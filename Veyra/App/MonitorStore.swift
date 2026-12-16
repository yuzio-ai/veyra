import Foundation
import Observation

@MainActor @Observable
final class MonitorStore {
    static let shared = MonitorStore()
    var quota = QuotaDisplayState()
    var tasks: [TaskSnapshot] = [] {
        didSet {
            cachedList = nil
            let count = tasks.count { $0.activity == .running }
            if runningCount != count { runningCount = count }
        }
    }
    var taskAncestors: [TaskReference] = [] { didSet { cachedList = nil } }
    private(set) var runningCount = 0
    @ObservationIgnored private var cachedList: TaskListPresentation?

    var taskList: TaskListPresentation {
        // Observe both inputs even on cache hits. Background polling needs only the count.
        let tasks = tasks, ancestors = taskAncestors
        if let cachedList { return cachedList }
        let list = TaskListPresentation(tasks: tasks, ancestors: ancestors)
        cachedList = list
        return list
    }

    private(set) var hasTaskSnapshot = false
    @ObservationIgnored var tasksUpdatedAt: Date? {
        didSet {
            if hasTaskSnapshot != (tasksUpdatedAt != nil) { hasTaskSnapshot = tasksUpdatedAt != nil }
        }
    }
    var taskError: String?
    var taskWarning: TaskReadWarning?
    var quotaBusy = false
    var tasksBusy = false
    var panelVisible = false
    var nextCalibrationAt: Date?
    var homePath: String
    var executablePath: String
    private(set) var pathResetRevision = 0
    private(set) var configurationState: CodexConfigurationState = .detecting
    private(set) var configurationLocation: CodexLocation?
    var hasManualPaths: Bool { !homePath.isEmpty || !executablePath.isEmpty }
    private(set) var codexServiceWarning: String?
    @ObservationIgnored private var previouslyHadCodexServices = false
    var taskReadState: TaskSourceReadState = .detecting
    private(set) var codexServicesAvailable = false
    var isPreview = false
    @ObservationIgnored private let resolveLocation: @Sendable (String, String) -> CodexLocation
    @ObservationIgnored private let inspectServices: @Sendable (CodexLocation) -> Bool

    @ObservationIgnored private var calibrationPolicy = QuotaCalibrationPolicy()
    @ObservationIgnored private var calibrationTask: Task<Void, Never>?
    @ObservationIgnored private var quotaPollingTask: Task<Void, Never>?
    @ObservationIgnored private var quotaWakeAt: Date?
    @ObservationIgnored private var lastQuotaAttemptAt: Date?
    @ObservationIgnored private var automaticQuotaEnabled = false
    @ObservationIgnored private var serviceRevision = 0
    @ObservationIgnored private var revision = 0
    @ObservationIgnored private var lifecycleRevision = 0
    @ObservationIgnored private var detectionRevision = 0
    @ObservationIgnored private var pathRevisions: [CodexPathField: Int] = [:]
    @ObservationIgnored private let inspectConfiguration: @Sendable (String, String) async -> CodexConfigurationReport
    @ObservationIgnored private let validatePath: @Sendable (String, CodexPathField) async -> CodexPathError?
    @ObservationIgnored private var authStamp: String?
    @ObservationIgnored private var suspended = false
    @ObservationIgnored private var attemptedLocalRead = false
    @ObservationIgnored private let projectResolver = TaskProjectResolver()
    @ObservationIgnored private let readLocal: @Sendable (URL) async throws -> TaskReadResult
    @ObservationIgnored private let fetchQuota: @Sendable (CodexLocation) async -> QuotaRefresh
    @ObservationIgnored private let now: @MainActor () -> Date
    @ObservationIgnored private let clock: PollingClock
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private lazy var scheduler = PollingScheduler(clock: clock) { [weak self] in
        await self?.refreshLocal()
    }

