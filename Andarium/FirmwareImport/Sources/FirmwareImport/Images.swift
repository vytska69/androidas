// SPDX-License-Identifier: GPL-2.0-or-later

import CFirmware
import Foundation

/// Android sparse images: one, or the pieces of one that was split for a
/// bootloader, each of which leaves out what the others hold.
enum SparseImage {
    static let magic: [UInt8] = [0x3a, 0xff, 0x26, 0xed]
    private static let mostChunks = 2_000_000

    static func isSparse(_ source: ByteSource) throws -> Bool { try source.prefix(4) == magic }

    static func open(_ pieces: [ByteSource], _ what: String, work: Work) throws -> ByteSource {
        let damaged = FirmwareImportError.damaged(what)
        var segments: [SegmentSource.Segment] = []
        var size: Int64 = 0
        for (index, piece) in pieces.enumerated() {
            let header = Fields(try piece.bytes(at: 0, count: 28), what)
            guard Array(header.bytes[0..<4]) == magic, try header.u16(4) == 1 else { throw damaged }
            let headerSize = try header.u16(8)
            let chunkHeaderSize = try header.u16(10)
            let block = Int64(try header.u32(12))
            let blocks = Int64(try header.u32(16))
            guard headerSize >= 28, chunkHeaderSize >= 12, block > 0, block % 4 == 0, block <= 1 << 20, blocks > 0
            else { throw damaged }
            let total = try product(block, blocks, what)
            size = max(size, total)
            var at = Int64(headerSize)
            var place: Int64 = 0
            for number in 0..<(try header.u32(20)) {
                if number % 1024 == 0 { try work.check() }
                let chunk = Fields(try piece.bytes(at: at, count: 12), what)
                let length = Int64(try chunk.u32(4)) * block
                let data = Int64(try chunk.u32(8)) - Int64(chunkHeaderSize)
                let start = at + Int64(chunkHeaderSize)
                guard length <= total - place, data >= 0, data <= piece.size, start <= piece.size - data else {
                    throw damaged
                }
                switch try chunk.u16(0) {
                case 0xcac1:
                    guard data == length else { throw damaged }
                    segments.append(.init(start: place, length: length, source: Int32(index), value: start))
                case 0xcac2:
                    guard data == 4 else { throw damaged }
                    let value = try Fields(try piece.bytes(at: start, count: 4), what).u32(0)
                    if value != 0 {
                        segments.append(.init(start: place, length: length, source: -1, value: Int64(value)))
                    }
                case 0xcac3: guard data == 0 else { throw damaged }
                case 0xcac4: guard data == 4, length == 0 else { throw damaged }
                default: throw damaged
                }
                guard segments.count <= mostChunks else { throw damaged }
                place += length
                at = start + data
            }
            guard place == total else { throw damaged }
        }
        return try SegmentSource(size: size, segments: segments, sources: pieces, what: what)
    }
}

/// The `super` partition: the partitions its metadata (LpMetadata) maps.
enum SuperImage {
    private static let geometryMagic = 0x616c_4467
    private static let headerMagic = 0x414c_5030

    static func isSuper(_ source: ByteSource) throws -> Bool {
        guard source.size > 12288 else { return false }
        for at in [Int64(4096), 8192]
        where try Fields(try source.bytes(at: at, count: 4), "super").u32(0) == geometryMagic { return true }
        return false
    }

