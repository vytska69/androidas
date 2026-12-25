// SPDX-License-Identifier: GPL-2.0-or-later

import CFirmware
import Foundation

/// The read-only system disk and its layout, as
/// `android/lineage-24/tools/ubd-disk.py` makes them from
/// `android/lineage-24/support/image/disk-policy.json`: one raw GPT image,
/// every partition exactly its image rounded up to 4 KiB, packed one behind
/// the other.
struct SystemDisk {
    struct Partition {
        var name: String
        var start: Int64
        /// What the layout records as the image; the partition is that rounded up.
        var imageBytes: Int64
        /// The image's own size, less than `imageBytes` where there is room for
        /// a larger one. Zeros follow it.
        var contentBytes: Int64
        var source: ByteSource
        /// What the image's SHA-256 has to be, where that is known.
        var expected: [UInt8]?
        /// Where the free room begins, where that is not the image's end: a
        /// partition of a finished system disk is one image with its room.
        var free: Int64?
        /// What was written over the image since, in this order.
        var changes: [Change] = []
        var size: Int64 { roundUp(imageBytes, to: SystemDisk.alignment) }
        /// What is still free behind the image and its changes, in the partition.
        var room: Range<Int64> {
            let end = changes.map { $0.offset + Int64($0.new.count) - start }.max() ?? 0
            return min(size, max(free ?? contentBytes, end))..<size
        }
    }

    struct Change {
        /// In the disk.
        var offset: Int64
        var old: [UInt8]
        var new: [UInt8]
    }

    static let alignment: Int64 = 4096
    static let sector: Int64 = 512
    static let entryCount = 128
    static let entrySize = 128
    private static let tableBytes = Int64(entryCount * entrySize)
    private static let largestPartition: Int64 = 16 << 30
    static let diskGuid = "358779df-968e-55bb-b626-1c9aea73298d"
    static let typeGuid = "0fc63daf-8483-4772-8e79-3d69d8477de4"
    /// The disk policy's partitions in its order.
    static let policy: [(name: String, guid: String)] = [
        ("init_boot", "5c438c71-20cd-5a5a-b057-f473040f149c"),
        ("recovery", "63b8ab73-87d1-5eb2-9fee-e1c4fd574d36"),
        ("system", "478179da-858a-572c-8130-e31643d17cd4"),
        ("system_ext", "b93c230a-1394-583f-8020-5bf49ba043cf"),
        ("product", "416cfbab-b208-5698-9d2b-b0535744aec3"),
        ("vendor", "70990669-bfb4-5ee7-b8b0-eb9a46e27953"),
        ("odm", "03ae4fa4-e900-55e8-9e6c-0f333b805171"),
    ]

    /// The data disk's template, which the host turns into each machine's disk.
    static var dataDisk: [String: Any] {
        func partition(_ name: String, _ start: Int64, _ size: Int64?, _ guid: String) -> [String: Any] {
            [
                "name": name, "start_bytes": start, "size_bytes": size.map { $0 as Any } ?? NSNull(),
                "type_guid": typeGuid,
                "unique_guid": guid,
            ]
        }
        return [
            "layout_version": 1, "alignment_bytes": 1 << 20, "partition_entry_count": entryCount,
            "disk_guid": "6917c8fc-d2af-5438-8fec-68f845a8d595", "trailing_free_bytes": 1 << 20,
            "capacity_gib": ["minimum": 4, "default": 8, "maximum": 128],
            "partitions": [
                partition("misc", 1 << 20, 1 << 20, "0c75e9c7-83e5-5561-b210-8392111fdb97"),
                partition("metadata", 2 << 20, 16 << 20, "936c6b70-34c2-5de7-94cf-ea7180856311"),
                partition("userdata", 64 << 20, nil, "523abb36-1f98-5d08-92d0-31c3c8a47304"),
            ],
        ]
    }

    private(set) var partitions: [Partition]
    private(set) var size: Int64

    /// `room` is the size of an image that `replace` may put in a partition's
    /// place later.
    init(_ images: [(name: String, source: ByteSource, expected: [UInt8]?)], room: [String: Int64] = [:]) throws {
        var at = Self.firstPlace
        var result: [Partition] = []
        for image in images {
            guard image.source.size > 0, image.source.size <= Self.largestPartition else {
                throw FirmwareImportError.unsupported("\(image.name): size")
            }
            let larger = room[image.name].map { roundUp(max($0, image.source.size), to: Self.alignment) }
            let partition = Partition(
                name: image.name, start: at, imageBytes: larger ?? image.source.size,
                contentBytes: image.source.size, source: image.source, expected: image.expected)
            at += partition.size
            result.append(partition)
        }
        guard result.count <= Self.entryCount else { throw FirmwareImportError.unsupported("partition count") }
        partitions = result
        size = Self.size(partitionsEnd: at)
    }

