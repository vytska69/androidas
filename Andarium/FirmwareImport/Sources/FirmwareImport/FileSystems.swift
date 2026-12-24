// SPDX-License-Identifier: GPL-2.0-or-later

import CFirmware
import Foundation

/// Just enough of a read-only file system to find what a system calls itself
/// and what is installed in it.
protocol FileSystem: AnyObject {
    associatedtype Node
    func root() throws -> Node
    /// The names in a folder and their nodes' numbers.
    func entries(_ node: Node) throws -> [String: Int64]
    func node(_ number: Int64) throws -> Node
    func isFolder(_ node: Node) -> Bool
    /// A regular file, not a link.
    func isFile(_ node: Node) -> Bool
    func contents(_ node: Node, limit: Int) throws -> [UInt8]
    /// A regular file of any size, read where it is.
    func stream(_ node: Node) throws -> ByteSource
    func attributes(_ node: Node) throws -> FileAttributes
    /// What to write to give a regular file, whose contents are `old`, other
    /// contents; only EROFS takes another length. Unsupported where that cannot
    /// be done without touching another file. The bytes from `room.lowerBound` on, up to
    /// the source's end, are zero and belong to nothing.
    func replace(_ node: Node, _ old: [UInt8], with new: [UInt8], room: Range<Int64>, work: Work) throws -> [Edit]
}

/// What a file or folder has besides its contents.
struct FileAttributes: Equatable {
    var permissions: Int
    var user: Int
    var group: Int
    /// Seconds.
    var modified: Int64
    /// The value of "security.selinux", if there is one.
    var label: [UInt8]?
}

/// Bytes to write at a place of a partition.
struct Edit {
    var offset: Int64
    var bytes: [UInt8]
}

enum FileSystems {
    enum Kind { case erofs, ext4 }

    /// Nil for anything the guest could not mount.
    static func kind(_ source: ByteSource) throws -> Kind? {
        guard source.size >= 4096 else { return nil }
        let block = Fields(try source.bytes(at: 1024, count: 128), "file system")
        // The guest's pages are 4 KiB, and it mounts no larger blocks.
        if try block.u32(0) == 0xe0f5_e1e2 { return try block.u8(12) <= 12 ? .erofs : nil }
        if try block.u16(56) == 0xef53 { return try block.u32(24) <= 2 ? .ext4 : nil }
        return nil
    }

    static func open(_ source: ByteSource) throws -> FolderReader {
        switch try kind(source) {
        case .erofs: Reader(try Erofs(source))
        case .ext4: Reader(try Ext4(source))
        case nil: throw FirmwareImportError.unsupported("file system")
        }
    }
}

/// Files by path. Links are not followed.
protocol FolderReader: AnyObject {
    /// Nil when there is no such file, or a link in its place.
    func file(_ path: String, limit: Int) throws -> [UInt8]?
    /// Nil when there is no such folder.
    func folder(_ path: String) throws -> [String]?
    func exists(_ path: String) throws -> Bool
    /// Nil when there is no such file, or something else in its place.
    func stream(_ path: String) throws -> ByteSource?
    func attributes(_ path: String) throws -> FileAttributes?
    /// See `FileSystem.replace`.
    func replace(_ path: String, _ old: [UInt8], with new: [UInt8], room: Range<Int64>, work: Work) throws -> [Edit]
}

private final class Reader<System: FileSystem>: FolderReader {
    private let system: System
    private var folders: [String: [String: Int64]?] = [:]

    init(_ system: System) { self.system = system }

    private func node(_ path: String) throws -> System.Node? {
        let parts = path.split(separator: "/")
        guard let name = parts.last else { return try system.root() }
        guard let number = try list(parts.dropLast().joined(separator: "/"))?[String(name)] else { return nil }
        return try system.node(number)
    }

    private func list(_ path: String) throws -> [String: Int64]? {
        if let known = folders[path] { return known }
        var result: [String: Int64]?
        if let node = try node(path), system.isFolder(node) { result = try system.entries(node) }
        folders[path] = .some(result)
        return result
    }

    func file(_ path: String, limit: Int) throws -> [UInt8]? {
        guard let node = try node(path), system.isFile(node) else { return nil }
        return try system.contents(node, limit: limit)
    }

    func folder(_ path: String) throws -> [String]? {
        try list(path).map { $0.keys.filter { $0 != "." && $0 != ".." }.sorted() }
    }

    func exists(_ path: String) throws -> Bool { try node(path) != nil }

    func stream(_ path: String) throws -> ByteSource? {
        guard let node = try node(path), system.isFile(node) else { return nil }
        let source = try system.stream(node)
        // A hole can make a file of any size.
        guard source.size <= largestStream else { throw FirmwareImportError.unsupported(path) }
        return source
    }

    func attributes(_ path: String) throws -> FileAttributes? {
        try node(path).map(system.attributes)
    }

    func replace(
        _ path: String, _ old: [UInt8], with new: [UInt8], room: Range<Int64>, work: Work
    ) throws -> [Edit] {
        guard let node = try node(path) else { throw FirmwareImportError.unsupported("file system") }
        return try system.replace(node, old, with: new, room: room, work: work)
    }
}

