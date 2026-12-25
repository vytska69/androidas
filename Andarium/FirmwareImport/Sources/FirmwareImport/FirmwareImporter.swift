// SPDX-License-Identifier: GPL-2.0-or-later

import CFirmware
import Foundation

/// Makes the system folder of a virtual machine from firmware: the firmware's
/// system side and the vendor side of the support pack on one disk. A complete
/// release of this project is taken over unchanged. Both calls block; use them
/// off the main thread.
public enum FirmwareImporter {
    /// How long the look into a stream that cannot seek may take before the
    /// system's version is left to the import.
    private static let patience: TimeInterval = 40

    /// What the files hold, without writing anything. Damage that only a full
    /// read shows is found by `run`.
    public static func inspect(
        _ files: [URL], support: URL, isCancelled: @escaping @Sendable () -> Bool
    ) throws -> FirmwareInfo {
        let work = Work(isCancelled: isCancelled)
        let firmware = try Firmware(files, work: work)
        let name = files.first?.lastPathComponent ?? ""
        work.deadline = Date().addingTimeInterval(patience)
        switch firmware.content {
        case .release(let release):
            return try ReleaseImport(release).info(name, work: work)
        case .partitions(let partitions):
            let plan = try ImportPlan(firmware, partitions, support: support)
            var facts = try SystemFacts(
                partitions: partitions.mapValues(\.source), vendorAPI: plan.support.vendorAPI, work: work)
            if !facts.isReadable { facts.use(firmware.metadata) }
            var info = try plan.info(name, facts)
            if plan.unpacksModules, let modules = try UnpackedModules(partitions.mapValues(\.source), work: work) {
                plan.count(plan.disk.size(lastImage: modules.imageBytes), in: &info)
            }
            return info
        }
    }

    /// Writes the system folder. It appears at `systemFolder` only when it is
    /// complete; until then its files are in a folder beside it with ".partial"
    /// added to the name, which any failure removes.
    public static func run(
        _ files: [URL], support: URL, into systemFolder: URL,
        progress: @escaping @Sendable (FirmwareProgress) -> Void, isCancelled: @escaping @Sendable () -> Bool
    ) throws -> FirmwareInfo {
        let work = Work(isCancelled: isCancelled, progress: progress)
        try work.begin(.reading, until: 0.1, total: 1)
        let name = files.first?.lastPathComponent ?? ""
        var info: FirmwareInfo?
        try writeFolder(systemFolder, work: work) { partial in
            let firmware = try Firmware(files, work: work)
            switch firmware.content {
            case .release(let release): info = try ReleaseImport(release).write(partial, name, work: work)
            case .partitions(let partitions):
                info = try ImportPlan(firmware, partitions, support: support).write(partial, name, work: work)
            }
        }
        guard let info else { throw FirmwareImportError.write(systemFolder.lastPathComponent) }
        return info
    }

    /// Has `body` fill a folder with ".partial" added to the name and gives it its
    /// name last; any failure removes it.
    static func writeFolder(_ systemFolder: URL, work: Work, _ body: (URL) throws -> Void) throws {
        let manager = FileManager.default
        guard !manager.fileExists(atPath: systemFolder.path) else {
            throw FirmwareImportError.write(systemFolder.lastPathComponent)
        }
        let partial = systemFolder.deletingLastPathComponent().appendingPathComponent(
            systemFolder.lastPathComponent + ".partial")
        try? manager.removeItem(at: partial)
        var isDone = false
        defer { if !isDone { try? manager.removeItem(at: partial) } }
        for folder in ["boot", "guest"] {
            do {
                try manager.createDirectory(
                    at: partial.appendingPathComponent(folder), withIntermediateDirectories: true)
            } catch { throw FirmwareImportError.write(partial.lastPathComponent) }
        }
        try body(partial)
        try work.check()
        do { try manager.moveItem(at: partial, to: systemFolder) } catch {
            throw FirmwareImportError.write(systemFolder.lastPathComponent)
        }
        isDone = true
        work.finish()
    }
}

/// The room for new files, as the system would make it for something the user
/// asked for.
func freeSpace(_ folder: URL) -> Int64 {
    var free = Int64.max
    var details = statvfs()
    if statvfs(folder.path, &details) == 0 {
        free = Int64(
            clamping: UInt64(details.f_bavail).multipliedReportingOverflow(by: UInt64(details.f_frsize)).partialValue)
    }
    #if canImport(Darwin)
    let values = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
    if let important = values?.volumeAvailableCapacityForImportantUsage, important > 0 {
        free = max(free == .max ? 0 : free, important)
    }
    #endif
    return free
}

