import Foundation

/// Retain only the fields used by monitoring, never the decoded source tree.
private struct ThreadSourceMetadata: Sendable {
    let parentID: String?
    let agentPath: String?
    let agentNickname: String?
    let agentRole: String?
    let isInternal: Bool

    init(source: String, model: String?, decode: (Data) throws -> JSONValue) {
        let review = model?.hasPrefix("codex-auto-review") == true
        guard !review, !source.isEmpty, source != "cli", source != "exec",
              let value = try? decode(Data(source.utf8)) else {
            isInternal = review
            parentID = nil; agentPath = nil; agentNickname = nil; agentRole = nil
            return
        }
        let agent = value["subagent"]
        isInternal = agent["other"].string != nil
        let spawn = agent["thread_spawn"]
        parentID = TaskText.nonempty(spawn["parent_thread_id"].string)
        agentPath = TaskText.nonempty(spawn["agent_path"].string)
        agentNickname = TaskText.nonempty(spawn["agent_nickname"].string)
        agentRole = TaskText.nonempty(spawn["agent_role"].string)
    }
}

struct ThreadMetadata: Sendable {
    let id: String
    let title: String
    let rolloutPath: String
    let model: String?
    let source: String
    let updatedAt: Date
    let tokens: Int64?
    var archived = false
    var storedAgentPath: String?
    var storedAgentNickname: String?
    var storedAgentRole: String?
    var workingDirectory: String?
    var projectID: String?
    var originator: String?
    private let parsed: ThreadSourceMetadata

    init(id: String, title: String, rolloutPath: String, model: String?, source: String,
         updatedAt: Date, tokens: Int64?, archived: Bool = false, storedAgentPath: String? = nil,
         storedAgentNickname: String? = nil, storedAgentRole: String? = nil, workingDirectory: String? = nil,
         projectID: String? = nil, originator: String? = nil,
         decodeSource: (Data) throws -> JSONValue = JSONValue.decode) {
        self.id = id; self.title = title; self.rolloutPath = rolloutPath
        self.model = model; self.source = source; self.updatedAt = updatedAt; self.tokens = tokens
        self.archived = archived; self.storedAgentPath = storedAgentPath
        self.storedAgentNickname = storedAgentNickname; self.storedAgentRole = storedAgentRole
        self.workingDirectory = workingDirectory; self.projectID = projectID; self.originator = originator
        parsed = ThreadSourceMetadata(source: source, model: model, decode: decodeSource)
    }

    var isInternal: Bool { parsed.isInternal }
    var parentID: String? { parsed.parentID }
    var agentPath: String? { TaskText.nonempty(storedAgentPath) ?? parsed.agentPath }
    var agentNickname: String? { TaskText.nonempty(storedAgentNickname) ?? parsed.agentNickname }
    var agentRole: String? { TaskText.nonempty(storedAgentRole) ?? parsed.agentRole }
    var displayTitle: String { TaskText.title(title, id: id, parentID: parentID, agentPath: agentPath, nickname: agentNickname) }
    var reference: TaskReference {
        TaskReference(id: id, title: displayTitle, parentID: parentID,
                      workingDirectory: workingDirectory, projectID: projectID, source: taskSource)
    }
    var taskSource: TaskSource {
        if parentID != nil { return .subtask }
        return ["cli", "exec"].contains(source) ? .cli : .desktop
    }
}

/// All derived indexes share the lifetime of the successful SQLite query.
struct ThreadMetadataSnapshot: Sendable {
    private(set) var threads: [ThreadMetadata] = []
    private var threadIndexByID: [String: Int] = [:]
    private(set) var originPaths: Set<String> = []
    private(set) var retainedPaths: Set<String> = []

    init(capacity: Int) {
        threads.reserveCapacity(capacity)
        threadIndexByID.reserveCapacity(capacity)
        retainedPaths.reserveCapacity(capacity)
    }

    mutating func append(_ thread: ThreadMetadata) {
        guard !thread.isInternal else { return }
        if threadIndexByID[thread.id] == nil { threadIndexByID[thread.id] = threads.count }
        threads.append(thread)
        retainedPaths.insert(thread.rolloutPath)
        if !thread.archived && thread.originator == nil && thread.parentID == nil {
            originPaths.insert(thread.rolloutPath)
        }
    }

    subscript(id: String) -> ThreadMetadata? {
        threadIndexByID[id].map { threads[$0] }
    }
}

enum TurnResolution: Equatable, Sendable {
    case known(TurnBoundary)
    case absent
    case ambiguous
}