/// The CRC-32C of ext4 and EROFS, which neither begins nor ends inverted.
private func crc32c(_ seed: UInt32, _ bytes: some Sequence<UInt8>) -> UInt32 {
    var value = seed
    for byte in bytes {
        value ^= UInt32(byte)
        for _ in 0..<8 { value = value >> 1 ^ (value & 1 == 0 ? 0 : 0x82f6_3b78) }
    }
    return value
}

private func little(_ value: UInt32, _ count: Int) -> [UInt8] {
    (0..<count).map { UInt8(truncatingIfNeeded: value >> UInt32(8 * $0)) }
}

/// The largest file read in parts: sizes of many of them can be added.
private let largestStream: Int64 = 16 << 30
/// The largest folder read whole.
private let folderLimit = 16 << 20

// MARK: - ext4

private final class Ext4: FileSystem {
    struct Node {
        var number: Int64
        var place: Int64
        var mode: Int
        var links: Int
        var size: Int64
        var flags: Int
        var map: Fields

        var hasExtents: Bool { flags & 0x80000 != 0 }
        var isInline: Bool { flags & 0x1000_0000 != 0 }
        /// Compressed, encrypted or sealed with fs-verity: more than the data
        /// would have to change.
        var isPlain: Bool { flags & (0x4 | 0x800 | 0x10_0000) == 0 }
    }

    private static let what = "ext4"
    /// The parts a file's tree may have where the whole file is read. A damaged
    /// tree can name one block many times.
    private static let budget = 20_000
    private let source: ByteSource
    private let block: Int64
    private let inodesPerGroup: Int64
    private let inodeSize: Int64
    private let descriptorSize: Int64
    private let descriptors: Int64
    private let inodes: Int64
    private let has64Bit: Bool
    /// Android's tools can let files with the same blocks share them.
    private let sharesBlocks: Bool
    /// What the inodes' checksums begin with, where they have any.
    private let checksumSeed: UInt32?

    init(_ source: ByteSource) throws {
        self.source = source
        let header = Fields(try source.bytes(at: 1024, count: 1024), Self.what)
        let optional = try header.u32(100)
        sharesBlocks = optional & 0x4000 != 0
        let shift = try header.u32(24)
        guard shift <= 6 else { throw header.damaged }
        block = 1024 << Int64(shift)
        inodes = Int64(try header.u32(0))
        inodesPerGroup = Int64(try header.u32(40))
        let revision = try header.u32(76)
        inodeSize = revision == 0 ? 128 : Int64(try header.u16(88))
        let features = try header.u32(96)
        // Filetype, extents, 64-bit, flexible groups, large attributes,
        // checksum seed, large folders, inline data, casefold.
        guard features & ~(0x2 | 0x40 | 0x80 | 0x200 | 0x400 | 0x2000 | 0x4000 | 0x8000 | 0x20000) == 0 else {
            throw FirmwareImportError.unsupported(Self.what)
        }
        has64Bit = features & 0x80 != 0
        descriptorSize = has64Bit ? Int64(try header.u16(254)) : 32
        guard inodesPerGroup > 0, inodeSize >= 128, inodeSize <= block, descriptorSize >= (has64Bit ? 64 : 32) else {
            throw header.damaged
        }
        descriptors = (Int64(try header.u32(20)) + 1) * block
        checksumSeed =
            optional & 0x400 == 0
            ? nil
            : features & 0x2000 != 0 ? UInt32(try header.u32(0x270)) : crc32c(~0, try header.slice(104, 16))
    }

    func root() throws -> Node { try node(2) }

    func node(_ number: Int64) throws -> Node {
        guard number > 0, number <= inodes else { throw FirmwareImportError.damaged(Self.what) }
        let group = (number - 1) / inodesPerGroup
        let descriptor = Fields(
            try source.bytes(at: descriptors + group * descriptorSize, count: Int(descriptorSize)), Self.what)
        var table = Int64(try descriptor.u32(8))
        if has64Bit { table |= Int64(try descriptor.u32(40)) << 32 }
        let place = try product(table, block, Self.what) + (number - 1) % inodesPerGroup * inodeSize
        let inode = Fields(try source.bytes(at: place, count: 128), Self.what)
        let size = Int64(try inode.u32(4)) | Int64(try inode.u32(108)) << 32
        guard size >= 0, size <= largestNumber else { throw inode.damaged }
        return Node(
            number: number, place: place, mode: try inode.u16(0), links: try inode.u16(26), size: size,
            flags: try inode.u32(32),
            map: Fields(Array(try inode.slice(40, 60)), Self.what))
    }

    func isFolder(_ node: Node) -> Bool { node.mode & 0xf000 == 0x4000 }
    func isFile(_ node: Node) -> Bool { node.mode & 0xf000 == 0x8000 }

    func contents(_ node: Node, limit: Int) throws -> [UInt8] {
        guard node.size <= Int64(limit) else { throw FirmwareImportError.damaged(Self.what) }
        var result = [UInt8](repeating: 0, count: Int(node.size))
        var left = node.size
        func put(_ start: Int64, _ place: Int64, _ count: Int64) throws {
            guard start < node.size else { return }
            let length = min(count, node.size - start)
            // No part of a file is there twice.
            guard length <= left else { throw FirmwareImportError.damaged(Self.what) }
            left -= length
            let data = try source.bytes(at: place, count: Int(length))
            result.replaceSubrange(Int(start)..<Int(start + length), with: data)
        }
        try map(node, budget: Self.budget, put)
        return result
    }

