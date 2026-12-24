// SPDX-License-Identifier: GPL-2.0-or-later

import CFirmware
import Foundation

/// The modules (APEX) that a system holds compressed, unpacked on the disk.
///
/// `apexd` unpacks such a module at the first start, one after the other, into
/// files of the data partition, which takes a virtual machine most of a minute,
/// and it reads one from there through dm-verity at every start. The support
/// pack's fstab mounts the partition `apex_unpacked` before the first `apexd`
/// runs, and binds each of its folders over the system's folder of the same
/// modules. So a folder here is a whole one: the unpacked modules, and copies of
/// the others. `apexd` finds modules like any that came unpacked, at the paths it
/// expects, and checks their signatures as ever.
///
/// Without compressed modules the partition is the pack's empty image: a folder
/// that is not there cannot be bound, and the system's own one stays.
struct UnpackedModules {
    /// In `OPTIONAL` of make-support-pack.py. A pack without it has no such mounts.
    static let partition = "apex_unpacked"

    private struct Module {
        var file: String
        /// The name in the new folder: a compressed one may end in ".capex".
        var name: String
        var source: ByteSource
        var attributes: FileAttributes
        var compressed: (apex: ApexFile, unpacked: Member)?
    }

    private struct Folder {
        var name: String
        var attributes: FileAttributes
        var modules: [Module]
    }

    /// What was done, for the manifest, by the paths in the system.
    struct Record {
        var unpacked: [String] = []
        /// Those that are as they were, because something about them is not as it
        /// should be. `apexd` decides about them.
        var kept: [String] = []

        var json: [String: Any] { ["unpacked": unpacked, "kept": kept] }
    }

    private static let mostModules = 1000
    /// What every file below /system is called where a file system has no labels.
    private static let label = Array("u:object_r:system_file:s0\0".utf8)

    private var folders: [Folder] = []
    private var kept: [String] = []

    /// Finds the compressed modules. Nil where there is none, or where that cannot
    /// be told; only cancelling and a file that cannot be read any more end it.
    init?(_ partitions: [String: ByteSource], work: Work) throws {
        do {
            guard let system = try partitions["system"].map(FileSystems.open) else { return nil }
            let base = try system.folder("system") != nil ? "system/" : ""
            try look("system", system, base + "apex", work: work)
            for name in ["system_ext", "product"] {
                do {
                    if let own = partitions[name] {
                        try look(name, try FileSystems.open(own), "apex", work: work)
                    } else {
                        try look(name, system, base + name + "/apex", work: work)
                    }
                } catch let error where PhoneProperties.isAboutTheImage(error) {}
            }
        } catch let error where PhoneProperties.isAboutTheImage(error) {
        } catch is Work.TooSlow { return nil }
        if folders.isEmpty { return nil }
    }

    private mutating func look(_ name: String, _ reader: FolderReader, _ path: String, work: Work) throws {
        guard let files = try reader.folder(path), !files.isEmpty, files.count <= Self.mostModules,
            var attributes = try reader.attributes(path)
        else { return }
        attributes.label = attributes.label ?? Self.label
        var modules: [Module] = []
        var doubtful: [String] = []
        for file in files {
            try work.check()
            // A folder or a link: not what apexd expects, so not what this knows.
            guard let source = try reader.stream(path + "/" + file),
                var attributes = try reader.attributes(path + "/" + file)
            else { return }
            attributes.label = attributes.label ?? Self.label
            var module = Module(file: file, name: file, source: source, attributes: attributes)
            if file.hasSuffix(".apex") || file.hasSuffix(".capex") {
                do {
                    let apex = try ApexFile(source, work: work)
                    if let unpacked = apex.unpacked {
                        if file.hasSuffix(".capex") { module.name = String(file.dropLast(6)) + ".apex" }
                        // Opening it says whether the compression is one that is known.
                        _ = try unpacked.open()
                        if apex.originalDigest == nil || module.name != file && files.contains(module.name) {
                            module.name = file
                            doubtful.append(name + "/apex/" + file)
                        } else {
                            module.compressed = (apex, unpacked)
                        }
                    }
                } catch let error where PhoneProperties.isAboutTheImage(error) {
                    module.name = file
                    doubtful.append(name + "/apex/" + file)
                }
            }
            modules.append(module)
        }
        if modules.contains(where: { $0.compressed != nil }) {
            folders.append(Folder(name: name, attributes: attributes, modules: modules))
            kept += doubtful
        }
    }

