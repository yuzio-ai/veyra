import Darwin
import Foundation

/// Large fragments are immutable across cursor copies. A contiguous reservation
/// is used only during one read, never grown beyond the file snapshot's bound.
struct JSONLLineBuffer: Sendable {
    private static let largeLineThreshold = 1024 * 1024
    static let reservationLimit = 17 * 1024 * 1024
    private(set) var reservation = 0
    private var canReserve = true
    private var pieces: [Data] = []
    private var tail = Data()
    private(set) var byteCount = 0
    var fragmentCount: Int { pieces.count + (tail.isEmpty ? 0 : 1) }

    init(partial: Data = Data()) {
        if !partial.isEmpty {
            pieces = [partial.withUnsafeBytes { Data($0) }]
            byteCount = partial.count
            canReserve = false
        }
    }

    mutating func append(_ bytes: Data, backwards: Bool = false, remaining: UInt64? = nil,
                         wholeFileChunk: Bool = false) throws {
        guard !bytes.isEmpty else { return }
        guard bytes.count <= Int.max - byteCount else { throw CocoaError(.fileReadTooLarge) }
        let total = byteCount + bytes.count
        if reservation > 0 {
            if total <= reservation {
                tail.append(bytes)
                byteCount = total
                return
            }
            // A hint can never limit the length of a valid record.
            seal()
        }
        // The hint includes later records. Delay multi-megabyte reservations
        // until this line alone fills a MiB. Smaller records stay segmented
        // unless the rest of the snapshot also fits in that budget.
        let limit = total < Self.largeLineThreshold ? Self.largeLineThreshold : Self.reservationLimit
        if !backwards, canReserve, let remaining, remaining > 0, total >= JSONLLineScanner.chunkSize,
           total < limit, remaining <= UInt64(limit - total) {
            let capacity = total + Int(remaining)
            var line = Data(capacity: capacity)
            for piece in pieces { line.append(piece) }
            line.append(tail)
            line.append(bytes)
            pieces = []
            tail = line
            reservation = capacity
            byteCount = total
            return
        }
        byteCount = total
        if !tail.isEmpty && (bytes.count >= 4096 || bytes.count > 64 * 1024 - tail.count) {
            pieces.append(tail)
            tail = Data()
        }
        // Reverse scans must keep fragments separate until their order is known.
        if backwards || bytes.count >= 4096 {
            pieces.append(wholeFileChunk ? bytes : bytes.withUnsafeBytes { Data($0) })
        } else {
            tail.append(bytes)
        }
    }

    /// Freeze large storage before a cursor is shared with the next poll.
    mutating func seal() {
        guard byteCount > 0 else { return }
        canReserve = false
        if reservation > 0 {
            if byteCount < reservation / 4 && reservation - byteCount > 1024 * 1024 {
                pieces.append(tail.withUnsafeBytes { Data($0) })
            } else {
                pieces.append(tail)
            }
            tail = Data()
            reservation = 0
        }
    }

    /// Reverse fragment order, never the bytes within a fragment.
    mutating func finishBackwardScan() {
        pieces.reverse()
    }

    mutating func takeLine() -> Data {
        defer { self = JSONLLineBuffer() }
        if pieces.isEmpty { return tail }
        if pieces.count == 1 && tail.isEmpty { return pieces[0] }
        var line = Data()
        line.reserveCapacity(byteCount)
        for piece in pieces { line.append(piece) }
        line.append(tail)
        return line
    }
}

/// Splits appended bytes only. The initial partial line (e.g. from a reverse scan)
/// has already been searched. Callers commit the cursor only after a successful read.
struct JSONLLineScanner: Sendable {
    static let chunkSize = 256 * 1024
    private static let searchThreshold = 1024
    private var buffer: JSONLLineBuffer
    var partialByteCount: Int { buffer.byteCount }

    init(partial: Data = Data()) {
        buffer = JSONLLineBuffer(partial: partial)
    }

    init(buffer: JSONLLineBuffer) {
        self.buffer = buffer
        self.buffer.seal()
    }

    static func firstNewline(in data: Data, from start: Data.Index) -> Data.Index? {
        guard start >= data.startIndex && start < data.endIndex else { return nil }
        let count = data.endIndex - start
        if count < searchThreshold { return data[start...].firstIndex(of: 0x0a) }
        return data.withUnsafeBytes { raw -> Int? in
            guard let base = raw.baseAddress else { return nil }
            let first = base.advanced(by: start - data.startIndex)
            guard let match = memchr(first, 0x0a, count) else { return nil }
            return start + first.distance(to: UnsafeRawPointer(match))
        }
    }

    /// Every byte read is scanned exactly once. The caller owns the file and offset.
    mutating func readChunk(from file: FileHandle, remaining: UInt64,
                            onLine: (Data) throws -> Void) throws -> Int {
        try Task.checkCancellation()
        return try autoreleasepool {
            let count = Int(min(UInt64(Self.chunkSize), remaining))
            guard let data = try file.read(upToCount: count), !data.isEmpty else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return try append(data, remainingByteCount: remaining - UInt64(data.count), fileChunk: true, onLine: onLine)
        }
    }

    @discardableResult
    mutating func append(_ data: Data, remainingByteCount: UInt64? = nil, fileChunk: Bool = false,
                         onLine: (Data) throws -> Void) throws -> Int {
        var start = data.startIndex
        while start < data.endIndex {
            guard let newline = Self.firstNewline(in: data, from: start) else {
                try buffer.append(data[start...], remaining: remainingByteCount,
                                  wholeFileChunk: fileChunk && start == data.startIndex && data.count == Self.chunkSize)
                if remainingByteCount == 0 { buffer.seal() }
                break
            }
            if buffer.byteCount == 0 {
                try onLine(Data(data[start..<newline]))
            } else {
                try buffer.append(data[start..<newline])
                try onLine(buffer.takeLine())
            }
            start = data.index(after: newline)
        }
        return data.count
    }
}