enum TaskResolver {
    static let recentActivityWindow: TimeInterval = 86_400

    static func mergeBoundaries(rollout: TurnBoundary?, stored: TurnBoundary?) -> TurnResolution {
        guard let fileTurn = rollout else { return stored.map { .known($0) } ?? .absent }
        guard let dbTurn = stored else { return .known(fileTurn) }

        if let id = fileTurn.turnID, !id.isEmpty, id == dbTurn.turnID {
            // Completion of this exact turn is authoritative even when the database
            // rounded its timestamp down to before the fractional start timestamp.
            if fileTurn.isRunning != dbTurn.isRunning {
                return .known(fileTurn.isRunning ? dbTurn : fileTurn)
            }
            return .known(TurnBoundary(turnID: id, isRunning: fileTurn.isRunning,
                                       date: fileTurn.date ?? dbTurn.date))
        }
        if !fileTurn.isRunning && !dbTurn.isRunning { return .known(fileTurn) }
        if let fileDate = fileTurn.date?.timeIntervalSince1970,
           let dbDate = dbTurn.date?.timeIntervalSince1970, fileDate.isFinite, dbDate.isFinite {
            let fileSecond = floor(fileDate), dbSecond = floor(dbDate)
            if fileSecond != dbSecond { return .known(fileSecond > dbSecond ? fileTurn : dbTurn) }
        }
        // Different (or missing) IDs within the same second cannot establish turn order.
        return .ambiguous
    }

    static func resolve(metadata: ThreadMetadata, rollout: RolloutState, storedTurn: TurnBoundary?, evidence: ProcessEvidence, processMatch: Bool? = nil, now: Date = Date()) -> TaskSnapshot? {
        guard !metadata.isInternal else { return nil }
        let resolution = mergeBoundaries(rollout: rollout.boundary, stored: storedTurn)
        let boundary: TurnBoundary?
        if case .known(let value) = resolution { boundary = value } else { boundary = nil }
        guard boundary?.isRunning != false else { return nil }
        let hasProcess = processMatch ?? evidence.matches(threadID: metadata.id, path: metadata.rolloutPath)
        guard hasProcess || boundary?.isRunning == true || resolution == .ambiguous else { return nil }
        // Historical inProgress records can outlive their process indefinitely.
        // Use recorded activity, never file timestamps that a migration may refresh.
        if evidence.reliable && !hasProcess && isExpired(metadata: metadata, rollout: rollout, storedTurn: storedTurn, now: now) { return nil }
        let activity: TaskActivity = boundary?.isRunning == true && hasProcess && evidence.reliable ? .running : .unknown
        let usage = rollout.usage ?? TokenUsage(total: metadata.tokens)
        return TaskSnapshot(id: metadata.id, title: metadata.displayTitle, model: rollout.model ?? metadata.model,
                            source: metadata.taskSource, parentID: metadata.parentID,
                            startedAt: boundary?.isRunning == true ? boundary?.date : nil,
                            updatedAt: rollout.usageDate ?? metadata.updatedAt, tokens: usage, activity: activity,
                            agentPath: metadata.agentPath, agentNickname: metadata.agentNickname, agentRole: metadata.agentRole,
                            progress: metadata.parentID == nil ? nil : rollout.display.progress(for: boundary),
                            workingDirectory: metadata.workingDirectory, projectID: metadata.projectID,
                            apiCostSource: .codex(URL(fileURLWithPath: metadata.rolloutPath)),
                            contextUsage: rollout.context.usage, rolloutModifiedAt: rollout.modifiedAt,
                            recordedOrigin: .resolve(originator: metadata.originator ?? rollout.originator, source: metadata.source))
    }

    static func isExpired(metadata: ThreadMetadata, rollout: RolloutState, storedTurn: TurnBoundary?, now: Date) -> Bool {
        let latestActivity = [metadata.updatedAt, rollout.usageDate, rollout.boundary?.date, storedTurn?.date]
            .compactMap { $0?.timeIntervalSince1970 }
            .filter { $0.isFinite && $0 > 0 }
            .max()
        guard let latestActivity else { return false }
        return now.timeIntervalSince1970 - latestActivity >= recentActivityWindow
    }
}

