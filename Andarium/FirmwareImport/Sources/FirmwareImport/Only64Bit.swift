// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// A system without 32-bit support, and the vendor side for it.
///
/// The support pack's vendor partition is that of a system with both: its
/// `ro.zygote` has init run a 32-bit self test whose failure restarts the machine,
/// and start a 32-bit zygote. The pack's odm images hold the properties of a
/// 64-bit vendor side as well, behind a mark that makes each a comment. Init reads
/// odm's file after vendor's, and the later line of a name counts
/// (init/property_service.cpp, PropertyLoadBootDefaults).
enum Only64Bit {
    /// `ODM_64_BIT_MARK` of make-support-pack.py.
    static let mark = Array("#only-64-bit ".utf8)
    static let file = "etc/build.prop"
    /// What decides which zygotes and self tests init has.
    static let property = "ro.zygote"
    /// The room odm keeps behind its image for the changed file.
    static let room: Int64 = 64 << 10

    /// Whether a system can run 64-bit code alone, or starts no other zygote. Nil
    /// where its programs do not say. `scripts` are the names in its `etc/init/hw`.
    /// `program` gives a regular file's contents from its `bin`: a link into the
    /// runtime APEX proves nothing, for it can be there without its target.
    static func isNeeded(scripts: [String] = [], _ program: (String) throws -> [UInt8]?) rethrows -> Bool? {
        func isProgram(_ name: String, _ kind: UInt8, _ machine: UInt8) throws -> Bool {
            guard let data = try program(name), data.count >= 20 else { return false }
            return data.starts(with: [0x7f, 0x45, 0x4c, 0x46, kind, 1]) && data[18] == machine && data[19] == 0
        }
        guard try isProgram("app_process64", 2, 183) else { return nil }
        // Init imports the zygotes' script by `ro.zygote`. A system built with both
        // halves for a phone with a 64-bit zygote alone (core_64_bit_only.mk) has no
        // script for two, and with `zygote64_32` it would start none.
        if scripts.contains("init.zygote64.rc"), !scripts.contains("init.zygote64_32.rc") { return true }
        // Init's self test runs before any APEX is there, with the system's own linker.
        let hasLinker = try isProgram("bootstrap/linker", 1, 40) || isProgram("linker", 1, 40)
        return try !(hasLinker && isProgram("app_process32", 1, 40))
    }

    /// The same text with spaces in place of the marks, which init skips, and the
    /// names behind them.
    static func enable(in data: [UInt8]) -> (data: [UInt8], found: [String]) {
        var result = data
        var found: [String] = []
        for line in data.split(separator: 0x0a) where line.starts(with: mark) {
            let property = line.dropFirst(mark.count)
            guard let equals = property.firstIndex(of: 0x3d) else { continue }
            result.replaceSubrange(
                line.startIndex..<property.startIndex, with: repeatElement(0x20, count: mark.count))
            found.append(String(decoding: property[..<equals], as: UTF8.self))
        }
        return (result, found)
    }

    /// Changes the written odm partition. False where the pack has nothing to
    /// turn on.
    static func enable(
        in disk: inout SystemDisk, written: ByteSource, file output: OutputFile, work: Work
    ) throws -> Bool {
        guard let odm = disk.partitions.first(where: { $0.name == "odm" }) else { return false }
        do {
            let reader = try FileSystems.open(try written.slice(odm.start, odm.size, odm.name))
            guard let old = try reader.file(file, limit: 1 << 20) else { return false }
            let (new, found) = enable(in: old)
            guard found.contains(property) else { return false }
            let edits = try reader.replace(file, old, with: new, room: odm.contentBytes..<odm.size, work: work)
            try disk.edit(odm.name, edits, written: written, file: output)
            return true
        } catch let error where PhoneProperties.isAboutTheImage(error) {
            return false
        }
    }
}