    init(readLocal: (@Sendable (URL) async throws -> TaskReadResult)? = nil,
         fetchQuota: (@Sendable (CodexLocation) async -> QuotaRefresh)? = nil,
         clock: PollingClock = .continuous(), now: @escaping @MainActor () -> Date = Date.init,
         defaults: UserDefaults = .standard,
         inspectConfiguration: @escaping @Sendable (String, String) async -> CodexConfigurationReport = CodexConfiguration.inspect,
         validatePath: @escaping @Sendable (String, CodexPathField) async -> CodexPathError? = CodexConfiguration.validate,
         inspectServices: @escaping @Sendable (CodexLocation) -> Bool = CodexConfiguration.servicesAvailable,
         resolveLocation: @escaping @Sendable (String, String) -> CodexLocation = { .resolve(homePath: $0, executablePath: $1) }) {
        self.resolveLocation = resolveLocation
        self.inspectServices = inspectServices
        self.inspectConfiguration = inspectConfiguration
        self.validatePath = validatePath
        let reader = LocalTaskReader()
        self.readLocal = readLocal ?? { try await reader.fetch(home: $0) }
        self.fetchQuota = fetchQuota ?? { location in
            let client = AppServerClient()
            let result = await client.fetch(location: location)
            await client.shutdown()
            return result
        }
        self.clock = clock; self.now = now; self.defaults = defaults
        homePath = defaults.string(forKey: "codexHome") ?? ""
        executablePath = defaults.string(forKey: "codexExecutable") ?? ""
        codexServicesAvailable = inspectServices(resolveLocation(homePath, executablePath))
        previouslyHadCodexServices = codexServicesAvailable
    }
    var location: CodexLocation { resolveLocation(homePath, executablePath) }
    var showsQuota: Bool { isPreview ? previewCodexServicesAvailable : codexServicesAvailable }
    var previewCodexServicesAvailable = true
    /// Task health is independent of the executable paths used for online quota.
    var hasSourceWarning: Bool { taskError != nil || taskWarning != nil }
    var taskSourceWarningSummary: String? {
        hasSourceWarning ? L10n.text("Some task data is unavailable. Running count may be incomplete.") : nil
    }
    var sourceDetectionFinished: Bool { taskReadState != .detecting }
    var noSourcesFound: Bool { taskReadState == .notFound && !showsQuota }
    var hasNoTaskData: Bool { taskReadState == .notFound && showsQuota }
    var pollingSeconds: Int {
        Int(TaskPollingPolicy.interval(panelVisible: panelVisible, hasRunningTasks: runningCount > 0).components.seconds)
    }

    var menu: MenuBarPresentation {
        let count = hasTaskSnapshot || taskReadState == .notFound ? String(runningCount) : "—"
        let windows = showsQuota ? quota.snapshot?.menuWindows ?? [] : []
        let marker = quota.error == nil ? "" : "*"
        let quotaLabel = windows.isEmpty ? L10n.text("Quota —") : windows.map {
            "\($0.durationLabel) \(DisplayFormat.percent($0.remainingPercent))\(marker)"
        }.joined(separator: " · ")
        let label = showsQuota ? L10n.text("\(quotaLabel) · Running \(count)") : L10n.text("Running \(count)")
        let tooltip = [label, taskSourceWarningSummary, codexServiceWarning].compactMap { $0 }.joined(separator: " · ")
        return MenuBarPresentation(icon: .init(windows: windows, showsQuota: showsQuota, taskCount: count),
                                   tooltip: tooltip)
    }

    func start() {
        guard !isPreview else { return }
        lifecycleRevision += 1
        suspended = false
        automaticQuotaEnabled = true
        scheduler.start()
    }
    func stop() {
        lifecycleRevision += 1
        automaticQuotaEnabled = false
        cancelQuotaWait()
        scheduler.stop()
    }
    func setPanelVisible(_ visible: Bool) {
        guard panelVisible != visible else { return }
        panelVisible = visible
        guard !isPreview else { return }
        scheduler.update(panelVisible: visible, hasRunningTasks: runningCount > 0)
    }
    func sleep() { suspended = true; stop() }
    func wake() { start() }

