import Foundation
import SQLite3

/// Opens existing databases read-only; never creates files or performs migrations.
final class SQLiteReader {
    private var db: OpaquePointer?
    private var columnCache: [String: Set<String>] = [:]
    private var columnSchemaVersion: Int64?
    init(url: URL) throws {
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK else {
            if let db { sqlite3_close(db) }
            db = nil
            throw MonitorFailure(L10n.text("Unable to read the Codex database. Check the data directory and file permissions."))
        }
        sqlite3_busy_timeout(db, 250)
    }
    deinit { sqlite3_close(db) }

    func rows(_ sql: String) throws -> [[String: String]] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw MonitorFailure(L10n.text("Unsupported Codex database schema. Update Veyra or check the data directory."))
        }
        defer { sqlite3_finalize(statement) }
        var rows: [[String: String]] = []
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { return rows }
            guard status == SQLITE_ROW else { throw MonitorFailure(L10n.text("The Codex database is busy. Retrying automatically shortly.")) }
            var row: [String: String] = [:]
            for column in 0..<sqlite3_column_count(statement) {
                guard sqlite3_column_type(statement, column) != SQLITE_NULL,
                      let name = sqlite3_column_name(statement, column), let value = sqlite3_column_text(statement, column) else { continue }
                row[String(cString: name)] = String(cString: value)
            }
            rows.append(row)
        }
    }
    func columns(in table: String) throws -> Set<String> {
        let schema = try version("schema_version")
        if schema != columnSchemaVersion { columnCache = [:]; columnSchemaVersion = schema }
        if let cached = columnCache[table] { return cached }
        let columns = Set(try rows("PRAGMA table_info(\(table))").compactMap { $0["name"] })
        columnCache[table] = columns
        return columns
    }
    func version(_ name: String) throws -> Int64 {
        guard ["data_version", "schema_version"].contains(name),
              let raw = try rows("PRAGMA \(name)").first?[name], let value = Int64(raw) else {
            throw MonitorFailure(L10n.text("Unable to check for Codex database updates."))
        }
        return value
    }

    /// One listing per directory per refresh. Root matches take precedence independently.
    static func databases(in home: URL, requireReadableHome: Bool = true) throws -> (state: URL, history: URL?) {
        let files = FileManager.default
        let root: [URL]
        do {
            root = try files.contentsOfDirectory(at: home, includingPropertiesForKeys: nil)
        } catch where !requireReadableHome {
            // Project resolution can still use a readable sqlite subdirectory.
            root = []
        } catch let error as CocoaError where [.fileNoSuchFile, .fileReadNoSuchFile].contains(error.code) {
            throw LocalTaskReadFailure.homeMissing
        }
        var state = latest("state", in: root)
        var history = latest("thread_history", in: root)
        if state == nil || history == nil {
            let folder = home.appendingPathComponent("sqlite")
            if files.fileExists(atPath: folder.path) {
                do {
                    let fallback = try files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                    state = state ?? latest("state", in: fallback)
                    history = history ?? latest("thread_history", in: fallback)
                } catch where state != nil {
                    // An unrelated fallback cannot block a valid root task database.
                }
            }
        }
        guard let state else { throw LocalTaskReadFailure.databaseMissing }
        return (state, history)
    }

    private static func latest(_ prefix: String, in urls: [URL]) -> URL? {
        let stem = prefix + "_"
        return urls.compactMap { url -> (Int, URL)? in
            let name = url.lastPathComponent
            guard name.hasPrefix(stem), name.hasSuffix(".sqlite"),
                  let version = Int(name.dropFirst(stem.count).dropLast(".sqlite".count)) else { return nil }
            return (version, url)
        }.max(by: { $0.0 < $1.0 })?.1
    }
}

/// Actor-confined connection and result cache. Versions never cross connection lifetimes.
final class SQLiteReadCache<Value> {
    private var identity: String?
    private var reader: SQLiteReader?
    private var dataVersion: Int64?
    private var schemaVersion: Int64?
    private var value: Value?

    func load(url: URL, query: (SQLiteReader) throws -> Value) throws -> (value: Value, queried: Bool) {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let stamp = "\(url.path):\(attrs[.systemNumber] ?? 0):\(attrs[.systemFileNumber] ?? 0)"
        if identity != stamp { reset(); identity = stamp }
        if reader == nil { reader = try SQLiteReader(url: url) }
        guard let reader else { throw MonitorFailure(L10n.text("Unable to read the Codex database.")) }
        let currentData = try reader.version("data_version")
        let currentSchema = try reader.version("schema_version")
        if dataVersion == currentData, schemaVersion == currentSchema, let value { return (value, false) }
        // Stamp BEFORE SELECT: a concurrent commit must invalidate the next read.
        let next = try query(reader)
        value = next; dataVersion = currentData; schemaVersion = currentSchema
        return (next, true)
    }
    func reset() {
        reader = nil; value = nil; identity = nil; dataVersion = nil; schemaVersion = nil
    }
}
