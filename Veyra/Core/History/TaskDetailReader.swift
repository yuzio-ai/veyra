import Foundation

struct TaskHistoryDetails: Equatable, Sendable {
    var cost: TaskAPICostEstimate
    var statistics: TaskSessionStatistics
}

/// Keeps only model identifiers and numeric usage. No messages, tools, or reasoning are retained.
struct TaskAPICostLedger: Sendable {
    private(set) var estimate = TaskAPICostEstimate()
    private(set) var latestUsage: TokenUsage?
    private var model: String?
    private var baseline: TaskCostTokens?
    private var sawUsage = false

    /// A rollout is mostly message and tool payloads, and JSON-decoding every
    /// one of them would dominate the first disclosure of a long session. Only
    /// these two record kinds can change the estimate; everything else is
    /// skipped before parsing, not after.
    private static let relevantMarkers = [Data("turn_context".utf8), Data("total_token_usage".utf8)]
    private static let countKeys = ["input_tokens", "cached_input_tokens", "output_tokens", "total_tokens", "reasoning_output_tokens"]

    mutating func apply(_ line: Data) {
        guard !line.isEmpty else { return }
        guard Self.relevantMarkers.contains(where: { line.range(of: $0) != nil }) else { return }
        guard let event = try? JSONValue.decode(line) else {
            estimate.note(.historyUnreadable)
            model = nil; baseline = nil; sawUsage = true
            return
        }
        let payload = event["payload"]
        if event["type"].string == "turn_context" {
            model = TaskText.nonempty(payload["model"].string)
            return
        }
        guard event["type"].string == "event_msg", payload["type"].string == "token_count",
              let object = payload["info"]["total_token_usage"].object else { return }
        let usage = TokenUsage(json: .object(object))
        latestUsage = usage
        let integers = Self.countKeys.allSatisfy { key in
            object[key].map { RecordedCount.value($0) != nil } ?? true
        }
        guard integers, let current = TaskCostTokens(usage: usage) else {
            estimate.note(.invalidUsage); baseline = nil; sawUsage = true
            return
        }
        defer { baseline = current; sawUsage = true }
        let previous = baseline ?? (sawUsage ? nil : .zero)
        guard let previous else { estimate.note(.invalidUsage); return }
        // A genuine counter reset starts a new unknown baseline. Discard the old
        // estimate so it cannot exceed the currently displayed cumulative usage.
        if current.input < previous.input || current.output < previous.output || current.cached < previous.cached {
            estimate = TaskAPICostEstimate(issues: [.counterReset])
            return
        }
        guard let delta = current.difference(from: previous) else { estimate.note(.invalidUsage); return }
        if delta == .zero && sawUsage { return }
        estimate.add(delta, model: model)
    }

    func result(expected: TokenUsage?) -> TaskAPICostEstimate {
        if let expected, let latestUsage,
           expected.input != latestUsage.input || expected.cachedInput != latestUsage.cachedInput
            || expected.output != latestUsage.output || expected.total != latestUsage.total {
            return TaskAPICostEstimate(issues: [.outOfDate])
        }
        var result = estimate
        if !sawUsage { result.note(.missingUsage) }
        return result
    }
}

/// Separate from the monitoring tail reader: history is scanned once on disclosure.
actor TaskDetailReader {
    static let shared = TaskDetailReader()

    private struct Key: Hashable {
        let url: URL
        let threadID: String
    }

    private struct Cursor {
        let identity: RolloutFile.Identity
        var offset: UInt64 = 0
        var modified: Date?
        var scanner = JSONLLineScanner()
        var cost = TaskAPICostLedger()
        var session: TaskSessionLedger
        var statistics = TaskSessionStatistics()
        var access: UInt64 = 0
    }

    private var cursors: [Key: Cursor] = [:]
    private var access: UInt64 = 0
    private(set) var lastReadByteCount = 0
    private(set) var lastOpenCount = 0

    func read(url: URL, threadID: String = "", expectedTokens: TokenUsage? = nil,
              pinned: Bool = false) throws -> TaskHistoryDetails {
        lastReadByteCount = 0
        lastOpenCount = 0
        try Task.checkCancellation()
        let source = try RolloutFile(url, pinned: pinned)
        let key = Key(url: url, threadID: threadID)
        let previous = cursors[key].flatMap {
            source.canResume(identity: $0.identity, offset: $0.offset, modified: $0.modified) ? $0 : nil
        }
        var cursor = previous ?? Cursor(identity: source.identity, session: TaskSessionLedger(threadID: threadID))
        // Even an empty new file must pass descriptor validation.
        if previous == nil || source.size > cursor.offset {
            let file = try source.open()
            defer { try? file.close() }
            lastOpenCount = 1
            try file.seek(toOffset: cursor.offset)
            while cursor.offset < source.size {
                let count = try cursor.scanner.readChunk(from: file, remaining: source.size - cursor.offset) { line in
                    try Task.checkCancellation()
                    cursor.cost.apply(line)
                    cursor.session.apply(line)
                }
                cursor.offset += UInt64(count)
                lastReadByteCount += count
            }
            if lastReadByteCount > 0 { cursor.statistics = cursor.session.result() }
        }
        try Task.checkCancellation()
        access &+= 1
        cursor.access = access
        cursor.modified = source.modified
        cursors[key] = cursor
        if cursors.count > 32, let oldest = cursors.min(by: { $0.value.access < $1.value.access })?.key {
            cursors.removeValue(forKey: oldest)
        }
        return TaskHistoryDetails(cost: cursor.cost.result(expected: expectedTokens),
                                  statistics: cursor.statistics)
    }
}
