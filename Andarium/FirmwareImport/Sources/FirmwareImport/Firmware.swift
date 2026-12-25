// SPDX-License-Identifier: GPL-2.0-or-later

import CFirmware
import Foundation

/// The partitions, or the whole release, found in the files the user chose.
struct Firmware {
    struct Partition {
        var source: ByteSource
        /// The SHA-256 the firmware states for the partition.
        var sha256: [UInt8]?
    }

    struct Release {
        var manifest: [UInt8]
        var layout: [UInt8]
        var commandLine: [UInt8]
        var disk: ByteSource
    }

    enum Content {
        case partitions([String: Partition])
        case release(Release)
    }

    var kind: FirmwareInfo.Kind
    var content: Content
    /// `META-INF/com/android/metadata` of an update package.
    var metadata: [String: String]
    var checks: [Check]

    /// Changes to the system's files that HyperOS's init mounts over them, after
    /// it looked for a signature in the partition's last bytes.
    static let patches = "mipatch"

    /// The order of the disk behind the system's own partitions.
    static func isExtra(_ name: String) -> Bool {
        ["mi_ext", "mi_product", patches, "prism", "optics"].contains(name) || name.hasPrefix("my_") && name.count > 3
    }

    static func isWanted(_ name: String) -> Bool {
        guard name.utf8.count <= 36,
            name.utf8.allSatisfy({ (0x61...0x7a).contains($0) || (0x30...0x39).contains($0) || $0 == 0x5f })
        else { return false }
        return ["system", "system_ext", "product"].contains(name) || isExtra(name)
    }

    init(_ files: [URL], work: Work) throws {
        guard let first = files.first else { throw FirmwareImportError.notFirmware("") }
        let search = Search(work)
        let sources = try files.map { ($0, try FileSource($0)) }
        // An unpacked super leaves an empty file for each partition of the other slot.
        let hasData = sources.contains { $0.1.size > 0 }
        for (file, source) in sources where source.size > 0 || !hasData {
            try search.file(file.lastPathComponent, source)
        }
        self = try search.result(first.lastPathComponent)
    }

    fileprivate init(kind: FirmwareInfo.Kind, content: Content, metadata: [String: String], checks: [Check]) {
        self.kind = kind
        self.content = content
        self.metadata = metadata
        self.checks = checks
    }
}

/// Collects what the files and the archives in them hold, then chooses.
private final class Search {
    private struct Piece {
        var number: Int
        var member: Member
    }

    private let work: Work
    private var release: Firmware.Release?
    private var payload: ByteSource?
    private var supers: [Piece] = []
    /// By the partition's name with its slot letter, if it has one.
    private var images: [String: [Piece]] = [:]
    private var lists: [String: Member] = [:]
    private var blocks: [String: Member] = [:]
    /// Images whose names say nothing.
    private var others: [Member] = []
    /// Whether there were images of `unwanted`.
    private var hasUnwanted = false
    private var metadata: [String: String] = [:]
    private var checks: [Check] = []
    private var isEncrypted = false

    init(_ work: Work) { self.work = work }

    // MARK: Looking

    /// One of the chosen files. Its content decides; the name helps.
    func file(_ name: String, _ source: ByteSource) throws {
        guard source.size > 0 else { throw FirmwareImportError.notFirmware(name) }
        let head = try source.prefix(512)
        if head.starts(with: Array("OPPOENCRYPT!".utf8)) || Self.isEncrypted(name) {
            throw FirmwareImportError.encrypted
        }
        if head.starts(with: [0x37, 0x7a, 0xbc, 0xaf]) { throw FirmwareImportError.unsupported("7z") }
        if head.starts(with: Array("Rar!".utf8)) { throw FirmwareImportError.unsupported("RAR") }
        if head.starts(with: Array("BZh".utf8)) { throw FirmwareImportError.unsupported("bzip2") }
        if try container(name, source, head, depth: 0, isCovered: false) { return }
        try add([Member(path: name, size: source.size, isCovered: false) { (source, nil) }], depth: 0)
    }

    private static func isEncrypted(_ name: String) -> Bool {
        let name = name.lowercased()
        return [".enc2", ".enc4", ".ofp", ".ops", ".ozip"].contains { name.hasSuffix($0) }
    }