    /// Calls `body` with each part of a file: where it begins in the file and
    /// in the source, and its length, which can go on past the file's end.
    private func map(_ node: Node, budget: Int, _ body: (Int64, Int64, Int64) throws -> Void) throws {
        if node.isInline {
            for part in try inlineParts(node) { try body(part.start, part.place, part.count) }
            return
        }
        func put(_ logical: Int64, _ physical: Int64, _ count: Int64) throws {
            try body(
                try product(logical, block, Self.what), try product(physical, block, Self.what),
                try product(count, block, Self.what))
        }
        var budget = budget
        if node.hasExtents {
            func walk(_ table: Fields, depth: Int) throws {
                guard try table.u16(0) == 0xf30a, try table.u16(6) == depth else { throw table.damaged }
                for index in 0..<(try table.u16(2)) {
                    budget -= 1
                    guard budget > 0 else { throw table.damaged }
                    let entry = 12 + index * 12
                    if depth == 0 {
                        let count = try table.u16(entry + 4)
                        let physical = Int64(try table.u16(entry + 6)) << 32 | Int64(try table.u32(entry + 8))
                        // Above 32768 the blocks are reserved but not written.
                        if count <= 32768 { try put(Int64(try table.u32(entry)), physical, Int64(count)) }
                    } else {
                        let physical = Int64(try table.u16(entry + 8)) << 32 | Int64(try table.u32(entry + 4))
                        try walk(
                            Fields(
                                try source.bytes(at: try product(physical, block, Self.what), count: Int(block)),
                                Self.what), depth: depth - 1)
                    }
                }
            }
            let depth = try node.map.u16(6)
            guard depth <= 5 else { throw node.map.damaged }
            try walk(node.map, depth: depth)
        } else {
            let blocks = (node.size + block - 1) / block
            var logical: Int64 = 0
            func walk(_ physical: Int64, depth: Int) throws {
                guard logical < blocks else { return }
                budget -= 1
                guard budget > 0 else { throw node.map.damaged }
                let each = block / 4
                if depth == 0 {
                    if physical != 0 { try put(logical, physical, 1) }
                    logical += 1
                } else if physical == 0 {
                    logical += (0..<depth).reduce(Int64(1)) { total, _ in total * each }
                } else {
                    let table = Fields(
                        try source.bytes(at: try product(physical, block, Self.what), count: Int(block)), Self.what)
                    for index in 0..<Int(each) where logical < blocks {
                        try walk(Int64(try table.u32(index * 4)), depth: depth - 1)
                    }
                }
            }
            for index in 0..<15 { try walk(Int64(try node.map.u32(index * 4)), depth: max(0, index - 11)) }
        }
    }

    /// A small file's parts in its inode: the 60 bytes where the map would be,
    /// then the value of the attribute "system.data".
    private func inlineParts(_ node: Node) throws -> [(start: Int64, place: Int64, count: Int64)] {
        var result = [(start: Int64(0), place: node.place + 40, count: min(60, node.size))]
        guard node.size > 60 else { return result }
        let inode = Fields(try source.bytes(at: node.place, count: Int(inodeSize)), Self.what)
        guard inodeSize > 128 else { throw inode.damaged }
        let first = 128 + (try inode.u16(128)) + 4
        guard try inode.u32(first - 4) == 0xea02_0000 else { throw inode.damaged }
        var at = first
        while try inode.u32(at) != 0 {
            let length = try inode.u8(at)
            if try inode.u8(at + 1) == 7, try inode.text(at + 16, length) == "data" {
                let place = first + (try inode.u16(at + 2))
                let count = try inode.u32(at + 8)
                guard try inode.u32(at + 4) == 0, Int64(count) == node.size - 60 else { throw inode.damaged }
                _ = try inode.slice(place, count)
                result.append((60, node.place + Int64(place), Int64(count)))
                return result
            }
            at += (16 + length + 3) & ~3
        }
        throw inode.damaged
    }

    func stream(_ node: Node) throws -> ByteSource {
        // Neither compressed nor encrypted.
        guard node.flags & (0x4 | 0x800) == 0 else { throw FirmwareImportError.unsupported(Self.what) }
        var segments: [SegmentSource.Segment] = []
        try map(node, budget: Self.budget) { start, place, count in
            guard start < node.size else { return }
            segments.append(
                .init(start: start, length: min(count, node.size - start), source: 0, value: place))
        }
        return try SegmentSource(size: node.size, segments: segments, sources: [source], what: Self.what)
    }

    func attributes(_ node: Node) throws -> FileAttributes {
        let inode = Fields(try source.bytes(at: node.place, count: Int(inodeSize)), Self.what)
        var label: [UInt8]?
        if inodeSize > 128 {
            let first = 128 + (try inode.u16(128)) + 4
            if first <= inodeSize - 4, try inode.u32(first - 4) == 0xea02_0000 {
                label = try Self.label(inode, from: first, valuesAt: first)
            }
        }
        let place = Int64(try inode.u32(104)) | (has64Bit ? Int64(try inode.u16(118)) << 32 : 0)
        if label == nil, place != 0 {
            let more = Fields(
                try source.bytes(at: try product(place, block, Self.what), count: Int(block)), Self.what)
            guard try more.u32(0) == 0xea02_0000 else { throw more.damaged }
            label = try Self.label(more, from: 32, valuesAt: 0)
        }
        return FileAttributes(
            permissions: node.mode & 0xfff, user: try inode.u16(2) | inode.u16(120) << 16,
            group: try inode.u16(24) | inode.u16(122) << 16, modified: Int64(try inode.u32(16)), label: label)
    }

