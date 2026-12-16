import Foundation
import XCTest

final class TaskProjectContextTests: XCTestCase {
    private func state(_ fixture: SQLiteFixture, migrated: Bool = false, catalogMigrated: Bool = false,
                       name: String = "Legacy", assignment: String = "old", projectless: [String] = [],
                       pending: [String]? = nil) throws {
        let host = "local:" + fixture.home.path
        var migration: [String: Any] = ["projectsMigrated": catalogMigrated, "threadAssignmentsMigrated": migrated]
        if let pending { migration["pendingThreadAssignmentIds"] = pending }
        let state: [String: Any] = [
            "local-projects": ["old": ["id": "old", "name": name, "rootPaths": ["/repo", "/other"]]],
            "thread-project-assignments": ["thread": ["projectKind": "local", "projectId": assignment]],
            "projectless-thread-ids": projectless,
            "thread-project-membership-host-ids": ["thread": "local"],
            "app-server-project-id-by-legacy-project-id-by-host": [host: ["old": "new"]],
            "app-server-projects-migration-by-host": [host: migration],
            "unrelated-private-state": ["ignored": "not retained"]]
        try JSONSerialization.data(withJSONObject: state).write(to: fixture.home.appendingPathComponent(".codex-global-state.json"), options: .atomic)
    }
    private func database(_ fixture: SQLiteFixture) throws {
        try fixture.execute("""
            PRAGMA journal_mode=WAL;
            CREATE TABLE projects(id TEXT, name TEXT);
            CREATE TABLE project_roots(project_id TEXT, position INTEGER, path TEXT);
            INSERT INTO projects VALUES ('new', 'Database');
            INSERT INTO project_roots VALUES ('new', 1, '/second'), ('new', 0, '/repo');
            """)
    }