    /// Whether the file is an archive or a payload, which is then taken in.
    private func container(_ name: String, _ source: ByteSource, _ head: [UInt8], depth: Int, isCovered: Bool) throws
        -> Bool
    {
        try work.check()
        if head.starts(with: [0x50, 0x4b, 3, 4]) || head.starts(with: [0x50, 0x4b, 5, 6]) {
            try add(try ZipArchive.members(source, name, work: work), depth: depth)
            return true
        }
        if head.starts(with: Payload.magic) {
            if payload == nil { payload = source }
            return true
        }
        if TarArchive.isTar(head) {
            if !isCovered, name.lowercased().hasSuffix(".md5"),
                let check = try TarArchive.checksum(source, name, work: work)
            {
                checks.append(check)
            }
            try add(try TarArchive.members(source, name, isCovered: isCovered, work: work), depth: depth)
            return true
        }
        // A compressed archive; a compressed image is opened when it is chosen.
        if head.starts(with: [0x1f, 0x8b]), !name.lowercased().hasSuffix(".img.gz") {
            let inner = try StreamSource(source, fw_format_gzip, size: nil, what: name, work: work)
            let head = try inner.prefix(512)
            if TarArchive.isTar(head) { return try container(name, inner, head, depth: depth, isCovered: true) }
        }
        return false
    }

    private static let endings = [".img", ".raw", ".ext4", ".lz4", ".gz", ".xz", ".zst"]
    private static let archives = [".zip", ".tar", ".tgz", ".tar.gz", ".tar.md5", ".md5"]

    /// Partitions with a file system that is not a system.
    private static let unwanted: Set<String> = [
        "vendor", "vendor_dlkm", "odm", "odm_dlkm", "system_dlkm", "system_other", "oem", "cust", "cache", "userdata",
        "metadata", "persist", "modem", "bluetooth", "dsp", "omr", "carrier",
    ]
    private static let slots = ["", "_a", "_b"]

    private static func withoutSlot(_ name: String) -> String {
        name.hasSuffix("_a") || name.hasSuffix("_b") ? String(name.dropLast(2)) : name
    }