    /// "security.selinux" of a list of attributes, whose values are counted from
    /// `valuesAt`.
    private static func label(_ list: Fields, from first: Int, valuesAt: Int) throws -> [UInt8]? {
        var at = first
        while at + 4 <= list.bytes.count, try list.u32(at) != 0 {
            let length = try list.u8(at)
            if try list.u8(at + 1) == 6, try list.text(at + 16, length) == "selinux" {
                // A value in an inode of its own is no label.
                guard try list.u32(at + 4) == 0 else { return nil }
                return Array(try list.slice(valuesAt + (try list.u16(at + 2)), try list.u32(at + 8)))
            }
            at += (16 + length + 3) & ~3
        }
        return nil
    }

    func replace(
        _ node: Node, _ old: [UInt8], with new: [UInt8], room: Range<Int64>, work: Work
    ) throws -> [Edit] {
        let unsupported = FirmwareImportError.unsupported(Self.what)
        guard node.mode & 0xf000 == 0x8000, node.isPlain, Int64(old.count) == node.size, new.count == old.count
        else { throw unsupported }
        var edits: [Edit] = []
        var blocks: Set<Int64> = []
        try map(node, budget: Self.budget) { start, place, count in
            guard start < node.size else { return }
            let range = Int(start)..<Int(min(start + count, node.size))
            for index in range where old[index] != new[index] {
                let offset = place + Int64(index - range.lowerBound)
                edits.append(Edit(offset: offset, bytes: [new[index]]))
                blocks.insert(offset / block)
            }
        }
        // A change in a hole has no place.
        guard edits.count == zip(old, new).reduce(0, { $0 + ($1.0 == $1.1 ? 0 : 1) }) else { throw unsupported }
        if node.isInline { return edits + (try checksum(node, edits)) }
        // No checksum of ext4 covers a file's data.
        if sharesBlocks, try isShared(blocks, besides: node, work: work) { throw unsupported }
        return edits
    }

    /// Whether another file has any of the blocks: a look at every inode.
    private func isShared(_ blocks: Set<Int64>, besides own: Node, work: Work) throws -> Bool {
        for number in 1...max(1, inodes) where number != own.number {
            try work.check()
            let node = try node(number)
            // Folders and files; a short link's target is where the map would be.
            guard node.links > 0, !node.isInline, [0x4000, 0x8000].contains(node.mode & 0xf000) else { continue }
            var isFound = false
            try map(node, budget: 1 << 20) { _, place, count in
                try work.check()
                let run = place / block..<(place + count) / block
                if !isFound { isFound = blocks.contains { run.contains($0) } }
            }
            if isFound { return true }
        }
        return false
    }

    /// The inode's checksum after the edits, which are in the inode.
    private func checksum(_ node: Node, _ edits: [Edit]) throws -> [Edit] {
        guard let checksumSeed else { return [] }
        var bytes = try source.bytes(at: node.place, count: Int(inodeSize))
        for edit in edits {
            let at = Int(edit.offset - node.place)
            bytes.replaceSubrange(at..<at + edit.bytes.count, with: edit.bytes)
        }
        let inode = Fields(bytes, Self.what)
        // The upper half is there where the inode's larger part reaches it.
        let isWhole = try inodeSize > 128 && inode.u16(128) >= 4
        for at in isWhole ? [124, 130] : [124] { bytes.replaceSubrange(at..<at + 2, with: [0, 0]) }
        let seed = crc32c(crc32c(checksumSeed, little(UInt32(node.number), 4)), try inode.slice(100, 4))
        let value = little(crc32c(seed, bytes), 4)
        return [Edit(offset: node.place + 124, bytes: Array(value[0..<2]))]
            + (isWhole ? [Edit(offset: node.place + 130, bytes: Array(value[2..<4]))] : [])
    }

    func entries(_ node: Node) throws -> [String: Int64] {
        let data = Fields(try contents(node, limit: folderLimit), Self.what)
        var result: [String: Int64] = [:]
        // In the inode the parent's number is in the place of "." and "..".
        var at = node.isInline ? 4 : 0
        while at + 8 <= data.bytes.count {
            let length = try data.u16(at + 4)
            guard length >= 8, length % 4 == 0 else { throw data.damaged }
            let number = Int64(try data.u32(at))
            let count = try data.u8(at + 6)
            if number != 0, count > 0 {
                guard count + 8 <= length else { throw data.damaged }
                result[String(decoding: try data.slice(at + 8, count), as: UTF8.self)] = number
            }
            at += length
        }
        return result
    }
}

// MARK: - EROFS

/// EROFS with all its compressed layouts up to Linux 6.14, on one device.
private final class Erofs: FileSystem {
    struct Node {
        /// Where the inode begins, its own size and that of its attributes.
        var place: Int64
        var headSize: Int64
        var layout: Int
        var mode: Int
        var size: Int64
        var value: Int
    }

    private struct Extent {
        enum Data {
            case raw(interlaced: Bool)
            case packed(Int)
            case fragment
        }

        var start: Int64
        var end: Int64
        var data: Data
        /// Where the stored bytes are: in the image, or in the packed file.
        var place: Int64
        var stored: Int
    }

