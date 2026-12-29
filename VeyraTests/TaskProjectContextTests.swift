import Foundation
import XCTest

final class TaskProjectContextTests: XCTestCase {
    private let database = ".codex-global-state"

    private func desktop(_ fixture: SQLiteFixture, wal: Bool = false) throws {
        if wal { try fixture.execute("PRAGMA journal_mode=WAL", database: database) }
        try fixture.execute("""
            CREATE TABLE settings(scope TEXT NOT NULL, key TEXT NOT NULL, value TEXT NOT NULL,
                                  PRIMARY KEY(scope, key)) WITHOUT ROWID;
            INSERT INTO settings VALUES
                ('global', 'local-projects', '{"a":{"id":"a","name":"Same","rootPaths":["/repo"]},"b":{"id":"b","name":"Same","rootPaths":["/repo"]}}'),
                ('global', 'thread-project-assignments', '{"root":{"projectKind":"local","projectId":"a"}}'),
                ('global', 'projectless-thread-ids', '[]'),
                ('atom', 'thread-project-assignments', '{"root":{"projectKind":"local","projectId":"b"}}'),
                ('global', 'unrelated', 'not JSON');
            """, database: database)
    }

    private func set(_ fixture: SQLiteFixture, _ key: String, _ json: String) throws {
        let value = json.replacingOccurrences(of: "'", with: "''")
        try fixture.execute("UPDATE settings SET value = '\(value)' WHERE scope = 'global' AND key = '\(key)'",
                            database: database)
    }

    private func task(_ id: String = "root", parent: String? = nil, origin: TaskOrigin = .desktop) -> TaskSnapshot {
        TaskSnapshot(id: id, title: id, model: nil, recordedOrigin: origin, parentID: parent,
                     startedAt: nil, updatedAt: .distantPast, tokens: TokenUsage(total: 23), activity: .running,
                     historySource: .unreadable)
    }

