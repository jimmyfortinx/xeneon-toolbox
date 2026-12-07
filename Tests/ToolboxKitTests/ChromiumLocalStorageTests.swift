import XCTest
@testable import ToolboxKit

final class ChromiumLocalStorageTests: XCTestCase {
    private typealias LS = ChromiumLocalStorage

    func testSnappyLiteralAndCopies() {
        // "abc" literal, then a 2-byte-offset copy of 9 bytes at offset 3.
        XCTAssertEqual(LS.snappyDecompress([0x0C, 0x08, 0x61, 0x62, 0x63, 0x22, 0x03, 0x00]), Array("abcabcabcabc".utf8))
        // "abc" literal, then a 1-byte-offset copy of 5 bytes at offset 3.
        XCTAssertEqual(LS.snappyDecompress([0x08, 0x08, 0x61, 0x62, 0x63, 0x05, 0x03]), Array("abcabcab".utf8))
    }

    func testSnappyRejectsBadInput() {
        XCTAssertNil(LS.snappyDecompress([0x05, 0x08, 0x61]))          // literal runs past the end
        XCTAssertNil(LS.snappyDecompress([0x04, 0x05, 0x03]))          // copy before any output
        XCTAssertNil(LS.snappyDecompress([0x09, 0x08, 0x61, 0x62, 0x63])) // wrong length
    }

    func testValueEncodings() {
        XCTAssertEqual(LS.decodeValue([1] + Array("caf".utf8) + [0xE9]), "café")
        XCTAssertEqual(LS.decodeValue([0, 0x68, 0, 0x69, 0]), "hi")
        XCTAssertNil(LS.decodeValue([]))
    }

    func testReadsTheNewestWriteAcrossTablesAndLog() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let table = Self.table([
            (Self.key("filter"), 10, 1, Self.latin1("old")),
            (Self.key("gone"), 11, 1, Self.latin1("still here?")),
            (Self.key("kept"), 12, 1, Self.latin1("table value")),
            (Array("_https://other.app".utf8) + [0, 1] + Array("filter".utf8), 13, 1, Self.latin1("other origin")),
        ])
        try Data(table).write(to: dir.appendingPathComponent("000010.ldb"))
        let log = Self.log(seq: 20, [(1, Self.key("filter"), Self.utf16("new")), (0, Self.key("gone"), [])])
        try Data(log).write(to: dir.appendingPathComponent("000011.log"))

        let values = LS.read(directory: dir, origin: "https://linear.app")
        XCTAssertEqual(values, ["filter": "new", "kept": "table value"])
    }

    func testTableWithSnappyBlocks() throws {
        let block = Self.block([(Self.key("a") + Self.tag(5, 1), Self.latin1("x"))])
        // A snappy stream that is one literal of the whole block.
        let compressed = [UInt8(block.count)] + [UInt8((block.count - 1) << 2)] + block
        let entries = try XCTUnwrap(LS.tableEntries(Self.table(dataBlock: compressed, compression: 1)))
        XCTAssertEqual(entries.map(\.seq), [5])
        XCTAssertEqual(entries.first?.value, Self.latin1("x"))
    }

    func testRejectsFilesThatAreNotTables() {
        XCTAssertNil(LS.tableEntries(Array(repeating: 0, count: 60)))
        XCTAssertEqual(LS.logEntries([1, 2, 3]), [])
    }

    // MARK: - Builders for tiny LevelDB files

    private static func key(_ name: String) -> [UInt8] { Array("_https://linear.app".utf8) + [0, 1] + Array(name.utf8) }
    private static func latin1(_ s: String) -> [UInt8] { [1] + Array(s.utf8) }
    private static func utf16(_ s: String) -> [UInt8] { [0] + s.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] } }
    private static func tag(_ seq: UInt64, _ kind: UInt64) -> [UInt8] { le((seq << 8) | kind, 8) }
    private static func le(_ v: UInt64, _ n: Int) -> [UInt8] { (0..<n).map { UInt8((v >> (8 * UInt64($0))) & 0xFF) } }
    private static func varint(_ v: Int) -> [UInt8] {
        var v = v, out: [UInt8] = []
        while v >= 0x80 { out.append(UInt8(v & 0x7F) | 0x80); v >>= 7 }
        return out + [UInt8(v)]
    }

    private static func block(_ entries: [([UInt8], [UInt8])]) -> [UInt8] {
        var out: [UInt8] = []
        for (k, v) in entries { out += varint(0) + varint(k.count) + varint(v.count) + k + v }
        return out + le(0, 4) + le(1, 4)
    }

    private static func table(_ entries: [([UInt8], UInt64, UInt64, [UInt8])]) -> [UInt8] {
        table(dataBlock: block(entries.map { ($0.0 + tag($0.1, $0.2), $0.3) }), compression: 0)
    }

    private static func table(dataBlock: [UInt8], compression: UInt8) -> [UInt8] {
        var file = dataBlock + [compression] + le(0, 4)
        let index = block([(Array("zzzz".utf8), varint(0) + varint(dataBlock.count))])
        let indexOffset = file.count
        file += index + [0] + le(0, 4)
        var footer = varint(0) + varint(0) + varint(indexOffset) + varint(index.count)
        footer += Array(repeating: 0, count: 40 - footer.count)
        return file + footer + le(ChromiumLocalStorage.tableMagic, 8)
    }

    private static func log(seq: UInt64, _ ops: [(UInt8, [UInt8], [UInt8])]) -> [UInt8] {
        var batch = le(seq, 8) + le(UInt64(ops.count), 4)
        for (kind, k, v) in ops {
            batch += [kind] + varint(k.count) + k
            if kind == 1 { batch += varint(v.count) + v }
        }
        return le(0, 4) + le(UInt64(batch.count), 2) + [1] + batch
    }
}