    private static let what = "EROFS"
    private static let largestExtent: Int64 = 16 << 20
    private let source: ByteSource
    private let blockBits: Int
    private var block: Int64 { 1 << Int64(blockBits) }
    private let metadata: Int64
    private let rootNumber: Int64
    private let packedNumber: Int64
    private let features: Int
    private var packed: (node: Node, extents: [Extent])?

    init(_ source: ByteSource) throws {
        self.source = source
        let header = Fields(try source.bytes(at: 1024, count: 128), Self.what)
        blockBits = try header.u8(12)
        guard (9...16).contains(blockBits) else { throw header.damaged }
        features = try header.u32(80)
        // Everything up to shared attribute prefixes; not 48-bit addresses or
        // compressed metadata.
        guard features & ~0x7f == 0 else { throw FirmwareImportError.unsupported(Self.what) }
        rootNumber = Int64(try header.u16(14))
        metadata = Int64(try header.u32(40)) << Int64(blockBits)
        packedNumber = try header.u64(96)
    }

    private var damaged: FirmwareImportError { .damaged(Self.what) }

    func root() throws -> Node { try node(rootNumber) }

    func node(_ number: Int64) throws -> Node {
        let place = metadata + (try product(number, 32, Self.what))
        let head = Fields(try source.prefix(at: place, 64), Self.what)
        let format = try head.u16(0)
        let isLong = format & 1 != 0
        let attributes = Int64(try head.u16(2))
        return Node(
            place: place, headSize: (isLong ? 64 : 32) + (attributes == 0 ? 0 : 12 + 4 * (attributes - 1)),
            layout: format >> 1 & 7,
            mode: try head.u16(4), size: isLong ? try head.u64(8) : Int64(try head.u32(8)), value: try head.u32(16))
    }

    func isFolder(_ node: Node) -> Bool { node.mode & 0xf000 == 0x4000 }
    func isFile(_ node: Node) -> Bool { node.mode & 0xf000 == 0x8000 }

    func contents(_ node: Node, limit: Int) throws -> [UInt8] {
        guard node.size <= Int64(limit) else { throw damaged }
        guard node.size > 0 else { return [] }
        switch node.layout {
        case 0: return try source.bytes(at: Int64(node.value) << Int64(blockBits), count: Int(node.size))
        case 2:
            // The last block's part follows the inode.
            let tail = node.size % block
            // A file that fits there has no block, and an address without meaning.
            let front =
                node.size == tail
                ? [] : try source.bytes(at: Int64(node.value) << Int64(blockBits), count: Int(node.size - tail))
            return front + (try source.bytes(at: node.place + node.headSize, count: Int(tail)))
        case 4:
            var result: [UInt8] = []
            try chunks(node) { _, place, count in
                result +=
                    try place.map { try source.bytes(at: $0, count: Int(count)) }
                    ?? [UInt8](repeating: 0, count: Int(count))
            }
            return result
        case 1, 3: return try read(try extents(node), 0, Int(node.size))
        default: throw FirmwareImportError.unsupported(Self.what)
        }
    }

    func entries(_ node: Node) throws -> [String: Int64] {
        let data = Fields(try contents(node, limit: folderLimit), Self.what)
        var result: [String: Int64] = [:]
        for start in stride(from: 0, to: data.bytes.count, by: Int(block)) {
            let end = min(start + Int(block), data.bytes.count)
            let first = try data.u16(start + 8)
            guard first >= 12, first % 12 == 0, first <= end - start else { throw damaged }
            for index in 0..<first / 12 {
                let entry = start + index * 12
                let name = start + (try data.u16(entry + 8))
                let next = index + 1 < first / 12 ? start + (try data.u16(entry + 20)) : end
                guard name <= next, next <= end else { throw damaged }
                result[try data.text(name, next - name)] = try data.u64(entry)
            }
        }
        return result
    }

    func stream(_ node: Node) throws -> ByteSource {
        func plain(_ parts: [(start: Int64, place: Int64, count: Int64)]) throws -> ByteSource {
            try SegmentSource(
                size: node.size,
                segments: parts.map { .init(start: $0.start, length: $0.count, source: 0, value: $0.place) },
                sources: [source], what: Self.what)
        }
        let first = Int64(node.value) << Int64(blockBits)
        guard node.size > 0 else { return try plain([]) }
        switch node.layout {
        case 0: return try plain([(0, first, node.size)])
        case 2:
            let tail = node.size % block
            return try plain([
                (0, node.size == tail ? 0 : first, node.size - tail),
                (node.size - tail, node.place + node.headSize, tail),
            ])
        case 4:
            var parts: [(start: Int64, place: Int64, count: Int64)] = []
            try chunks(node) { start, place, count in
                if let place { parts.append((start, place, count)) }
            }
            return try plain(parts)
        case 1, 3: return try Unpacked(self, node.size, try extents(node))
        default: throw FirmwareImportError.unsupported(Self.what)
        }
    }

    /// A compressed file, of which one extent at a time is in memory.
    private final class Unpacked: ByteSource {
        let size: Int64
        private let system: Erofs
        private let extents: [Extent]
        private var index = 0
        private var held: (index: Int, bytes: [UInt8])?

        init(_ system: Erofs, _ size: Int64, _ extents: [Extent]) throws {
            self.system = system
            self.size = size
            self.extents = extents
            var end: Int64 = 0
            for extent in extents {
                guard extent.start == end, extent.end > end else { throw system.damaged }
                end = extent.end
            }
            guard end == size else { throw system.damaged }
        }

