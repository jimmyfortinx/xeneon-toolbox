import Foundation

// Chromium (and so every Electron app) keeps a page's `localStorage` in a
// LevelDB folder: `.ldb` tables with Snappy-compressed blocks, plus a `.log`
// file that holds the newest writes. This reader is read-only and lenient: a
// file it cannot parse is skipped, and for each key the write with the highest
// sequence number wins (a delete hides older values).

public enum ChromiumLocalStorage {
    /// Every value stored for `origin` (for example "https://linear.app"),
    /// keyed by its localStorage key.
    public static func read(directory: URL, origin: String, fileManager: FileManager = .default) -> [String: String] {
        let files = (try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        var newest: [[UInt8]: (seq: UInt64, value: [UInt8]?)] = [:]
        for url in files {
            let ext = url.pathExtension
            guard ext == "ldb" || ext == "log", let data = try? Data(contentsOf: url) else { continue }
            let bytes = [UInt8](data)
            let entries = ext == "ldb" ? (tableEntries(bytes) ?? []) : logEntries(bytes)
            for e in entries where (newest[e.key]?.seq ?? 0) <= e.seq {
                newest[e.key] = (e.seq, e.value)
            }
        }
        let prefix = [UInt8]("_\(origin)".utf8) + [0, 1]
        var out: [String: String] = [:]
        for (key, entry) in newest {
            guard let value = entry.value, key.count > prefix.count, Array(key.prefix(prefix.count)) == prefix,
                  let name = String(bytes: key.dropFirst(prefix.count), encoding: .isoLatin1),
                  let text = decodeValue(value) else { continue }
            out[name] = text
        }
        return out
    }

    struct Entry: Equatable {
        var key: [UInt8]
        var seq: UInt64
        var value: [UInt8]?   // nil for a delete
    }

    /// A stored string: a leading 0 means UTF-16 little-endian, 1 means Latin-1.
    static func decodeValue(_ v: [UInt8]) -> String? {
        guard let kind = v.first else { return nil }
        let body = Data(v.dropFirst())
        switch kind {
        case 0: return String(data: body, encoding: .utf16LittleEndian)
        case 1: return String(data: body, encoding: .isoLatin1)
        default: return nil
        }
    }

    // MARK: - Snappy

    static func snappyDecompress(_ b: [UInt8]) -> [UInt8]? {
        guard let (expected, start) = varint(b, 0), expected < 64 << 20 else { return nil }
        var out: [UInt8] = []
        out.reserveCapacity(Int(expected))
        var i = start
        func copy(_ offset: Int, _ length: Int) -> Bool {
            guard offset > 0, offset <= out.count else { return false }
            for _ in 0..<length { out.append(out[out.count - offset]) }
            return true
        }
        while i < b.count {
            let tag = b[i]; i += 1
            switch tag & 3 {
            case 0:
                var length = Int(tag >> 2)
                if length >= 60 {
                    let n = length - 59
                    guard i + n <= b.count else { return nil }
                    length = 0
                    for k in 0..<n { length |= Int(b[i + k]) << (8 * k) }
                    i += n
                }
                length += 1
                guard i + length <= b.count else { return nil }
                out.append(contentsOf: b[i..<(i + length)])
                i += length
            case 1:
                guard i < b.count else { return nil }
                let length = Int((tag >> 2) & 7) + 4
                let offset = (Int(tag >> 5) << 8) | Int(b[i]); i += 1
                guard copy(offset, length) else { return nil }
            case 2:
                guard i + 2 <= b.count else { return nil }
                let offset = Int(b[i]) | Int(b[i + 1]) << 8; i += 2
                guard copy(offset, Int(tag >> 2) + 1) else { return nil }
            default:
                guard i + 4 <= b.count else { return nil }
                let offset = Int(littleEndian(b, i, 4)); i += 4
                guard copy(offset, Int(tag >> 2) + 1) else { return nil }
            }
        }
        return out.count == Int(expected) ? out : nil
    }

    // MARK: - Tables (.ldb)

    static let tableMagic: UInt64 = 0xdb47_7524_8b80_fb57

    static func tableEntries(_ f: [UInt8]) -> [Entry]? {
        guard f.count >= 48, littleEndian(f, f.count - 8, 8) == tableMagic else { return nil }
        let footer = Array(f[(f.count - 48)...])
        guard let (_, a) = varint(footer, 0), let (_, b) = varint(footer, a),
              let (indexOffset, c) = varint(footer, b), let (indexSize, _) = varint(footer, c),
              let index = readBlock(f, Int(indexOffset), Int(indexSize)),
              let handles = blockEntries(index) else { return nil }
        var out: [Entry] = []
        for (_, handle) in handles {
            guard let (offset, n) = varint(handle, 0), let (size, _) = varint(handle, n),
                  let block = readBlock(f, Int(offset), Int(size)),
                  let entries = blockEntries(block) else { continue }
            for (internalKey, value) in entries where internalKey.count >= 8 {
                let tag = littleEndian(internalKey, internalKey.count - 8, 8)
                out.append(Entry(key: Array(internalKey.dropLast(8)), seq: tag >> 8, value: tag & 0xFF == 1 ? value : nil))
            }
        }
        return out
    }

    /// One block plus its 5-byte trailer (compression type, CRC).
    static func readBlock(_ f: [UInt8], _ offset: Int, _ size: Int) -> [UInt8]? {
        guard offset >= 0, size >= 0, offset + size + 5 <= f.count else { return nil }
        let raw = Array(f[offset..<(offset + size)])
        switch f[offset + size] {
        case 0: return raw
        case 1: return snappyDecompress(raw)
        default: return nil
        }
    }

    static func blockEntries(_ block: [UInt8]) -> [([UInt8], [UInt8])]? {
        guard block.count >= 4 else { return nil }
        let restarts = Int(littleEndian(block, block.count - 4, 4))
        let end = block.count - 4 - 4 * restarts
        guard end >= 0 else { return nil }
        var out: [([UInt8], [UInt8])] = []
        var key: [UInt8] = []
        var i = 0
        while i < end {
            guard let (shared, a) = varint(block, i), let (unshared, b) = varint(block, a),
                  let (valueLength, c) = varint(block, b) else { return nil }
            let s = Int(shared), u = Int(unshared), v = Int(valueLength)
            guard s <= key.count, c + u + v <= end else { return nil }
            key = Array(key.prefix(s)) + block[c..<(c + u)]
            out.append((key, Array(block[(c + u)..<(c + u + v)])))
            i = c + u + v
        }
        return out
    }

    // MARK: - Write-ahead log (.log)

    static func logEntries(_ f: [UInt8]) -> [Entry] {
        let blockSize = 32_768
        var records: [[UInt8]] = []
        var pending: [UInt8] = []
        var i = 0
        while i + 7 <= f.count {
            let left = blockSize - i % blockSize
            if left < 7 { i += left; continue }
            let length = Int(f[i + 4]) | Int(f[i + 5]) << 8
            let type = f[i + 6]
            if type == 0 && length == 0 { i += left; continue }   // zero-filled tail of a block
            guard i + 7 + length <= f.count else { break }
            let fragment = f[(i + 7)..<(i + 7 + length)]
            i += 7 + length
            switch type {
            case 1: records.append(Array(fragment))
            case 2: pending = Array(fragment)
            case 3: pending += fragment
            case 4: pending += fragment; records.append(pending); pending = []
            default: break
            }
        }
        var out: [Entry] = []
        for r in records where r.count >= 12 {
            let seq = littleEndian(r, 0, 8)
            let count = Int(littleEndian(r, 8, 4))
            var j = 12
            for n in 0..<count {
                guard j < r.count else { break }
                let kind = r[j]; j += 1
                guard let (keyLength, k) = varint(r, j), k + Int(keyLength) <= r.count else { break }
                let key = Array(r[k..<(k + Int(keyLength))]); j = k + Int(keyLength)
                if kind == 1 {
                    guard let (valueLength, v) = varint(r, j), v + Int(valueLength) <= r.count else { break }
                    out.append(Entry(key: key, seq: seq + UInt64(n), value: Array(r[v..<(v + Int(valueLength))])))
                    j = v + Int(valueLength)
                } else {
                    out.append(Entry(key: key, seq: seq + UInt64(n), value: nil))
                }
            }
        }
        return out
    }

    // MARK: - Helpers

    static func varint(_ b: [UInt8], _ start: Int) -> (UInt64, Int)? {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        var i = start
        while i < b.count, shift < 64 {
            let byte = b[i]; i += 1
            result |= UInt64(byte & 0x7F) << shift
            if byte < 0x80 { return (result, i) }
            shift += 7
        }
        return nil
    }

    static func littleEndian(_ b: [UInt8], _ start: Int, _ count: Int) -> UInt64 {
        var v: UInt64 = 0
        for k in 0..<count where start + k < b.count { v |= UInt64(b[start + k]) << (8 * UInt64(k)) }
        return v
    }
}