actor LocalTaskReader {
    private var rollouts = RolloutReader()
    private var lastHome: URL?
    private var readRevision: UInt64 = 0
    private(set) var metadataBuildCount = 0
    private let metadataCache = SQLiteReadCache<ThreadMetadataSnapshot>()
    private let historyCache = SQLiteReadCache<[String: TurnBoundary]>()
    private let now: @Sendable () -> Date
    private let collectEvidence: @Sendable (URL) async -> ProcessEvidence

    init(collectEvidence: @escaping @Sendable (URL) async -> ProcessEvidence = ProcessEvidence.collect) {
        self.init(now: { Date() }, collectEvidence: collectEvidence)
    }

    init(now: @escaping @Sendable () -> Date,
         collectEvidence: @escaping @Sendable (URL) async -> ProcessEvidence = ProcessEvidence.collect) {
        self.now = now
        self.collectEvidence = collectEvidence
    }

    func fetch(home: URL) async throws -> TaskReadResult {
        let checkedAt = now()
        readRevision &+= 1
        let revision = readRevision
        if lastHome != home {
            rollouts = RolloutReader(); lastHome = home
            metadataCache.reset(); historyCache.reset()
        }
        var metrics = TaskReadMetrics()
        do {
            _ = try FileManager.default.contentsOfDirectory(at: home, includingPropertiesForKeys: nil)
        } catch {
            let failure = error as NSError
            if failure.domain == NSCocoaErrorDomain,
               [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(failure.code) {
                throw LocalTaskReadFailure.homeMissing
            }
            throw error
        }
        guard let stateURL = SQLiteReader.database(named: "state", in: home) else {
            metadataCache.reset()
            // Only inspect the fallback directory when no usable database was
            // discovered. An unrelated sqlite path must not block a root database.
            let sqlite = home.appendingPathComponent("sqlite")
            if FileManager.default.fileExists(atPath: sqlite.path) {
                _ = try FileManager.default.contentsOfDirectory(at: sqlite, includingPropertiesForKeys: nil)
            }
            throw LocalTaskReadFailure.databaseMissing
        }
        // Only the evidence collection leaves this actor. Both SQLite caches
        // remain confined here and finish reading before the first suspension.
        async let pendingEvidence = collectEvidence(home)
        metrics.processCollections = 1
        let loaded = try metadataCache.load(url: stateURL, query: Self.readMetadata)
        let metadata = loaded.value
        metrics.metadataQueries = loaded.queried ? 1 : 0
        if loaded.queried {
            metadataBuildCount += 1
            rollouts.keepOnly(paths: metadata.retainedPaths)
        }
        var turns: [String: TurnBoundary] = [:]
        var historyUnavailable = false
        if let historyURL = SQLiteReader.database(named: "thread_history", in: home) {
            do {
                let loaded = try historyCache.load(url: historyURL, query: Self.readHistory)
                turns = loaded.value
                metrics.historyQueries = loaded.queried ? 1 : 0
            } catch { historyUnavailable = true }
        } else { historyCache.reset() }

        let evidence = await pendingEvidence
        // A reentrant fetch may have replaced the snapshot and its rollout cursors.
        guard revision == readRevision else { throw CancellationError() }
        try Task.checkCancellation()
        var tasks: [TaskSnapshot] = [], unreadable = false
        let recent = checkedAt.addingTimeInterval(-TaskResolver.recentActivityWindow)
        // Share one snapshot even if the thread needing a deeper scan comes last.
        var candidates: [(index: Int, hasProcess: Bool, stored: TurnBoundary?)] = []
        var boundaryPaths: Set<String> = []
        for (index, thread) in metadata.threads.enumerated() where !thread.archived {
            let hasProcess = evidence.matches(threadID: thread.id, path: thread.rolloutPath)
            let stored = turns[thread.id]
            guard hasProcess || stored?.isRunning == true || (stored == nil && thread.updatedAt > recent) else { continue }
            candidates.append((index, hasProcess, stored))
            if stored == nil { boundaryPaths.insert(thread.rolloutPath) }
        }

        var readPaths: [String: RolloutState] = [:]
        for (index, hasProcess, stored) in candidates {
            let thread = metadata.threads[index]
            let rollout: RolloutState
            do {
                if let cached = readPaths[thread.rolloutPath] { rollout = cached }
                else {
                    rollout = try rollouts.read(URL(fileURLWithPath: thread.rolloutPath),
                                                requireBoundary: boundaryPaths.contains(thread.rolloutPath),
                                                readOriginator: metadata.originPaths.contains(thread.rolloutPath))
                    metrics.rolloutBytes += rollouts.lastReadByteCount
                    metrics.rolloutOpens += rollouts.lastOpenCount
                    readPaths[thread.rolloutPath] = rollout
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                rollout = RolloutState()
                if evidence.reliable && !hasProcess,
                   TaskResolver.isExpired(metadata: thread, rollout: rollout, storedTurn: stored, now: checkedAt),
                   Self.hasCompressedReplacement(for: thread.rolloutPath, readError: error) {
                    // Codex can compress old logs without updating rollout_path or
                    // clearing inProgress. This expired task needs no live details.
                    continue
                }
                unreadable = true
            }
            if let snapshot = TaskResolver.resolve(metadata: thread, rollout: rollout, storedTurn: stored,
                                                   evidence: evidence, processMatch: hasProcess, now: checkedAt) {
                tasks.append(snapshot)
            }
        }
        tasks.sort {
            if $0.activity != $1.activity { return $0.activity == .running }
            if $0.startedAt != $1.startedAt { return ($0.startedAt ?? .distantPast) > ($1.startedAt ?? .distantPast) }
            return $0.id < $1.id
        }
        let taskIDs = Set(tasks.map(\.id))
        var ancestors: [String: TaskReference] = [:]
        for task in tasks {
            var parentID = task.parentID, seen: Set<String> = [task.id]
            while let id = parentID, seen.insert(id).inserted, let parent = metadata[id] {
                if !taskIDs.contains(id) { ancestors[id] = parent.reference }
                parentID = parent.parentID
            }
        }
        let warning: TaskReadWarning? = !evidence.reliable ? .processUnverified
            : historyUnavailable ? .historyUnavailable
            : unreadable ? .sessionUnreadable : nil
        return TaskReadResult(tasks: tasks, fetchedAt: checkedAt, warning: warning,
                              metrics: metrics,
                              ancestors: ancestors.values.sorted { $0.id < $1.id })
    }

    private static func hasCompressedReplacement(for path: String, readError: Error) -> Bool {
        let error = readError as NSError
        guard error.domain == NSCocoaErrorDomain,
              error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError else { return false }
        let url = URL(fileURLWithPath: path)
        guard url.pathExtension == "jsonl" else { return false }
        return (try? url.appendingPathExtension("zst").resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
    }

    private static func readMetadata(_ db: SQLiteReader) throws -> ThreadMetadataSnapshot {
        let columns = try db.columns(in: "threads")
        guard columns.contains("id"), columns.contains("rollout_path") else {
            throw MonitorFailure(L10n.text("This Codex database version is not supported."))
        }
        let optional = ["title", "name", "model", "source", "updated_at", "tokens_used", "archived", "agent_path", "agent_nickname", "agent_role", "cwd", "project_id", "originator"]
            .map { columns.contains($0) ? $0 : "NULL AS \($0)" }
        let rows = try db.rows("SELECT id, rollout_path, \(optional.joined(separator: ", ")) FROM threads")
        var snapshot = ThreadMetadataSnapshot(capacity: rows.count)
        for row in rows {
            guard let id = row["id"], let path = row["rollout_path"] else { continue }
            let name = TaskText.nonempty(row["name"]) ?? TaskText.nonempty(row["title"]) ?? ""
            let item = ThreadMetadata(id: id, title: name, rolloutPath: path, model: row["model"], source: row["source"] ?? "",
                                      updatedAt: Date(timeIntervalSince1970: Double(row["updated_at"] ?? "0") ?? 0),
                                      tokens: row["tokens_used"].flatMap(Int64.init), archived: row["archived"] == "1",
                                      storedAgentPath: row["agent_path"], storedAgentNickname: row["agent_nickname"], storedAgentRole: row["agent_role"],
                                      workingDirectory: TaskText.nonempty(row["cwd"]), projectID: TaskText.nonempty(row["project_id"]),
                                      originator: TaskText.nonempty(row["originator"]))
            snapshot.append(item)
        }
        return snapshot
    }

    private static func readHistory(_ history: SQLiteReader) throws -> [String: TurnBoundary] {
        let rows = try history.rows("""
            SELECT t.thread_id, t.turn_id, t.status, t.started_at, t.completed_at
            FROM thread_turns t JOIN
                (SELECT thread_id, MAX(rollout_ordinal) AS latest FROM thread_turns GROUP BY thread_id) latest
            ON t.thread_id = latest.thread_id AND t.rollout_ordinal = latest.latest
            """)
        var turns: [String: TurnBoundary] = [:]
        for row in rows {
            guard let id = row["thread_id"] else { continue }
            let running = row["status"] == "inProgress"
            let seconds = Double((running ? row["started_at"] : row["completed_at"]) ?? "")
            turns[id] = TurnBoundary(turnID: row["turn_id"], isRunning: running, date: seconds.map(Date.init(timeIntervalSince1970:)))
        }
        return turns
    }
}