    /// Partitions that are in their places already: one behind the other from the
    /// table on, as the runtime wants every disk.
    init(placed: [Partition]) throws {
        var at = Self.firstPlace
        for partition in placed {
            guard partition.start == at, partition.imageBytes > 0, partition.contentBytes <= partition.size,
                partition.size <= Self.largestPartition
            else { throw FirmwareImportError.unsupported("\(partition.name): place") }
            at += partition.size
        }
        guard placed.count <= Self.entryCount else { throw FirmwareImportError.unsupported("partition count") }
        partitions = placed
        size = Self.size(partitionsEnd: at)
    }

    static var firstPlace: Int64 { roundUp(2 * sector + tableBytes, to: alignment) }

    private static func size(partitionsEnd end: Int64) -> Int64 {
        roundUp(end + tableBytes + sector, to: alignment)
    }

    /// The disk's size with an image of another size in the last partition.
    func size(lastImage bytes: Int64) -> Int64 {
        Self.size(partitionsEnd: (partitions.last?.start ?? 0) + roundUp(bytes, to: Self.alignment))
    }

    /// Fits the last partition and the tables to an image that the file has in its
    /// place already.
    mutating func resizeLast(_ name: String, imageBytes: Int64, file: OutputFile) throws {
        guard let index = partitions.indices.last, partitions[index].name == name,
            imageBytes > 0, imageBytes <= Self.largestPartition
        else { throw FirmwareImportError.unsupported("\(name): size") }
        partitions[index].imageBytes = imageBytes
        partitions[index].contentBytes = imageBytes
        partitions[index].expected = nil
        size = size(lastImage: imageBytes)
        // Shorter first: nothing of what was there stays behind the image.
        try file.resize(partitions[index].start + imageBytes)
        try writeTables(file)
    }

    /// Writes the last partition's own image again over whatever is there.
    func restoreLast(_ name: String, file: OutputFile, work: Work) throws {
        guard let last = partitions.last, last.name == name else { return }
        try file.resize(last.start)
        try file.resize(size)
        try write(name, to: file, work: work)
        try writeTables(file)
    }

    /// Puts another image in a partition that has the room for it.
    mutating func replace(_ name: String, with source: ByteSource, expected: [UInt8]) throws {
        guard let index = partitions.firstIndex(where: { $0.name == name }),
            source.size <= partitions[index].imageBytes
        else { throw FirmwareImportError.unsupported("\(name): size") }
        partitions[index].contentBytes = source.size
        partitions[index].source = source
        partitions[index].expected = expected
    }

    /// Writes over a partition that is on the disk already. The offsets are the
    /// partition's.
    mutating func edit(_ name: String, _ edits: [Edit], written: ByteSource, file: OutputFile) throws {
        guard let index = partitions.firstIndex(where: { $0.name == name }) else { return }
        let start = partitions[index].start
        let place = try written.slice(start, partitions[index].size, name)
        for edit in edits {
            let old = try place.bytes(at: edit.offset, count: edit.bytes.count)
            try edit.bytes.withUnsafeBytes { try file.write($0, at: start + edit.offset) }
            partitions[index].changes.append(Change(offset: start + edit.offset, old: old, new: edit.bytes))
        }
    }

    /// The policy's GUID, or for a brand's own partition one made from its
    /// name, which is the same in every import.
    static func guid(_ name: String) throws -> String {
        if let known = policy.first(where: { $0.name == name }) { return known.guid }
        var bytes = Array(try Digest.sha256(Array("andarium-import-partition:\(name)".utf8))[0..<16])
        bytes[6] = bytes[6] & 0x0f | 0x80
        bytes[8] = bytes[8] & 0x3f | 0x80
        let text = hex(bytes)
        var parts: [Substring] = []
        var rest = text[...]
        for count in [8, 4, 4, 4, 12] {
            parts.append(rest.prefix(count))
            rest = rest.dropFirst(count)
        }
        return parts.joined(separator: "-")
    }

    // MARK: GPT

    private static func little(_ value: Int64, _ count: Int) -> [UInt8] {
        (0..<count).map { UInt8(truncatingIfNeeded: value >> Int64(8 * $0)) }
    }

    /// The mixed-endian form of a GUID on disk.
    private static func bytes(_ guid: String) -> [UInt8] {
        guard let value = UUID(uuidString: guid)?.uuid else { return [UInt8](repeating: 0, count: 16) }
        return [
            value.3, value.2, value.1, value.0, value.5, value.4, value.7, value.6, value.8, value.9, value.10,
            value.11, value.12,
            value.13, value.14, value.15,
        ]
    }

