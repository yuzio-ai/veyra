import Foundation

/// Actor-confined. Each disclosure metric has its own cache and can finish independently.
/// State must have value semantics so failed or cancelled reads cannot alter a saved cursor.
struct SessionHistoryCache<Key: Hashable, State> {
    private struct Cursor {
        let identity: RolloutFile.Identity
        var offset: UInt64 = 0
        var modified: Date?
        var scanner = JSONLLineScanner()
        var state: State
        var access: UInt64 = 0
    }

    private var cursors: [Key: Cursor] = [:]
    private var access: UInt64 = 0
    private(set) var lastReadByteCount = 0
    private(set) var lastOpenCount = 0

    mutating func read(url: URL, key: Key, pinned: Bool, initial: @autoclosure () -> State,
                       apply: (inout State, Data) throws -> Void,
                       finish: (inout State) -> Void = { _ in }) throws -> State {
        lastReadByteCount = 0
        lastOpenCount = 0
        try Task.checkCancellation()
        let source = try RolloutFile(url, pinned: pinned)
        let previous = cursors[key].flatMap {
            source.canResume(identity: $0.identity, offset: $0.offset, modified: $0.modified) ? $0 : nil
        }
        var cursor = previous ?? Cursor(identity: source.identity, state: initial())
        // Even an empty new file must pass descriptor validation.
        if previous == nil || source.size > cursor.offset {
            let file = try source.open()
            defer { try? file.close() }
            lastOpenCount = 1
            try file.seek(toOffset: cursor.offset)
            while cursor.offset < source.size {
                let count = try cursor.scanner.readChunk(from: file, remaining: source.size - cursor.offset) {
                    try apply(&cursor.state, $0)
                }
                cursor.offset += UInt64(count)
                lastReadByteCount += count
            }
            if lastReadByteCount > 0 { finish(&cursor.state) }
        }
        try Task.checkCancellation()
        access &+= 1
        cursor.access = access
        cursor.modified = source.modified
        cursors[key] = cursor
        if cursors.count > 32, let oldest = cursors.min(by: { $0.value.access < $1.value.access })?.key {
            cursors.removeValue(forKey: oldest)
        }
        return cursor.state
    }
}