    /// "system_a.img.lz4" is "system_a"; "super.img_sparsechunk.3" is "super", 3.
    private static func partition(_ file: String) -> (name: String, number: Int)? {
        var name = file.lowercased()
        var number = 0
        if let range = name.range(of: #"[._](img_)?(sparsechunk[._]?)?[0-9]+(\.img)?$"#, options: .regularExpression),
            name.contains("sparsechunk") || name.hasPrefix("super")
        {
            let digits = name[range].filter { ("0"..."9").contains($0) }
            guard let value = Int(digits) else { return nil }
            number = value
            name.removeSubrange(range)
            if !name.contains(".") { name += ".img" }
        }
        let whole = name
        while let ending = endings.first(where: { name.hasSuffix($0) }) { name.removeLast(ending.count) }
        guard name != whole else { return nil }
        return (name, number)
    }

    private func add(_ members: [Member], depth: Int) throws {
        try releaseFiles(members)
        // Samsung's second set of the same carrier files.
        let hasCarrier = members.contains { $0.name.hasPrefix("CSC_") }
        for member in members {
            try work.check()
            let name = member.name
            let lower = name.lowercased()
            if Self.isEncrypted(name) { isEncrypted = true; continue }
            if lower == "payload.bin" {
                if payload == nil { payload = try member.open().source }
            } else if member.path == "META-INF/com/android/metadata" {
                for line in String(decoding: try small(member, 1 << 20), as: UTF8.self).split(
                    whereSeparator: \.isNewline)
                {
                    let parts = line.split(separator: "=", maxSplits: 1)
                    if parts.count == 2, metadata[String(parts[0])] == nil {
                        metadata[String(parts[0])] = String(parts[1])
                    }
                }
            } else if lower.hasSuffix(".transfer.list") {
                keep(&lists, String(lower.dropLast(14)), member)
            } else if lower.hasSuffix(".new.dat.br") {
                keep(&blocks, String(lower.dropLast(11)), member)
            } else if lower.hasSuffix(".new.dat") {
                keep(&blocks, String(lower.dropLast(8)), member)
            } else if let (partition, number) = Self.partition(name) {
                let piece = Piece(number: number, member: member)
                if partition == "super" {
                    if !supers.contains(where: { $0.number == number }) { supers.append(piece) }
                } else if Firmware.isWanted(Self.withoutSlot(partition)) {
                    if images[partition]?.contains(where: { $0.number == number }) != true {
                        images[partition, default: []].append(piece)
                    }
                } else if Self.unwanted.contains(Self.withoutSlot(partition)) {
                    hasUnwanted = true
                } else if depth == 0 || lower.contains("system") || lower.contains("gsi") {
                    others.append(member)
                }
            } else if depth < 3, member.size > 1 << 20 || depth == 0,
                Self.archives.contains(where: { lower.hasSuffix($0) })
            {
                if ["BL_", "CP_"].contains(where: { name.hasPrefix($0) }) || hasCarrier && name.hasPrefix("HOME_CSC_") {
                    continue
                }
                let (source, check) = try member.open()
                let before = checks.count
                let found = try container(
                    name, source, try source.prefix(512), depth: depth + 1, isCovered: member.isCovered)
                // The checksum of the whole covers what was added from it.
                if found, let check { checks.replaceSubrange(before..., with: [check]) }
            } else if members.count == 1, depth == 0 {
                others.append(member)
            }
        }
    }

    private func keep(_ table: inout [String: Member], _ name: String, _ member: Member) {
        if Firmware.isWanted(name), table[name] == nil { table[name] = member }
    }

    private func small(_ member: Member, _ limit: Int) throws -> [UInt8] {
        let (source, check) = try member.open()
        let bytes = try source.contents(limit: limit, member.name)
        try check?.run()
        return bytes
    }

    private func releaseFiles(_ members: [Member]) throws {
        guard release == nil else { return }
        for manifest in members where manifest.name == "release-manifest.json" {
            func find(_ path: String) -> Member? { members.first { $0.path == manifest.folder + path } }
            guard let layout = find("guest/partition-layout.json"), let disk = find("guest/system.img"),
                let line = find("boot/kernel-command-line.txt")
            else { continue }
            // The layout has the disk's SHA-256, so the archive's own check adds nothing.
            release = Firmware.Release(
                manifest: try small(manifest, 8 << 20), layout: try small(layout, 1 << 20),
                commandLine: try small(line, 1 << 16),
                disk: try disk.open().source)
            return
        }
    }

    // MARK: Choosing

    func result(_ fileName: String) throws -> Firmware {
        if let release { return Firmware(kind: .release, content: .release(release), metadata: [:], checks: []) }
        var parts: [String: Firmware.Partition] = [:]
        var kind = FirmwareInfo.Kind.images
        func take(_ found: [String: Firmware.Partition], as new: FirmwareInfo.Kind) {
            if parts["system"] == nil, found["system"] != nil { kind = new }
            parts.merge(found) { first, _ in first }
        }
        if let payload {
            take(
                try Payload.partitions(payload, work: work, isWanted: Firmware.isWanted).mapValues {
                    Firmware.Partition(source: $0.source, sha256: $0.sha256)
                }, as: .payload)
        }
        if parts["system"] == nil, !supers.isEmpty {
            take(try superPartitions(try image(supers, "super.img")), as: .super)
        }
        if parts["system"] == nil {
            for (name, list) in lists.sorted(by: { $0.key < $1.key }) {
                guard let data = blocks[name] else { continue }
                take([name: Firmware.Partition(source: try blockImage(name, list, data), sha256: nil)], as: .images)
            }
        }
        for (name, pieces) in try imagesOfOneSlot().sorted(by: { $0.key < $1.key }) where parts[name] == nil {
            // The system decides whose partitions are taken; brand extras come
            // from any file.
            guard kind == .images || Firmware.isExtra(name) else { continue }
            take([name: Firmware.Partition(source: try image(pieces, name), sha256: nil)], as: .images)
        }
        if parts["system"] == nil, let other = others.max(by: { $0.size < $1.size }) {
            let source = try image([Piece(number: 0, member: other)], other.name)
            if try SuperImage.isSuper(source) {
                take(try superPartitions(source), as: .super)
            } else if try FileSystems.kind(source) != nil {
                take(["system": Firmware.Partition(source: source, sha256: nil)], as: .images)
            }
        }
        // An empty partition is an absent one, and what the guest cannot mount
        // would only stop it.
        for (name, part) in parts where try FileSystems.kind(part.source) == nil {
            if !Firmware.isExtra(name), part.source.size > 0, try !part.source.prefix(1 << 16).allSatisfy({ $0 == 0 }) {
                throw FirmwareImportError.unsupported("\(name): file system")
            }
            parts[name] = nil
        }
        guard parts["system"] != nil else {
            if isEncrypted { throw FirmwareImportError.encrypted }
            guard payload == nil, supers.isEmpty, parts.isEmpty, images.isEmpty, lists.isEmpty, !hasUnwanted else {
                throw FirmwareImportError.missingPartition("system")
            }
            throw FirmwareImportError.notFirmware(fileName)
        }
        if kind == .images, parts.count == 1 { kind = .gsi }
        return Firmware(kind: kind, content: .partitions(parts), metadata: metadata, checks: checks)
    }

    /// The images by partition. Those of the system's slot are taken: parts of
    /// two systems do not make one.
    private func imagesOfOneSlot() throws -> [String: [Piece]] {
        func pieces(_ name: String) -> [Piece]? {
            images[name].flatMap { $0.contains { $0.member.size > 0 } ? $0 : nil }
        }
        let candidates = Self.slots.filter { pieces("system" + $0) != nil }
        var chosen = candidates.first
        if candidates.count > 1 {
            chosen =
                try candidates.first { slot in
                    // Only a look: what is not taken needs no check.
                    let before = checks
                    defer { checks = before }
                    return try FileSystems.kind(try image(pieces("system" + slot) ?? [], "system")) != nil
                } ?? chosen
        }
        // Without a slot letter, the others can be of any one slot.
        var order = Self.slots
        if let chosen, !chosen.isEmpty { order = [chosen, ""] }
        var result: [String: [Piece]] = [:]
        for name in Set(images.keys.map(Self.withoutSlot)) {
            result[name] = order.lazy.compactMap { pieces(name + $0) }.first
        }
        return result
    }

    private func superPartitions(_ source: ByteSource) throws -> [String: Firmware.Partition] {
        try SuperImage.partitions(source, "super.img").filter { Firmware.isWanted($0.key) }.mapValues {
            Firmware.Partition(source: $0, sha256: nil)
        }
    }

    /// The raw image a file or its pieces stand for.
    private func image(_ pieces: [Piece], _ name: String) throws -> ByteSource {
        let pieces = pieces.sorted { $0.number < $1.number }
        // A piece leaves out what the others hold, so a missing one would only
        // leave zeros behind.
        for (piece, next) in zip(pieces, pieces.dropFirst()) where next.number != piece.number + 1 {
            throw FirmwareImportError.missingPartition("\(name) (\(piece.number + 1))")
        }
        let sources = try pieces.map { piece in
            let (source, check) = try piece.member.open()
            if let check { checks.append(check) }
            return try unpacked(source, piece.member.name)
        }
        if try sources.allSatisfy({ try SparseImage.isSparse($0) }) {
            return try SparseImage.open(sources, name, work: work)
        }
        guard sources.count > 1 else { return sources[0] }
        var segments: [SegmentSource.Segment] = []
        var size: Int64 = 0
        for (index, source) in sources.enumerated() {
            segments.append(.init(start: size, length: source.size, source: Int32(index), value: 0))
            size += source.size
        }
        return try SegmentSource(size: size, segments: segments, sources: sources, what: name)
    }

    /// Without the compression around an image, twice at most.
    private func unpacked(_ source: ByteSource, _ name: String) throws -> ByteSource {
        var source = source
        for _ in 0..<2 {
            let head = try source.prefix(6)
            if head.starts(with: [0x1f, 0x8b]) {
                source = try StreamSource(source, fw_format_gzip, size: nil, what: name, work: work)
            } else if head == [0xfd, 0x37, 0x7a, 0x58, 0x5a, 0] {
                source = try StreamSource(source, fw_format_xz, size: nil, what: name, work: work)
            } else if head.starts(with: [0x28, 0xb5, 0x2f, 0xfd]) {
                source = try StreamSource(source, fw_format_zstd, size: nil, what: name, work: work)
            } else if head.starts(with: [4, 0x22, 0x4d, 0x18]) {
                source = try Lz4Source(source, what: name, work: work)
            } else {
                break
            }
        }
        return source
    }

    private func blockImage(_ name: String, _ list: Member, _ data: Member) throws -> ByteSource {
        let plan = try BlockImage.plan(try small(list, 64 << 20), name)
        var (source, check) = try data.open()
        if let check { checks.append(check) }
        if data.name.lowercased().hasSuffix(".br") {
            source = try StreamSource(source, fw_format_brotli, size: plan.dataSize, what: data.name, work: work)
        }
        guard source.size == plan.dataSize else { throw FirmwareImportError.damaged(data.name) }
        return try plan.open(source, name)
    }
}
