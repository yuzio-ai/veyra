import XCTest

final class JSONLLineScannerTests: XCTestCase {
    func testNewlineSearchUsesSliceIndicesAndNeverRescansPrefix() throws {
        let slice = (Data(repeating: 65, count: 1025) + Data([10])).dropFirst(2)
        XCTAssertEqual(slice.count, 1024)
        XCTAssertNil(JSONLLineScanner.firstNewline(in: slice, from: slice.startIndex - 1))
        XCTAssertEqual(JSONLLineScanner.firstNewline(in: slice, from: slice.startIndex), slice.endIndex - 1)
        for length in [0, 1, 1023, 4095, 4096, 16384, 262144] {
            let body = Data(repeating: 65, count: length)
            let data = (Data([0, 10, 10]) + body + Data([10, 10])).dropFirst(2)
            let next = data.startIndex + 1
            XCTAssertEqual(JSONLLineScanner.firstNewline(in: data, from: next), next + length)
            XCTAssertNil(JSONLLineScanner.firstNewline(in: data, from: data.endIndex))
            var scanner = JSONLLineScanner()
            var lines = [Data]()
            XCTAssertEqual(try scanner.append(data) { lines.append($0) }, data.count)
            XCTAssertEqual(lines, [Data(), body, Data()])
        }
    }

    func testUnexpectedEOFThrowsCorruptFile() throws {
        let pipe = Pipe()
        try pipe.fileHandleForWriting.close()
        defer { try? pipe.fileHandleForReading.close() }
        var scanner = JSONLLineScanner()
        XCTAssertThrowsError(try scanner.readChunk(from: pipe.fileHandleForReading, remaining: 1) { _ in
            XCTFail("A short read must not publish a line")
        }) { error in
            XCTAssertEqual((error as? CocoaError)?.code, .fileReadCorruptFile)
        }
    }

    func testScansOnlyNewBytesAndPreservesUTF8AcrossChunks() {
        let prefix = Data(repeating: 65, count: 256 * 1024)
        var scanner = JSONLLineScanner(partial: prefix)
        var lines = [Data]()
        for chunk in [prefix, Data("🧪".utf8.prefix(2)), Data(), Data("🧪".utf8.suffix(2))] {
            XCTAssertEqual(try scanner.append(chunk) { lines.append($0) }, chunk.count)
        }
        XCTAssertTrue(lines.isEmpty)
        let suffix = Data("!\n\nnext\nlast".utf8).dropFirst()
        XCTAssertEqual(try scanner.append(suffix) { lines.append($0) }, suffix.count)
        XCTAssertEqual(lines, [prefix + prefix + Data("🧪".utf8), Data(), Data("next".utf8)])
        XCTAssertEqual(scanner.partialByteCount, 4)
        XCTAssertEqual(try scanner.append(Data([10])) { lines.append($0) }, 1)
        XCTAssertEqual(lines.last, Data("last".utf8))
        XCTAssertEqual(scanner.partialByteCount, 0)
    }

    func testThrowDiscardsWorkingCursorAndStopsDelivery() {
        let saved = JSONLLineScanner(partial: Data("prev".utf8))
        var working = saved
        var lines = [Data]()
        XCTAssertThrowsError(try working.append(Data("\nsecond\n".utf8)) { line in
            lines.append(line)
            throw CancellationError()
        })
        XCTAssertEqual(lines, [Data("prev".utf8)])
        var retry = saved
        XCTAssertNoThrow(try retry.append(Data([10])) { XCTAssertEqual($0, Data("prev".utf8)) })
    }

    func testSmallAppendsStayBoundedAndReversePreservesBytes() throws {
        var small = JSONLLineBuffer()
        for _ in 0..<70_000 { try small.append(Data([65])) }
        XCTAssertEqual(small.fragmentCount, 2)
        XCTAssertEqual(small.takeLine(), Data(repeating: 65, count: 70_000))
        XCTAssertEqual(small.byteCount, 0)

        var reversed = JSONLLineBuffer()
        for part in ["😀", "中文", "first"] { try reversed.append(Data(part.utf8), backwards: true) }
        reversed.finishBackwardScan()
        var scanner = JSONLLineScanner(buffer: reversed)
        try scanner.append(Data("end\n".utf8)) { XCTAssertEqual($0, Data("first中文😀end".utf8)) }

        var reversedLarge = JSONLLineBuffer()
        let first = Data(repeating: 65, count: JSONLLineScanner.chunkSize)
        let second = Data(repeating: 66, count: JSONLLineScanner.chunkSize)
        try reversedLarge.append(second, backwards: true, remaining: UInt64(first.count))
        try reversedLarge.append(first, backwards: true, remaining: 0)
        XCTAssertEqual(reversedLarge.reservation, 0)
        reversedLarge.finishBackwardScan()
        XCTAssertEqual(reversedLarge.takeLine(), first + second)
    }

