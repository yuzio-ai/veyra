import XCTest
import Foundation
import SQLite3

final class SQLiteFixture {
    private enum Failure: Error {
        case open, execute(String)
    }

    let home: URL
    private var handles: [String: OpaquePointer] = [:]
    init() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }
    deinit {
        handles.values.forEach { sqlite3_close($0) }
        try? FileManager.default.removeItem(at: home)
    }
    func execute(_ sql: String, database: String = "state_5") throws {
        if handles[database] == nil {
            var pointer: OpaquePointer?
            guard sqlite3_open(home.appendingPathComponent(database + ".sqlite").path, &pointer) == SQLITE_OK,
                  let pointer else { throw Failure.open }
            handles[database] = pointer
        }
        guard sqlite3_exec(handles[database], sql, nil, nil, nil) == SQLITE_OK else { throw Failure.execute(sql) }
    }
    func threads() throws {
        try execute("PRAGMA journal_mode=WAL; CREATE TABLE threads(id TEXT PRIMARY KEY, rollout_path TEXT, title TEXT, source TEXT, model TEXT, updated_at INTEGER, archived INTEGER)")
    }
    func insert(_ id: String, path: URL, updated: Int = 1788400000, archived: Bool = false, model: String = "test") throws {
        try execute("INSERT INTO threads VALUES ('\(id)', '\(path.path)', 'Fixture', 'cli', '\(model)', \(updated), \(archived ? 1 : 0))")
    }
    func log(_ name: String, used: Int = 20) throws -> URL {
        let path = home.appendingPathComponent(name + ".jsonl")
        let text = #"{"type":"event_msg","timestamp":"2026-09-03T01:00:00Z","payload":{"type":"token_count","rate_limits":{"limit_id":"codex","primary":{"used_percent":\#(used),"window_minutes":300}}}}"# + "\n"
        try text.write(to: path, atomically: false, encoding: .utf8)
        return path
    }
}

final class LocalTaskCacheTests: XCTestCase {
    func testSharedLogUsesStrongestBoundaryRequirementInEitherOrder() async throws {
        for ids in [["stored", "recent"], ["recent", "stored"]] {
            let fixture = try SQLiteFixture()
            try fixture.threads()
            try unfinishedHistory(fixture)
            try fixture.execute("INSERT INTO thread_turns VALUES('stored','one',1,'inProgress',1788397200,NULL)",
                                database: "thread_history_1")
            let url = fixture.home.appendingPathComponent("shared.jsonl")
            for id in ids { try fixture.insert(id, path: url) }
            let reader = LocalTaskReader(now: { Date(timeIntervalSince1970: 1788400001) }) { _ in
                ProcessEvidence(threadIDs: ["stored"])
            }
            for kind in ["task_started", "task_complete"] {
                let text = """
                {"type":"event_msg","payload":{"type":"\(kind)","turn_id":"one"}}
                {"padding":"\(String(repeating: "x", count: JSONLLineScanner.chunkSize))"}
                {"type":"turn_context","payload":{"model":"test"}}
                {"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":123}}}}

                """
                try Data(text.utf8).write(to: url, options: .atomic)
                let first = try await reader.fetch(home: fixture.home)
                XCTAssertEqual(first.tasks.map(\.id), kind == "task_started" ? ["stored", "recent"] : [])
                XCTAssertEqual(first.metrics.rolloutOpens, 1)
                let cached = try await reader.fetch(home: fixture.home)
                XCTAssertEqual(cached.tasks, first.tasks)
                XCTAssertEqual(cached.metrics.rolloutOpens, 0)
                XCTAssertEqual(cached.metrics.rolloutBytes, 0)
            }
        }
    }

    func testSharedUnfinishedHeaderIsReadOnceAcrossThreads() async throws {
        let fixture = try SQLiteFixture()
        try fixture.threads()
        let url = fixture.home.appendingPathComponent("shared.jsonl")
        let prefix = #"{"type":"session_meta","payload":{"originator":"codex_vscode","extra":""# + String(repeating: "a", count: 540_000)
        try Data(prefix.utf8).write(to: url)
        for id in ["one", "two"] { try fixture.insert(id, path: url) }
        let reader = LocalTaskReader { _ in ProcessEvidence(threadIDs: ["one", "two"]) }
        let initial = try await reader.fetch(home: fixture.home)
        XCTAssertEqual(initial.metrics.rolloutBytes, prefix.utf8.count)
        let suffix = Data("\"}}\n".utf8)
        try suffix.appendTo(url)
        let completed = try await reader.fetch(home: fixture.home)
        XCTAssertEqual(completed.metrics.rolloutBytes, suffix.count)
        XCTAssertEqual(completed.metrics.rolloutOpens, 1)
        XCTAssertEqual(completed.tasks.map(\.recordedOrigin), [.ide, .ide])
    }

