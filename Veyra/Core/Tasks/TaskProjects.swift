import Foundation

struct TaskProject: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let roots: [String]
}

struct TaskProjectCounts: Equatable, Sendable {
    var main = 0
    var subtasks = 0

    var total: Int { main + subtasks }

    mutating func add(_ row: TaskGroupRow) {
        if row.isSubagent { subtasks += 1 } else { main += 1 }
    }

    var summary: String {
        let mainLabel = L10n.text("\(main) main tasks")
        let subtaskLabel = L10n.text("\(subtasks) subtasks")
        if subtasks == 0 { return mainLabel }
        if main == 0 { return subtaskLabel }
        return L10n.text("\(mainLabel) · \(subtaskLabel)")
    }
}

struct TaskProjectGroup: Identifiable, Equatable, Sendable {
    let project: TaskProject?
    let groups: [TaskGroup]
    var id: String { project.map { "project:" + $0.id } ?? "unassigned" }
    var title: String { project?.name ?? L10n.text("Unassigned project") }
    private var running = TaskProjectCounts()
    private var unknown = TaskProjectCounts()
    private var latestActivity = Date.distantPast
    var runningCount: Int { running.total }
    var unknownCount: Int { unknown.total }

    init(project: TaskProject?, groups: [TaskGroup]) {
        self.project = project
        self.groups = groups
        for group in groups {
            for row in group.rows {
                guard let task = row.task else { continue }
                latestActivity = max(latestActivity, task.updatedAt, task.startedAt ?? .distantPast)
                switch task.activity {
                case .running: running.add(row)
                case .unknown: unknown.add(row)
                }
            }
        }
    }

    func counts(for activity: TaskActivity) -> TaskProjectCounts {
        activity == .running ? running : unknown
    }

    static func make(groups: [TaskGroup], projectsByThread: [String: TaskProject]) -> [TaskProjectGroup] {
        var buckets: [String: (TaskProject?, [TaskGroup])] = [:]
        for group in groups {
            // The root session owns the whole tree, including archived or missing parents.
            let project = projectsByThread[group.id]
            let key = project.map { "project:" + $0.id } ?? "unassigned"
            if buckets[key] == nil { buckets[key] = (project, []) }
            buckets[key]?.1.append(group)
        }
        return buckets.values.map { TaskProjectGroup(project: $0.0, groups: $0.1) }.sorted {
            if ($0.project == nil) != ($1.project == nil) { return $0.project != nil }
            if $0.latestActivity != $1.latestActivity { return $0.latestActivity > $1.latestActivity }
            return $0.id < $1.id
        }
    }
}