    /// The partitions without their slot letters. Where both slots have a
    /// partition, the one whose system has a file system is taken.
    static func partitions(_ source: ByteSource, _ what: String) throws -> [String: ByteSource] {
        guard
            let geometry = try unlessDamaged({ try geometry(source, at: 4096, what) })
                ?? unlessDamaged({ try geometry(source, at: 8192, what) })
        else { throw FirmwareImportError.damaged(what) }
        var found: [String: ByteSource] = [:]
        var failure: Error = FirmwareImportError.damaged(what)
        // Each slot has its own table and a copy of it at the end.
        for slot in 0..<geometry.slots {
            var table: [String: ByteSource]?
            for copy in [slot, geometry.slots + slot] {
                do {
                    table = try read(source, at: 12288 + Int64(copy) * geometry.size, limit: geometry.size, what)
                    break
                } catch let error as FirmwareImportError {
                    if case .cancelled = error { throw error }
                    failure = error
                }
            }
            // A slot's own table is the current one for its partitions; the other
            // is as old as the last update of that slot.
            let own = ["_a", "_b"].dropFirst(slot).first
            for (name, partition) in table ?? [:] {
                if found[name] == nil || own.map(name.hasSuffix) == true { found[name] = partition }
            }
        }
        guard !found.isEmpty else { throw failure }
        let slots = ["", "_a", "_b"]
        let whole = try slots.filter { slot in
            guard let system = found["system" + slot] else { return false }
            return try unlessDamaged { try FileSystems.kind(system) != nil } == true
        }
        let order = whole + slots.filter { !whole.contains($0) }
        var result: [String: ByteSource] = [:]
        // One slot only: parts of two systems do not make one.
        let chosen = order[0]
        for (name, partition) in found {
            if name.hasSuffix("_a") || name.hasSuffix("_b") {
                if name.hasSuffix(chosen), !chosen.isEmpty { result[String(name.dropLast(2))] = partition }
            } else if result[name] == nil {
                result[name] = partition
            }
        }
        return result
    }

    /// nil for what the files hold wrong. Cancelling and the time limit go on.
    private static func unlessDamaged<Value>(_ body: () throws -> Value) throws -> Value? {
        do { return try body() } catch let error as FirmwareImportError {
            if case .cancelled = error { throw error }
            return nil
        }
    }

    private static func geometry(_ source: ByteSource, at: Int64, _ what: String) throws -> (size: Int64, slots: Int) {
        let fields = Fields(try source.bytes(at: at, count: 4096), what)
        let count = try fields.u32(4)
        guard try fields.u32(0) == geometryMagic, count >= 52, count <= 4096 else { throw fields.damaged }
        try check(Array(fields.bytes[0..<count]), hashAt: 8, what)
        let size = Int64(try fields.u32(40))
        let slots = try fields.u32(44)
        guard size > 0, size <= 16 << 20, slots > 0, slots <= 8 else { throw fields.damaged }
        return (size, slots)
    }

    /// A SHA-256 stored inside the bytes it covers, counted as zeros.
    private static func check(_ bytes: [UInt8], hashAt: Int, _ what: String) throws {
        guard bytes.count >= hashAt + 32 else { throw FirmwareImportError.damaged(what) }
        var cleared = bytes
        cleared.replaceSubrange(hashAt..<hashAt + 32, with: [UInt8](repeating: 0, count: 32))
        guard try Digest.sha256(cleared) == Array(bytes[hashAt..<hashAt + 32]) else {
            throw FirmwareImportError.damaged(what)
        }
    }