    /// Refresh local activity; the independent quota schedule never blocks task reads.
    func refreshAll() async {
        guard !isPreview, !suspended else { return }
        tasksBusy = true
        await scheduler.refreshNow()
        tasksBusy = false
    }
    func calibrateQuota() async {
        guard !isPreview, !suspended else { return }
        let location = location
        refreshServiceAvailability()
        guard showsQuota else { return }
        let initialAuth = checkAuthentication(at: location.home)
        if let calibrationTask { await calibrationTask.value; return }
        guard calibrationPolicy.allowsRequest(at: now()) else { return }
        let version = revision, serviceVersion = serviceRevision, started = now()
        lastQuotaAttemptAt = started
        calibrationPolicy.began(at: started)
        nextCalibrationAt = calibrationPolicy.nextAllowedAt
        quotaBusy = true
        let task = Task { [weak self, fetchQuota] in
            let result = await fetchQuota(location)
            guard let self, version == self.revision else { return }
            self.refreshServiceAvailability()
            // Keep account-level cooldowns even when service availability changes
            // while the request is pending.
            self.calibrationPolicy.finished(result, startedAt: started, now: self.now())
            self.nextCalibrationAt = self.calibrationPolicy.nextAllowedAt
            let currentAuth = AppServerClient.authenticationStamp(at: location.home)
            if serviceVersion == self.serviceRevision, self.showsQuota {
                var next = self.quota
                if currentAuth != initialAuth {
                    next.invalidateAccount()
                    next.error = L10n.text("Your sign-in has changed. Sync quota again.")
                } else { next.apply(result) }
                if next != self.quota { self.quota = next }
            }
            self.authStamp = currentAuth
            self.quotaBusy = false
            self.calibrationTask = nil
            self.scheduleQuotaRefresh()
        }
        calibrationTask = task
        await task.value
    }
    private func refreshLocal() async {
        let version = revision, location = location
        let input: [TaskSnapshot], ancestors: [TaskReference]
        var stateDatabase: URL?
        guard !suspended else { return }
        refreshServiceAvailability()
        if !attemptedLocalRead { tasksBusy = true; attemptedLocalRead = true }
        checkAuthentication(at: location.home)
        do {
            let result = try await readLocal(location.home)
            guard version == revision else { return }
            stateDatabase = result.stateDatabase
            input = result.tasks
            ancestors = result.ancestors
            tasksUpdatedAt = result.fetchedAt
            if taskReadState != .available { taskReadState = .available }
            if taskWarning != result.warning { taskWarning = result.warning }
            if taskError != nil { taskError = nil }
        } catch {
            guard version == revision else { return }
            let missing = error is LocalTaskReadFailure
            let homeMissing: Bool
            if case LocalTaskReadFailure.homeMissing = error { homeMissing = true } else { homeMissing = false }
            let expected = hasTaskSnapshot || (homeMissing && hasManualPaths)
            let message: String? = missing && !expected ? nil
                : L10n.text("Unable to read Codex task records. Check its data directory.")
            let state: TaskSourceReadState = missing && !expected ? .notFound : .failed
            if taskReadState != state { taskReadState = state }
            if taskError != message { taskError = message }
            if taskWarning != nil { taskWarning = nil }
            // The resolver overwrites every assignment, including cached ancestors.
            ancestors = taskAncestors
            input = tasks.map { task in
                var copy = task; copy.activity = .unknown
                return copy
            }
        }
        let resolved = await projectResolver.resolve(tasks: input, ancestors: ancestors, home: location.home,
                                                     stateDatabase: stateDatabase)
        guard version == revision else { return }
        if taskAncestors != resolved.ancestors { taskAncestors = resolved.ancestors }
        if tasks != resolved.tasks { tasks = resolved.tasks }
        if tasksBusy { tasksBusy = false }
        scheduler.update(panelVisible: panelVisible, hasRunningTasks: runningCount > 0)
        scheduleQuotaRefresh()
    }

    /// Check service paths independently of local task database availability.
    func refreshServiceAvailability() {
        let location = location
        let available = inspectServices(location)
        let expectsServices = !executablePath.isEmpty || previouslyHadCodexServices
            || (!homePath.isEmpty && location.executable != nil)
        let warning = !available && expectsServices
            ? L10n.text("Codex quota is unavailable. Check its paths in Settings.") : nil
        if codexServiceWarning != warning { codexServiceWarning = warning }
        if available { previouslyHadCodexServices = true }
        guard available != codexServicesAvailable else { return }
        codexServicesAvailable = available
        serviceRevision += 1
        quota = QuotaDisplayState()
        cancelQuotaWait()
        scheduleQuotaRefresh()
    }

    private func cancelQuotaWait() {
        quotaPollingTask?.cancel()
        quotaPollingTask = nil
        quotaWakeAt = nil
    }

