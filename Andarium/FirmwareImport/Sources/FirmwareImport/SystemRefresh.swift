// SPDX-License-Identifier: GPL-2.0-or-later

import CFirmware
import Foundation

/// An imported system keeps the support pack of the application that imported
/// it. This gives it the pack of another build without the firmware's file: the
/// firmware's partitions are on the disk and stay as they are, and everything
/// that comes from the pack is made again as an import makes it.
extension FirmwareImporter {
    /// Whether the system in the folder is an imported one with another support
    /// pack than this one. One that says none was imported before there was a
    /// record of it. Quick: it reads three small files.
    public static func isOutdated(_ systemFolder: URL, support: URL) -> Bool {
        guard let manifest = try? object(systemFolder, "release-manifest.json"),
            manifest["product_family"] as? String == "imported-android",
            let origin = manifest["import"] as? [String: Any], let identity = try? SupportPack.identity(support)
        else { return false }
        return origin["support"] as? String != identity
    }

    /// Writes the system in `systemFolder` with this support pack to `newFolder`,
    /// which appears only when it is complete, as with `run`. The old folder is
    /// only read. The release's identifier stays, for the system that Android's
    /// data belongs to is the same one.
    public static func refresh(
        _ systemFolder: URL, support: URL, into newFolder: URL,
        progress: @escaping @Sendable (FirmwareProgress) -> Void, isCancelled: @escaping @Sendable () -> Bool
    ) throws {
        try refresh(systemFolder, support: support, into: newFolder, progress: progress, isCancelled: isCancelled) {
            fw_clone_file($0.path, $1.path) == 0
        }
    }

    /// `clone` makes the second file a copy of the first that shares its blocks, or
    /// says that it cannot.
    static func refresh(
        _ systemFolder: URL, support: URL, into newFolder: URL,
        progress: @escaping @Sendable (FirmwareProgress) -> Void, isCancelled: @escaping @Sendable () -> Bool,
        clone: (URL, URL) -> Bool
    ) throws {
        let work = Work(isCancelled: isCancelled, progress: progress)
        try work.begin(.reading, until: 0.02, total: 1)
        try writeFolder(newFolder, work: work) {
            try RefreshPlan(systemFolder, support: support, work: work).write($0, clone: clone, work: work)
        }
    }

    fileprivate static func object(_ folder: URL, _ path: String) throws -> [String: Any] {
        let data = try FileSource(folder.appendingPathComponent(path)).contents(limit: 4 << 20, path)
        guard let object = try? JSONSerialization.jsonObject(with: Data(data)) as? [String: Any] else {
            throw FirmwareImportError.damaged(path)
        }
        return object
    }
}

private struct RefreshPlan {
    /// A partition of the disk there is.
    private struct Old {
        var name: String
        var start: Int64
        var size: Int64
        var imageBytes: Int64
        var sha256: [UInt8]
    }

    private static let layoutName = "guest/partition-layout.json"
    private let image: URL
    private let support: SupportPack
    private let identity: String
    private var manifest: [String: Any]
    private var origin: [String: Any]
    private let taken: [String]
    private let facts: SystemFacts
    private let warnings: [FirmwareWarning]
    /// The partition for the modules is made anew, not kept.
    private let makesModules: Bool
    private var disk: SystemDisk
    /// The partitions of the pack, which are written.
    private let own: [String]
    /// Where the old disk's partitions end, before its backup table.
    private let oldEnd: Int64