func requireSpace(_ needed: Int64, in folder: URL) throws {
    // The small files, and what the file system keeps about the large one.
    let needed = needed + 16 << 20
    let free = freeSpace(folder)
    guard needed <= free else { throw FirmwareImportError.noSpace(needed: needed, free: free) }
}

func save(_ data: some DataProtocol, _ url: URL) throws {
    let file = try OutputFile(url, needed: Int64(data.count))
    try Array(data).withUnsafeBytes { try file.write($0, at: 0) }
    try file.synchronize()
}

/// The disk to make of a firmware's partitions and the support pack.
private struct ImportPlan {
    let firmware: Firmware
    let support: SupportPack
    let supportIdentity: String
    let taken: [String]
    let disk: SystemDisk
    /// Whether the pack mounts the partition for the modules.
    var unpacksModules: Bool { disk.partitions.last?.name == UnpackedModules.partition }

    init(_ firmware: Firmware, _ partitions: [String: Firmware.Partition], support folder: URL) throws {
        self.firmware = firmware
        let support = try SupportPack(folder)
        self.support = support
        supportIdentity = try SupportPack.identity(folder)
        let own = SystemDisk.policy.map(\.name)
        var images: [(name: String, source: ByteSource, expected: [UInt8]?)] = []
        for name in own {
            if let partition = partitions[name] {
                images.append((name, partition.source, partition.sha256))
            } else if let image = support.images[name] ?? support.images["empty"] {
                images.append((name, image.source, image.sha256))
            }
        }
        let extras = partitions.keys.filter(Firmware.isExtra).sorted()
        guard extras.count <= 32 else { throw FirmwareImportError.unsupported("partition count") }
        // Its size shows last, so it is the last one.
        let modules = support.optionalPartitions.filter { $0 == UnpackedModules.partition }
        for name in Set(extras).union(support.optionalPartitions).subtracting(modules).sorted() + modules {
            if let partition = partitions[name] {
                images.append((name, partition.source, partition.sha256))
            } else if let empty = support.images["empty"] {
                images.append((name, empty.source, empty.sha256))
            }
        }
        taken = own.filter { partitions[$0] != nil } + extras
        // Which odm image it is and which files change shows only in the written
        // system, and the disk's size is the same whatever it is.
        let odm = [support.images["odm"], support.odmWithReader].compactMap { $0?.source.size }.max() ?? 0
        var room = ["odm": roundUp(odm, to: SystemDisk.alignment) + PrecompiledPolicy.room + Only64Bit.room]
        // Room behind the patches would hide their signature, which is at the end.
        for name in taken where name != Firmware.patches {
            room[name] = (partitions[name]?.source.size ?? 0) + PhoneProperties.room
        }
        disk = try SystemDisk(images, room: room)
    }

    func info(_ fileName: String, _ facts: SystemFacts) throws -> FirmwareInfo {
        // The guest's processor is arm64 only.
        guard facts.abis.isEmpty || facts.abis.contains("arm64-v8a") else {
            throw FirmwareImportError.unsupported(facts.abis.joined(separator: ","))
        }
        return FirmwareInfo(
            fileName: fileName, kind: firmware.kind, name: facts.name, brand: facts.brand,
            androidVersion: facts.version, sdk: facts.sdk,
            partitions: taken, bytesNeeded: disk.size,
            warnings: facts.warnings(
                taken: Set(taken), neededSDK: support.sdk, canAddReader: support.odmWithReader != nil))
    }

    /// The size with the modules unpacked, which are left out for want of space.
    func count(_ size: Int64, in info: inout FirmwareInfo) {
        info.bytesNeeded = size
        info.bytesOptional = max(0, size - disk.size)
    }

