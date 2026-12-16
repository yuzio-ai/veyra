import Darwin
import Foundation

/// Use one physical file for the metadata, cursor and read. A published
/// detail URL is already resolved and must not follow a subsequently added link.
struct RolloutFile {
    struct Identity: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
        }
    }

    let url: URL
    let size: UInt64
    let identity: Identity
    let modified: Date?

    private static func withPath<T>(_ url: URL, _ body: (UnsafePointer<CChar>) throws -> T) throws -> T {
        try url.withUnsafeFileSystemRepresentation { path in
            guard let path else { throw CocoaError(.fileReadInvalidFileName) }
            return try body(path)
        }
    }

    private static func readError() -> CocoaError {
        CocoaError(errno == ENOENT ? .fileReadNoSuchFile : .fileReadNoPermission)
    }

    static func physicalURL(_ url: URL) throws -> URL {
        try withPath(url) { requested in
            guard let path = realpath(requested, nil) else { throw readError() }
            defer { free(path) }
            return URL(fileURLWithFileSystemRepresentation: path, isDirectory: false, relativeTo: nil)
        }
    }

    struct Scope {
        private let root: String
        private let spellings: Set<String>

        init(home: URL) throws {
            root = try RolloutFile.physicalURL(home).path
            spellings = [home.path, root, home.resolvingSymlinksInPath().path]
        }

        func allows(_ requested: URL, target: URL) -> Bool {
            let prefix = root == "/" ? "/" : root + "/"
            guard target.path.hasPrefix(prefix), target.pathExtension == "jsonl" else { return false }
            let relative = target.path.dropFirst(prefix.count)
            if relative.hasPrefix("sessions/") || relative.hasPrefix("archived_sessions/") { return true }
            // Legacy files are directly in the home, never in a nested backup
            // or another home's session tree. Do not follow links to them.
            guard !relative.contains("/") else { return false }
            return spellings.contains { requested.path == ($0 == "/" ? "/" : $0 + "/") + relative }
        }

        func hasCompressedReplacement(for requested: URL, readError: Error) -> Bool {
            let error = readError as NSError
            guard error.domain == NSCocoaErrorDomain,
                  error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError,
                  requested.pathExtension == "jsonl",
                  let parent = try? RolloutFile.physicalURL(requested.deletingLastPathComponent()) else { return false }
            let name = requested.lastPathComponent
            guard allows(requested, target: parent.appendingPathComponent(name, isDirectory: false)) else { return false }
            // Pin the checked directory. Neither a dangling source link nor a
            // linked archive is evidence of a successfully compressed session.
            guard let directory = try? RolloutFile.withPath(parent, {
                Darwin.open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
            }), directory >= 0 else { return false }
            defer { Darwin.close(directory) }
            var info = stat()
            guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == -1, errno == ENOENT else { return false }
            return fstatat(directory, name + ".zst", &info, AT_SYMLINK_NOFOLLOW) == 0
                && (info.st_mode & S_IFMT) == S_IFREG
        }
    }

    init(_ requested: URL, scope: Scope? = nil, pinned: Bool = false) throws {
        url = try Self.physicalURL(requested)
        if pinned && requested.path != url.path {
            // macOS temporary directories may use the system /private aliases.
            guard (requested.path.hasPrefix("/var/") || requested.path.hasPrefix("/tmp/")),
                  url.path == "/private" + requested.path else { throw CocoaError(.fileReadNoPermission) }
        }
        if let scope, !scope.allows(requested, target: url) { throw CocoaError(.fileReadNoPermission) }
        var info = stat()
        try Self.withPath(url) { path in
            guard Darwin.lstat(path, &info) == 0 else { throw Self.readError() }
        }
        guard (info.st_mode & S_IFMT) == S_IFREG, info.st_size >= 0 else {
            throw CocoaError(.fileReadNoPermission)
        }
        size = UInt64(info.st_size)
        identity = Identity(info)
        modified = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9)
    }

    func canResume(identity: Identity, offset: UInt64, modified: Date?) -> Bool {
        self.identity == identity && (size > offset || (size == offset && self.modified == modified))
    }

    func open() throws -> FileHandle {
        let descriptor = try Self.withPath(url) { path in
            let fd = Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
            guard fd >= 0 else { throw Self.readError() }
            return fd
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              Identity(info) == identity else {
            try? handle.close()
            throw CocoaError(.fileReadUnknown)
        }
        return handle
    }
}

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
    var detailURL: URL?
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
        let identity: RolloutFile.Identity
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

    mutating func read(_ url: URL, requireBoundary: Bool = true, readOriginator: Bool = false,
                       scope: RolloutFile.Scope? = nil) throws -> RolloutState {
        // Release Foundation's temporary file buffers between logs, even when
        // one polling task consumes many large records without suspending.
        try autoreleasepool {
            try readSession(url, requireBoundary: requireBoundary, readOriginator: readOriginator, scope: scope)
        }
    }

    private mutating func readSession(_ url: URL, requireBoundary: Bool, readOriginator: Bool,
                                      scope: RolloutFile.Scope?) throws -> RolloutState {
        lastScannedByteCount = 0
        lastReadByteCount = 0
        lastOpenCount = 0
        let source = try RolloutFile(url, scope: scope)
        let size = source.size, identity = source.identity, modified = source.modified
        let previous: Cursor? = cursors[url.path].flatMap { cursor in
            source.canResume(identity: cursor.identity, offset: cursor.offset, modified: cursor.modified) ? cursor : nil
        }
        if var cursor = previous,
           cursor.didReachStart || hasRequiredFields(cursor.state, requireBoundary: requireBoundary) {
            if readOriginator {
                cursor.header.request(didReachStart: cursor.didReachStart,
                                      partialBytes: cursor.scanner.partialByteCount, offset: cursor.offset)
            }
            if size > cursor.offset || (readOriginator && cursor.header.needsRead(size: size)) {
                let file = try source.open()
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
            cursor.state.detailURL = source.url
            cursor.state.modifiedAt = modified
            cursors[url.path] = cursor
            return cursor.state
        }
        let file = try source.open()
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
        state.detailURL = source.url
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