    init(_ folder: URL, support pack: URL, work: Work) throws {
        support = try SupportPack(pack)
        identity = try SupportPack.identity(pack)
        manifest = try FirmwareImporter.object(folder, "release-manifest.json")
        guard manifest["product_family"] as? String == "imported-android",
            let origin = manifest["import"] as? [String: Any], let names = origin["partitions"] as? [String]
        else { throw FirmwareImportError.unsupported("release-manifest.json") }
        self.origin = origin
        image = folder.appendingPathComponent("guest/system.img")
        let source = try FileSource(image)
        let old = try Self.partitions(try FirmwareImporter.object(folder, Self.layoutName), size: source.size)
        oldEnd = (old.last?.start ?? 0) + (old.last?.size ?? 0)
        let taken = names.filter { name in old.contains { $0.name == name } }
        guard taken.contains("system"), taken.count == names.count else {
            throw FirmwareImportError.damaged(Self.layoutName)
        }
        self.taken = taken

        var sources: [String: ByteSource] = [:]
        for partition in old where taken.contains(partition.name) {
            sources[partition.name] = try source.slice(partition.start, partition.size, partition.name)
        }
        var facts = try SystemFacts(partitions: sources, vendorAPI: support.vendorAPI, work: work)
        // An update package may have said it for a system that cannot be read.
        facts.sdk = facts.sdk ?? origin["sdk"] as? Int
        self.facts = facts
        warnings = facts.warnings(
            taken: Set(taken), neededSDK: support.sdk, canAddReader: support.odmWithReader != nil)

        let modules = UnpackedModules.partition
        let hasModules = support.optionalPartitions.contains(modules)
        let unpacked = (origin["modules"] as? [String: Any])?["unpacked"] as? [String] ?? []
        let keepsModules = hasModules && !unpacked.isEmpty && old.contains { $0.name == modules }
        makesModules = hasModules && !keepsModules
        let kept = Set(taken + (keepsModules ? [modules] : []))

        // What the import takes from the pack, and the room it keeps in odm.
        var wanted: [(name: String, image: SupportPack.Image, bytes: Int64)] = []
        for name in SystemDisk.policy.map(\.name) + support.optionalPartitions.sorted()
        where !kept.contains(name) && name != modules {
            var image = support.images[name] ?? support.images["empty"]
            if name == "odm", warnings.contains(.screenReaderAdded) { image = support.odmWithReader }
            guard let image else { throw FirmwareImportError.unreadable("support.json: \(name)") }
            let size = roundUp(image.source.size, to: SystemDisk.alignment)
            wanted.append((name, image, name == "odm" ? size + PrecompiledPolicy.room + Only64Bit.room : size))
        }
        own = wanted.map(\.name) + (makesModules ? [modules] : [])

        var placed: [SystemDisk.Partition] = []
        for place in try Self.places(old, kept: kept, wanted: wanted.map { ($0.name, $0.bytes) }) {
            var partition = SystemDisk.Partition(
                name: place.name, start: place.start, imageBytes: place.size, contentBytes: place.size, source: source,
                expected: nil)
            if let own = wanted.first(where: { $0.name == place.name }) {
                partition.contentBytes = own.image.source.size
                partition.source = own.image.source
                partition.expected = own.image.sha256
                if place.size == roundUp(partition.contentBytes, to: SystemDisk.alignment) {
                    partition.imageBytes = partition.contentBytes
                }
            } else {
                partition.source = try source.slice(place.start, place.size, place.name)
                if let own = old.first(where: { $0.name == place.name && kept.contains($0.name) }) {
                    partition.expected = own.sha256
                    partition.imageBytes = own.imageBytes
                }
                if taken.contains(place.name) { partition.free = try Self.freeRoom(partition.source) }
            }
            placed.append(partition)
        }
        // Its size shows last, so it is the last one.
        if makesModules, let empty = support.images["empty"] {
            placed.append(
                .init(
                    name: modules, start: placed.last.map { $0.start + $0.size } ?? SystemDisk.firstPlace,
                    imageBytes: empty.source.size,
                    contentBytes: empty.source.size, source: empty.source, expected: empty.sha256))
        }
        disk = try SystemDisk(placed: placed)
    }

    private static func partitions(_ layout: [String: Any], size: Int64) throws -> [Old] {
        let damaged = FirmwareImportError.damaged(layoutName)
        guard layout["schema_version"] as? Int == 2, let disk = layout["system_disk"] as? [String: Any],
            disk["size_bytes"] as? Int == Int(size), let entries = disk["partitions"] as? [[String: Any]],
            entries.count <= SystemDisk.entryCount
        else { throw damaged }
        var at = SystemDisk.firstPlace
        var result: [Old] = []
        for entry in entries {
            guard let name = entry["name"] as? String, !result.contains(where: { $0.name == name }),
                entry["start_bytes"] as? Int == Int(at), let bytes = (entry["size_bytes"] as? Int).map(Int64.init),
                bytes > 0, bytes % SystemDisk.alignment == 0, bytes <= size - at,
                let image = (entry["image_bytes"] as? Int).map(Int64.init), image > bytes - SystemDisk.alignment,
                image <= bytes,
                let digest = (entry["sha256"] as? String).flatMap(SupportPack.bytes), digest.count == 32
            else { throw damaged }
            result.append(Old(name: name, start: at, size: bytes, imageBytes: image, sha256: digest))
            at += bytes
        }
        return result
    }

    /// Where each partition goes. The firmware's stay in their places, so that a
    /// copy which shares their blocks need not hold them twice. One of the pack
    /// keeps its place if it still fits there, with zeros behind it, and else gets
    /// the place of another that has moved, or one at the end. Nothing may be
    /// between two partitions, so what is left over becomes one that nobody mounts.
    private static func places(
        _ old: [Old], kept: Set<String>, wanted: [(name: String, bytes: Int64)]
    ) throws -> [(name: String, start: Int64, size: Int64)] {
        let need = Dictionary(uniqueKeysWithValues: wanted)
        func stays(_ partition: Old) -> Bool {
            kept.contains(partition.name) || need[partition.name].map { $0 <= partition.size } ?? false
        }
        var rest = wanted.filter { item in !old.contains { $0.name == item.name && stays($0) } }
        var result: [(name: String, start: Int64, size: Int64)] = []
        var at = SystemDisk.firstPlace
        var spares = 0
        func place(_ name: String, _ size: Int64) {
            result.append((name, at, size))
            at += size
        }
        for partition in old where stays(partition) {
            while let index = rest.firstIndex(where: { $0.bytes <= partition.start - at }) {
                place(rest[index].name, rest[index].bytes)
                rest.remove(at: index)
            }
            if at < partition.start {
                spares += 1
                place("spare_\(spares)", partition.start - at)
            }
            place(partition.name, partition.size)
        }
        for item in rest { place(item.name, item.bytes) }
        guard Set(result.map(\.name)).count == result.count else {
            throw FirmwareImportError.unsupported("partition names")
        }
        return result
    }

