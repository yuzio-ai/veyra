import Foundation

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
    private static let relevantMarkers = [Data("turn_context".utf8), Data(#"total_token_usage"#.utf8)]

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
        // JSONValue's general integer accessor tolerates fractional numbers;
        // money calculations require actual nonnegative integer counts.
        let countKeys = ["input_tokens", "cached_input_tokens", "output_tokens", "total_tokens", "reasoning_output_tokens"]
        let integers = countKeys.allSatisfy { key in
            guard let value = object[key] else { return true }
            guard let number = value.double else { return false }
            return number >= 0 && number.rounded(.towardZero) == number && value.integer != nil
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

/// Separate from the monitoring tail reader: history is scanned only on disclosure.
actor TaskAPICostReader {
    static let shared = TaskAPICostReader()

    private var history = SessionHistoryCache<URL, TaskAPICostLedger>()
    var lastReadByteCount: Int { history.lastReadByteCount }
    var lastOpenCount: Int { history.lastOpenCount }

    func estimate(url: URL, expected: TokenUsage? = nil, pinned: Bool = false) throws -> TaskAPICostEstimate {
        let ledger = try history.read(url: url, key: url, pinned: pinned, initial: TaskAPICostLedger()) {
            $0.apply($1)
        }
        // The same bytes can be requested for a different UI snapshot.
        return ledger.result(expected: expected)
    }
}