    /// The first 34 sectors and the last 33.
    func table() throws -> (front: [UInt8], back: [UInt8]) {
        let sectors = size / Self.sector
        let tableSectors = Self.tableBytes / Self.sector
        var entries: [UInt8] = []
        for partition in partitions {
            var name = partition.name.utf16.flatMap { Self.little(Int64($0), 2) }
            name += [UInt8](repeating: 0, count: 72 - name.count)
            entries += Self.bytes(Self.typeGuid) + Self.bytes(try Self.guid(partition.name))
            entries += Self.little(partition.start / Self.sector, 8)
            entries += Self.little((partition.start + partition.size) / Self.sector - 1, 8)
            entries += [UInt8](repeating: 0, count: 8) + name
        }
        entries += [UInt8](repeating: 0, count: Int(Self.tableBytes) - entries.count)
        let entriesCRC = Int64(fw_crc32(0, entries, entries.count))

        func header(at current: Int64, other: Int64, entriesAt: Int64) -> [UInt8] {
            var header = Array("EFI PART".utf8) + Self.little(0x10000, 4) + Self.little(92, 4) + Self.little(0, 8)
            header += Self.little(current, 8) + Self.little(other, 8) + Self.little(2 + tableSectors, 8)
            header += Self.little(sectors - tableSectors - 2, 8) + Self.bytes(Self.diskGuid) + Self.little(entriesAt, 8)
            header +=
                Self.little(Int64(Self.entryCount), 4) + Self.little(Int64(Self.entrySize), 4)
                + Self.little(entriesCRC, 4)
            header.replaceSubrange(16..<20, with: Self.little(Int64(fw_crc32(0, header, header.count)), 4))
            return header + [UInt8](repeating: 0, count: Int(Self.sector) - header.count)
        }
        var mbr = [UInt8](repeating: 0, count: Int(Self.sector))
        mbr.replaceSubrange(
            446..<462,
            with: [0, 0, 2, 0, 0xee, 0xff, 0xff, 0xff] + Self.little(1, 4)
                + Self.little(min(sectors - 1, 0xffff_ffff), 4))
        mbr[510] = 0x55
        mbr[511] = 0xaa
        return (
            mbr + header(at: 1, other: sectors - 1, entriesAt: 2) + entries,
            entries + header(at: sectors - 1, other: 1, entriesAt: sectors - tableSectors - 1)
        )
    }

    // MARK: Writing

    /// Writes the disk once, from front to back, but for the partition named
    /// `later`, which `write(_:to:work:)` writes. The file is made at its full
    /// size, so what is zero is not written.
    func write(_ file: OutputFile, later: String? = nil, work: Work) throws {
        try writeTables(file)
        for partition in partitions where partition.name != later {
            try write(partition.name, to: file, work: work)
        }
        try file.synchronize()
    }

    func writeTables(_ file: OutputFile) throws {
        try file.resize(size)
        let (front, back) = try table()
        try front.withUnsafeBytes { try file.write($0, at: 0) }
        try back.withUnsafeBytes { try file.write($0, at: size - Int64(back.count)) }
    }

    /// Writes a partition over what the file has in its place, zeros too.
    func overwrite(_ name: String, in file: OutputFile, written: ByteSource, work: Work) throws {
        try write(name, to: file, work: work, zeros: true)
        for partition in partitions where partition.name == name {
            var at = partition.start + partition.contentBytes
            let rest = try written.slice(at, partition.size - partition.contentBytes, name)
            try readAll(rest, count: rest.size, work: work) { part in
                if fw_is_zero(part.baseAddress, part.count) == 0 {
                    let zeros = [UInt8](repeating: 0, count: part.count)
                    try zeros.withUnsafeBytes { try file.write($0, at: at) }
                }
                at += Int64(part.count)
            }
        }
    }

    func write(_ name: String, to file: OutputFile, work: Work, zeros: Bool = false) throws {
        for partition in partitions where partition.name == name {
            work.rename(.partition(name))
            var at = partition.start
            try readAll(partition.source, count: partition.contentBytes, work: work) { part in
                if zeros || fw_is_zero(part.baseAddress, part.count) == 0 { try file.write(part, at: at) }
                at += Int64(part.count)
            }
        }
    }

