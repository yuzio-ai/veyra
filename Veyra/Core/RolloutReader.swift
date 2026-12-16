import Foundation

struct TurnBoundary: Equatable, Sendable {
    let turnID: String?
    let isRunning: Bool
    let date: Date?
}

struct RolloutState: Sendable {
    var usage: TokenUsage?
    var usageDate: Date?
    var boundary: TurnBoundary?
    var model: String?
    var display = RolloutDisplay()
    var context = RolloutContext()
    var modifiedAt: Date?
    var originator: String?
}

/// Lifecycle/token data plus explicitly public progress; never reasoning or tool output.
enum RolloutEvent {
    static func apply(_ line: Data, to state: inout RolloutState, newestFirst: Bool = false) {
        guard let event = try? JSONValue.decode(line) else { return }
        apply(event, to: &state, newestFirst: newestFirst)
    }

    static func apply(_ event: JSONValue, to state: inout RolloutState, newestFirst: Bool = false) {
        state.display.apply(event, newestFirst: newestFirst)
        state.context.apply(event, newestFirst: newestFirst)
        let payload = event["payload"]
        if event["type"].string == "turn_context" {
            let model = payload["model"].string
            if !newestFirst || state.model == nil { state.model = model ?? state.model }
            return
        }
        guard event["type"].string == "event_msg" else { return }
        let kind = payload["type"].string
        if kind == "token_count", payload["info"]["total_token_usage"].object != nil {
            if !newestFirst || state.usage == nil {
                state.usage = TokenUsage(json: payload["info"]["total_token_usage"])
                state.usageDate = timestamp(event["timestamp"].string)
            }
        }
        if ["task_started", "task_complete", "task_completed", "turn_aborted", "task_failed", "turn_failed"].contains(kind) {
            if !newestFirst || state.boundary == nil {
                state.boundary = TurnBoundary(turnID: payload["turn_id"].string, isRunning: kind == "task_started",
                                              date: timestamp(event["timestamp"].string))
            }
        }
    }
    static func timestamp(_ value: String?) -> Date? {
        guard let value else { return nil }
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = parser.date(from: value) { return date }
        parser.formatOptions = [.withInternetDateTime]
        return parser.date(from: value)
    }
}

struct RolloutReader {
    private enum HeaderState {
        case notRequested
        case sharedFirstLine
        case independent(JSONLLineBuffer)
        case checked

        mutating func request(didReachStart: Bool, partialBytes: Int, offset: UInt64) {
            guard case .notRequested = self else { return }
            // A partial covering the entire snapshot proves no newline has occurred.
            self = didReachStart && UInt64(partialBytes) == offset
                ? .sharedFirstLine : .independent(JSONLLineBuffer())
        }

        func needsRead(size: UInt64) -> Bool {
            guard case .independent(let buffer) = self else { return false }
            return UInt64(buffer.byteCount) < size
        }
    }

    private struct Cursor {
        var identity: String
        var offset: UInt64
        var modified: Date?
        var scanner: JSONLLineScanner
        var state: RolloutState
        var didReachStart: Bool
        var header: HeaderState
    }
    private var cursors: [String: Cursor] = [:]
    private(set) var lastScannedByteCount = 0
    private(set) var lastReadByteCount = 0
    private(set) var lastOpenCount = 0

    mutating func read(_ url: URL, requireBoundary: Bool = true, readOriginator: Bool = false) throws -> RolloutState {
        // Release Foundation's temporary file buffers between logs, even when
        // one polling task consumes many large records without suspending.
        try autoreleasepool {
            try readSession(url, requireBoundary: requireBoundary, readOriginator: readOriginator)
        }
    }