    /// The size of the image if every module is what it should be.
    var imageBytes: Int64 {
        let plan = folders.map { folder in
            ErofsWriter.Folder(
                name: folder.name, attributes: folder.attributes,
                files: folder.modules.map {
                    .init(
                        name: $0.name, attributes: $0.attributes, size: $0.compressed?.unpacked.size ?? $0.source.size,
                        place: 0)
                })
        }
        return ErofsWriter.size(plan, root: folders[0].attributes)
    }

    /// Puts the image into the disk's last partition, whose size becomes the
    /// image's. The partition has the pack's empty image again if there is no space
    /// for it, or no module that is what it should be; that is no error.
    func write(
        to disk: inout SystemDisk, at url: URL, file: OutputFile, free: Int64? = nil, work: Work
    ) throws -> Record {
        let all = Record(
            kept: folders.flatMap { folder in
                folder.modules.filter { $0.compressed != nil }.map { folder.name + "/apex/" + $0.file }
            } + kept)
        guard let start = disk.partitions.last?.start else { return all }
        let more = disk.size(lastImage: imageBytes) - disk.size
        // As much is left as the import asks for besides the disk.
        guard more + 16 << 20 <= free ?? freeSpace(url.deletingLastPathComponent()) else { return all }
        let total = folders.reduce(0) { sum, folder in
            folder.modules.reduce(sum) { $0 + ($1.compressed.map { 2 * $0.unpacked.size } ?? $1.source.size) }
        }
        try work.begin(.partition(Self.partition), until: 0.92, total: total)
        do {
            if let (size, record) = try write(url, file, start, work) {
                try disk.resizeLast(Self.partition, imageBytes: size, file: file)
                return record
            }
        } catch FirmwareImportError.noSpace {}
        try disk.restoreLast(Self.partition, file: file, work: work)
        return all
    }

    private func write(
        _ url: URL, _ file: OutputFile, _ start: Int64, _ work: Work
    ) throws -> (Int64, Record)? {
        var record = Record(kept: kept)
        var result: [ErofsWriter.Folder] = []
        var at = ErofsWriter.block

        /// Writes a file and fills its last block; what a failed one left there goes.
        func copy(_ source: ByteSource) throws {
            var place = start + at
            try readAll(source, count: source.size, work: work) {
                try file.write($0, at: place)
                place += Int64($0.count)
            }
            let end = roundUp(place, to: ErofsWriter.block)
            let rest = [UInt8](repeating: 0, count: Int(end - place))
            try rest.withUnsafeBytes { try file.write($0, at: place) }
        }
        func unpack(_ apex: ApexFile, _ member: Member) throws -> Bool {
            do {
                let (source, check) = try member.open()
                try copy(source)
                try check?.run()
                // What is on the disk is what is looked at.
                let written = try FileSource(url).slice(start + at, member.size, member.path)
                return try ApexFile(written, work: work).isOriginal(of: apex, work: work)
            } catch let error where PhoneProperties.isAboutTheImage(error) {
                return false
            }
        }

        for folder in folders {
            let before = at
            var isWorthIt = false
            var new = ErofsWriter.Folder(name: folder.name, attributes: folder.attributes, files: [])
            var left: [String] = []
            for module in folder.modules {
                var entry = ErofsWriter.File(
                    name: module.name, attributes: module.attributes, size: module.source.size, place: at)
                let path = folder.name + "/apex/" + module.file
                if let (apex, member) = module.compressed, try unpack(apex, member) {
                    entry.size = member.size
                    record.unpacked.append(path)
                    isWorthIt = true
                } else {
                    entry.name = module.file
                    if module.compressed != nil { left.append(path) }
                    try copy(module.source)
                }
                new.files.append(entry)
                at += roundUp(entry.size, to: ErofsWriter.block)
            }
            record.kept += left
            if isWorthIt { result.append(new) } else { at = before }
        }
        guard let root = result.first?.attributes else { return nil }
        let (front, back) = ErofsWriter.metadata(result, root: root, at: at)
        try front.withUnsafeBytes { try file.write($0, at: start) }
        try back.withUnsafeBytes { try file.write($0, at: start + at) }
        return (at + Int64(back.count), record)
    }
}