    private static func read(_ source: ByteSource, at: Int64, limit: Int64, _ what: String) throws -> [String:
        ByteSource]
    {
        let start = Fields(try source.bytes(at: at, count: 128), what)
        guard try start.u32(0) == headerMagic, try start.u16(4) == 10 else { throw start.damaged }
        let headerSize = try start.u32(8)
        let tablesSize = try start.u32(44)
        guard headerSize >= 128, headerSize <= 4096, Int64(headerSize) + Int64(tablesSize) <= limit else {
            throw start.damaged
        }
        let header = Fields(try source.bytes(at: at, count: headerSize), what)
        try check(header.bytes, hashAt: 12, what)
        let tables = Fields(try source.bytes(at: at + Int64(headerSize), count: tablesSize), what)
        guard try Digest.sha256(tables.bytes) == Array(try header.slice(48, 32)) else { throw header.damaged }
        func table(_ at: Int, least: Int) throws -> (offset: Int, count: Int, size: Int) {
            let result = (offset: try header.u32(at), count: try header.u32(at + 4), size: try header.u32(at + 8))
            guard result.size >= least, result.offset <= tablesSize, result.count <= tablesSize / result.size,
                result.count * result.size <= tablesSize - result.offset
            else { throw header.damaged }
            return result
        }
        let partitions = try table(80, least: 52)
        let extents = try table(92, least: 24)
        var result: [String: ByteSource] = [:]
        // Each extent belongs to one partition.
        var left = extents.count
        for index in 0..<partitions.count {
            let entry = partitions.offset + index * partitions.size
            let name = try tables.text(entry, 36)
            let first = try tables.u32(entry + 40)
            let count = try tables.u32(entry + 44)
            guard first <= extents.count, count <= extents.count - first, count <= left else { throw header.damaged }
            left -= count
            var segments: [SegmentSource.Segment] = []
            var size: Int64 = 0
            for number in first..<first + count {
                let extent = extents.offset + number * extents.size
                let length = try product(try tables.u64(extent), 512, what)
                switch try tables.u32(extent + 8) {
                case 0:
                    guard try tables.u32(extent + 20) == 0 else {
                        throw FirmwareImportError.unsupported("super on several partitions")
                    }
                    segments.append(
                        .init(
                            start: size, length: length, source: 0,
                            value: try product(try tables.u64(extent + 12), 512, what)))
                case 1: break
                default: throw header.damaged
                }
                size += length
                guard size <= largestNumber else { throw header.damaged }
            }
            if size > 0 {
                result[name] = try SegmentSource(size: size, segments: segments, sources: [source], what: what)
            }
        }
        return result
    }
}

/// `NAME.transfer.list` with `NAME.new.dat`: a partition as the blocks an
/// update script writes.
enum BlockImage {
    /// The data's size and the image built on it once the data is open.
    struct Plan {
        fileprivate var segments: [SegmentSource.Segment]
        fileprivate var size: Int64
        var dataSize: Int64

        func open(_ data: ByteSource, _ what: String) throws -> ByteSource {
            try SegmentSource(size: size, segments: segments, sources: [data], what: what)
        }
    }

    private static let block: Int64 = 4096

    static func plan(_ list: [UInt8], _ what: String) throws -> Plan {
        let damaged = FirmwareImportError.damaged(what)
        let lines = String(decoding: list, as: UTF8.self).split(whereSeparator: \.isNewline)
        guard let version = lines.first.flatMap({ Int($0) }), (1...4).contains(version) else { throw damaged }
        var plan = Plan(segments: [], size: 0, dataSize: 0)
        for line in lines.dropFirst(version >= 2 ? 4 : 2) {
            let words = line.split(separator: " ")
            switch words.first {
            case "erase", "zero", "new":
                guard words.count == 2 else { throw damaged }
                let numbers = words[1].split(separator: ",").map { Int64($0) ?? -1 }
                guard numbers.count >= 3, numbers.count % 2 == 1, numbers[0] == Int64(numbers.count - 1) else {
                    throw damaged
                }
                for index in stride(from: 1, to: numbers.count, by: 2) {
                    guard numbers[index] >= 0, numbers[index + 1] > numbers[index], numbers[index + 1] <= 1 << 28 else {
                        throw damaged
                    }
                    let start = numbers[index] * block
                    let length = numbers[index + 1] * block - start
                    if words[0] == "new" {
                        plan.segments.append(.init(start: start, length: length, source: 0, value: plan.dataSize))
                        plan.dataSize += length
                    }
                    plan.size = max(plan.size, start + length)
                }
            case "move", "bsdiff", "imgdiff", "stash", "free": throw FirmwareImportError.incremental
            // The device makes the hash tree; this one does not use it.
            case "compute_hash_tree", nil: break
            default: throw damaged
            }
        }
        guard plan.dataSize > 0 else { throw FirmwareImportError.incremental }
        return plan
    }
}