    /// Reads the written disk back: every partition against what it had to be
    /// before its changes, and the digests the layout records.
    func digests(_ written: ByteSource, work: Work) throws -> (disk: String, partitions: [String]) {
        let whole = try Digest.sha256()
        var results: [String] = []
        var at: Int64 = 0
        func pass(_ end: Int64, _ parts: [Digest], image: Digest? = nil, changes: [Change] = []) throws {
            let source = try written.slice(at, end - at, "system.img")
            var place = at
            try readAll(source, count: end - at, work: work) { data in
                whole.update(data)
                for part in parts { part.update(data) }
                try Self.undo(changes, in: data, at: place) { image?.update($0) }
                place += Int64(data.count)
            }
            at = end
        }
        for partition in partitions {
            try pass(partition.start, [])
            // The layout's digest covers the zeros behind the image too.
            let digest = try Digest.sha256()
            let isPadded = partition.contentBytes < partition.size
            let isOther = isPadded || !partition.changes.isEmpty
            let image = isOther && partition.expected != nil ? try Digest.sha256() : nil
            try pass(
                partition.start + partition.contentBytes, [digest], image: image, changes: partition.changes)
            if isPadded { try pass(partition.start + partition.size, [digest], changes: partition.changes) }
            let value = digest.finish()
            if let expected = partition.expected, expected != image?.finish() ?? value {
                throw FirmwareImportError.damaged(partition.name)
            }
            results.append(hex(value))
        }
        try pass(size, [])
        return (hex(whole.finish()), results)
    }

    /// Gives `body` the data, which is at `place` of the disk, as it was before
    /// the changes. Every changed byte has to be what was written there.
    private static func undo(
        _ changes: [Change], in data: UnsafeRawBufferPointer, at place: Int64, _ body: (UnsafeRawBufferPointer) -> Void
    ) throws {
        let range = place..<place + Int64(data.count)
        let here = changes.filter { $0.offset < range.upperBound && $0.offset + Int64($0.new.count) > range.lowerBound }
        guard !here.isEmpty else { return body(data) }
        var copy = Array(data)
        // The last one first: a later change can be of the same bytes.
        for change in here.reversed() {
            for (index, byte) in change.new.enumerated() where range.contains(change.offset + Int64(index)) {
                let at = Int(change.offset + Int64(index) - place)
                guard copy[at] == byte else { throw FirmwareImportError.damaged("system.img") }
                copy[at] = change.old[index]
            }
        }
        copy.withUnsafeBytes(body)
    }

    func layout(disk: String, digests: [String]) throws -> Data {
        let entries: [[String: Any]] = try zip(partitions, digests).map { partition, digest in
            [
                "name": partition.name, "start_bytes": partition.start, "size_bytes": partition.size,
                "image_bytes": partition.imageBytes,
                "sha256": digest, "type_guid": Self.typeGuid, "unique_guid": try Self.guid(partition.name),
            ]
        }
        return try json([
            "schema_version": 2, "sector_size": Self.sector,
            "system_disk": [
                "size_bytes": size, "sha256": disk, "alignment_bytes": Self.alignment,
                "partition_entry_count": Self.entryCount,
                "disk_guid": Self.diskGuid, "partitions": entries,
            ] as [String: Any],
            "data_disk": Self.dataDisk,
        ])
    }
}

func json(_ object: [String: Any]) throws -> Data {
    guard
        let data = try? JSONSerialization.data(
            withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    else { throw FirmwareImportError.write("JSON") }
    return data + Data("\n".utf8)
}

/// The file being written. A full disk is told apart from any other failure.
final class OutputFile {
    private let descriptor: Int32
    private let url: URL
    private var name: String { url.lastPathComponent }
    private let needed: Int64
    private var unsynchronized = 0

    /// `needed` is what the whole import writes, for the message about space.
    /// The file is new, but for a copy that is to be changed.
    init(_ url: URL, needed: Int64, isCopy: Bool = false) throws {
        self.url = url
        self.needed = needed
        descriptor = open(url.path, O_WRONLY | (isCopy ? 0 : O_CREAT | O_EXCL) | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw FirmwareImportError.write(url.lastPathComponent) }
    }

    deinit {
        if descriptor >= 0 { close(descriptor) }
    }

    private func failure() -> FirmwareImportError {
        guard errno == ENOSPC || errno == EDQUOT else { return .write(name) }
        return .noSpace(needed: needed, free: freeSpace(url.deletingLastPathComponent()))
    }

    func resize(_ size: Int64) throws {
        guard ftruncate(descriptor, off_t(size)) == 0 else { throw failure() }
    }

    func write(_ data: UnsafeRawBufferPointer, at offset: Int64) throws {
        var done = 0
        while done < data.count {
            let count = pwrite(descriptor, data.baseAddress! + done, data.count - done, off_t(offset + Int64(done)))
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw failure() }
            done += count
        }
        // In steps, so the last one does not hold up cancelling.
        unsynchronized += data.count
        if unsynchronized >= 128 << 20 { try synchronize() }
    }

    func synchronize() throws {
        guard fsync(descriptor) == 0 else { throw failure() }
        unsynchronized = 0
    }
}
