import Foundation

/// The Desktop settings database is the only source of project membership.
actor TaskProjectContextReader {
    private struct Project: Decodable {
        let id: String
        let name: String
        let rootPaths: [String]

        private enum CodingKeys: String, CodingKey { case id, name, rootPaths }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            id = try fields.decode(String.self, forKey: .id)
            name = try fields.decode(String.self, forKey: .name)
            // A malformed tooltip path must not invalidate project membership.
            let paths = try? fields.decode([Record<String>].self, forKey: .rootPaths)
            rootPaths = paths?.compactMap { TaskText.nonempty($0.value) } ?? []
        }
    }

    private struct Assignment: Decodable {
        let projectKind: String
        let projectId: String
    }

    // Ignore a malformed item without losing unrelated, valid memberships.
    private struct Record<Value: Decodable>: Decodable {
        let value: Value?
        init(from decoder: Decoder) { value = try? Value(from: decoder) }
    }

    private let cache = SQLiteReadCache<[String: TaskProject]>()

    func read(home: URL, tasks: [TaskSnapshot], ancestors: [TaskReference]) -> [String: TaskProject] {
        guard !tasks.isEmpty else { cache.reset(); return [:] }
        let url = home.appendingPathComponent(".codex-global-state.sqlite")
        let context: [String: TaskProject]
        do {
            context = try cache.load(url: url, query: Self.readContext).value
        } catch {
            cache.reset()
            return [:]
        }

        // Only expose the current families to the UI. A missing parent can still
        // have a Desktop assignment under the ID used by its placeholder row.
        var result: [String: TaskProject] = [:]
        func include(_ id: String) {
            if let project = context[id] { result[id] = project }
        }
        for task in tasks {
            include(task.id)
            if let parent = task.parentID { include(parent) }
        }
        for ancestor in ancestors {
            include(ancestor.id)
            if let parent = ancestor.parentID { include(parent) }
        }
        return result
    }

    private static func readContext(_ db: SQLiteReader) throws -> [String: TaskProject] {
        // One SELECT keeps the catalog, assignments and opt-outs in the same snapshot.
        let rows = try db.rows("""
            SELECT key, value FROM settings WHERE scope = 'global'
            AND key IN ('local-projects', 'thread-project-assignments', 'projectless-thread-ids')
            """)
        var settings: [String: String] = [:]
        for row in rows {
            guard let key = row["key"], let value = row["value"], settings[key] == nil else { return [:] }
            settings[key] = value
        }
        guard let catalog = settings["local-projects"], let mappings = settings["thread-project-assignments"] else {
            return [:]
        }
        let decoder = JSONDecoder()
        let projectless = try settings["projectless-thread-ids"].map {
            try decoder.decode(Set<String>.self, from: Data($0.utf8))
        } ?? []
        var projects: [String: TaskProject] = [:]
        for (id, record) in try decoder.decode([String: Record<Project>].self, from: Data(catalog.utf8)) {
            guard let project = record.value, project.id == id, TaskText.nonempty(id) != nil,
                  let name = TaskText.nonempty(project.name) else { continue }
            projects[id] = TaskProject(id: id, name: name, roots: project.rootPaths)
        }
        var result: [String: TaskProject] = [:]
        for (thread, record) in try decoder.decode([String: Record<Assignment>].self, from: Data(mappings.utf8)) {
            guard !projectless.contains(thread), let assignment = record.value,
                  assignment.projectKind == "local", let project = projects[assignment.projectId] else { continue }
            result[thread] = project
        }
        return result
    }
}