    func write(_ folder: URL, _ fileName: String, work: Work) throws -> FirmwareInfo {
        try requireSpace(disk.size, in: folder)
        if !firmware.checks.isEmpty {
            try work.begin(.reading, until: 0.2, total: firmware.checks.reduce(0) { $0 + $1.bytes })
            for check in firmware.checks { try check.run() }
        }
        let image = folder.appendingPathComponent("guest/system.img")
        try work.begin(.reading, until: 0.85, total: disk.partitions.reduce(0) { $0 + $1.imageBytes })
        let file = try OutputFile(image, needed: disk.size)
        try disk.write(file, later: "odm", work: work)
        var written = try FileSource(image)
        var finished: [String: ByteSource] = [:]
        for partition in disk.partitions where taken.contains(partition.name) {
            finished[partition.name] = try written.slice(partition.start, partition.imageBytes, partition.name)
        }
        var facts = try SystemFacts(partitions: finished, vendorAPI: support.vendorAPI, work: work)
        if !facts.isReadable { facts.use(firmware.metadata) }
        var info = try info(fileName, facts)
        var chosen = disk
        if info.warnings.contains(.screenReaderAdded), let odm = support.odmWithReader {
            try chosen.replace("odm", with: odm.source, expected: odm.sha256)
        }
        var properties = try PhoneProperties.disable(
            in: &chosen, partitions: taken, written: written, file: file, work: work)
        try chosen.write("odm", to: file, work: work)
        let hasPolicy =
            try facts.sdk == support.sdk
            && PrecompiledPolicy.add(to: &chosen, partitions: taken, written: written, file: file, work: work)
        if info.warnings.contains(.only64Bit),
            try !Only64Bit.enable(in: &chosen, written: written, file: file, work: work)
        {
            properties.append(
                .init(partition: "odm", file: Only64Bit.file, properties: [Only64Bit.property], isDone: false))
        }
        var modules: UnpackedModules.Record?
        if unpacksModules {
            modules = try UnpackedModules(finished, work: work)?.write(to: &chosen, at: image, file: file, work: work)
            count(chosen.size, in: &info)
            written = try FileSource(image)
        }
        try file.synchronize()
        try work.begin(.checking, until: 0.98, total: chosen.size)
        let digests = try chosen.digests(written, work: work)
        try work.begin(.finishing, until: 0.99, total: 1)
        try save(
            try chosen.layout(disk: digests.disk, digests: digests.partitions),
            folder.appendingPathComponent("guest/partition-layout.json"))
        try save(support.commandLine, folder.appendingPathComponent("boot/kernel-command-line.txt"))
        try save(
            try manifest(
                info, facts, properties, modules, hasPolicy: hasPolicy, disk: digests.disk, size: chosen.size,
                work: work),
            folder.appendingPathComponent("release-manifest.json"))
        return info
    }

    /// What `SystemInfo` and `ReleaseIdentity` of AndariumCore read, and what
    /// was imported. It claims none of the project's own features.
    private func manifest(
        _ info: FirmwareInfo, _ facts: SystemFacts, _ properties: [PhoneProperties.Record],
        _ modules: UnpackedModules.Record?, hasPolicy: Bool, disk: String, size: Int64, work: Work
    ) throws -> Data {
        let sdk = facts.sdk ?? support.sdk
        // Since Android 14 (34) the version is the SDK level less 20.
        let major = facts.version.flatMap { Int($0.prefix { ("0"..."9").contains($0) }) } ?? max(1, sdk - 20)
        var android: [String: Any] = [
            "major": major, "sdk": sdk, "build_number": 1, "fingerprint": facts.fingerprint ?? "unknown",
            "security_patch": facts.securityPatch ?? "unknown", "vendor_api_level": support.vendorAPI,
            "abi_list": facts.abis,
        ]
        android["build_id"] = facts.buildID
        var origin: [String: Any] = [
            "schema": 1, "file": info.fileName, "kind": info.kind.rawValue, "name": info.name,
            "partitions": info.partitions,
            // Another one in the application says that this system is to be
            // brought up to date (`isOutdated`).
            "support": supportIdentity, "seconds": work.seconds, "bytes": size,
            // Without it, every start compiles the SELinux policy first.
            "policy_precompiled": hasPolicy,
            // A property that could not be changed concerns only who looks for the
            // reason of a start that fails, so the person is not told.
            "warnings": info.warnings.map(\.record)
                + properties.filter { !$0.isDone }.map { ["kind": "propertiesKept"].merging($0.json) { $1 } },
        ]
        for (key, isSaid) in [("properties_disabled", false), ("properties_said", true)] {
            let changed = properties.filter { $0.isDone && $0.isSaid == isSaid }.map(\.json)
            if !changed.isEmpty { origin[key] = changed }
        }
        if let modules { origin["modules"] = modules.json }
        origin["brand"] = info.brand
        origin["android"] = info.androidVersion
        origin["sdk"] = info.sdk
        return try json([
            "schema_version": 8, "acceptance": "imported", "product_family": "imported-android",
            "release_id": "imported-" + disk.prefix(16), "android": android,
            "kernel": ["family": "android-6.18", "release": "6.18", "page_size": 4096] as [String: Any],
            "import": origin,
        ])
    }
}

extension FirmwareWarning {
    var record: [String: Any] {
        switch self {
        case .olderAndroid(let found, let needed): ["kind": "olderAndroid", "found": found, "needed": needed]
        case .unknownAndroid: ["kind": "unknownAndroid"]
        case .dynamicPartitionsMissing(let names): ["kind": "dynamicPartitionsMissing", "partitions": names]
        case .noScreenReader: ["kind": "noScreenReader"]
        case .screenReaderAdded: ["kind": "screenReaderAdded"]
        case .only64Bit: ["kind": "only64Bit"]
        }
    }
}