    /// Where a partition that the import wrote has nothing any more: behind the
    /// image, whose own end may be zeros, and behind the changed files there.
    private static func freeRoom(_ source: ByteSource) throws -> Int64 {
        var free = source.size
        while free - SystemDisk.alignment >= max(0, source.size - PhoneProperties.room) {
            let block = try source.bytes(at: free - SystemDisk.alignment, count: Int(SystemDisk.alignment))
            guard fw_is_zero(block, block.count) != 0 else { break }
            free -= SystemDisk.alignment
        }
        return free
    }

    func write(_ folder: URL, clone: (URL, URL) -> Bool, work: Work) throws {
        let target = folder.appendingPathComponent("guest/system.img")
        let packBytes = disk.partitions.reduce(0) { $0 + (own.contains($1.name) ? $1.size : 0) }
        let isClone = clone(image, target)
        try requireSpace(isClone ? packBytes : disk.size, in: folder)
        let file = try OutputFile(target, needed: isClone ? packBytes : disk.size, isCopy: isClone)
        let kept = isClone ? [] : disk.partitions.filter { !own.contains($0.name) && $0.expected != nil }
        try work.begin(.reading, until: isClone ? 0.1 : 0.5, total: packBytes + kept.reduce(0) { $0 + $1.size })
        // The clone still holds the old backup table behind the old last
        // partition. When the disk grows by less than that table, writeTables
        // extends the file without covering it, and the stale table would be
        // left in the slack beyond the new last partition. Cut the file to the
        // old partitions' end first, as resizeLast does for a shorter image, so
        // that what writeTables does not write over is zero.
        if isClone { try file.resize(oldEnd) }
        try disk.writeTables(file)
        for partition in kept { try disk.write(partition.name, to: file, work: work) }
        var written = try FileSource(target)
        for name in own { try disk.overwrite(name, in: file, written: written, work: work) }

        var chosen = disk
        let properties = try PhoneProperties.disable(
            in: &chosen, partitions: taken, written: written, file: file, work: work)
        let hasPolicy =
            try facts.sdk == support.sdk
            && PrecompiledPolicy.add(to: &chosen, partitions: taken, written: written, file: file, work: work)
        var failed = properties.filter { !$0.isDone }
        if warnings.contains(.only64Bit),
            try !Only64Bit.enable(in: &chosen, written: written, file: file, work: work)
        {
            failed.append(
                .init(partition: "odm", file: Only64Bit.file, properties: [Only64Bit.property], isDone: false))
        }
        var origin = origin
        if makesModules {
            var sources: [String: ByteSource] = [:]
            for partition in chosen.partitions where taken.contains(partition.name) {
                sources[partition.name] = try written.slice(partition.start, partition.size, partition.name)
            }
            let record = try UnpackedModules(sources, work: work)?.write(
                to: &chosen, at: target, file: file, work: work)
            origin["modules"] = record?.json
            written = try FileSource(target)
        }
        try file.synchronize()
        try work.begin(.checking, until: 0.98, total: chosen.size)
        let digests = try chosen.digests(written, work: work)
        try work.begin(.finishing, until: 0.99, total: 1)
        try save(
            try chosen.layout(disk: digests.disk, digests: digests.partitions),
            folder.appendingPathComponent("guest/partition-layout.json"))
        try save(support.commandLine, folder.appendingPathComponent("boot/kernel-command-line.txt"))

        // What was done before is still so; the rest is said as an import says it.
        for (key, isSaid) in [("properties_disabled", false), ("properties_said", true)] {
            let changed = properties.filter { $0.isDone && $0.isSaid == isSaid }.map(\.json)
            if !changed.isEmpty { origin[key] = (origin[key] as? [[String: Any]] ?? []) + changed }
        }
        origin["policy_precompiled"] = hasPolicy
        origin["warnings"] =
            warnings.map(\.record) + failed.map { ["kind": "propertiesKept"].merging($0.json) { $1 } }
        origin["support"] = identity
        origin["bytes"] = chosen.size
        origin["refreshed_seconds"] = work.seconds
        var manifest = manifest
        var android = manifest["android"] as? [String: Any] ?? [:]
        android["vendor_api_level"] = support.vendorAPI
        manifest["android"] = android
        manifest["import"] = origin
        try save(try json(manifest), folder.appendingPathComponent("release-manifest.json"))
    }
}
