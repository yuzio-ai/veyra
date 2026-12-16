import Foundation

struct TaskSessionStatistics: Equatable, Sendable {
    var toolMilliseconds: Double?
    var meanTTFTMilliseconds: Double?
    var ttftSampleCount: Int64 = 0
    var historyUnreadable = false
}

/// Stores only identifiers and timing. Tool intervals are unioned across the session;
/// nested wrappers and parallel calls therefore cannot count the same wait twice.
struct TaskSessionLedger: Sendable {
    private struct ItemKey: Hashable, Sendable {
        let turn: String
        let item: String
    }
    private struct Interval: Sendable {
        let start: Int64
        let end: Int64
    }
    private enum TurnOwner: Equatable, Sendable {
        case confirmed(String), conflicted
    }
    let threadID: String
    private var tools: [ItemKey: Interval] = [:]
    private var owners: [String: TurnOwner] = [:]
    private var ttft: [String: Int64] = [:]
    private var unreadable = false
    private static let eventKinds: Set<String> = ["item_started", "item_completed", "task_complete", "task_completed",
                                                "turn_complete", "turn_aborted", "task_failed", "turn_failed"]
    private static let markers = eventKinds.map { Data($0.utf8) }
    private static let toolTypes: Set<String> = [
        "CommandExecution", "McpToolCall", "DynamicToolCall", "FileChange", "CollabAgentToolCall",
        "WebSearch", "ImageView", "ImageGeneration", "Extension"
    ]

    mutating func apply(_ line: Data) {
        guard Self.markers.contains(where: { line.range(of: $0) != nil }) else { return }
        guard let event = try? JSONValue.decode(line) else { unreadable = true; return }
        guard event["type"].string == "event_msg" else { return }
        let payload = event["payload"]
        guard let turn = TaskText.nonempty(payload["turn_id"].string) else { return }
        guard let kind = payload["type"].string, Self.eventKinds.contains(kind) else { return }
        let recordedThread = TaskText.nonempty(payload["thread_id"].string)
        if let recordedThread {
            let owner = TurnOwner.confirmed(recordedThread)
            if let previous = owners[turn], previous != owner { owners[turn] = .conflicted }
            else { owners[turn] = owner }
        }
        if ["task_complete", "task_completed", "turn_complete"].contains(kind) {
            // Keep the latest terminal result even before ownership is known. A fork
            // can copy completions without thread_id, so membership is checked in result().
            ttft[turn] = payload["error"] == .null ? RecordedCount.value(payload["time_to_first_token_ms"]) : nil
        } else if ["turn_aborted", "task_failed", "turn_failed"].contains(kind) {
            ttft.removeValue(forKey: turn)
        } else if kind == "item_completed" {
            guard recordedThread == nil || recordedThread == threadID else { return }
            let item = payload["item"]
            guard let type = item["type"].string, Self.toolTypes.contains(type),
                  let id = TaskText.nonempty(item["id"].string) else { return }
            let key = ItemKey(turn: turn, item: id)
            tools.removeValue(forKey: key)
            guard item["status"].string != "in_progress", item["status"].string != "inProgress",
                  let start = RecordedCount.value(payload["started_at_ms"]), start > 0,
                  let end = RecordedCount.value(payload["completed_at_ms"]), end >= start else { return }
            tools[key] = Interval(start: start, end: end)
        }
    }

    func result() -> TaskSessionStatistics {
        let intervals = tools.values.sorted { $0.start < $1.start }
        var merged: Interval?
        var milliseconds = 0.0
        for interval in intervals {
            if let current = merged {
                if interval.start <= current.end {
                    merged = Interval(start: current.start, end: max(current.end, interval.end))
                } else {
                    milliseconds += Double(current.end - current.start)
                    merged = interval
                }
            } else { merged = interval }
        }
        if let merged { milliseconds += Double(merged.end - merged.start) }
        let samples = ttft.filter { owners[$0.key] == .confirmed(threadID) }.values
        return TaskSessionStatistics(toolMilliseconds: intervals.isEmpty ? nil : milliseconds,
            meanTTFTMilliseconds: samples.isEmpty ? nil : samples.reduce(0.0) { $0 + Double($1) } / Double(samples.count),
            ttftSampleCount: Int64(samples.count), historyUnreadable: unreadable)
    }
}

/// Independent from the polling tail reader. Called only from an expanded disclosure.
actor TaskSessionStatisticsReader {
    static let shared = TaskSessionStatisticsReader()

    private struct Key: Hashable { let url: URL; let threadID: String }
    private struct State {
        var ledger: TaskSessionLedger
        var statistics = TaskSessionStatistics()
    }
    private var history = SessionHistoryCache<Key, State>()
    var lastReadByteCount: Int { history.lastReadByteCount }
    var lastOpenCount: Int { history.lastOpenCount }

    func read(url: URL, threadID: String, pinned: Bool = false) throws -> TaskSessionStatistics {
        let key = Key(url: url, threadID: threadID)
        return try history.read(url: url, key: key, pinned: pinned,
                                initial: State(ledger: TaskSessionLedger(threadID: threadID))) { state, line in
            try Task.checkCancellation()
            state.ledger.apply(line)
        } finish: { state in
            state.statistics = state.ledger.result()
        }.statistics
    }
}

enum TaskSessionText {
    static func basedOn(_ turns: Int64) -> String { L10n.text("Based on \(turns) turns") }

    static func duration(_ milliseconds: Double?) -> String {
        guard let milliseconds, milliseconds.isFinite, milliseconds >= 0 else { return "—" }
        if milliseconds < 60_000 {
            let seconds = (milliseconds / 1_000).formatted(.number
                .locale(L10n.languageOverride.map(Locale.init(identifier:)) ?? .current).precision(.fractionLength(1)))
            return L10n.text("\(seconds) seconds")
        }
        return DisplayFormat.duration(since: Date(timeIntervalSince1970: 0),
                                      now: Date(timeIntervalSince1970: milliseconds / 1_000))
    }
}