    func testProjectLookupCanUseSQLiteSubdirectoryWithoutListingHome() throws {
        let fixture = try SQLiteFixture()
        let files = FileManager.default
        let folder = fixture.home.appendingPathComponent("sqlite")
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        try fixture.execute("CREATE TABLE projects(id TEXT, name TEXT)", database: "sqlite/state_5")
        try files.setAttributes([.posixPermissions: 0o100], ofItemAtPath: fixture.home.path)
        defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixture.home.path) }
        if files.isReadableFile(atPath: fixture.home.path) { throw XCTSkip("Host bypasses directory permissions") }
        XCTAssertThrowsError(try SQLiteReader.databases(in: fixture.home))
        let result = try SQLiteReader.databases(in: fixture.home, requireReadableHome: false)
        XCTAssertEqual(result.state.resolvingSymlinksInPath(),
                       folder.appendingPathComponent("state_5.sqlite").resolvingSymlinksInPath())
    }

    func testLegacyPartialAndCompleteMigrationSelectsCatalogAndAssignments() throws {
        let fixture = try SQLiteFixture(); try database(fixture)
        let reader = TaskProjectContextReader()
        try state(fixture)
        var context = reader.read(home: fixture.home)
        XCTAssertEqual(context.project("old")?.id, "new")
        XCTAssertEqual(context.project("new")?.name, "Legacy")
        XCTAssertEqual(context.project("old")?.roots, ["/repo", "/other"])
        XCTAssertEqual(context.assignments["thread"], "old")
        XCTAssertFalse(context.assignmentsMigrated)
        try state(fixture, catalogMigrated: true)
        context = reader.read(home: fixture.home)
        XCTAssertEqual(context.project("old")?.name, "Database")
        XCTAssertEqual(context.project("new")?.roots, ["/repo", "/second"])
        XCTAssertEqual(context.assignments["thread"], "old")
        try state(fixture, migrated: true, catalogMigrated: true, projectless: ["thread"])
        context = reader.read(home: fixture.home)
        XCTAssertTrue(context.assignmentsMigrated)
        XCTAssertTrue(context.assignments.isEmpty)
        XCTAssertEqual(context.projectless, ["thread"])
        XCTAssertEqual(context.membershipHosts["thread"], "local")
        try fixture.execute("DELETE FROM projects; DELETE FROM project_roots")
        XCTAssertTrue(reader.read(home: fixture.home).projects.isEmpty, "Do not resurrect deleted migrated projects from legacy state")
    }

    func testActiveOwnerMigrationUsesRenamedCatalogAndKeepsPendingAssignments() async throws {
        let fixture = try SQLiteFixture()
        try database(fixture)
        let host = "local:" + fixture.home.path
        let migrationKey = "app-server-projects-migration-by-host"
        let activeKey = "electron-owner-value:\(migrationKey):current"
        let inactiveKey = "electron-owner-value:\(migrationKey):previous"
        var desktop: [String: Any] = [
            "electron-renderer-content-owner": "current",
            "local-projects": ["old": ["id": "old", "name": "Old Name", "rootPaths": ["/old-repo"]]],
            "thread-project-assignments": [
                "moved": ["projectKind": "local", "projectId": "deleted"],
                "pending": ["projectKind": "local", "projectId": "old"]
            ],
            "app-server-project-id-by-legacy-project-id-by-host": [host: ["old": "new"]],
            migrationKey: [host: ["projectsMigrated": false, "threadAssignmentsMigrated": true]],
            activeKey: [
                host: ["projectsMigrated": true, "threadAssignmentsMigrated": false,
                       "pendingThreadAssignmentIds": ["pending"]],
                "remote:other": NSNull()
            ],
            inactiveKey: [host: ["projectsMigrated": false, "threadAssignmentsMigrated": false]]
        ]
        let stateURL = fixture.home.appendingPathComponent(".codex-global-state.json")
        func writeState() throws {
            try JSONSerialization.data(withJSONObject: desktop).write(to: stateURL, options: .atomic)
        }
        func task(_ id: String, path: String) -> TaskSnapshot {
            TaskSnapshot(id: id, title: id, model: nil, source: .desktop, parentID: nil,
                         startedAt: nil, updatedAt: .now, tokens: TokenUsage(), activity: .running,
                         workingDirectory: path)
        }
        let reader = TaskProjectContextReader()
        let resolver = TaskProjectResolver()
        let renamed = TaskProject(id: "new", name: "Database", roots: ["/repo", "/second"])
        try writeState()
        var context = reader.read(home: fixture.home)
        XCTAssertEqual(context.project("old"), renamed)
        let result = await resolver.resolve(tasks: [task("moved", path: "/repo"), task("pending", path: "/old-repo"),
                                                    task("old-path", path: "/old-repo")],
                                            ancestors: [], context: context, now: .now)
        XCTAssertEqual(result.tasks.map(\.projectAssignment), [.project(renamed), .project(renamed), .unavailable])

        desktop["electron-renderer-content-owner"] = "previous"
        try writeState()
        context = reader.read(home: fixture.home)
        XCTAssertEqual(context.project("new")?.primaryRoot, "/old-repo")
        XCTAssertFalse(context.assignmentsMigrated(for: "moved"))

        desktop["electron-renderer-content-owner"] = "unmatched"
        try writeState()
        context = reader.read(home: fixture.home)
        XCTAssertEqual(context.project("new")?.primaryRoot, "/old-repo")
        XCTAssertTrue(context.assignmentsMigrated(for: "moved"))

        desktop["electron-renderer-content-owner"] = "current"
        desktop[activeKey] = [host: NSNull()]
        try writeState()
        XCTAssertTrue(reader.read(home: fixture.home).desktopStateUnreadable)
    }

    func testFileCacheAtomicReplacementParseFailureRecoveryAndHomeSwitch() throws {
        let first = try SQLiteFixture(), second = try SQLiteFixture()
        let reader = TaskProjectContextReader()
        try state(first)
        XCTAssertEqual(reader.read(home: first.home).project("old")?.name, "Legacy")
        let reads = reader.desktopReads
        _ = reader.read(home: first.home)
        XCTAssertEqual(reader.desktopReads, reads)
        try state(first, name: "Rename")
        XCTAssertEqual(reader.read(home: first.home).project("old")?.name, "Rename")
        try Data("broken".utf8).write(to: first.home.appendingPathComponent(".codex-global-state.json"), options: .atomic)
        XCTAssertTrue(reader.read(home: first.home).projects.isEmpty)
        XCTAssertTrue(reader.read(home: first.home).desktopStateUnreadable)
        let failedReads = reader.desktopReads
        XCTAssertTrue(reader.read(home: first.home).projects.isEmpty)
        XCTAssertEqual(reader.desktopReads, failedReads)
        try state(first, name: "Recover", assignment: "missing")
        XCTAssertEqual(reader.read(home: first.home).assignments["thread"], "missing")
        XCTAssertFalse(reader.read(home: first.home).desktopStateUnreadable)
        try state(second, name: "Second")
        XCTAssertEqual(reader.read(home: second.home).project("old")?.name, "Second")
        XCTAssertEqual(reader.read(home: first.home).project("old")?.name, "Recover")
    }

    func testMissingOptionalTablesColumnsAndMalformedDesktopRetainAvailableDatabaseCatalog() throws {
        let fixture = try SQLiteFixture(); try fixture.threads()
        let reader = TaskProjectContextReader()
        XCTAssertTrue(reader.read(home: fixture.home).projects.isEmpty)
        try fixture.execute("CREATE TABLE projects(id TEXT, name TEXT); INSERT INTO projects VALUES ('p', 'Available')")
        XCTAssertEqual(reader.read(home: fixture.home).projects["p"]?.roots, [])
        try fixture.execute("CREATE TABLE project_roots(project_id TEXT, path TEXT); INSERT INTO project_roots VALUES ('p', '/root')")
        XCTAssertEqual(reader.read(home: fixture.home).projects["p"]?.roots, ["/root"])
        try Data("{bad".utf8).write(to: fixture.home.appendingPathComponent(".codex-global-state.json"))
        XCTAssertEqual(reader.read(home: fixture.home).projects["p"]?.name, "Available")
        try fixture.execute("UPDATE projects SET name='Renamed'; UPDATE project_roots SET path='/moved'")
        let updated = reader.read(home: fixture.home)
        XCTAssertEqual(updated.projects["p"]?.name, "Renamed")
        XCTAssertEqual(updated.projects["p"]?.roots, ["/moved"])
    }

    func testPrimaryRootRequiresZeroPositionOrSingleUnorderedRoot() throws {
        let fixture = try SQLiteFixture()
        try fixture.execute("""
            CREATE TABLE projects(id TEXT, name TEXT);
            CREATE TABLE project_roots(project_id TEXT, position INTEGER, path TEXT);
            INSERT INTO projects VALUES ('p', 'Project');
            INSERT INTO project_roots VALUES ('p', 1, '/secondary');
            """)
        let reader = TaskProjectContextReader()
        XCTAssertNil(reader.read(home: fixture.home).projects["p"]?.primaryRoot)
        try fixture.execute("INSERT INTO project_roots VALUES ('p', 0, '/primary')")
        XCTAssertEqual(reader.read(home: fixture.home).projects["p"]?.primaryRoot, "/primary")
        try fixture.execute("INSERT INTO project_roots VALUES ('p', 0, '/duplicate')")
        XCTAssertNil(reader.read(home: fixture.home).projects["p"]?.primaryRoot)
        try fixture.execute("DROP TABLE project_roots; CREATE TABLE project_roots(project_id TEXT, path TEXT); INSERT INTO project_roots VALUES ('p', ' '), ('p', '/one')")
        XCTAssertEqual(reader.read(home: fixture.home).projects["p"]?.primaryRoot, "/one")
        try fixture.execute("INSERT INTO project_roots VALUES ('p', '/two')")
        XCTAssertNil(reader.read(home: fixture.home).projects["p"]?.primaryRoot)
    }

    func testOptionalTaskMetadataReachesSnapshotsAndAncestors() async throws {
        let fixture = try SQLiteFixture(); try fixture.threads()
        try fixture.execute("ALTER TABLE threads ADD COLUMN cwd TEXT; ALTER TABLE threads ADD COLUMN project_id TEXT")
        let parent = try fixture.log("parent"), child = try fixture.log("child")
        try fixture.execute("""
            INSERT INTO threads VALUES ('parent', '\(parent.path)', 'Parent', 'vscode', 'm', 1788400000, 1, '/parent', 'p');
            INSERT INTO threads VALUES ('child', '\(child.path)', 'Child', '{"subagent":{"thread_spawn":{"parent_thread_id":"parent"}}}', 'm', 1788400000, 0, '/child', NULL);
            """)
        var contents = try Data(contentsOf: child)
        contents.append(Data("{\"type\":\"event_msg\",\"payload\":{\"type\":\"task_started\",\"turn_id\":\"t\"}}\n".utf8))
        try contents.write(to: child)
        let result = try await LocalTaskReader { _ in ProcessEvidence(threadIDs: ["child"]) }.fetch(home: fixture.home)
        XCTAssertEqual(result.tasks.first?.workingDirectory, "/child")
        XCTAssertEqual(result.ancestors.first?.projectID, "p")
        XCTAssertEqual(result.ancestors.first?.workingDirectory, "/parent")
    }

    func testNullDesktopMembershipAndExplicitProjectlessStayDistinctAcrossMigrationAndRefresh() async throws {
        let fixture = try SQLiteFixture(); try fixture.threads(); try database(fixture)
        try fixture.execute("ALTER TABLE threads ADD COLUMN cwd TEXT; ALTER TABLE threads ADD COLUMN project_id TEXT")
        for id in ["missing", "explicit"] {
            let path = try fixture.log(id)
            var data = try Data(contentsOf: path)
            data.append(Data("{\"type\":\"event_msg\",\"payload\":{\"type\":\"task_started\",\"turn_id\":\"t\"}}\n".utf8))
            try data.write(to: path)
            try fixture.execute("INSERT INTO threads VALUES ('\(id)', '\(path.path)', 'Fixture', 'vscode', 'm', 1788400000, 0, '/repo/src', NULL)")
        }
        let read = try await LocalTaskReader { _ in ProcessEvidence(threadIDs: ["missing", "explicit"]) }.fetch(home: fixture.home)
        XCTAssertEqual(read.tasks.count, 2)
        XCTAssertTrue(read.tasks.allSatisfy { $0.source == .desktop && $0.projectID == nil && $0.activity == .running })
        let resolver = TaskProjectResolver()
        for completed in [false, true] {
            try state(fixture, migrated: completed, catalogMigrated: true, projectless: ["explicit"],
                      pending: completed ? nil : ["thread"])
            let resolved = await resolver.resolve(tasks: read.tasks, ancestors: read.ancestors, home: fixture.home)
            let assignments = Dictionary(uniqueKeysWithValues: resolved.tasks.map { ($0.id, $0.projectAssignment) })
            XCTAssertEqual(assignments["missing"], .project(TaskProject(id: "new", name: "Database", roots: ["/repo", "/second"], primaryRoot: "/repo")))
            XCTAssertEqual(assignments["explicit"], .unassigned)
            let groups = TaskProjectGroup.make(groups: TaskGroup.make(tasks: resolved.tasks, ancestors: resolved.ancestors))
            XCTAssertEqual(groups.map(\.project?.id), ["new", nil])
            XCTAssertEqual(groups.map(\.runningCount), [1, 1])
        }
        try state(fixture, migrated: true, catalogMigrated: true)
        let refreshed = await resolver.resolve(tasks: read.tasks, ancestors: read.ancestors, home: fixture.home)
        XCTAssertTrue(refreshed.tasks.allSatisfy {
            if case .project(let project) = $0.projectAssignment { return project.id == "new" }
            return false
        })
    }

    @MainActor
    func testFailedRefreshReassignsCachedFamilyWithoutAdvancingReadTime() async throws {
        let fixture = try SQLiteFixture()
        try state(fixture)
        let missing = fixture.home.appendingPathComponent("missing")
        let store = MonitorStore(readLocal: { _ in
            if FileManager.default.fileExists(atPath: missing.path) { throw LocalTaskReadFailure.databaseMissing }
            let task = TaskSnapshot(id: "child", title: "Child", model: nil, source: .subtask, parentID: "thread",
                                    startedAt: nil, updatedAt: .now, tokens: TokenUsage(), activity: .running,
                                    workingDirectory: "/repo")
            return TaskReadResult(tasks: [task], fetchedAt: .now, warning: nil,
                                  ancestors: [TaskReference(id: "thread", title: "Parent", parentID: nil)])
        }, inspectServices: { _ in false },
           resolveLocation: { [home = fixture.home] _, _ in CodexLocation(home: home, executable: nil) })
        await store.refreshAll()
        let fetched = try XCTUnwrap(store.tasksUpdatedAt)
        XCTAssertEqual(store.tasks.first?.projectAssignment, store.taskAncestors.first?.projectAssignment)
        try state(fixture, name: "Renamed", assignment: "missing")
        try Data().write(to: missing)
        await store.refreshAll()
        XCTAssertEqual(store.tasksUpdatedAt, fetched)
        XCTAssertNotNil(store.taskError)
        XCTAssertEqual(store.tasks.first?.activity, .unknown)
        XCTAssertEqual(store.taskAncestors.first?.projectAssignment, .unassigned)
        XCTAssertEqual(store.tasks.first?.projectAssignment,
                       .project(TaskProject(id: "new", name: "Renamed", roots: ["/repo", "/other"])))
    }

    @MainActor
    func testStoreRefreshMovesAndRenamesTasksWithoutChangingActivity() async throws {
        let fixture = try SQLiteFixture(); try state(fixture)
        let suite = "veyra-project-test-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set(fixture.home.path, forKey: "codexHome")
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let local = TaskSnapshot(id: "thread", title: "Task", model: nil, source: .desktop, parentID: nil,
                                 startedAt: nil, updatedAt: .now, tokens: TokenUsage(), activity: .running)
        let other = TaskSnapshot(id: "other", title: "Other", model: nil, source: .cli, parentID: nil,
                                 startedAt: nil, updatedAt: .now, tokens: TokenUsage(), activity: .running,
                                 workingDirectory: "/repo/sub")
        let store = MonitorStore(readLocal: { _ in TaskReadResult(tasks: [local, other], fetchedAt: .now, warning: nil) },
                                 defaults: defaults)
        await store.refreshAll()
        XCTAssertEqual(store.tasks.map(\.projectAssignment).map { assignment -> String? in
            if case .project(let p) = assignment { return p.name }; return nil
        }, ["Legacy", "Legacy"])
        try state(fixture, name: "Renamed", assignment: "missing")
        await store.refreshAll()
        XCTAssertEqual(store.tasks.first?.projectAssignment, .unassigned)
        XCTAssertEqual(store.tasks.last?.projectAssignment, .project(TaskProject(id: "new", name: "Renamed", roots: ["/repo", "/other"])))
        XCTAssertEqual(store.runningCount, 2)
        XCTAssertNil(store.taskError)
        try Data("broken".utf8).write(to: fixture.home.appendingPathComponent(".codex-global-state.json"), options: .atomic)
        await store.refreshAll()
        XCTAssertEqual(store.tasks.map(\.activity), [.running, .running])
        XCTAssertNil(store.taskError); XCTAssertNil(store.taskWarning)
        store.stop()
    }
}