    func testReservationBoundFallbackAndSnapshotIsolation() throws {
        let chunk = Data(repeating: 65, count: JSONLLineScanner.chunkSize)
        let large = Data(repeating: 65, count: 1024 * 1024)
        let remaining = UInt64(JSONLLineBuffer.reservationLimit - large.count)
        for hint in [remaining + 1, UInt64.max, 0] {
            var buffer = JSONLLineBuffer()
            try buffer.append(large, remaining: hint)
            XCTAssertEqual(buffer.reservation, 0)
        }
        var saved = JSONLLineBuffer()
        for index in 1...4 {
            try saved.append(chunk, remaining: UInt64(JSONLLineBuffer.reservationLimit - index * chunk.count))
            if index < 4 { XCTAssertEqual(saved.reservation, 0) }
        }
        XCTAssertEqual(saved.reservation, JSONLLineBuffer.reservationLimit)
        saved.seal()
        XCTAssertEqual(saved.reservation, 0)
        var working = saved
        try working.append(chunk, remaining: 8)
        XCTAssertEqual(working.reservation, 0)
        XCTAssertEqual(working.takeLine(), large + chunk)
        XCTAssertEqual(saved.takeLine(), large)

        var underestimated = JSONLLineBuffer()
        try underestimated.append(chunk, remaining: 1)
        try underestimated.append(chunk)
        XCTAssertEqual(underestimated.reservation, 0)
        XCTAssertEqual(underestimated.takeLine(), chunk + chunk)
    }

    func testShortLineInLargeSnapshotDoesNotReserveTheRestOfTheFile() throws {
        let chunk = Data(repeating: 65, count: JSONLLineScanner.chunkSize)
        let suffix = Data(repeating: 66, count: 44 * 1024)
        let limit = 1024 * 1024
        for size in [limit, limit + 1, 16 * limit] {
            var buffer = JSONLLineBuffer()
            try buffer.append(chunk, remaining: UInt64(size - chunk.count))
            XCTAssertEqual(buffer.reservation, size == limit ? limit : 0)
            try buffer.append(suffix)
            XCTAssertEqual(buffer.takeLine(), chunk + suffix)
        }
    }

    func testSameBytesAcrossReadBoundariesAndCancelledDelivery() throws {
        let chunk = JSONLLineScanner.chunkSize
        let body = Data(repeating: 65, count: chunk * 3 + 11) + Data("中😀".utf8)
        let bytes = Data([10]) + body + Data("\nnext\n\n".utf8)
        for width in [4095, chunk - 1, chunk, chunk + 1] {
            var scanner = JSONLLineScanner()
            var lines: [Data] = []
            for offset in stride(from: 0, to: bytes.count, by: width) {
                let end = min(offset + width, bytes.count)
                let count = try scanner.append(bytes[offset..<end], remainingByteCount: UInt64(bytes.count - end)) {
                    lines.append($0)
                }
                XCTAssertEqual(count, end - offset)
            }
            XCTAssertEqual(lines, [Data(), body, Data("next".utf8), Data()])
            XCTAssertEqual(scanner.partialByteCount, 0)
        }

        var saved = JSONLLineScanner()
        try saved.append(body.prefix(chunk), remainingByteCount: UInt64(body.count - chunk)) { _ in XCTFail() }
        try saved.append(body.dropFirst(chunk), remainingByteCount: 0) { _ in XCTFail() }
        var copy = saved
        XCTAssertThrowsError(try copy.append(Data("!\n".utf8)) { _ in throw CancellationError() })
        try saved.append(Data([10])) { XCTAssertEqual($0, body) }
    }
}