extension SystemFacts {
    /// An update package's own description, for a system that cannot be read.
    fileprivate mutating func use(_ metadata: [String: String]) {
        sdk = metadata["post-sdk-level"].flatMap { Int($0) }
        securityPatch = metadata["post-security-patch-level"]
        // "brand/product/device:17/ID/number:user/release-keys"
        guard let fingerprint = metadata["post-build"]?.split(separator: "|").first.map(String.init) else { return }
        self.fingerprint = fingerprint
        brand = fingerprint.split(separator: "/").first.map(String.init)
        if let part = fingerprint.split(separator: ":").dropFirst().first, let text = part.split(separator: "/").first {
            version = String(text)
            name = "Android \(text)"
        }
    }
}

/// A complete release of this project: its four files, unchanged.
private struct ReleaseImport {
    private let release: Firmware.Release
    private let partitions: [(name: String, start: Int64, size: Int64)]
    private let sha256: String
    private let android: [String: Any]

    init(_ release: Firmware.Release) throws {
        let damaged = FirmwareImportError.damaged("partition-layout.json")
        self.release = release
        guard let manifest = try? JSONSerialization.jsonObject(with: Data(release.manifest)) as? [String: Any],
            let android = manifest["android"] as? [String: Any], manifest["release_id"] is String
        else { throw FirmwareImportError.damaged("release-manifest.json") }
        guard let layout = try? JSONSerialization.jsonObject(with: Data(release.layout)) as? [String: Any],
            layout["schema_version"] as? Int == 2, let disk = layout["system_disk"] as? [String: Any],
            let sha256 = disk["sha256"] as? String, disk["size_bytes"] as? Int == Int(release.disk.size),
            let entries = disk["partitions"] as? [[String: Any]], layout["data_disk"] is [String: Any]
        else { throw damaged }
        partitions = try entries.map {
            guard let name = $0["name"] as? String, let start = $0["start_bytes"] as? Int,
                let size = $0["image_bytes"] as? Int,
                start >= 0, size > 0, size <= Int(release.disk.size), start <= Int(release.disk.size) - size
            else { throw damaged }
            return (name, Int64(start), Int64(size))
        }
        self.sha256 = sha256
        self.android = android
    }

    func info(_ fileName: String, disk: ByteSource? = nil, work: Work) throws -> FirmwareInfo {
        let disk = disk ?? release.disk
        var sources: [String: ByteSource] = [:]
        for partition in partitions where Firmware.isWanted(partition.name) {
            sources[partition.name] = try disk.slice(partition.start, partition.size, partition.name)
        }
        let sdk = android["sdk"] as? Int
        // It has its own vendor side, so there is nothing to compare with.
        let facts = try SystemFacts(
            partitions: sources, vendorAPI: android["vendor_api_level"] as? Int ?? 0, work: work)
        var warnings: [FirmwareWarning] = []
        if facts.hasScreenReader == false { warnings.append(.noScreenReader) }
        if facts.isOnly64Bit == true { warnings.append(.only64Bit) }
        let major = (android["major"] as? Int).map(String.init)
        return FirmwareInfo(
            fileName: fileName, kind: .release,
            name: facts.isReadable ? facts.name : major.map { "Android \($0)" } ?? "Android",
            brand: facts.brand, androidVersion: major ?? facts.version, sdk: sdk ?? facts.sdk,
            partitions: partitions.map(\.name),
            bytesNeeded: disk.size, warnings: warnings)
    }

    func write(_ folder: URL, _ fileName: String, work: Work) throws -> FirmwareInfo {
        let size = release.disk.size
        try requireSpace(size, in: folder)
        let image = folder.appendingPathComponent("guest/system.img")
        try work.begin(.partition("system.img"), until: 0.85, total: size)
        let file = try OutputFile(image, needed: size)
        try file.resize(size)
        var at: Int64 = 0
        try readAll(release.disk, count: size, work: work) { part in
            if fw_is_zero(part.baseAddress, part.count) == 0 { try file.write(part, at: at) }
            at += Int64(part.count)
        }
        try file.synchronize()
        try work.begin(.checking, until: 0.98, total: size)
        let written = try FileSource(image)
        let digest = try Digest.sha256()
        try readAll(written, count: size, work: work) { digest.update($0) }
        guard hex(digest.finish()) == sha256 else { throw FirmwareImportError.damaged("system.img") }
        try work.begin(.finishing, until: 0.99, total: 1)
        let info = try info(fileName, disk: written, work: work)
        try save(release.layout, folder.appendingPathComponent("guest/partition-layout.json"))
        try save(release.commandLine, folder.appendingPathComponent("boot/kernel-command-line.txt"))
        try save(release.manifest, folder.appendingPathComponent("release-manifest.json"))
        return info
    }
}
