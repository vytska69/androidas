// SPDX-License-Identifier: GPL-2.0-or-later

import CFirmware
import Foundation

/// A file inside an archive, or one the user chose.
struct Member {
    /// The path, with "/" between folders.
    var path: String
    var size: Int64
    /// Whether the archive's own checksum covers the bytes.
    var isCovered: Bool
    /// The bytes, and what checks them against the archive's checksum.
    var open: () throws -> (source: ByteSource, check: Check?)

    var name: String { path.split(separator: "/").last.map(String.init) ?? path }
    /// The path without the name, with its "/" at the end.
    var folder: String { String(path.dropLast(name.count)) }
}

/// Work that only proves the input undamaged. The import does it; the first
/// look at a file does not.
struct Check {
    var bytes: Int64
    var run: () throws -> Void
}

/// Reads `source` once in order.
func readAll(_ source: ByteSource, count: Int64, work: Work, _ body: (UnsafeRawBufferPointer) throws -> Void) throws {
    let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 1 << 20, alignment: 16)
    defer { buffer.deallocate() }
    var at: Int64 = 0
    while at < count {
        let part = UnsafeMutableRawBufferPointer(rebasing: buffer[0..<Int(min(Int64(buffer.count), count - at))])
        try source.load(part, at: at)
        try body(UnsafeRawBufferPointer(part))
        at += Int64(part.count)
        try work.advance(part.count)
    }
}

enum ZipArchive {
    private static let mostEntries: Int64 = 500_000

    static func members(_ base: ByteSource, _ what: String, work: Work) throws -> [Member] {
        let damaged = FirmwareImportError.damaged(what)
        // The end record is followed by a comment of at most 64 KiB.
        let tailStart = max(0, base.size - 65557)
        let tail = Fields(try base.prefix(at: tailStart, 65557), what)
        guard
            let end = stride(from: tail.bytes.count - 22, through: 0, by: -1).first(where: {
                tail.bytes[$0] == 0x50 && tail.bytes[$0 + 1] == 0x4b && tail.bytes[$0 + 2] == 5
                    && tail.bytes[$0 + 3] == 6
            })
        else { throw damaged }
        var count = Int64(try tail.u16(end + 10))
        var length = Int64(try tail.u32(end + 12))
        var start = Int64(try tail.u32(end + 16))
        if count == 0xffff || length == 0xffff_ffff || start == 0xffff_ffff,
            end >= 20, try tail.u32(end - 20) == 0x0706_4b50
        {
            let record = Fields(try base.bytes(at: try tail.u64(end - 20 + 8), count: 56), what)
            guard try record.u32(0) == 0x0606_4b50 else { throw damaged }
            count = try record.u64(32)
            length = try record.u64(40)
            start = try record.u64(48)
        }
        guard count <= mostEntries, length <= 128 << 20 else { throw damaged }
        let table = Fields(try base.slice(start, length, what).contents(limit: 128 << 20, what), what)
        var members: [Member] = []
        var at = 0
        for number in 0..<count {
            if number % 1024 == 0 { try work.check() }
            guard try table.u32(at) == 0x0201_4b50 else { throw damaged }
            let flags = try table.u16(at + 8)
            let method = try table.u16(at + 10)
            let crc = UInt32(try table.u32(at + 16))
            var packed = Int64(try table.u32(at + 20))
            var size = Int64(try table.u32(at + 24))
            let nameSize = try table.u16(at + 28)
            let extraSize = try table.u16(at + 30)
            var header = Int64(try table.u32(at + 42))
            let path = String(decoding: try table.slice(at + 46, nameSize), as: UTF8.self)
            // The 64-bit values, only those whose 32-bit fields are full.
            var extra = at + 46 + nameSize
            let extraEnd = extra + extraSize
            while extra + 4 <= extraEnd {
                let kind = try table.u16(extra)
                let fieldEnd = extra + 4 + (try table.u16(extra + 2))
                guard fieldEnd <= extraEnd else { break }
                if kind == 1 {
                    var field = extra + 4
                    func next() throws -> Int64 {
                        guard field + 8 <= fieldEnd else { throw damaged }
                        defer { field += 8 }
                        return try table.u64(field)
                    }
                    if size == 0xffff_ffff { size = try next() }
                    if packed == 0xffff_ffff { packed = try next() }
                    if header == 0xffff_ffff { header = try next() }
                }
                extra = fieldEnd
            }
            at = extraEnd + (try table.u16(at + 32))
            if path.hasSuffix("/") { continue }
            let entry = (packed: packed, size: size, header: header)
            members.append(
                Member(path: path, size: size, isCovered: true) {
                    guard flags & 1 == 0 else { throw FirmwareImportError.encrypted }
                    let local = Fields(try base.bytes(at: entry.header, count: 30), path)
                    guard try local.u32(0) == 0x0403_4b50 else { throw FirmwareImportError.damaged(path) }
                    let dataStart = entry.header + 30 + Int64(try local.u16(26)) + Int64(try local.u16(28))
                    let data = try base.slice(dataStart, entry.packed, path)
                    switch method {
                    case 0:
                        guard entry.packed == entry.size else { throw FirmwareImportError.damaged(path) }
                        return (
                            data,
                            Check(bytes: entry.size) {
                                var value: UInt32 = 0
                                try readAll(data, count: entry.size, work: work) {
                                    value = fw_crc32(value, $0.baseAddress, $0.count)
                                }
                                guard value == crc else { throw FirmwareImportError.damaged(path) }
                            }
                        )
                    case 8:
                        let stream = try StreamSource(
                            data, fw_format_deflate, size: entry.size, crc: crc, what: path, work: work)
                        return (stream, Check(bytes: entry.size) { try stream.verify() })
                    default:
                        throw FirmwareImportError.unsupported("ZIP method \(method)")
                    }
                })
        }
        return members
    }
}