    private func scheduleQuotaRefresh() {
        guard automaticQuotaEnabled, !suspended, !isPreview, showsQuota, !quotaBusy else {
            cancelQuotaWait()
            return
        }
        let interval: TimeInterval = runningCount == 0 ? 3600 : 60
        let due = max(lastQuotaAttemptAt?.addingTimeInterval(interval) ?? now(),
                      calibrationPolicy.nextAllowedAt ?? .distantPast)
        guard quotaWakeAt != due || quotaPollingTask == nil else { return }
        quotaPollingTask?.cancel()
        quotaWakeAt = due
        quotaPollingTask = Task { [weak self, clock] in
            guard let self else { return }
            let delay = due.timeIntervalSince(self.now())
            do { if delay > 0 { try await clock.sleep(.seconds(delay)) } } catch { return }
            guard !Task.isCancelled, self.automaticQuotaEnabled, !self.suspended else { return }
            self.quotaPollingTask = nil; self.quotaWakeAt = nil
            await self.calibrateQuota()
        }
    }

    @discardableResult
    private func checkAuthentication(at home: URL) -> String {
        let stamp = AppServerClient.authenticationStamp(at: home)
        if let authStamp, authStamp != stamp {
            quota = QuotaDisplayState()
        }
        authStamp = stamp
        return stamp
    }

    func displayedPath(for field: CodexPathField) -> String {
        switch field {
        case .home: homePath.isEmpty ? configurationLocation?.home.path ?? "" : homePath
        case .executable: executablePath.isEmpty ? configurationLocation?.executable?.path ?? "" : executablePath
        }
    }

    func detectConfiguration() async {
        detectionRevision += 1
        let request = detectionRevision, version = revision
        configurationState = .detecting
        let report = await inspectConfiguration(homePath, executablePath)
        guard request == detectionRevision, version == revision, !Task.isCancelled else { return }
        configurationLocation = report.location
        configurationState = report.state
    }

    func commitPath(_ text: String, field: CodexPathField, resetVersion: Int? = nil) async -> CodexPathCommitResult {
        guard resetVersion == nil || resetVersion == pathResetRevision else { return .superseded }
        let path = CodexConfiguration.normalized(text)
        pathRevisions[field, default: 0] += 1
        let request = pathRevisions[field]
        let error = await validatePath(path, field)
        guard request == pathRevisions[field], !Task.isCancelled else { return .superseded }
        if let error { return .rejected(error) }
        let oldPath = field == .home ? homePath : executablePath
        guard path != oldPath else { return .unchanged }
        saveSettings(home: field == .home ? path : homePath,
                     executable: field == .executable ? path : executablePath)
        await detectConfiguration()
        return .applied
    }

    func restoreAutomaticPaths() async {
        // Invalidate pending and queued field validations before clearing both overrides.
        pathResetRevision += 1
        for field in CodexPathField.allCases { pathRevisions[field, default: 0] += 1 }
        if hasManualPaths { saveSettings(home: "", executable: "") }
        await detectConfiguration()
    }

    func saveSettings(home: String, executable: String) {
        stop()
        revision += 1
        detectionRevision += 1
        configurationState = .detecting
        calibrationTask = nil
        homePath = home.trimmingCharacters(in: .whitespacesAndNewlines)
        executablePath = executable.trimmingCharacters(in: .whitespacesAndNewlines)
        defaults.set(homePath, forKey: "codexHome")
        defaults.set(executablePath, forKey: "codexExecutable")
        quota = QuotaDisplayState()
        calibrationPolicy = QuotaCalibrationPolicy(); nextCalibrationAt = nil; authStamp = nil
        lastQuotaAttemptAt = nil; serviceRevision += 1
        tasks = []
        tasksUpdatedAt = nil
        taskError = nil; taskWarning = nil; taskReadState = .detecting
        taskAncestors = []
        quotaBusy = false; tasksBusy = false
        refreshServiceAvailability()
        attemptedLocalRead = false
        // Join any old local read, then immediately read the new location once it has drained.
        let version = revision, lifecycle = lifecycleRevision
        Task { [weak self] in
            guard let self else { return }
            await self.scheduler.drain()
            guard version == self.revision, lifecycle == self.lifecycleRevision, !self.suspended else { return }
            self.start()
        }
    }
}

struct MenuBarPresentation: Equatable {
    struct Icon: Equatable {
        let windows: [QuotaWindow]
        let showsQuota: Bool
        let taskCount: String
    }
    let icon: Icon
    let tooltip: String
    var accessibilityLabel: String { L10n.text("Veyra, \(tooltip)") }
}