    func testOnlyExplicitLocalMappingsAndNoProjectOverridesConflicts() async throws {
        let fixture = try SQLiteFixture()
        try desktop(fixture)
        try set(fixture, "thread-project-assignments", """
            {"root":{"projectKind":"local","projectId":"b"},
             "cli":{"projectKind":"local","projectId":"a"},
             "none":{"projectKind":"local","projectId":"a"},
             "remote":{"projectKind":"remote","projectId":"a"},
             "deleted":{"projectKind":"local","projectId":"gone"},
             "other":{"projectKind":"local","projectId":"b"},
             "invalid":false}
            """)
        try set(fixture, "projectless-thread-ids", #"["none"]"#)
        let tasks = [task(), task("cli", origin: .cli), task("none"), task("remote"),
                     task("deleted"), task("missing"), task("invalid")]
        let result = await TaskProjectContextReader().read(home: fixture.home, tasks: tasks, ancestors: [])
        XCTAssertEqual(result, ["root": TaskProject(id: "b", name: "Same", roots: ["/repo"]),
                                "cli": TaskProject(id: "a", name: "Same", roots: ["/repo"])])
    }

    func testMalformedDisplayPathsNeverChangeExplicitFamilyMembership() async throws {
        let fixture = try SQLiteFixture()
        try desktop(fixture, wal: true)
        let reader = TaskProjectContextReader()
        let tasks = [task(), task("child", parent: "root")]
        let cases: [(String, [String])] = [
            (#"["/repo",null,42,{},"  "," /other "]"#, ["/repo", "/other"]),
            (#""/repo""#, []),
            ("null", []),
            (#"["/restored"]"#, ["/restored"])
        ]
        for (paths, expected) in cases {
            try set(fixture, "local-projects", #"{"a":{"id":"a","name":"Same","rootPaths":\#(paths)}}"#)
            let projects = await reader.read(home: fixture.home, tasks: tasks, ancestors: [])
            let list = TaskListPresentation(tasks: tasks, ancestors: [], projectsByThread: projects)
            XCTAssertEqual(list.running.map(\.id), ["project:a"], paths)
            XCTAssertEqual(list.running.first?.project?.roots, expected, paths)
            XCTAssertEqual(list.running.first?.counts(for: .running), TaskProjectCounts(main: 1, subtasks: 1))
        }
    }

    func testChangingClientNeverMovesAnExplicitlyAssignedFamily() async throws {
        let fixture = try SQLiteFixture()
        try desktop(fixture)
        let reader = TaskProjectContextReader()
        for origin in [TaskOrigin.desktop, .cli, .ide, .exec, .work, .unknown] {
            let tasks = [task(origin: origin), task("child", parent: "root", origin: .cli)]
            let projects = await reader.read(home: fixture.home, tasks: tasks, ancestors: [])
            let list = TaskListPresentation(tasks: tasks, ancestors: [], projectsByThread: projects)
            XCTAssertEqual(list.running.map(\.id), ["project:a"])
            XCTAssertEqual(list.running.first?.counts(for: .running), TaskProjectCounts(main: 1, subtasks: 1))
        }
    }

    func testLegacyStateAndMatchingDirectoriesNeverSupplyMembership() async throws {
        let fixture = try SQLiteFixture()
        try fixture.threads()
        try fixture.execute("""
            ALTER TABLE threads ADD COLUMN cwd TEXT;
            ALTER TABLE threads ADD COLUMN project_id TEXT;
            CREATE TABLE projects(id TEXT, name TEXT);
            CREATE TABLE project_roots(project_id TEXT, position INTEGER, path TEXT);
            INSERT INTO projects VALUES ('a', 'Legacy');
            INSERT INTO project_roots VALUES ('a', 0, '/repo');
            """)
        let legacy = """
            {"local-projects":{"a":{"id":"a","name":"Legacy","rootPaths":["/repo"]}},
             "thread-project-assignments":{"root":{"projectKind":"local","projectId":"a"}}}
            """
        try Data(legacy.utf8).write(to: fixture.home.appendingPathComponent(".codex-global-state.json"))
        for (id, source, project) in [("root", "vscode", "'a'"), ("cli", "cli", "NULL")] {
            let url = try fixture.log(id)
            let started = #"{"type":"event_msg","payload":{"type":"task_started","turn_id":"t"}}"# + "\n"
            try Data(started.utf8).write(to: url)
            try fixture.execute("""
                INSERT INTO threads VALUES ('\(id)', '\(url.path)', 'Task', '\(source)', 'm', 1788400000, 0, '/repo', \(project))
                """)
        }
        let read = try await LocalTaskReader { _ in ProcessEvidence(threadIDs: ["root", "cli"]) }.fetch(home: fixture.home)
        XCTAssertEqual(Set(read.tasks.map(\.id)), ["root", "cli"])
        let reader = TaskProjectContextReader()
        let absent = await reader.read(home: fixture.home, tasks: read.tasks, ancestors: [])
        XCTAssertTrue(absent.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.home.appendingPathComponent(database + ".sqlite").path))
        try desktop(fixture)
        try set(fixture, "local-projects", #"{"a":{"id":"a","name":"One","rootPaths":["/repo"]}}"#)
        try set(fixture, "thread-project-assignments", "{}")
        let empty = await reader.read(home: fixture.home, tasks: read.tasks, ancestors: [])
        XCTAssertTrue(empty.isEmpty)
    }

    func testDeletedMismatchedAndMalformedProjectsCannotRetainPreviousAssignment() async throws {
        let fixture = try SQLiteFixture()
        try desktop(fixture)
        let reader = TaskProjectContextReader()
        let tasks = [task()]
        let initial = await reader.read(home: fixture.home, tasks: tasks, ancestors: [])
        XCTAssertEqual(initial["root"]?.id, "a")
        for invalid in ["{}", #"{"a":{"id":"b","name":"Other"}}"#, #"{"a":{"id":"a","name":" "}}"#, "{"] {
            try set(fixture, "local-projects", invalid)
            let result = await reader.read(home: fixture.home, tasks: tasks, ancestors: [])
            XCTAssertTrue(result.isEmpty)
        }
        try set(fixture, "local-projects", #"{"a":{"id":"a","name":"Restored"},"other":null}"#)
        try fixture.execute("DELETE FROM settings WHERE key='projectless-thread-ids'", database: database)
        let restored = await reader.read(home: fixture.home, tasks: tasks, ancestors: [])
        XCTAssertEqual(restored["root"], TaskProject(id: "a", name: "Restored", roots: []))
        try set(fixture, "thread-project-assignments", "broken")
        let malformed = await reader.read(home: fixture.home, tasks: tasks, ancestors: [])
        XCTAssertTrue(malformed.isEmpty)
    }

    func testDatabaseReplacementRemovalAndHomeSwitchInvalidateCachedResults() async throws {
        let first = try SQLiteFixture(), second = try SQLiteFixture()
        try desktop(first)
        try desktop(second)
        try set(second, "thread-project-assignments", #"{"root":{"projectKind":"local","projectId":"b"}}"#)
        let reader = TaskProjectContextReader()
        let tasks = [task()]
        let original = await reader.read(home: first.home, tasks: tasks, ancestors: [])
        XCTAssertEqual(original["root"]?.id, "a")
        let path = first.home.appendingPathComponent(database + ".sqlite")
        let replacement = second.home.appendingPathComponent(database + ".sqlite")
        try Data(contentsOf: replacement).write(to: path, options: .atomic)
        let replaced = await reader.read(home: first.home, tasks: tasks, ancestors: [])
        XCTAssertEqual(replaced["root"]?.id, "b")
        try set(second, "thread-project-assignments", "{}")
        let switched = await reader.read(home: second.home, tasks: tasks, ancestors: [])
        XCTAssertTrue(switched.isEmpty)
        let back = await reader.read(home: first.home, tasks: tasks, ancestors: [])
        XCTAssertEqual(back["root"]?.id, "b")
        try FileManager.default.removeItem(at: path)
        let removed = await reader.read(home: first.home, tasks: tasks, ancestors: [])
        XCTAssertTrue(removed.isEmpty)
    }

    @MainActor
    func testOnlyDesktopChangesMoveRenameRemoveAndRestoreRunningFamily() async throws {
        let fixture = try SQLiteFixture()
        try desktop(fixture, wal: true)
        let tasks = [task(), task("child", parent: "root")]
        let store = MonitorStore(readLocal: { _ in TaskReadResult(tasks: tasks, fetchedAt: .now, warning: nil) },
            inspectServices: { _ in false },
            resolveLocation: { [home = fixture.home] _, _ in CodexLocation(home: home, executable: nil) })
        defer { store.stop() }
        await store.refreshAll()
        XCTAssertEqual(store.taskList.running.map(\.id), ["project:a"])
        try set(fixture, "thread-project-assignments", """
            {"root":{"projectKind":"local","projectId":"b"},"child":{"projectKind":"local","projectId":"a"}}
            """)
        await store.refreshAll()
        XCTAssertEqual(store.taskList.running.map(\.id), ["project:b"])
        XCTAssertEqual(store.taskList.running.first?.groups.first?.rows.map(\.id), ["root", "child"])
        try set(fixture, "local-projects", #"{"b":{"id":"b","name":"Renamed","rootPaths":["/moved","/repo"]}}"#)
        await store.refreshAll()
        XCTAssertEqual(store.taskList.running.first?.project, TaskProject(id: "b", name: "Renamed", roots: ["/moved", "/repo"]))
        try set(fixture, "projectless-thread-ids", #"["root"]"#)
        await store.refreshAll()
        XCTAssertEqual(store.taskList.running.map(\.id), ["unassigned"])
        try set(fixture, "projectless-thread-ids", "[]")
        await store.refreshAll()
        XCTAssertEqual(store.taskList.running.map(\.id), ["project:b"])
        try set(fixture, "thread-project-assignments", "{}")
        await store.refreshAll()
        XCTAssertEqual(store.taskList.running.map(\.id), ["unassigned"])
        try set(fixture, "thread-project-assignments", #"{"root":{"projectKind":"local","projectId":"b"}}"#)
        await store.refreshAll()
        XCTAssertEqual(store.taskList.running.map(\.id), ["project:b"])
        try fixture.execute("DROP TABLE settings", database: database)
        await store.refreshAll()
        XCTAssertEqual(store.taskList.running.map(\.id), ["unassigned"])
        XCTAssertEqual(store.tasks, tasks)
        XCTAssertEqual(store.runningCount, 2)
        XCTAssertNil(store.taskError)
        XCTAssertNil(store.taskWarning)
    }

    @MainActor
    func testFailedTaskRefreshStillTracksAncestorMoveAndMalformedDesktopState() async throws {
        let fixture = try SQLiteFixture()
        try desktop(fixture)
        let missing = fixture.home.appendingPathComponent("missing")
        let child = task("child", parent: "middle")
        let store = MonitorStore(readLocal: { _ in
            if FileManager.default.fileExists(atPath: missing.path) { throw LocalTaskReadFailure.databaseMissing }
            return TaskReadResult(tasks: [child], fetchedAt: .now, warning: nil,
                                  ancestors: [TaskReference(id: "middle", title: "Middle", parentID: "root")])
        }, inspectServices: { _ in false },
           resolveLocation: { [home = fixture.home] _, _ in CodexLocation(home: home, executable: nil) })
        defer { store.stop() }
        await store.refreshAll()
        let fetched = try XCTUnwrap(store.tasksUpdatedAt)
        XCTAssertEqual(store.taskList.running.map(\.id), ["project:a"])
        try set(fixture, "thread-project-assignments", #"{"root":{"projectKind":"local","projectId":"b"}}"#)
        try Data().write(to: missing)
        await store.refreshAll()
        XCTAssertEqual(store.tasksUpdatedAt, fetched)
        XCTAssertNotNil(store.taskError)
        XCTAssertEqual(store.tasks.first?.activity, .unknown)
        XCTAssertEqual(store.taskList.unconfirmed.map(\.id), ["project:b"])
        try set(fixture, "projectless-thread-ids", "bad")
        await store.refreshAll()
        XCTAssertEqual(store.taskList.unconfirmed.map(\.id), ["unassigned"])
        XCTAssertEqual(store.taskList.unconfirmedCount, 1)
    }
}