        func fill(_ buffer: UnsafeMutableRawBufferPointer, at offset: Int64) throws {
            var done = 0
            while done < buffer.count {
                let position = offset + Int64(done)
                if !(extents[index].start..<extents[index].end).contains(position) {
                    var low = 0
                    var high = extents.count
                    while low + 1 < high {
                        let middle = (low + high) / 2
                        if extents[middle].start <= position { low = middle } else { high = middle }
                    }
                    index = low
                }
                let extent = extents[index]
                let inside = position - extent.start
                let count = Int(min(Int64(buffer.count - done), extent.end - position))
                if case .fragment = extent.data {
                    let part = try system.packedBytes(extent.place + inside, count)
                    part.withUnsafeBytes { _ = memcpy(buffer.baseAddress! + done, $0.baseAddress!, count) }
                } else {
                    if held?.index != index {
                        held = nil
                        held = (index, try system.unpack(extent, Int(extent.end - extent.start)))
                    }
                    held?.bytes.withUnsafeBytes {
                        _ = memcpy(buffer.baseAddress! + done, $0.baseAddress! + Int(inside), count)
                    }
                }
                done += count
            }
        }
    }

    func attributes(_ node: Node) throws -> FileAttributes {
        let inode = Fields(try source.prefix(at: node.place, 64), Self.what)
        let header = Fields(try source.bytes(at: 1024, count: 128), Self.what)
        let isLong = try inode.u16(0) & 1 != 0
        var result = FileAttributes(
            permissions: node.mode & 0xfff, user: isLong ? try inode.u32(24) : try inode.u16(24),
            group: isLong ? try inode.u32(28) : try inode.u16(26),
            // A short inode has the time of the whole image.
            modified: isLong ? try inode.u64(32) : try header.u64(24), label: nil)
        let count = node.headSize - (isLong ? 64 : 32)
        guard count > 0 else { return result }
        let list = Fields(
            try source.bytes(at: node.place + (isLong ? 64 : 32), count: Int(count)), Self.what)
        func label(_ list: Fields, _ at: Int) throws -> [UInt8]? {
            let length = try list.u8(at)
            guard try list.u8(at + 1) == 6, try list.text(at + 4, length) == "selinux" else { return nil }
            return Array(try list.slice(at + 4 + length, try list.u16(at + 2)))
        }
        // Those that many files have are elsewhere, by their number.
        let shared = try list.u8(4)
        let table = Int64(try header.u32(44)) << Int64(blockBits)
        for index in 0..<shared where result.label == nil {
            let place = table + Int64(try list.u32(12 + index * 4)) * 4
            result.label = try label(Fields(try source.prefix(at: place, 1024), Self.what), 0)
        }
        var at = 12 + shared * 4
        while result.label == nil, at + 4 <= list.bytes.count, try list.u32(at) != 0 {
            result.label = try label(list, at)
            at += (4 + (try list.u8(at)) + (try list.u16(at + 2)) + 3) & ~3
        }
        return result
    }

    /// Calls `body` with each part of a file of chunks, whose place is nil for a
    /// hole.
    private func chunks(_ node: Node, _ body: (Int64, Int64?, Int64) throws -> Void) throws {
        let bits = Int64(blockBits + node.value & 0x1f)
        let hasIndexes = node.value & 0x20 != 0
        guard bits <= 40 else { throw damaged }
        let width = hasIndexes ? 8 : 4
        let table = roundUp(node.place + node.headSize, to: Int64(width))
        for index in 0..<((node.size - 1) >> bits) + 1 {
            let entry = Fields(try source.bytes(at: table + index * Int64(width), count: width), Self.what)
            let address = try entry.u32(hasIndexes ? 4 : 0)
            let count = min(1 << bits, node.size - index << bits)
            if address != 0xffff_ffff, hasIndexes, try entry.u16(2) != 0 {
                throw FirmwareImportError.unsupported(Self.what)
            }
            try body(index << bits, address == 0xffff_ffff ? nil : Int64(address) << Int64(blockBits), count)
        }
    }

    /// A copy of the file in the room behind the image, for which the inode
    /// becomes that of a flat file. It serves every layout, and what the file
    /// had before, which others can share, stays as it is.
    func replace(
        _ node: Node, _ old: [UInt8], with new: [UInt8], room: Range<Int64>, work: Work
    ) throws -> [Edit] {
        let start = roundUp(room.lowerBound, to: block)
        let end = start + roundUp(Int64(new.count), to: block)
        let header = Fields(try source.bytes(at: 1024, count: 128), Self.what)
        // With other devices a block's number may not be a place in this one.
        guard node.mode & 0xf000 == 0x8000, !new.isEmpty, end <= room.upperBound, try header.u16(86) == 0,
            end >> Int64(blockBits) < 0xffff_ffff
        else { throw FirmwareImportError.unsupported(Self.what) }
        let format = try Fields(try source.bytes(at: node.place, count: 2), Self.what).u16(0)
        var edits = [
            Edit(offset: start, bytes: new),
            // The layout is in bits 1 to 3; 0 is flat, without a tail behind the inode.
            Edit(offset: node.place, bytes: little(UInt32(format & ~0xe), 2)),
            Edit(offset: node.place + 16, bytes: little(UInt32(start >> Int64(blockBits)), 4)),
        ]
        if Int64(new.count) != node.size {
            edits.append(Edit(offset: node.place + 8, bytes: little(UInt32(new.count), 4)))
        }
        // Bits 32 to 47 of a block's number; in a short inode mostly the links.
        if format & 0x11 != 0 { edits.append(Edit(offset: node.place + 6, bytes: [0, 0])) }
        edits.append(Edit(offset: 1024 + 36, bytes: little(UInt32(end >> Int64(blockBits)), 4)))
        // The superblock's checksum covers its whole block, inodes there too.
        if try header.u32(8) & 1 != 0 {
            var bytes = try source.bytes(at: 1024, count: Int(block > 1024 ? block - 1024 : block))
            for edit in edits {
                for (index, byte) in edit.bytes.enumerated() {
                    let at = edit.offset + Int64(index) - 1024
                    if at >= 0, at < Int64(bytes.count) { bytes[Int(at)] = byte }
                }
            }
            // As if it began with the magic number and an empty checksum.
            edits.append(Edit(offset: 1024 + 4, bytes: little(crc32c(0x5045_b54a, bytes[8...]), 4)))
        }
        return edits
    }