enum TarArchive {
    static func isTar(_ header: [UInt8]) -> Bool {
        header.count >= 512 && Array(header[257..<262]) == Array("ustar".utf8)
    }

    static func members(_ base: ByteSource, _ what: String, isCovered: Bool, work: Work) throws -> [Member] {
        let damaged = FirmwareImportError.damaged(what)
        var members: [Member] = []
        var at: Int64 = 0
        var longName: String?
        var longSize: Int64?
        while at + 512 <= base.size {
            try work.check()
            let header = Fields(try base.bytes(at: at, count: 512), what)
            if header.bytes.allSatisfy({ $0 == 0 }) { break }
            guard isTar(header.bytes) else {
                // The checksum line of a .tar.md5 whose end blocks are absent.
                if !members.isEmpty, base.size - at < 1024 { break }
                throw damaged
            }
            let recorded = try number(header, 148, 8, damaged)
            let sum = header.bytes.enumerated().reduce(0) {
                $0 + ((148..<156).contains($1.offset) ? 32 : Int64($1.element))
            }
            guard recorded == sum else { throw damaged }
            var size = try number(header, 124, 12, damaged)
            let type = try header.u8(156)
            let start = at + 512
            if type == 0x4c || type == 0x78 {  // "L", "x"
                let data = try base.slice(start, size, what).contents(limit: 1 << 20, what)
                if type == 0x4c {
                    longName = String(decoding: data.prefix { $0 != 0 }, as: UTF8.self)
                } else {
                    let records = try extended(data, damaged)
                    longName = records["path"] ?? longName
                    if let text = records["size"] {
                        guard let value = Int64(text), value >= 0, value <= largestNumber else { throw damaged }
                        longSize = value
                    }
                }
            } else {
                if let longSize { size = longSize }
                if type == 0 || type == 0x30 {  // a file
                    var path = try header.text(0, 100)
                    let parent = try header.text(345, 155)
                    // GNU tar has other fields there and a space after "ustar".
                    if try header.u8(262) == 0, !parent.isEmpty { path = parent + "/" + path }
                    path = longName ?? path
                    while path.hasPrefix("./") { path.removeFirst(2) }
                    let data = try base.slice(start, size, path)
                    members.append(Member(path: path, size: size, isCovered: isCovered) { (data, nil) })
                    guard members.count <= 100_000 else { throw damaged }
                }
                longName = nil
                longSize = nil
            }
            guard size <= base.size - start else { throw damaged }
            at = start + roundUp(size, to: 512)
        }
        return members
    }

    /// Octal text, or a big-endian number after a byte of 0x80.
    private static func number(_ header: Fields, _ at: Int, _ count: Int, _ damaged: FirmwareImportError) throws
        -> Int64
    {
        let field = Array(try header.slice(at, count))
        if field[0] & 0x80 != 0 {
            guard field[0] == 0x80, field.dropLast(8).dropFirst().allSatisfy({ $0 == 0 }) else { throw damaged }
            let value = try header.big(at + count - 8, 8)
            guard value <= UInt64(largestNumber) else { throw damaged }
            return Int64(value)
        }
        let text = String(decoding: field, as: UTF8.self).trimmingCharacters(in: CharacterSet(charactersIn: " \0"))
        if text.isEmpty { return 0 }
        guard let value = Int64(text, radix: 8), value >= 0 else { throw damaged }
        return value
    }

    /// "LENGTH KEY=VALUE\n" records.
    private static func extended(_ data: [UInt8], _ damaged: FirmwareImportError) throws -> [String: String] {
        var records: [String: String] = [:]
        var at = 0
        while at < data.count, data[at] != 0 {
            guard let space = data[at...].firstIndex(of: 0x20),
                let length = Int(String(decoding: data[at..<space], as: UTF8.self)),
                length > space - at + 1, length <= data.count - at
            else { throw damaged }
            let record = data[space + 1..<at + length - 1]
            guard let equals = record.firstIndex(of: 0x3d) else { throw damaged }
            records[String(decoding: record[..<equals], as: UTF8.self)] = String(
                decoding: record[(equals + 1)...], as: UTF8.self)
            at += length
        }
        return records
    }

    /// The line `md5sum` wrote behind the archive of a .tar.md5, as a check.
    static func checksum(_ base: ByteSource, _ what: String, work: Work) throws -> Check? {
        let tail = try base.prefix(at: max(0, base.size - 512), 512)
        var line = tail[...]
        while line.last == 0x0a || line.last == 0x0d { line.removeLast() }
        // "<32 digits>  <name>", with nothing but text up to the end.
        for start in line.indices where line.endIndex - start > 34 {
            let digits = line[start..<start + 32]
            guard line[start + 32] == 0x20,
                digits.allSatisfy({ (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }),
                line[(start + 33)...].allSatisfy({ $0 >= 0x20 })
            else { continue }
            let expected = String(decoding: digits, as: UTF8.self)
            let count = base.size - Int64(tail.count - start)
            return Check(bytes: count) {
                let digest = try Digest.md5()
                try readAll(base, count: count, work: work) { digest.update($0) }
                guard hex(digest.finish()) == expected else { throw FirmwareImportError.damaged(what) }
            }
        }
        return nil
    }
}