    private mutating func readSession(_ url: URL, requireBoundary: Bool, readOriginator: Bool) throws -> RolloutState {
        lastScannedByteCount = 0
        lastReadByteCount = 0
        lastOpenCount = 0
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
        let identity = "\(attributes[.systemNumber] ?? 0):\(attributes[.systemFileNumber] ?? 0)"
        let modified = attributes[.modificationDate] as? Date
        let previous: Cursor? = cursors[url.path].flatMap { cursor in
            guard cursor.identity == identity, size >= cursor.offset,
                  !(size == cursor.offset && modified != cursor.modified) else { return nil }
            return cursor
        }
        if var cursor = previous,
           cursor.didReachStart || hasRequiredFields(cursor.state, requireBoundary: requireBoundary) {
            if readOriginator {
                cursor.header.request(didReachStart: cursor.didReachStart,
                                      partialBytes: cursor.scanner.partialByteCount, offset: cursor.offset)
            }
            if size > cursor.offset || (readOriginator && cursor.header.needsRead(size: size)) {
                let file = try FileHandle(forReadingFrom: url)
                lastOpenCount = 1
                defer { try? file.close() }
                try file.seek(toOffset: cursor.offset)
                while cursor.offset < size {
                    let count = try cursor.scanner.readChunk(from: file, remaining: size - cursor.offset) { line in
                        if case .sharedFirstLine = cursor.header {
                            cursor.header = .checked
                            guard let event = try? JSONValue.decode(line) else { return }
                            Self.applyOriginator(event, to: &cursor.state)
                            RolloutEvent.apply(event, to: &cursor.state)
                        } else {
                            RolloutEvent.apply(line, to: &cursor.state)
                        }
                    }
                    cursor.offset += UInt64(count)
                    lastReadByteCount += count
                    lastScannedByteCount += count
                }
                if readOriginator {
                    try readHeader(file, size: size, header: &cursor.header, state: &cursor.state)
                }
            }
            try Task.checkCancellation()
            cursor.modified = modified
            cursor.state.modifiedAt = modified
            cursors[url.path] = cursor
            return cursor.state
        }
        let file = try FileHandle(forReadingFrom: url)
        lastOpenCount = 1
        defer { try? file.close() }
        var state = RolloutState(), partial = JSONLLineBuffer(), fragments = JSONLLineBuffer()
        var position = size
        var collectingPartial = true
        while position > 0 {
            try Task.checkCancellation()
            let start = position > UInt64(JSONLLineScanner.chunkSize) ? position - UInt64(JSONLLineScanner.chunkSize) : 0
            try autoreleasepool {
                try file.seek(toOffset: start)
                let data = try file.read(upToCount: Int(position - start)) ?? Data()
                guard data.count == Int(position - start) else { throw CocoaError(.fileReadCorruptFile) }
                lastReadByteCount += data.count
                let parts = data.split(separator: UInt8(0x0a), omittingEmptySubsequences: false)
                // A newline closes the line to its right in a reverse scan. Keep
                // fragments in scan order and assemble only when its start is known.
                for part in parts.dropFirst().reversed() {
                    try fragments.append(part, backwards: true)
                    fragments.finishBackwardScan()
                    if collectingPartial {
                        partial = fragments
                        fragments = JSONLLineBuffer()
                        collectingPartial = false
                    } else {
                        RolloutEvent.apply(fragments.takeLine(), to: &state, newestFirst: true)
                    }
                }
                if let first = parts.first {
                    try fragments.append(first, backwards: true, wholeFileChunk: first.count == JSONLLineScanner.chunkSize)
                }
                if start == 0 {
                    fragments.finishBackwardScan()
                    if collectingPartial { partial = fragments }
                    else { RolloutEvent.apply(fragments.takeLine(), to: &state, newestFirst: true) }
                }
            }
            position = start
            if hasRequiredFields(state, requireBoundary: requireBoundary) { break }
        }
        var header = HeaderState.notRequested
        if readOriginator {
            header.request(didReachStart: position == 0, partialBytes: partial.byteCount, offset: size)
            try readHeader(file, size: size, header: &header, state: &state)
        }
        try Task.checkCancellation()
        state.modifiedAt = modified
        cursors[url.path] = Cursor(identity: identity, offset: size, modified: modified,
                                   scanner: JSONLLineScanner(buffer: partial),
                                   state: state, didReachStart: position == 0, header: header)
        return state
    }

    private static func applyOriginator(_ event: JSONValue, to state: inout RolloutState) {
        if event["type"].string == "session_meta" {
            state.originator = TaskText.nonempty(event["payload"]["originator"].string)
        }
    }

    /// Tail scans can stop before the first line. Read just that line when needed.
    private mutating func readHeader(_ file: FileHandle, size: UInt64,
                                     header: inout HeaderState, state: inout RolloutState) throws {
        guard case .independent(var buffer) = header, UInt64(buffer.byteCount) < size else { return }
        try file.seek(toOffset: UInt64(buffer.byteCount))
        while UInt64(buffer.byteCount) < size {
            try Task.checkCancellation()
            let complete = try autoreleasepool {
                let count = Int(min(64 * 1024, size - UInt64(buffer.byteCount)))
                guard let data = try file.read(upToCount: count), !data.isEmpty else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                lastReadByteCount += data.count
                if let end = JSONLLineScanner.firstNewline(in: data, from: data.startIndex) {
                    try buffer.append(data[..<end])
                    return true
                }
                try buffer.append(data, remaining: size - UInt64(buffer.byteCount) - UInt64(data.count))
                return false
            }
            if complete {
                if let event = try? JSONValue.decode(buffer.takeLine()) {
                    Self.applyOriginator(event, to: &state)
                }
                header = .checked
                return
            }
        }
        buffer.seal()
        header = .independent(buffer)
    }

    private func hasRequiredFields(_ state: RolloutState, requireBoundary: Bool) -> Bool {
        state.usage != nil && state.model != nil && !state.context.needsEarlierModel
            && (!requireBoundary || state.boundary != nil)
    }

    mutating func keepOnly(paths: Set<String>) { cursors = cursors.filter { paths.contains($0.key) } }
}