    // MARK: Compressed files

    private struct Cluster {
        /// 0 plain, 1 and 3 the two compressed heads, 2 goes on.
        var type: Int
        var offset: Int
        /// The stored blocks of the extent before, where this one tells.
        var blocks: Int?
        var address: Int
    }

    private func extents(_ node: Node) throws -> [Extent] {
        let start = roundUp(node.place + node.headSize, to: 8)
        let header = Fields(try source.bytes(at: start, count: 8), Self.what)
        let flags = try header.u16(4)
        let algorithms = try header.u8(6)
        let bits = try header.u8(7)
        if bits & 0x80 != 0 {
            // The whole file is in the packed one.
            let place = try header.raw64(0) ^ 1 << 63
            guard place <= UInt64(largestNumber) else { throw damaged }
            return [Extent(start: 0, end: node.size, data: .fragment, place: Int64(place), stored: 0)]
        }
        let shift = Int64(blockBits + bits & 7)
        let count = (node.size + (1 << shift) - 1) >> shift
        guard count <= 4 << 20 else { throw damaged }
        let (clusters, tail) =
            node.layout == 1
            ? try fullIndex(start + 16, Int(count), Int(shift))
            : try compactIndex(start + 8, Int(count), Int(shift), flags)

        var heads: [(index: Int, start: Int64)] = []
        for (index, cluster) in clusters.enumerated() where cluster.type != 2 {
            guard cluster.offset < 1 << shift else { throw damaged }
            let start = Int64(index) << shift + Int64(cluster.offset)
            // The last cluster can only mark the end of what is before it.
            if start < node.size { heads.append((index, start)) }
        }
        guard heads.first?.start == 0 else { throw damaged }
        var result: [Extent] = []
        for (number, head) in heads.enumerated() {
            let cluster = clusters[head.index]
            let isLast = number == heads.count - 1
            let end = isLast ? node.size : min(node.size, heads[number + 1].start)
            guard head.start <= end else { throw damaged }
            if head.start == end { continue }
            var extent = Extent(
                start: head.start, end: end, data: .raw(interlaced: flags & 0x10 != 0),
                place: Int64(cluster.address) << Int64(blockBits),
                stored: Int(1 << shift))
            if cluster.type != 0 { extent.data = .packed(cluster.type == 1 ? algorithms & 15 : algorithms >> 4) }
            if head.index + 1 < clusters.count, let blocks = clusters[head.index + 1].blocks {
                extent.stored = blocks << blockBits
            }
            if isLast, flags & 8 != 0 {
                extent.place = tail
                extent.stored = try header.u16(2)
            } else if isLast, flags & 0x20 != 0 {
                extent.data = .fragment
                extent.place = Int64(try header.u32(0)) + (node.layout == 1 ? Int64(cluster.address) << 32 : 0)
                guard extent.place <= largestNumber else { throw damaged }
            }
            result.append(extent)
        }
        return result
    }

    /// Eight bytes for each cluster. Also returns where the index ends, which
    /// is where a tail kept in it begins.
    private func fullIndex(_ start: Int64, _ count: Int, _ shift: Int) throws -> ([Cluster], Int64) {
        let table = Fields(try source.bytes(at: start, count: count * 8), Self.what)
        let clusters = try (0..<count).map { index in
            let entry = index * 8
            let type = try table.u16(entry) & 3
            var cluster = Cluster(
                type: type, offset: try table.u16(entry + 2), blocks: nil, address: try table.u32(entry + 4))
            if type == 2 {
                let delta = try table.u16(entry + 4)
                if delta & 0x800 != 0 { cluster.blocks = delta & 0x7ff }
            }
            return cluster
        }
        return (clusters, start + Int64(count) * 8)
    }