    func testSourceDecodedOnceAndStoredAgentFieldsStillOverrideFallbacks() {
        var calls = 0
        func make(_ source: String, model: String? = nil) -> ThreadMetadata {
            ThreadMetadata(id: "id", title: "", rolloutPath: "log", model: model, source: source,
                           updatedAt: .distantPast, tokens: nil) { data in
                calls += 1
                return try JSONValue.decode(data)
            }
        }
        for source in ["cli", "exec", ""] {
            XCTAssertNil(make(source).parentID)
        }
        XCTAssertTrue(make("{}", model: "codex-auto-review").isInternal)
        XCTAssertEqual(calls, 0)
        var child = make(#"{"subagent":{"thread_spawn":{"parent_thread_id":"parent","agent_path":"/root/read","agent_nickname":"Ada","agent_role":"reader"}}}"#)
        XCTAssertEqual(child.reference.parentID, "parent")
        XCTAssertEqual(child.agentPath, "/root/read")
        XCTAssertEqual(child.agentNickname, "Ada")
        XCTAssertEqual(child.agentRole, "reader")
        XCTAssertFalse(child.isInternal)
        child.storedAgentNickname = " DB "
        child.storedAgentRole = " "
        XCTAssertEqual(child.agentNickname, "DB")
        XCTAssertEqual(child.agentRole, "reader")
        XCTAssertEqual(calls, 1)
        XCTAssertFalse(make("{").isInternal)
        XCTAssertTrue(make(#"{"subagent":{"other":"review"}}"#).isInternal)
        XCTAssertEqual(calls, 3)
    }

    func testSnapshotPreservesFirstAncestorAndSharedOriginPath() {
        var snapshot = ThreadMetadataSnapshot(capacity: 4)
        func add(_ id: String, _ path: String, source: String = "cli", archived: Bool = false) {
            snapshot.append(ThreadMetadata(id: id, title: path, rolloutPath: path, model: nil, source: source,
                                           updatedAt: .distantPast, tokens: nil, archived: archived))
        }
        add("parent", "archived", archived: true)
        add("child", "shared", source: #"{"subagent":{"thread_spawn":{"parent_thread_id":"parent"}}}"#)
        XCTAssertTrue(snapshot.originPaths.isEmpty)
        add("parent", "shared")
        add("internal", "excluded", source: #"{"subagent":{"other":"review"}}"#)
        XCTAssertEqual(snapshot["parent"]?.title, "archived")
        XCTAssertNil(snapshot["internal"])
        XCTAssertEqual(snapshot.threads.count, 3)
        XCTAssertEqual(snapshot.retainedPaths, ["archived", "shared"])
        XCTAssertEqual(snapshot.originPaths, ["shared"])
    }

    func testSharedLogAndIndexesSurviveCacheHitAndUnrelatedCommit() async throws {
        let fixture = try SQLiteFixture()
        try fixture.threads()
        try fixture.execute("CREATE TABLE other(value INTEGER)")
        let path = fixture.home.appendingPathComponent("shared.jsonl")
        try (#"{"type":"session_meta","payload":{"originator":"codex_vscode"}}"# + "\n")
            .write(to: path, atomically: false, encoding: .utf8)
        try fixture.insert("child", path: path)
        try fixture.insert("parent", path: path)
        try fixture.execute(#"UPDATE threads SET source='{"subagent":{"thread_spawn":{"parent_thread_id":"parent"}}}' WHERE id='child'"#)
        let reader = LocalTaskReader { _ in ProcessEvidence(threadIDs: ["child", "parent"]) }
        let first = try await reader.fetch(home: fixture.home)
        XCTAssertEqual(first.metrics.rolloutOpens, 1)
        XCTAssertEqual(first.tasks.map(\.recordedOrigin), [.ide, .ide])
        for commit in [false, true] {
            if commit { try fixture.execute("INSERT INTO other VALUES(1)") }
            let next = try await reader.fetch(home: fixture.home)
            XCTAssertEqual(next.metrics.metadataQueries, commit ? 1 : 0)
            let builds = await reader.metadataBuildCount
            XCTAssertEqual(builds, commit ? 2 : 1)
            XCTAssertEqual(next.metrics.rolloutOpens, 0)
            XCTAssertEqual(next.tasks, first.tasks)
        }
        try fixture.execute("DELETE FROM threads")
        let deleted = try await reader.fetch(home: fixture.home)
        XCTAssertTrue(deleted.tasks.isEmpty)
        try fixture.insert("parent", path: path)
        let replacement = try await reader.fetch(home: fixture.home)
        XCTAssertEqual(replacement.tasks.map(\.id), ["parent"])
        XCTAssertEqual(replacement.metrics.rolloutOpens, 1)
    }

    func testRecordedTUIOriginDistinguishesCLIWhenSourcesMatch() async throws {
        let fixture = try SQLiteFixture()
        try fixture.threads()
        let cliPath = try fixture.log("cli"), desktopPath = try fixture.log("desktop")
        try fixture.insert("cli", path: cliPath)
        try fixture.insert("desktop", path: desktopPath)
        try fixture.execute("""
            ALTER TABLE threads ADD COLUMN originator TEXT;
            UPDATE threads SET source='vscode', originator='codex-tui' WHERE id='cli';
            UPDATE threads SET source='vscode', originator='Codex Desktop' WHERE id='desktop';
            """)
        let reader = LocalTaskReader { _ in ProcessEvidence(threadIDs: ["cli", "desktop"]) }
        let result = try await reader.fetch(home: fixture.home)
        let tasks = Dictionary(uniqueKeysWithValues: result.tasks.map { ($0.id, $0) })
        XCTAssertEqual(tasks["cli"]?.recordedOrigin, .cli)
        XCTAssertEqual(tasks["desktop"]?.recordedOrigin, .desktop)
        XCTAssertEqual(tasks["cli"]?.recordedOrigin.label, "Codex CLI")
        XCTAssertEqual(tasks["desktop"]?.recordedOrigin.label, "Codex Desktop")
    }

    func testMissingDatabaseOriginReadsActiveSessionHeaderAndCachesIt() async throws {
        let fixture = try SQLiteFixture()
        try fixture.threads()
        let path = fixture.home.appendingPathComponent("active.jsonl")
        let header = #"{"type":"session_meta","payload":{"originator":"codex_vscode","instructions":""#
            + String(repeating: "x", count: 70_000) + "\"}}\n"
        let started = #"{"type":"event_msg","payload":{"type":"task_started","turn_id":"one"}}"# + "\n"
        try (header + started).write(to: path, atomically: false, encoding: .utf8)
        try fixture.insert("task", path: path)
        try fixture.execute("UPDATE threads SET source='vscode' WHERE id='task'")
        let reader = LocalTaskReader { _ in ProcessEvidence(threadIDs: ["task"]) }
        let first = try await reader.fetch(home: fixture.home)
        XCTAssertEqual(first.tasks.first?.recordedOrigin, .ide)
        let cached = try await reader.fetch(home: fixture.home)
        XCTAssertEqual(cached.tasks.first?.recordedOrigin, .ide)
        XCTAssertEqual(cached.metrics.rolloutBytes, 0)
        XCTAssertEqual(cached.metrics.rolloutOpens, 0)
        try fixture.execute("ALTER TABLE threads ADD COLUMN originator TEXT; UPDATE threads SET originator='T3 Code' WHERE id='task'")
        let updated = try await reader.fetch(home: fixture.home)
        let task = try XCTUnwrap(updated.tasks.first)
        XCTAssertEqual(task.recordedOrigin, .unknown, "An unrecognized database origin still takes precedence over the session header")
        XCTAssertEqual(task.recordedOrigin.label, "Codex")
        XCTAssertEqual(task.recordedOrigin.detail, TaskOrigin.unknown.detail)
        XCTAssertEqual(task.activity, .running)
        XCTAssertEqual(task.parentID, first.tasks.first?.parentID)
    }

    func testDatabaseDiscoveryPrefersRootPerDatabaseAndRescansOnEachRefresh() throws {
        let fixture = try SQLiteFixture()
        let home = fixture.home, fallback = home.appendingPathComponent("sqlite")
        try FileManager.default.createDirectory(at: fallback, withIntermediateDirectories: true)
        for name in ["state_1.sqlite", "state_10.sqlite", "state_20.sqlite-wal", "state_invalid.sqlite"] {
            try Data().write(to: home.appendingPathComponent(name))
        }
        for name in ["state_20.sqlite", "thread_history_3.sqlite", "thread_history_12.sqlite"] {
            try Data().write(to: fallback.appendingPathComponent(name))
        }
        let first = try SQLiteReader.databases(in: home)
        XCTAssertEqual(first.state.lastPathComponent, "state_10.sqlite")
        XCTAssertEqual(first.history?.lastPathComponent, "thread_history_12.sqlite")
        try Data().write(to: home.appendingPathComponent("thread_history_1.sqlite"))
        XCTAssertEqual(try SQLiteReader.databases(in: home).history?.lastPathComponent, "thread_history_1.sqlite")
    }

    func testCodexDatabaseInHomeIsReadableDespiteUnrelatedInvalidSQLitePath() async throws {
        let fixture = try SQLiteFixture()
        try fixture.threads()
        try Data("unrelated file".utf8).write(to: fixture.home.appendingPathComponent("sqlite"))
        let reader = LocalTaskReader(collectEvidence: { _ in ProcessEvidence() })

        let result = try await reader.fetch(home: fixture.home)

        XCTAssertTrue(result.tasks.isEmpty)
        XCTAssertNil(result.warning)
        XCTAssertEqual(result.metrics.metadataQueries, 1)
    }

    func testUnreadableHistoryKeepsWarningWhileSessionEventsRecoverRunningTask() async throws {
        let fixture = try SQLiteFixture()
        try fixture.threads()
        let path = try fixture.log("history-fallback")
        try fixture.insert("task", path: path)
        try Data((#"{"type":"event_msg","timestamp":"2026-09-03T01:00:00Z","payload":{"type":"task_started","turn_id":"one"}}"# + "\n").utf8).appendTo(path)
        // An existing history database with an incompatible schema must fail its query.
        try fixture.execute("CREATE TABLE unrelated(value INTEGER)", database: "thread_history_1")
        let reader = LocalTaskReader(now: { Date(timeIntervalSince1970: 1788400001) }) { _ in
            ProcessEvidence(threadIDs: ["task"])
        }
        for _ in 0..<2 {
            let result = try await reader.fetch(home: fixture.home)
            XCTAssertEqual(result.tasks.first?.activity, .running)
            XCTAssertEqual(result.warning, .historyUnavailable,
                           "Recovering one task does not prove the entire fallback is complete")
        }
        try fixture.execute("CREATE TABLE thread_turns(thread_id TEXT, turn_id TEXT, rollout_ordinal INTEGER, status TEXT, started_at INTEGER, completed_at INTEGER)", database: "thread_history_1")
        let recovered = try await reader.fetch(home: fixture.home)
        XCTAssertEqual(recovered.tasks.first?.activity, .running)
        XCTAssertNil(recovered.warning)
    }

    func testUnnamedChildUsesOptionalMetadataAndRetainsArchivedParentWithoutCountingIt() async throws {
        let fixture = try SQLiteFixture(); try fixture.threads()
        let parentPath = try fixture.log("parent"), childPath = try fixture.log("child")
        try fixture.insert("parent", path: parentPath, archived: true)
        try fixture.insert("child", path: childPath)
        try fixture.execute("ALTER TABLE threads ADD COLUMN name TEXT; ALTER TABLE threads ADD COLUMN agent_path TEXT; ALTER TABLE threads ADD COLUMN agent_nickname TEXT; ALTER TABLE threads ADD COLUMN agent_role TEXT")
        try fixture.execute("""
            UPDATE threads SET name='归档父任务' WHERE id='parent';
            UPDATE threads SET title='', name='  ', agent_path='/root/ios_phone_auth_r2_review',
                agent_nickname='Lorentz', agent_role='reviewer',
                source='{"subagent":{"thread_spawn":{"parent_thread_id":"parent"}}}' WHERE id='child';
            """)
        let childEvents = [#"{"type":"event_msg","payload":{"type":"task_started","turn_id":"child-turn"}}"#,
                           #"{"type":"turn_context","payload":{"model":"test"}}"#,
                           #"{"type":"response_item","payload":{"type":"message","role":"assistant","phase":"commentary","content":[{"type":"output_text","text":"正在检查认证边界"}],"internal_chat_message_metadata_passthrough":{"turn_id":"child-turn"}}}"#]
        try Data((childEvents.joined(separator: "\n") + "\n").utf8).appendTo(childPath)
        let reader = LocalTaskReader { _ in ProcessEvidence(threadIDs: ["child"]) }
        let first = try await reader.fetch(home: fixture.home)
        XCTAssertEqual(first.tasks.count, 1)
        XCTAssertEqual(first.tasks[0].title, "ios phone auth r2 review")
        XCTAssertEqual(first.tasks[0].agentRole, "reviewer")
        XCTAssertEqual(first.tasks[0].progress?.text, "正在检查认证边界")
        XCTAssertEqual(first.ancestors, [TaskReference(id: "parent", title: "归档父任务", parentID: nil)])
        let cached = try await reader.fetch(home: fixture.home)
        XCTAssertEqual(cached.metrics.metadataQueries, 0)
        XCTAssertEqual(cached.metrics.rolloutBytes, 0)
        XCTAssertEqual(cached.metrics.rolloutOpens, 0)
        try fixture.execute("UPDATE threads SET name='新的父任务标题' WHERE id='parent'")
        let renamed = try await reader.fetch(home: fixture.home)
        XCTAssertEqual(renamed.ancestors.first?.title, "新的父任务标题")
        XCTAssertEqual(renamed.metrics.rolloutBytes, 0)
    }

    func testCacheHitWALCommitAndQueryRaceCannotMarkOldResultCurrent() throws {
        let fixture = try SQLiteFixture()
        try fixture.execute("PRAGMA journal_mode=WAL; CREATE TABLE sample(value INTEGER); INSERT INTO sample VALUES(1)")
        let url = fixture.home.appendingPathComponent("state_5.sqlite")
        let cache = SQLiteReadCache<String>()
        func query(_ reader: SQLiteReader) throws -> String { try reader.rows("SELECT value FROM sample").first!["value"]! }
        XCTAssertTrue(try cache.load(url: url, query: query).queried)
        XCTAssertFalse(try cache.load(url: url, query: query).queried)
        try fixture.execute("UPDATE sample SET value=2")
        let raced = try cache.load(url: url) { reader in
            let old = try query(reader)
            try fixture.execute("UPDATE sample SET value=3")
            return old
        }
        XCTAssertEqual(raced.value, "2")
        let next = try cache.load(url: url, query: query)
        XCTAssertTrue(next.queried)
        XCTAssertEqual(next.value, "3")
        try fixture.execute("UPDATE sample SET value=4")
        XCTAssertThrowsError(try cache.load(url: url) { _ -> String in throw SQLiteReadFailure.step })
        XCTAssertEqual(try cache.load(url: url, query: query).value, "4")
        try fixture.execute("ALTER TABLE sample ADD COLUMN extra TEXT")
        XCTAssertTrue(try cache.load(url: url, query: query).queried)
    }
    func testOpenIsReadOnlyAndFailedQueryDoesNotPopulateCache() throws {
        let fixture = try SQLiteFixture()
        let url = fixture.home.appendingPathComponent("state_5.sqlite")
        XCTAssertThrowsError(try SQLiteReader(url: url)) { error in
            XCTAssertEqual(error as? SQLiteReadFailure, .open)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        try fixture.execute("CREATE TABLE sample(value INTEGER)")
        let cache = SQLiteReadCache<Int>()
        XCTAssertThrowsError(try cache.load(url: url) { try $0.rows("SELECT * FROM missing").count }) { error in
            XCTAssertEqual(error as? SQLiteReadFailure, .prepare)
        }
        let recovered = try cache.load(url: url) { try $0.rows("SELECT * FROM sample").count }
        XCTAssertTrue(recovered.queried)
        XCTAssertEqual(recovered.value, 0)
    }

    func testAtomicDatabaseReplacementReconnects() throws {
        let first = try SQLiteFixture(), second = try SQLiteFixture()
        try first.execute("CREATE TABLE sample(value INTEGER); INSERT INTO sample VALUES(1)")
        try second.execute("CREATE TABLE sample(value INTEGER); INSERT INTO sample VALUES(2)")
        let url = first.home.appendingPathComponent("state_5.sqlite")
        let cache = SQLiteReadCache<String>()
        func query(_ db: SQLiteReader) throws -> String { try db.rows("SELECT value FROM sample").first!["value"]! }
        XCTAssertEqual(try cache.load(url: url, query: query).value, "1")
        let replacement = try Data(contentsOf: second.home.appendingPathComponent("state_5.sqlite"))
        try replacement.write(to: url, options: .atomic)
        XCTAssertEqual(try cache.load(url: url, query: query).value, "2")
    }
    func testMetadataHistoryAndLogCacheStillDetectProcessExitAndLogCompletion() async throws {
        let fixture = try SQLiteFixture()
        try fixture.threads()
        let path = try fixture.log("running")
        let started = #"{"type":"event_msg","timestamp":"2026-09-03T01:00:00Z","payload":{"type":"task_started","turn_id":"one"}}"# + "\n"
        let model = #"{"type":"turn_context","payload":{"model":"test"}}"# + "\n"
        try (started + model).data(using: .utf8)!.appendTo(path)
        try fixture.insert("task", path: path)
        try fixture.execute("PRAGMA journal_mode=WAL; CREATE TABLE thread_turns(thread_id TEXT, turn_id TEXT, rollout_ordinal INTEGER, status TEXT, started_at INTEGER, completed_at INTEGER); CREATE UNIQUE INDEX idx_thread_turns_page ON thread_turns(thread_id, rollout_ordinal); INSERT INTO thread_turns VALUES('task','one',1,'inProgress',1788397200,NULL)", database: "thread_history_1")
        let evidence = EvidenceFixture(ProcessEvidence(threadIDs: ["task"]))
        let reader = LocalTaskReader(now: { Date(timeIntervalSince1970: 1788400001) }) { _ in await evidence.get() }
        let first = try await reader.fetch(home: fixture.home)
        XCTAssertEqual(first.tasks.first?.activity, .running)
        XCTAssertEqual(first.metrics.metadataQueries, 1)
        let cached = try await reader.fetch(home: fixture.home)
        XCTAssertEqual(cached.metrics.metadataQueries, 0)
        XCTAssertEqual(cached.metrics.historyQueries, 0)
        XCTAssertEqual(cached.metrics.rolloutBytes, 0)
        XCTAssertEqual(cached.metrics.rolloutOpens, 0)
        await evidence.set(ProcessEvidence())
        let exited = try await reader.fetch(home: fixture.home)
        XCTAssertEqual(exited.tasks.first?.activity, .unknown)
        await evidence.set(ProcessEvidence(threadIDs: ["task"]))
        try Data((#"{"type":"event_msg","timestamp":"2026-09-03T01:00:01Z","payload":{"type":"task_complete","turn_id":"one"}}"# + "\n").utf8).appendTo(path)
        let completed = try await reader.fetch(home: fixture.home)
        XCTAssertTrue(completed.tasks.isEmpty)
        XCTAssertEqual(completed.metrics.metadataQueries, 0)
        XCTAssertGreaterThan(completed.metrics.rolloutBytes, 0)
        try fixture.execute("UPDATE threads SET archived=1")
        let archived = try await reader.fetch(home: fixture.home)
        XCTAssertTrue(archived.tasks.isEmpty)

        try fixture.execute("DELETE FROM threads")
        let deleted = try await reader.fetch(home: fixture.home)
        XCTAssertTrue(deleted.tasks.isEmpty)
    }
    func testTaskPollingNeverBackfillsArchivedLogs() async throws {
        let fixture = try SQLiteFixture(); try fixture.threads()
        for i in 0..<24 {
            let path = try fixture.log("log-\(i)")
            let filler = Data(String(repeating: "{}\n", count: 100_000).utf8)
            try filler.appendTo(path)
            try fixture.insert("id-\(i)", path: path, updated: i, archived: true)
        }
        let internalPath = try fixture.log("internal", used: 99)
        try fixture.insert("internal", path: internalPath, updated: 1000, archived: true, model: "codex-auto-review-test")
        let reader = LocalTaskReader { _ in ProcessEvidence() }
        let first = try await reader.fetch(home: fixture.home)
        XCTAssertTrue(first.tasks.isEmpty)

        XCTAssertEqual(first.metrics.rolloutBytes, 0)
        XCTAssertEqual(first.metrics.rolloutOpens, 0)
        let next = try await reader.fetch(home: fixture.home)
        XCTAssertEqual(next.metrics.rolloutBytes, 0)
        XCTAssertEqual(next.metrics.rolloutOpens, 0)
        let fresh = try fixture.log("fresh")
        try fixture.insert("fresh", path: fresh, updated: 2000, archived: true)
        let refreshed = try await reader.fetch(home: fixture.home)

        XCTAssertEqual(refreshed.metrics.rolloutOpens, 0)
    }
    func testLegacyProcessPathsResolveSymlinksAndUnreliableEvidenceStaysUnknown() throws {
        let fixture = try SQLiteFixture(), path = try fixture.log("real")
        let link = fixture.home.appendingPathComponent("alias.jsonl")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: path)
        let evidence = ProcessEvidence(rolloutPaths: [path.resolvingSymlinksInPath().path], reliable: false)
        XCTAssertTrue(evidence.matches(threadID: "task", path: link.path))
        let metadata = ThreadMetadata(id: "task", title: "Fixture", rolloutPath: link.path, model: nil, source: "cli", updatedAt: .now, tokens: nil)
        let task = TaskResolver.resolve(metadata: metadata, rollout: RolloutState(boundary: TurnBoundary(turnID: "one", isRunning: true, date: .now)), storedTurn: nil, evidence: evidence)
        XCTAssertEqual(task?.activity, .unknown)
    }
    func testProcessEvidenceAcceptsAlternateHomeSpellingOnlyForMatchingDirectory() throws {
        let fixture = try SQLiteFixture()
        let real = fixture.home.appendingPathComponent("real")
        let locks = real.appendingPathComponent("thread-writer-locks")
        try FileManager.default.createDirectory(at: locks, withIntermediateDirectories: true)
        let id = UUID().uuidString
        try Data().write(to: locks.appendingPathComponent(id + ".lock"))
        let alias = fixture.home.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: real)
        let text = "p1\nccodex\nn\(alias.path)/thread-writer-locks/\(id).lock\n"
        XCTAssertEqual(ProcessEvidence.parse(text, home: real).threadIDs, [id])
        XCTAssertTrue(ProcessEvidence.parse(text, home: fixture.home.appendingPathComponent("other")).threadIDs.isEmpty)
    }

    func testOnlyHomeLocksWithMatchingTargetIDsConfirmRunningTasks() throws {
        let fixture = try SQLiteFixture()
        let files = FileManager.default
        let id = UUID().uuidString, other = UUID().uuidString
        func lock(_ directory: String, _ name: String) throws -> URL {
            let folder = fixture.home.appendingPathComponent(directory)
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appendingPathComponent(name + ".lock")
            try Data().write(to: url)
            return url
        }
        func parse(_ path: URL) -> Set<String> {
            ProcessEvidence.parse("p1\nccodex\nn\(path.path)\n", home: fixture.home).threadIDs
        }
        for directory in ["backup/thread-writer-locks", "sessions/other/thread-writer-locks",
                          "thread-writer-locks/nested"] {
            XCTAssertTrue(parse(try lock(directory, id)).isEmpty)
        }
        let genuine = try lock("thread-writer-locks", other)
        XCTAssertEqual(parse(genuine), [other])
        let alias = genuine.deletingLastPathComponent().appendingPathComponent(id + ".lock")
        try files.createSymbolicLink(at: alias, withDestinationURL: genuine)
        XCTAssertTrue(parse(alias).isEmpty)
    }

    func testProcessPathsMatchAliasesButNeverJustTheFilename() throws {
        let fixture = try SQLiteFixture()
        let root = fixture.home.appendingPathComponent("sessions")
        let nested = root.appendingPathComponent("sub")
        let files = FileManager.default
        try files.createDirectory(at: nested, withIntermediateDirectories: true)
        let open = root.appendingPathComponent("rollout-open.jsonl")
        let other = nested.appendingPathComponent(open.lastPathComponent)
        let different = root.appendingPathComponent("rollout-different.jsonl")
        for file in [open, other, different] { try Data().write(to: file) }
        let link = root.appendingPathComponent("rollout-link.jsonl")
        try files.createSymbolicLink(at: link, withDestinationURL: open)
        let directoryLink = fixture.home.appendingPathComponent("alias")
        try files.createSymbolicLink(at: directoryLink, withDestinationURL: root)
        func parse(_ path: String) -> ProcessEvidence {
            ProcessEvidence.parse("p1\nccodex\nn\(path)\n", home: fixture.home)
        }
        let evidence = parse(open.path)
        XCTAssertEqual(evidence.rolloutPaths, [open.path])
        XCTAssertTrue(evidence.matches(threadID: "task", path: link.path))
        XCTAssertTrue(evidence.matches(threadID: "task", path: directoryLink.appendingPathComponent(open.lastPathComponent).path))
        XCTAssertTrue(parse(link.path).matches(threadID: "task", path: open.path))
        XCTAssertFalse(evidence.matches(threadID: "task", path: other.path))
        XCTAssertFalse(evidence.matches(threadID: "task", path: different.path))
        XCTAssertFalse(evidence.matches(threadID: "task", path: root.appendingPathComponent("missing.jsonl").path))
        try files.removeItem(at: link)
        try files.createSymbolicLink(at: link, withDestinationURL: different)
        XCTAssertFalse(parse(open.path).matches(threadID: "task", path: link.path))
        XCTAssertTrue(parse(different.path).matches(threadID: "task", path: link.path))
    }

    func testFileAliasReadsTargetBoundariesAndDetectsRetargetingWithoutMetadataChange() async throws {
        let fixture = try SQLiteFixture()
        try fixture.threads()
        let files = FileManager.default
        let root = fixture.home.appendingPathComponent("sessions")
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        let first = root.appendingPathComponent("rollout-first.jsonl")
        let next = root.appendingPathComponent("rollout-next.jsonl")
        let alias = root.appendingPathComponent("rollout-alias.jsonl")
        let start = #"{"type":"event_msg","payload":{"type":"task_started","turn_id":"one"}}"# + "\n"
        let end = #"{"type":"event_msg","payload":{"type":"task_complete","turn_id":"one"}}"# + "\n"
        try Data(start.utf8).write(to: first)
        try Data((start + end).utf8).write(to: next)
        try files.createSymbolicLink(at: alias, withDestinationURL: first)
        try fixture.insert("task", path: alias)
        let reader = LocalTaskReader { home in
            let path = alias.resolvingSymlinksInPath().path
            return ProcessEvidence.parse("p1\nccodex\nn\(path)\n", home: home)
        }
        let running = try await reader.fetch(home: fixture.home)
        XCTAssertEqual(running.tasks.first?.activity, .running)
        XCTAssertNil(running.warning)
        try files.removeItem(at: alias)
        try files.createSymbolicLink(at: alias, withDestinationURL: next)
        let finished = try await reader.fetch(home: fixture.home)
        XCTAssertTrue(finished.tasks.isEmpty)
        XCTAssertNil(finished.warning)
        XCTAssertEqual(finished.metrics.metadataQueries, 0)
        XCTAssertEqual(finished.metrics.rolloutOpens, 1)
    }

    func testLockAndStoredTurnCannotReadEscapedSessionOrExposeItToDetails() async throws {
        let home = try SQLiteFixture(), outside = try SQLiteFixture()
        try home.threads()
        let files = FileManager.default
        let sessions = home.home.appendingPathComponent("sessions")
        try files.createDirectory(at: sessions, withIntermediateDirectories: true)
        let foreign = outside.home.appendingPathComponent("rollout-other.jsonl")
        let log = """
        {"type":"session_meta","payload":{"originator":"codex_vscode"}}
        {"type":"turn_context","payload":{"model":"foreign"}}
        {"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":12345}}}}
        {"type":"event_msg","payload":{"type":"task_started","turn_id":"other"}}

        """
        try Data(log.utf8).write(to: foreign)
        let leaf = sessions.appendingPathComponent("rollout-leaf.jsonl")
        let folder = sessions.appendingPathComponent("folder")
        try files.createSymbolicLink(at: leaf, withDestinationURL: foreign)
        try files.createSymbolicLink(at: folder, withDestinationURL: outside.home)
        try home.insert("locked", path: leaf)
        try home.insert("stored", path: folder.appendingPathComponent(foreign.lastPathComponent))
        try home.insert("recent", path: leaf)
        try unfinishedHistory(home)
        try home.execute("INSERT INTO thread_turns VALUES('stored','one',1,'inProgress',1788400000,NULL)",
                         database: "thread_history_1")
        let reader = LocalTaskReader(now: { Date(timeIntervalSince1970: 1788400001) }) { _ in
            ProcessEvidence(threadIDs: ["locked"])
        }
        let result = try await reader.fetch(home: home.home)
        XCTAssertEqual(result.warning, .sessionUnreadable)
        XCTAssertEqual(result.metrics.rolloutOpens, 0)
        XCTAssertEqual(result.metrics.rolloutBytes, 0)
        XCTAssertEqual(result.tasks.map(\.id), ["stored", "locked"])
        for task in result.tasks {
            XCTAssertEqual(task.activity, .unknown)
            XCTAssertEqual(task.model, "test")
            XCTAssertNil(task.tokens.total)
            XCTAssertEqual(task.historySource, .unreadable)
            XCTAssertNil(task.rolloutModifiedAt)
            XCTAssertEqual(task.recordedOrigin, .cli)
        }
    }

    func testDirectBackupPathsAreNotEligibleForLegacySessionReads() async throws {
        let fixture = try SQLiteFixture()
        try fixture.threads()
        let backup = fixture.home.appendingPathComponent("backup/sessions")
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
        let file = backup.appendingPathComponent("rollout-other.jsonl")
        try Data((#"{"type":"turn_context","payload":{"model":"other"}}"# + "\n").utf8).write(to: file)
        try fixture.insert("locked", path: file)
        let reader = LocalTaskReader { _ in ProcessEvidence(threadIDs: ["locked"]) }
        let result = try await reader.fetch(home: fixture.home)
        XCTAssertEqual(result.metrics.rolloutOpens, 0)
        XCTAssertEqual(result.warning, .sessionUnreadable)
        XCTAssertEqual(result.tasks.first?.model, "test")
        XCTAssertEqual(result.tasks.first?.historySource, .unreadable)
    }

    func testUnreadableDetailsKeepRecordedUsageAndRecoverWithoutDatabaseWrite() async throws {
        let fixture = try SQLiteFixture()
        try fixture.threads()
        let path = fixture.home.appendingPathComponent("legacy.jsonl")
        try fixture.insert("locked", path: path)
        try fixture.execute("ALTER TABLE threads ADD COLUMN tokens_used INTEGER; UPDATE threads SET tokens_used=123")
        let reader = LocalTaskReader { _ in ProcessEvidence(threadIDs: ["locked"]) }
        let missing = try await reader.fetch(home: fixture.home)
        XCTAssertEqual(missing.warning, .sessionUnreadable)
        XCTAssertEqual(missing.tasks.first?.tokens.total, 123)
        XCTAssertEqual(missing.tasks.first?.historySource, .unreadable)

        _ = try fixture.log("legacy")
        let restored = try await reader.fetch(home: fixture.home)
        XCTAssertNil(restored.warning)
        XCTAssertEqual(restored.metrics.metadataQueries, 0)
        let task = try XCTUnwrap(restored.tasks.first)
        guard case .codex(let url) = task.historySource else { return XCTFail("Expected readable history") }
        XCTAssertEqual(url, try RolloutFile.physicalURL(path))
        let details = try await TaskDetailReader().read(url: url, threadID: task.id,
                                                        expectedTokens: task.tokens, pinned: true)
        XCTAssertEqual(details.cost.issues, [.missingUsage])
        XCTAssertFalse(details.statistics.historyUnreadable)

        try FileManager.default.removeItem(at: path)
        let removed = try await reader.fetch(home: fixture.home)
        XCTAssertEqual(removed.tasks.first?.historySource, .unreadable)
    }

    func testDetailReadersUseApprovedTargetAcrossAppendAndRetargeting() async throws {
        let fixture = try SQLiteFixture()
        try fixture.threads()
        let files = FileManager.default
        let sessions = fixture.home.appendingPathComponent("sessions")
        try files.createDirectory(at: sessions, withIntermediateDirectories: true)
        let link = sessions.appendingPathComponent("rollout-alias.jsonl")
        let first = sessions.appendingPathComponent("rollout-first.jsonl")
        let second = sessions.appendingPathComponent("rollout-second.jsonl")
        let header = """
        {"type":"turn_context","payload":{"model":"gpt-6.1-sol"}}
        {"type":"event_msg","payload":{"type":"task_started","turn_id":"one"}}

        """
        func events(_ count: Int) -> String {
            """
            {"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":\(count * 1000000),"cached_input_tokens":0,"output_tokens":0}}}}
            {"type":"event_msg","payload":{"type":"item_completed","thread_id":"task","turn_id":"one","started_at_ms":1000,"completed_at_ms":\(1000 + count * 200),"item":{"type":"CommandExecution","id":"tool","status":"completed"}}}

            """
        }
        try Data((header + events(1)).utf8).write(to: first)
        try Data((header + events(3)).utf8).write(to: second)
        try files.createSymbolicLink(at: link, withDestinationURL: first)
        try fixture.insert("task", path: link)
        let reader = LocalTaskReader { _ in ProcessEvidence(threadIDs: ["task"]) }
        let details = TaskDetailReader()
        for count in 1...3 {
            if count == 2 { try Data(events(2).utf8).appendTo(first) }
            if count == 3 {
                try files.removeItem(at: link)
                try files.createSymbolicLink(at: link, withDestinationURL: second)
            }
            let result = try await reader.fetch(home: fixture.home)
            let task = try XCTUnwrap(result.tasks.first)
            guard case .codex(let target) = task.historySource else { return XCTFail("Missing detail URL") }
            XCTAssertEqual(target, try RolloutFile.physicalURL(count == 3 ? second : first))
            let actual = try await details.read(url: target, threadID: task.id, expectedTokens: task.tokens, pinned: true)
            XCTAssertEqual(actual.cost.total?.amountUSD, Decimal(count * 2))
            XCTAssertEqual(actual.statistics.toolMilliseconds, Double(count * 200))
            let alias = try await details.read(url: link, threadID: task.id, expectedTokens: task.tokens)
            XCTAssertEqual(alias, actual)
        }
        let approved = try RolloutFile.physicalURL(second)
        try files.removeItem(at: second)
        try files.createSymbolicLink(at: second, withDestinationURL: first)
        do {
            _ = try await details.read(url: approved, threadID: "task", pinned: true)
            XCTFail("Previously approved path became a link")
        } catch let error as CocoaError { XCTAssertEqual(error.code, .fileReadNoPermission) }
    }

    func testSessionDirectoryLinkToBackupIsNotProcessEvidence() throws {
        let fixture = try SQLiteFixture()
        let backup = fixture.home.appendingPathComponent("backup")
        let sessions = fixture.home.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
        try Data().write(to: backup.appendingPathComponent("rollout-other.jsonl"))
        try FileManager.default.createSymbolicLink(at: sessions, withDestinationURL: backup)
        let path = sessions.appendingPathComponent("rollout-other.jsonl").path
        let evidence = ProcessEvidence.parse("p1\nccodex\nn\(path)\n", home: fixture.home)
        XCTAssertTrue(evidence.rolloutPaths.isEmpty)
        XCTAssertFalse(evidence.matches(threadID: "other", path: path))
    }

    func testPrivateTempSpellingAndHomeBoundaries() throws {
        let files = FileManager.default
        let home = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(UUID().uuidString)
        let archived = home.appendingPathComponent("archived_sessions")
        try files.createDirectory(at: archived, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: home) }
        let open = archived.appendingPathComponent("rollout-real.jsonl")
        try Data().write(to: open)
        let link = archived.appendingPathComponent("会话.jsonl")
        try files.createSymbolicLink(at: link, withDestinationURL: open)
        let other = try SQLiteFixture()
        let outside = try other.log("outside")
        let escape = archived.appendingPathComponent("rollout-escape.jsonl")
        try files.createSymbolicLink(at: escape, withDestinationURL: outside)
        let evidence = ProcessEvidence.parse("p1\nccodex\nn\(open.path)\nn\(escape.path)\nn\(outside.path)\n", home: home)
        XCTAssertEqual(evidence.rolloutPaths, [open.path])
        XCTAssertTrue(evidence.matches(threadID: "task", path: link.path))
        XCTAssertTrue(evidence.matches(threadID: "task", path: open.path.replacingOccurrences(of: "/private/tmp/", with: "/tmp/")))
        XCTAssertFalse(evidence.matches(threadID: "task", path: outside.path))
        XCTAssertFalse(evidence.matches(threadID: "task", path: escape.path))
    }

    private func unfinishedHistory(_ fixture: SQLiteFixture) throws {
        try fixture.execute("""
            PRAGMA journal_mode=WAL;
            CREATE TABLE thread_turns(thread_id TEXT, turn_id TEXT, rollout_ordinal INTEGER,
                status TEXT, started_at INTEGER, completed_at INTEGER);
            """, database: "thread_history_1")
    }

    private func unfinishedTask(_ id: String, fixture: SQLiteFixture, resumed: Bool = false) throws -> URL {
        let path = try fixture.log(id)
        try fixture.insert(id, path: path, updated: 1788397200)
        if resumed {
            let previousEvents = [#"{"type":"event_msg","timestamp":"2026-09-02T01:00:00Z","payload":{"type":"task_started","turn_id":"previous"}}"#,
                                  #"{"type":"event_msg","timestamp":"2026-09-02T01:01:00Z","payload":{"type":"turn_aborted","turn_id":"previous"}}"#]
            try Data((previousEvents.joined(separator: "\n") + "\n").utf8).appendTo(path)
            try fixture.execute("INSERT INTO thread_turns VALUES('\(id)','previous',1,'interrupted',NULL,NULL)", database: "thread_history_1")
        }
        let lastEvents = [#"{"type":"event_msg","timestamp":"2026-09-03T01:00:00Z","payload":{"type":"task_started","turn_id":"last"}}"#,
                          #"{"type":"turn_context","payload":{"model":"test"}}"#]
        try Data((lastEvents.joined(separator: "\n") + "\n").utf8).appendTo(path)
        try fixture.execute("INSERT INTO thread_turns VALUES('\(id)','last',9,'inProgress',NULL,NULL)", database: "thread_history_1")
        return path
    }

    func testHistoricalUnfinishedTasksExpireOnCacheHits() async throws {
        let fixture = try SQLiteFixture(); try fixture.threads(); try unfinishedHistory(fixture)
        _ = try unfinishedTask("started-only", fixture: fixture)
        _ = try unfinishedTask("resumed", fixture: fixture, resumed: true)
        let lastActivity = Date(timeIntervalSince1970: 1788397200)
        let clock = TaskReaderClock(lastActivity.addingTimeInterval(86_399.999))
        let reader = LocalTaskReader(now: { clock.get() }) { _ in ProcessEvidence() }
        let recent = try await reader.fetch(home: fixture.home)
        XCTAssertEqual(Set(recent.tasks.map(\.id)), ["started-only", "resumed"])
        XCTAssertTrue(recent.tasks.allSatisfy { $0.activity == .unknown })
        XCTAssertEqual(recent.fetchedAt, clock.get())

        for age in [86_400.0, 180.0 * 86_400] {
            clock.set(lastActivity.addingTimeInterval(age))
            let expired = try await reader.fetch(home: fixture.home)
            XCTAssertTrue(expired.tasks.isEmpty)
            XCTAssertNil(expired.warning)
            XCTAssertEqual(expired.fetchedAt, clock.get())
            XCTAssertEqual(expired.metrics.metadataQueries, 0)
            XCTAssertEqual(expired.metrics.historyQueries, 0)
            XCTAssertEqual(expired.metrics.rolloutBytes, 0)
            XCTAssertEqual(expired.metrics.rolloutOpens, 0)
        }
    }

    func testRecentLogActivitySurvivesOldMetadataAndMigrationDoesNotReviveStaleTasks() async throws {
        let fixture = try SQLiteFixture(); try fixture.threads(); try unfinishedHistory(fixture)
        let stale = try unfinishedTask("stale", fixture: fixture)
        let started = try unfinishedTask("fresh-start", fixture: fixture)
        let usage = try unfinishedTask("fresh-usage", fixture: fixture)
        try Data((#"{"type":"event_msg","timestamp":"2026-09-05T01:00:00Z","payload":{"type":"task_started","turn_id":"new"}}"# + "\n").utf8).appendTo(started)
        try Data((#"{"type":"event_msg","timestamp":"2026-09-05T01:00:00Z","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":123}}}}"# + "\n").utf8).appendTo(usage)
        let reader = LocalTaskReader(now: { Date(timeIntervalSince1970: 1788570001) }) { _ in ProcessEvidence() }
        let first = try await reader.fetch(home: fixture.home)
        XCTAssertEqual(Set(first.tasks.map(\.id)), ["fresh-start", "fresh-usage"])
        // A migration may rewrite the file and project identical turn rows with new file metadata.
        let original = try Data(contentsOf: stale)
        try original.write(to: stale, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1788570001)], ofItemAtPath: stale.path)
        try fixture.execute("DELETE FROM thread_turns WHERE thread_id='stale'; INSERT INTO thread_turns VALUES('stale','last',9,'inProgress',NULL,NULL)", database: "thread_history_1")
        let migrated = try await reader.fetch(home: fixture.home)
        XCTAssertEqual(Set(migrated.tasks.map(\.id)), ["fresh-start", "fresh-usage"])
        XCTAssertEqual(migrated.metrics.historyQueries, 1)
        XCTAssertGreaterThan(migrated.metrics.rolloutBytes, 0)
    }

    func testUnreadableRolloutUsesStoredActivityAndProcessFailuresKeepWarning() async throws {
        let fixture = try SQLiteFixture(); try fixture.threads(); try unfinishedHistory(fixture)
        let path = try unfinishedTask("task", fixture: fixture)
        try FileManager.default.removeItem(at: path)
        let evidence = EvidenceFixture(ProcessEvidence())
        let reader = LocalTaskReader(now: { Date(timeIntervalSince1970: 1788570001) }) { _ in await evidence.get() }
        let stale = try await reader.fetch(home: fixture.home)
        XCTAssertTrue(stale.tasks.isEmpty)
        XCTAssertEqual(stale.warning, .sessionUnreadable)

        await evidence.set(ProcessEvidence(reliable: false))
        let unavailable = try await reader.fetch(home: fixture.home)
        XCTAssertEqual(unavailable.tasks.first?.activity, .unknown)
        XCTAssertEqual(unavailable.warning, .processUnverified)

        await evidence.set(ProcessEvidence(threadIDs: ["task"]))
        let live = try await reader.fetch(home: fixture.home)
        XCTAssertEqual(live.tasks.first?.activity, .running)

        await evidence.set(ProcessEvidence())
        try fixture.execute("UPDATE thread_turns SET started_at=1788570000", database: "thread_history_1")
        let recent = try await reader.fetch(home: fixture.home)
        XCTAssertEqual(recent.tasks.first?.activity, .unknown)
        XCTAssertEqual(recent.warning, .sessionUnreadable)
    }

    private func compressedUnfinishedTask(_ id: String, fixture: SQLiteFixture) throws -> URL {
        let path = try unfinishedTask(id, fixture: fixture)
        // An empty Zstandard frame; the reader only checks the replacement file,
        // and must never decompress or rewrite a historical source log.
        try Data([0x28, 0xb5, 0x2f, 0xfd, 0x20, 0x00, 0x01, 0x00, 0x00])
            .write(to: path.appendingPathExtension("zst"))
        try FileManager.default.removeItem(at: path)
        return path
    }

    func testCompressedReplacementMustBeRegularAndWithinSessionScope() async throws {
        let fixture = try SQLiteFixture(), outside = try SQLiteFixture()
        try fixture.threads()
        try unfinishedHistory(fixture)
        let source = try unfinishedTask("old", fixture: fixture)
        let files = FileManager.default
        try files.removeItem(at: source)
        let foreign = outside.home.appendingPathComponent("old.jsonl")
        let foreignArchive = foreign.appendingPathExtension("zst")
        try Data().write(to: foreignArchive)
        try files.createSymbolicLink(at: source.appendingPathExtension("zst"), withDestinationURL: foreignArchive)
        let sessions = fixture.home.appendingPathComponent("sessions")
        try files.createSymbolicLink(at: sessions, withDestinationURL: outside.home)
        let reader = LocalTaskReader(now: { Date(timeIntervalSince1970: 1788497200) }) { _ in ProcessEvidence() }
        for url in [foreign, sessions.appendingPathComponent("old.jsonl"), source] {
            try fixture.execute("UPDATE threads SET rollout_path='\(url.path)' WHERE id='old'")
            let result = try await reader.fetch(home: fixture.home)
            XCTAssertTrue(result.tasks.isEmpty)
            XCTAssertEqual(result.warning, .sessionUnreadable)
        }
    }

    func testExpiredCompressedRolloutSkipsWarningsOnCacheHits() async throws {
        let fixture = try SQLiteFixture(); try fixture.threads(); try unfinishedHistory(fixture)
        let path = try compressedUnfinishedTask("compressed", fixture: fixture)
        let archived = try fixture.log("archived")
        try fixture.insert("archived", path: archived, updated: 1788397201, archived: true)
        let lastActivity = Date(timeIntervalSince1970: 1788397200)
        let clock = TaskReaderClock(lastActivity.addingTimeInterval(86_400))
        let reader = LocalTaskReader(now: { clock.get() }) { _ in ProcessEvidence() }
        for age in [86_400.0, 180.0 * 86_400] {
            clock.set(lastActivity.addingTimeInterval(age))
            let expired = try await reader.fetch(home: fixture.home)
            XCTAssertTrue(expired.tasks.isEmpty)
            XCTAssertNil(expired.warning)

            XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
            XCTAssertEqual(try Data(contentsOf: path.appendingPathExtension("zst")).count, 9)
            if age > 86_400 {
                XCTAssertEqual(expired.metrics.metadataQueries, 0)
                XCTAssertEqual(expired.metrics.historyQueries, 0)
            }
        }
        // A missing source without its compressed replacement is still a fault.
        try FileManager.default.removeItem(at: path.appendingPathExtension("zst"))
        let missing = try await reader.fetch(home: fixture.home)
        XCTAssertEqual(missing.warning, .sessionUnreadable)
    }

    func testCompressedRolloutKeepsRecentAndLiveTaskWarnings() async throws {
        let fixture = try SQLiteFixture(); try fixture.threads(); try unfinishedHistory(fixture)
        _ = try compressedUnfinishedTask("task", fixture: fixture)
        let lastActivity = Date(timeIntervalSince1970: 1788397200)
        let clock = TaskReaderClock(lastActivity.addingTimeInterval(86_399.999))
        let evidence = EvidenceFixture(ProcessEvidence())
        let reader = LocalTaskReader(now: { clock.get() }) { _ in await evidence.get() }
        let recent = try await reader.fetch(home: fixture.home)
        XCTAssertEqual(recent.warning, .sessionUnreadable)
        XCTAssertEqual(recent.tasks.first?.activity, .unknown)

        clock.set(lastActivity.addingTimeInterval(86_400))
        await evidence.set(ProcessEvidence(threadIDs: ["task"]))
        let live = try await reader.fetch(home: fixture.home)
        XCTAssertEqual(live.warning, .sessionUnreadable)
        XCTAssertEqual(live.tasks.first?.activity, .running)

        await evidence.set(ProcessEvidence(reliable: false))
        let unverified = try await reader.fetch(home: fixture.home)
        XCTAssertEqual(unverified.warning, .processUnverified)
        XCTAssertEqual(unverified.tasks.first?.activity, .unknown)
    }

    func testCompressedRolloutUsesLatestRecordedActivityRatherThanFileDate() async throws {
        let fixture = try SQLiteFixture(); try fixture.threads(); try unfinishedHistory(fixture)
        let path = try compressedUnfinishedTask("task", fixture: fixture)
        let reader = LocalTaskReader(now: { Date(timeIntervalSince1970: 1788570001) }) { _ in ProcessEvidence() }
        // Recent history overrides old metadata even though the source is missing.
        try fixture.execute("UPDATE thread_turns SET started_at=1788570000", database: "thread_history_1")
        let recentTurn = try await reader.fetch(home: fixture.home)
        XCTAssertEqual(recentTurn.warning, .sessionUnreadable)
        XCTAssertEqual(recentTurn.tasks.count, 1)
        try fixture.execute("UPDATE thread_turns SET started_at=NULL", database: "thread_history_1")
        try fixture.execute("UPDATE threads SET updated_at=1788570000")
        let recentMetadata = try await reader.fetch(home: fixture.home)
        XCTAssertEqual(recentMetadata.warning, .sessionUnreadable)
        XCTAssertEqual(recentMetadata.tasks.count, 1)
        try fixture.execute("UPDATE threads SET updated_at=0")
        let unknownAge = try await reader.fetch(home: fixture.home)
        XCTAssertEqual(unknownAge.warning, .sessionUnreadable)
        XCTAssertEqual(unknownAge.tasks.count, 1)
        // A newly created compressed file cannot revive an expired task.
        try fixture.execute("UPDATE threads SET updated_at=1788397200")
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1788570001)],
                                             ofItemAtPath: path.appendingPathExtension("zst").path)
        let expired = try await reader.fetch(home: fixture.home)
        XCTAssertNil(expired.warning)
        XCTAssertTrue(expired.tasks.isEmpty)
    }

    func testCompressedSiblingDoesNotHideOtherReadFailures() async throws {
        let fixture = try SQLiteFixture(); try fixture.threads(); try unfinishedHistory(fixture)
        let path = try compressedUnfinishedTask("task", fixture: fixture)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
        let reader = LocalTaskReader(now: { Date(timeIntervalSince1970: 1788570001) }) { _ in ProcessEvidence() }
        let unreadable = try await reader.fetch(home: fixture.home)
        XCTAssertEqual(unreadable.warning, .sessionUnreadable)

        // A directory named *.zst is not a compressed replacement.
        try FileManager.default.removeItem(at: path)
        try FileManager.default.removeItem(at: path.appendingPathExtension("zst"))
        try FileManager.default.createDirectory(at: path.appendingPathExtension("zst"), withIntermediateDirectories: false)
        let invalidReplacement = try await reader.fetch(home: fixture.home)
        XCTAssertEqual(invalidReplacement.warning, .sessionUnreadable)
    }

    func testExpiredCompressedTaskDoesNotHideAnotherMissingSession() async throws {
        let fixture = try SQLiteFixture(); try fixture.threads(); try unfinishedHistory(fixture)
        _ = try compressedUnfinishedTask("compressed", fixture: fixture)
        let missingPath = try unfinishedTask("missing", fixture: fixture)
        try FileManager.default.removeItem(at: missingPath)
        let reader = LocalTaskReader(now: { Date(timeIntervalSince1970: 1788570001) }) { _ in ProcessEvidence() }
        let result = try await reader.fetch(home: fixture.home)
        XCTAssertTrue(result.tasks.isEmpty)
        XCTAssertEqual(result.warning, .sessionUnreadable)
    }

    func testMetadataReadyWhileEvidenceIsPendingAndNextReadSeesCommit() async throws {
        let fixture = try SQLiteFixture()
        try fixture.threads()
        let path = try fixture.log("task")
        try fixture.insert("task", path: path)
        let gate = EvidenceGate()
        let reader = LocalTaskReader { _ in await gate.collect() }
        let home = fixture.home
        let pending = Task { try await reader.fetch(home: home) }
        await gate.waitForStart()
        let builds = await reader.metadataBuildCount
        XCTAssertEqual(builds, 1)
        try fixture.execute("UPDATE threads SET title='Renamed'")
        await gate.release()
        let first = try await pending.value
        XCTAssertEqual(first.tasks.first?.title, "Fixture")
        let next = try await reader.fetch(home: home)
        XCTAssertEqual(next.tasks.first?.title, "Renamed")
        XCTAssertEqual(next.metrics.metadataQueries, 1)
        let calls = await gate.calls
        XCTAssertEqual(calls, 2)
    }

    func testSupersededReadDoesNotRestoreOldHomeCursors() async throws {
        let first = try SQLiteFixture(), second = try SQLiteFixture()
        try first.threads()
        try second.threads()
        try first.insert("task", path: first.log("old"))
        try second.insert("task", path: second.log("new"))
        let gate = EvidenceGate(), oldHome = first.home
        let reader = LocalTaskReader { home in
            if home == oldHome { return await gate.collect() }
            return ProcessEvidence(threadIDs: ["task"])
        }
        let pending = Task { try await reader.fetch(home: oldHome) }
        await gate.waitForStart()
        let current = try await reader.fetch(home: second.home)
        await gate.release()
        do {
            _ = try await pending.value
            XCTFail("Superseded read should discard its snapshot")
        } catch is CancellationError {}
        let cached = try await reader.fetch(home: second.home)
        XCTAssertEqual(cached.tasks, current.tasks)
        XCTAssertEqual(cached.metrics.metadataQueries, 0)
        XCTAssertEqual(cached.metrics.rolloutOpens, 0)
    }

    func testFailedMetadataQueryJoinsCollectionBeforeRecovery() async throws {
        let fixture = try SQLiteFixture()
        try fixture.execute("CREATE TABLE unrelated(value INTEGER)")
        let gate = EvidenceGate()
        let reader = LocalTaskReader { _ in await gate.collect() }
        let home = fixture.home
        let pending = Task { try await reader.fetch(home: home) }
        await gate.waitForStart()
        let builds = await reader.metadataBuildCount
        XCTAssertEqual(builds, 0)
        await gate.release()
        do {
            _ = try await pending.value
            XCTFail("Missing threads table must fail")
        } catch SQLiteReadFailure.unsupportedSchema {}
        let completed = await gate.completed
        XCTAssertEqual(completed, 1)
        try fixture.threads()
        let result = try await reader.fetch(home: home)
        XCTAssertEqual(result.metrics.metadataQueries, 1)
        let calls = await gate.calls
        XCTAssertEqual(calls, 2)
    }

    func testFetchCapturesOneTimeBeforeAwaitingProcessCollection() async throws {
        let fixture = try SQLiteFixture(); try fixture.threads()
        let path = try fixture.log("recent-without-history")
        try fixture.insert("task", path: path, updated: 1788397200)
        try Data((#"{"type":"event_msg","timestamp":"2026-09-03T01:00:00Z","payload":{"type":"task_started","turn_id":"one"}}"# + "\n").utf8).appendTo(path)
        let beforeExpiry = Date(timeIntervalSince1970: 1788397200 + 86_399)
        let clock = TaskReaderClock(beforeExpiry)
        let reader = LocalTaskReader(now: { clock.get() }) { _ in
            clock.set(beforeExpiry.addingTimeInterval(2))
            return ProcessEvidence()
        }
        let result = try await reader.fetch(home: fixture.home)
        XCTAssertEqual(result.fetchedAt, beforeExpiry)
        XCTAssertEqual(result.tasks.first?.activity, .unknown)
        let next = try await reader.fetch(home: fixture.home)
        XCTAssertTrue(next.tasks.isEmpty)
    }
}

// Synchronous Sendable clock closure; every access to its mutable date is locked.
private final class TaskReaderClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date: Date
    init(_ date: Date) { self.date = date }
    func get() -> Date { lock.withLock { date } }
    func set(_ date: Date) { lock.withLock { self.date = date } }
}

private actor EvidenceGate {
    private var started: CheckedContinuation<Void, Never>?
    private var blocked: CheckedContinuation<Void, Never>?
    private(set) var calls = 0
    private(set) var completed = 0

    func collect() async -> ProcessEvidence {
        calls += 1
        if calls == 1 {
            started?.resume()
            started = nil
            await withCheckedContinuation { blocked = $0 }
        }
        completed += 1
        return ProcessEvidence(threadIDs: ["task"])
    }

    func waitForStart() async {
        if calls == 0 { await withCheckedContinuation { started = $0 } }
    }

    func release() {
        blocked?.resume()
        blocked = nil
    }
}

private actor EvidenceFixture {
    var evidence: ProcessEvidence
    init(_ evidence: ProcessEvidence) { self.evidence = evidence }
    func get() -> ProcessEvidence { evidence }
    func set(_ value: ProcessEvidence) { evidence = value }
}

private extension Data {
    func appendTo(_ url: URL) throws {
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        try file.seekToEnd(); try file.write(contentsOf: self)
    }
}
