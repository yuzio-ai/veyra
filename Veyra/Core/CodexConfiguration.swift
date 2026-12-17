import Foundation
import Observation

enum CodexPathField: String, CaseIterable, Sendable {
    case home, executable
}

enum CodexPathError: Error, Equatable, Sendable {
    case absolutePathRequired, invalidDirectory, invalidExecutable

    var message: String {
        switch self {
        case .absolutePathRequired: L10n.text("Use an absolute path or a path beginning with ~. Not applied.")
        case .invalidDirectory: L10n.text("Choose an existing, readable directory. Not applied.")
        case .invalidExecutable: L10n.text("Choose an executable file. Not applied.")
        }
    }
}

enum CodexConfigurationState: Equatable, Sendable {
    case detecting, valid, notFound
    case invalid(CodexPathField)
}

struct CodexConfigurationReport: Equatable, Sendable {
    let location: CodexLocation
    let state: CodexConfigurationState
}

enum CodexPathCommitResult: Equatable {
    case applied, unchanged, superseded
    case rejected(CodexPathError)
}

enum CodexConfiguration {
    static func servicesAvailable(at location: CodexLocation) -> Bool {
        guard let executable = location.executable else { return false }
        return validateLocation(location.home, field: .home) == nil
            && validateLocation(executable, field: .executable) == nil
    }

    static func normalized(_ path: String) -> String {
        path.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Empty overrides are always allowed, even when discovery currently fails.
    static func validate(_ path: String, field: CodexPathField) async -> CodexPathError? {
        await Task.detached { () -> CodexPathError? in
            let path = normalized(path)
            guard !path.isEmpty else { return nil }
            let expanded = (path as NSString).expandingTildeInPath
            guard (expanded as NSString).isAbsolutePath else { return .absolutePathRequired }
            return validateLocation(URL(fileURLWithPath: expanded), field: field)
        }.value
    }

    static func inspect(home: String, executable: String) async -> CodexConfigurationReport {
        await Task.detached {
            let location = CodexLocation.resolve(homePath: home, executablePath: executable)
            let state: CodexConfigurationState
            if home.isEmpty, executable.isEmpty, location.executable == nil {
                state = .notFound
            } else if validateLocation(location.home, field: .home) != nil {
                state = .invalid(.home)
            } else if let executable = location.executable {
                state = validateLocation(executable, field: .executable) == nil ? .valid : .invalid(.executable)
            } else {
                state = .notFound
            }
            return CodexConfigurationReport(location: location, state: state)
        }.value
    }

    private static func validateLocation(_ url: URL, field: CodexPathField) -> CodexPathError? {
        let resolved = url.resolvingSymlinksInPath()
        let values = try? resolved.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
        let files = FileManager.default
        switch field {
        case .home:
            return values?.isDirectory == true && files.isReadableFile(atPath: resolved.path)
                && files.isExecutableFile(atPath: resolved.path) ? nil : .invalidDirectory
        case .executable:
            return values?.isRegularFile == true && files.isExecutableFile(atPath: resolved.path)
                ? nil : .invalidExecutable
        }
    }
}

@MainActor @Observable
final class CodexSettingsStore {
    private(set) var state: CodexConfigurationState = .detecting
    private(set) var location: CodexLocation?
    private(set) var resetRevision = 0

    @ObservationIgnored private let currentPaths: @MainActor () -> (home: String, executable: String)
    @ObservationIgnored private let applyPaths: @MainActor (String, String) -> Void
    @ObservationIgnored private let inspectConfiguration: @Sendable (String, String) async -> CodexConfigurationReport
    @ObservationIgnored private let validatePath: @Sendable (String, CodexPathField) async -> CodexPathError?
    @ObservationIgnored private var detectionRevision = 0
    @ObservationIgnored private var pathRevisions: [CodexPathField: Int] = [:]

    init(currentPaths: @escaping @MainActor () -> (home: String, executable: String),
         applyPaths: @escaping @MainActor (String, String) -> Void,
         inspectConfiguration: @escaping @Sendable (String, String) async -> CodexConfigurationReport = CodexConfiguration.inspect,
         validatePath: @escaping @Sendable (String, CodexPathField) async -> CodexPathError? = CodexConfiguration.validate) {
        self.currentPaths = currentPaths
        self.applyPaths = applyPaths
        self.inspectConfiguration = inspectConfiguration
        self.validatePath = validatePath
    }

    var hasManualPaths: Bool {
        let paths = currentPaths()
        return !paths.home.isEmpty || !paths.executable.isEmpty
    }

    func displayedPath(for field: CodexPathField) -> String {
        let paths = currentPaths()
        switch field {
        case .home: return paths.home.isEmpty ? location?.home.path ?? "" : paths.home
        case .executable: return paths.executable.isEmpty ? location?.executable?.path ?? "" : paths.executable
        }
    }

    func detect() async {
        detectionRevision += 1
        let request = detectionRevision
        let paths = currentPaths()
        state = .detecting
        let report = await inspectConfiguration(paths.home, paths.executable)
        guard request == detectionRevision, currentPaths() == paths, !Task.isCancelled else { return }
        location = report.location
        state = report.state
    }

    func commit(_ text: String, field: CodexPathField, resetVersion: Int? = nil) async -> CodexPathCommitResult {
        guard resetVersion == nil || resetVersion == resetRevision else { return .superseded }
        let path = CodexConfiguration.normalized(text)
        pathRevisions[field, default: 0] += 1
        let request = pathRevisions[field]
        let error = await validatePath(path, field)
        guard request == pathRevisions[field], !Task.isCancelled else { return .superseded }
        if let error { return .rejected(error) }
        let current = currentPaths()
        let oldPath = field == .home ? current.home : current.executable
        guard path != oldPath else { return .unchanged }
        state = .detecting
        applyPaths(field == .home ? path : current.home,
                   field == .executable ? path : current.executable)
        await detect()
        return .applied
    }

    func restoreAutomatic() async {
        // Invalidate pending and queued field validations before clearing both overrides.
        resetRevision += 1
        for field in CodexPathField.allCases { pathRevisions[field, default: 0] += 1 }
        if hasManualPaths {
            state = .detecting
            applyPaths("", "")
        }
        await detect()
    }
}
