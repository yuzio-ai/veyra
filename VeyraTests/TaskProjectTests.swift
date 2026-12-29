import Foundation
import XCTest

final class TaskProjectTests: XCTestCase {
    private let date = Date(timeIntervalSince1970: 100)
    private func project(_ id: String = "p", name: String = "Project", roots: [String]) -> TaskProject {
        TaskProject(id: id, name: name, roots: roots)
    }
    private func task(_ id: String, origin: TaskOrigin = .cli, parent: String? = nil,
                      activity: TaskActivity = .running, updated: Date? = nil) -> TaskSnapshot {
        TaskSnapshot(id: id, title: id, model: nil, recordedOrigin: origin, parentID: parent,
                     startedAt: nil, updatedAt: updated ?? date, tokens: TokenUsage(), activity: activity,
                     historySource: .unreadable)
    }

    func testFamilyUsesOnlyRootAndDoesNotCountContextRows() {
        let a = project("a", roots: []), b = project("b", roots: [])
        let tasks = [task("child", parent: "ended"), task("grandchild", parent: "child", activity: .unknown),
                     task("independent")]
        let ancestors = [TaskReference(id: "ended", title: "Ended", parentID: nil)]
        let groups = TaskProjectGroup.make(groups: TaskGroup.make(tasks: tasks, ancestors: ancestors),
            projectsByThread: ["ended": a, "child": b, "grandchild": b, "independent": a])
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups[0].project, a)
        XCTAssertEqual(groups[0].groups.flatMap(\.rows).map(\.id), ["ended", "child", "grandchild", "independent"])
        XCTAssertEqual(groups[0].runningCount, 2)
        XCTAssertEqual(groups[0].unknownCount, 1)
    }

    func testMissingParentNeverBorrowsEvenUnanimousChildAssignments() {
        let a = project("a", roots: []), b = project("b", roots: [])
        let trees = TaskGroup.make(tasks: [task("one", parent: "missing"), task("two", parent: "one")], ancestors: [])
        let unassigned = TaskProjectGroup.make(groups: trees, projectsByThread: ["one": a, "two": a])
        XCTAssertEqual(unassigned.map(\.id), ["unassigned"])
        let assigned = TaskProjectGroup.make(groups: trees, projectsByThread: ["missing": b, "one": a])
        XCTAssertEqual(assigned.map(\.id), ["project:b"])
    }

    func testOrderingIsStableUnassignedLastSameNameAndDirectoryDoNotMerge() {
        let a = project("a", name: "Same", roots: ["/repo"]), b = project("b", name: "Same", roots: ["/repo"])
        let input = [task("unknown"), task("recent", updated: date.addingTimeInterval(1)), task("a1"), task("a2")]
        let groups = TaskProjectGroup.make(groups: TaskGroup.make(tasks: input, ancestors: []),
                                           projectsByThread: ["recent": b, "a1": a, "a2": a])
        XCTAssertEqual(groups.map(\.id), ["project:b", "project:a", "unassigned"])
        XCTAssertEqual(groups[1].groups.map(\.id), ["a1", "a2"])
        let tied = TaskProjectGroup.make(groups: TaskGroup.make(tasks: [task("b"), task("a")], ancestors: []),
                                         projectsByThread: ["b": b, "a": a])
        XCTAssertEqual(tied.map(\.id), ["project:a", "project:b"])
    }

    func testUnassignedRootBlocksChildAssignmentAndTitleLocalizes() {
        let p = project(roots: [])
        let groups = TaskGroup.make(tasks: [task("child", parent: "root")],
            ancestors: [TaskReference(id: "root", title: "Root", parentID: nil)])
        let result = TaskProjectGroup.make(groups: groups, projectsByThread: ["child": p])
        XCTAssertNil(result[0].project)
        for language in ["en", "zh-Hans"] {
            L10n.$languageOverride.withValue(language) {
                XCTAssertEqual(result[0].title, language == "en" ? "Unassigned project" : "未归属项目")
                XCTAssertEqual(L10n.text("\(p.name) · \(2) running tasks"), language == "en" ? "Project · 2 running tasks" : "Project · 2 个运行中任务")
            }
        }
    }

    func testProjectCountsSeparateActivityAndSubagentClassification() {
        let tasks = [task("root"), task("child", parent: "root"),
                     task("deep", parent: "child", activity: .unknown),
                     task("orphan", origin: .desktop, parent: "missing"),
                     task("other"), task("unknown-main", activity: .unknown)]
        let project = TaskProjectGroup(project: nil, groups: TaskGroup.make(tasks: tasks, ancestors: []))
        XCTAssertEqual(project.counts(for: .running), TaskProjectCounts(main: 2, subtasks: 2))
        XCTAssertEqual(project.counts(for: .unknown), TaskProjectCounts(main: 1, subtasks: 1))
        XCTAssertEqual(project.runningCount, 4)
        XCTAssertEqual(project.unknownCount, 2)
    }

    func testOnlyRunningChildDoesNotCountAncestorPlaceholderOrUnknownParent() {
        let child = task("child", parent: "parent")
        let ancestor = TaskReference(id: "parent", title: "Parent", parentID: nil)
        let context = TaskProjectGroup(project: nil, groups: TaskGroup.make(tasks: [child], ancestors: [ancestor]))
        XCTAssertEqual(context.counts(for: .running), TaskProjectCounts(main: 0, subtasks: 1))
        XCTAssertEqual(context.counts(for: .unknown), TaskProjectCounts())
        let mixed = TaskProjectGroup(project: nil, groups: TaskGroup.make(
            tasks: [task("parent", activity: .unknown), child], ancestors: []))
        XCTAssertEqual(mixed.counts(for: .running), TaskProjectCounts(main: 0, subtasks: 1))
        XCTAssertEqual(mixed.counts(for: .unknown), TaskProjectCounts(main: 1, subtasks: 0))
    }

    func testLinkedSubagentsCountAsSubtasksAndRootsAsMainTasks() {
        // A linked subagent remains a subtask while its root counts as a main task.
        let child = task("linked-child", parent: "linked-parent")
        let row = TaskGroupRow(reference: TaskReference(id: child.id, title: child.title, parentID: "linked-parent"),
                               task: child, parentTitle: "Parent", depth: 1)
        XCTAssertTrue(row.isSubagent)
        let project = TaskProjectGroup(project: nil, groups: [TaskGroup(id: row.id, rows: [row])])
        XCTAssertEqual(project.counts(for: .running), TaskProjectCounts(main: 0, subtasks: 1))
        let parent = task("linked-parent")
        let root = TaskGroupRow(reference: TaskReference(id: parent.id, title: parent.title, parentID: nil),
                                task: parent, parentTitle: nil, depth: 0)
        XCTAssertFalse(root.isSubagent)
    }

    func testSubagentClassificationIsIndependentOfClientAndCycleRepair() throws {
        for origin in [TaskOrigin.desktop, .cli, .ide, .exec, .work, .unknown] {
            let tasks = [task("main", origin: origin), task("child", origin: origin, parent: "main"),
                         task("cycle", origin: origin, parent: "cycle")]
            let groups = TaskGroup.make(tasks: tasks, ancestors: [])
            let rows = groups.flatMap(\.rows)
            XCTAssertFalse(try XCTUnwrap(rows.first { $0.id == "main" }).isSubagent)
            XCTAssertTrue(try XCTUnwrap(rows.first { $0.id == "child" }).isSubagent)
            let cycle = try XCTUnwrap(rows.first { $0.id == "cycle" })
            XCTAssertEqual(cycle.depth, 0)
            XCTAssertTrue(cycle.isSubagent)
            let project = TaskProjectGroup(project: nil, groups: groups)
            XCTAssertEqual(project.counts(for: .running), TaskProjectCounts(main: 1, subtasks: 2))
        }
    }

    func testProjectCountSummaryLocalizesPluralsAndOmitsZeroParts() {
        for language in ["en", "zh-Hans"] {
            L10n.$languageOverride.withValue(language) {
                let english = language == "en"
                XCTAssertEqual(TaskProjectCounts(main: 1, subtasks: 1).summary,
                               english ? "1 main task · 1 subtask" : "1 主任务 · 1 子任务")
                XCTAssertEqual(TaskProjectCounts(main: 2, subtasks: 3).summary,
                               english ? "2 main tasks · 3 subtasks" : "2 主任务 · 3 子任务")
                XCTAssertEqual(TaskProjectCounts(main: 1, subtasks: 0).summary,
                               english ? "1 main task" : "1 主任务")
                XCTAssertEqual(TaskProjectCounts(main: 0, subtasks: 2).summary,
                               english ? "2 subtasks" : "2 子任务")
                XCTAssertEqual(TaskProjectCounts().summary, english ? "0 main tasks" : "0 主任务")
                XCTAssertEqual(L10n.text("Unconfirmed"), english ? "Unconfirmed" : "未确认")
            }
        }
    }
}
