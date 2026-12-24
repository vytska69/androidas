// SPDX-License-Identifier: GPL-2.0-or-later

import CFirmware
import Foundation

/// The SELinux policy of an imported system with the support pack's vendor side,
/// compiled here in place of at every start.
///
/// Init loads the policy precompiled for its vendor side where the hashes beside
/// it are those of system, system_ext and product, and else compiles the same
/// files with secilc first (init/selinux.cpp, OpenSplitPolicy). This gives the
/// odm partition what that would make, byte for byte, with those hashes, in the
/// empty files the pack's odm images have for it. The policy is no other, and init
/// goes on compiling it itself wherever this leaves the files empty: for another
/// Android version than the pack's, whose init may choose other files, and for a
/// policy that this compiler does not take.
enum PrecompiledPolicy {
    /// `PRECOMPILED` of make-support-pack.py.
    static let file = "etc/selinux/precompiled_sepolicy"
    /// The room odm keeps behind its image: a policy of up to 8 MiB, and a block
    /// for each hash.
    static let room: Int64 = 8 << 20 + 16 << 10
    /// `SEPOLICY_VERSION` of Android's init.
    private static let version: Int32 = 30
    private static let largestFile = 16 << 20
    private static let folder = "etc/selinux/"

    /// One of the three system-side partitions.
    struct Side {
        var name: String
        var files: FolderReader
        /// Of its root: "system/" in a system partition that is the root folder.
        var root: String

        /// Nil where there is no such file. A link is followed by init but not by
        /// the reader, so the choice of files would be another.
        func file(_ name: String) throws -> [UInt8]? {
            let path = root + folder + name
            if let data = try files.file(path, limit: largestFile) { return data }
            guard try !files.exists(path) else { throw FirmwareImportError.unsupported(path) }
            return nil
        }

        /// The hash init compares: the first line of the file.
        func hash() throws -> [UInt8]? {
            let prefix = name == "system" ? "plat" : name
            return try file("\(prefix)_sepolicy_and_mapping.sha256").map { firstLine($0) }
        }
    }

    static func firstLine(_ data: [UInt8]) -> [UInt8] { Array(data.prefix { $0 != 0x0a }) }

    /// The files in the order of init's command line, or nil where init would not
    /// start without one of them.
    static func inputs(_ sides: [Side], vendor: FolderReader, odm: FolderReader) throws -> [(String, [UInt8])]? {
        func own(_ reader: FolderReader, _ name: String) throws -> [UInt8]? {
            try reader.file(folder + name, limit: largestFile)
        }
        func number(_ name: String) throws -> String? {
            guard let line = try own(vendor, name).map(firstLine), !line.isEmpty,
                line.allSatisfy({ (0x30...0x39).contains($0) || $0 == 0x2e })
            else { return nil }
            return String(decoding: line, as: UTF8.self)
        }
        guard let mapping = try number("plat_sepolicy_vers.txt"), let labels = try number("genfs_labels_version.txt"),
            let system = sides.first(where: { $0.name == "system" }),
            let platform = try system.file("plat_sepolicy.cil"),
            let platformMapping = try system.file("mapping/\(mapping).cil"),
            let genfs = try system.file("plat_sepolicy_genfs_\(labels).cil"),
            let published = try own(vendor, "plat_pub_versioned.cil"),
            let vendorPolicy = try own(vendor, "vendor_sepolicy.cil"),
            let odmPolicy = try own(odm, "odm_sepolicy.cil")
        else { return nil }
        var result = [("plat", platform), ("mapping", platformMapping)]
        func add(_ side: Side?, _ name: String) throws {
            if let side, let data = try side.file(name) { result.append((side.name, data)) }
        }
        try add(system, "mapping/\(mapping).compat.cil")
        let systemExt = sides.first { $0.name == "system_ext" }
        try add(systemExt, "system_ext_sepolicy.cil")
        try add(systemExt, "mapping/\(mapping).cil")
        try add(systemExt, "mapping/\(mapping).compat.cil")
        let product = sides.first { $0.name == "product" }
        try add(product, "product_sepolicy.cil")
        try add(product, "mapping/\(mapping).cil")
        return result + [("published", published), ("vendor", vendorPolicy), ("odm", odmPolicy), ("genfs", genfs)]
    }

    /// Nil for a policy that the compiler refuses.
    static func compile(_ inputs: [(String, [UInt8])]) -> [UInt8]? {
        // One buffer keeps every file in its place during the call.
        let all = inputs.flatMap(\.1)
        let names = inputs.map { strdup($0.0) }
        defer { names.forEach { free($0) } }
        return all.withUnsafeBufferPointer { buffer in
            var at = 0
            var texts: [fw_text] = []
            for (index, input) in inputs.enumerated() where !input.1.isEmpty {
                texts.append(fw_text(name: names[index], data: buffer.baseAddress! + at, size: input.1.count))
                at += input.1.count
            }
            var policy: UnsafeMutablePointer<UInt8>?
            var size = 0
            guard fw_policy_compile(texts, texts.count, version, &policy, &size) == 0, let policy else { return nil }
            defer { free(policy) }
            return Array(UnsafeBufferPointer(start: policy, count: size))
        }
    }

    /// Fills the files of the written odm partition. False where init has to
    /// compile the policy; only cancelling and a failing disk end the import.
    static func add(
        to disk: inout SystemDisk, partitions: [String], written: ByteSource, file output: OutputFile, work: Work
    ) throws -> Bool {
        func open(_ name: String) throws -> FolderReader? {
            guard let partition = disk.partitions.first(where: { $0.name == name }) else { return nil }
            return try FileSystems.open(try written.slice(partition.start, partition.size, name))
        }
        do {
            // In a system that has the others as folders, what init sees there
            // depends on more than the files.
            guard Set(["system", "system_ext", "product"]).isSubset(of: partitions),
                let vendor = try open("vendor"), let odm = try open("odm"),
                try odm.file(file, limit: largestFile) == []
            else { return false }
            var sides: [Side] = []
            var changes: [(path: String, data: [UInt8])] = []
            for name in ["system", "system_ext", "product"] {
                guard let files = try open(name) else { return false }
                let isRoot = try name == "system" && files.folder("system/etc") != nil
                let side = Side(name: name, files: files, root: isRoot ? "system/" : "")
                let place = file + (name == "system" ? ".plat" : ".\(name)") + "_sepolicy_and_mapping.sha256"
                // Init takes no precompiled policy when one of the two is missing.
                guard let hash = try side.hash(), hash.count == 64, try odm.file(place, limit: 4096) == [] else {
                    return false
                }
                sides.append(side)
                changes.append((place, hash + [0x0a]))
            }
            try work.check()
            guard let inputs = try inputs(sides, vendor: vendor, odm: odm), let policy = compile(inputs) else {
                return false
            }
            try work.check()
            // The policy comes first: init takes none whose hashes are not there.
            changes.insert((file, policy), at: 0)
            let needed = changes.reduce(0) { $0 + roundUp(Int64($1.data.count), to: SystemDisk.alignment) }
            guard let room = disk.partitions.first(where: { $0.name == "odm" })?.room,
                needed <= Int64(room.count) - Only64Bit.room
            else { return false }
            for change in changes {
                guard let partition = disk.partitions.first(where: { $0.name == "odm" }), let odm = try open("odm")
                else { return false }
                let edits = try odm.replace(change.path, [], with: change.data, room: partition.room, work: work)
                try disk.edit("odm", edits, written: written, file: output)
            }
            return true
        } catch let error where PhoneProperties.isAboutTheImage(error) {
            return false
        }
    }
}