    /// Packs of 2 clusters in 8 bytes or 16 in 32, each with one address.
    private func compactIndex(_ start: Int64, _ count: Int, _ shift: Int, _ flags: Int) throws -> ([Cluster], Int64) {
        let isBig = flags & 6 != 0
        let first = min(count, Int((32 - start % 32) / 4 & 7))
        let small = flags & 1 != 0 && shift <= 12 ? (count - first) / 16 * 16 : 0
        var clusters: [Cluster] = []
        clusters.reserveCapacity(count + 16)
        var at = start
        let lowBits = max(shift, 12)
        while clusters.count < count {
            let isSmall = clusters.count >= first && clusters.count < first + small
            let number = isSmall ? 16 : 2
            let size = isSmall ? 32 : 8
            let width = (size - 4) * 8 / number
            guard lowBits + 2 <= width else { throw damaged }
            let pack = Fields(try source.prefix(at: at, size) + [0, 0, 0, 0], Self.what)
            let values = try (0..<number).map { index in
                let bit = index * width
                let value = try pack.u32(bit / 8) >> (bit & 7)
                return (low: value & (1 << lowBits - 1), type: value >> lowBits & 3)
            }
            let address = try pack.u32(size - 4)
            for index in 0..<number {
                var cluster = Cluster(type: values[index].type, offset: values[index].low, blocks: nil, address: 0)
                if cluster.type == 2 {
                    if values[index].low & 0x800 != 0 { cluster.blocks = values[index].low & 0x7ff }
                } else {
                    // The pack's address is that of its first stored extent.
                    var blocks = isBig ? 0 : 1
                    var before = index
                    while before > 0 {
                        before -= 1
                        let value = values[before]
                        if value.type == 2 {
                            if !isBig {
                                before -= value.low
                                if before >= 0 { blocks += 1 }
                            } else if value.low & 0x800 != 0 {
                                before -= 1
                                blocks += value.low & 0x7ff
                            } else {
                                guard value.low > 1 else { throw damaged }
                                before -= value.low - 2
                            }
                        } else {
                            blocks += 1
                        }
                    }
                    cluster.address = (address + blocks) & 0xffff_ffff
                }
                clusters.append(cluster)
            }
            at += Int64(size)
        }
        clusters.removeLast(clusters.count - count)
        return (clusters, at)
    }

    /// `count` bytes of a file from `offset`.
    private func read(_ extents: [Extent], _ offset: Int64, _ count: Int) throws -> [UInt8] {
        let end = offset + Int64(count)
        var result: [UInt8] = []
        result.reserveCapacity(count)
        for extent in extents where extent.end > offset && extent.start < end {
            guard extent.start <= offset + Int64(result.count) else { throw damaged }
            let from = max(extent.start, offset) - extent.start
            let to = min(extent.end, end) - extent.start
            if case .fragment = extent.data {
                result += try packedBytes(extent.place + from, Int(to - from))
            } else {
                result += try unpack(extent, Int(to))[Int(from)...]
            }
        }
        guard result.count == count else { throw damaged }
        return result
    }

    private func packedBytes(_ offset: Int64, _ count: Int) throws -> [UInt8] {
        if packed == nil {
            guard packedNumber != 0 else { throw damaged }
            let node = try node(packedNumber)
            packed = (node, node.layout == 1 || node.layout == 3 ? try extents(node) : [])
        }
        guard let packed, offset <= packed.node.size, Int64(count) <= packed.node.size - offset else { throw damaged }
        if packed.extents.isEmpty {
            // Stored plainly, with its last part perhaps behind the inode.
            let whole = packed.node.size - (packed.node.layout == 2 ? packed.node.size % block : 0)
            guard packed.node.layout == 0 || packed.node.layout == 2 else {
                throw FirmwareImportError.unsupported(Self.what)
            }
            var result: [UInt8] = []
            let end = offset + Int64(count)
            if offset < whole {
                result = try source.bytes(
                    at: Int64(packed.node.value) << Int64(blockBits) + offset, count: Int(min(end, whole) - offset))
            }
            if end > whole {
                let from = max(offset, whole)
                result += try source.bytes(
                    at: packed.node.place + packed.node.headSize + from - whole, count: Int(end - from))
            }
            return result
        }
        // A fragment of the packed file would point at itself.
        for extent in packed.extents {
            if case .fragment = extent.data { throw damaged }
        }
        return try read(packed.extents, offset, count)
    }

    /// The first `count` bytes of an extent.
    private func unpack(_ extent: Extent, _ count: Int) throws -> [UInt8] {
        guard Int64(count) <= Self.largestExtent, extent.stored <= 4 << 20 else { throw damaged }
        let input = try source.bytes(at: extent.place, count: extent.stored)
        switch extent.data {
        case .fragment: throw damaged
        case .raw(let interlaced):
            guard count <= input.count else { throw damaged }
            let skip = Int(extent.start % block)
            guard interlaced, input.count == Int(block), skip > 0 else { return Array(input[0..<count]) }
            // The bytes keep their place in the block and wrap around its end.
            let right = min(input.count - skip, count)
            return Array(input[skip..<skip + right] + input[0..<count - right])
        case .packed(let algorithm):
            // The stored bytes end with the extent's last block.
            let zeros = features & 1 != 0 ? input.prefix { $0 == 0 }.count : 0
            let data = Array(input[zeros...])
            var output = [UInt8](repeating: 0, count: count)
            let produced: Int
            switch algorithm {
            case 0: produced = fw_lz4_block(data, data.count, &output, count, 0, 1)
            case 1: produced = fw_microlzma_block(data, data.count, &output, count)
            case 2: produced = fw_deflate_block(data, data.count, &output, count, 1)
            case 3: produced = fw_zstd_block(data, data.count, &output, count, 1)
            default: throw FirmwareImportError.unsupported(Self.what)
            }
            guard produced == count else { throw damaged }
            return output
        }
    }
}
