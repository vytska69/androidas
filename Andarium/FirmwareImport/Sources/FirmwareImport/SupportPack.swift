// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// The vendor side the application carries (`andarium-support`).
struct SupportPack {
    struct Image {
        var source: ByteSource
        var sha256: [UInt8]
    }

    var sdk: Int
    var vendorAPI: Int
    var images: [String: Image]
    /// The odm image that has a screen reader too, for a firmware without one.
    var odmWithReader: Image? { images["odm_screen_reader"] }
    var commandLine: [UInt8]
    /// Partitions of phone makers that the pack's fstab names. First-stage init
    /// stops without one of them, so the disk has every one, empty if need be.
    var optionalPartitions: [String]

    /// Names what an import takes from here besides the firmware: the pack, the
    /// kernel's command line and the importer's own changes to the system. Two
    /// builds of the application with the same one make the same system of a
    /// firmware.
    static func identity(_ folder: URL) throws -> String {
        // The description has the SHA-256 of every image.
        var data = Array(
            "\(revision)\n\((PhoneProperties.disabled + PhoneProperties.said).joined(separator: "\n"))\n".utf8)
        for name in ["support.json", "kernel-command-line.txt"] {
            data += try FileSource(folder.appendingPathComponent(name)).contents(limit: 1 << 20, name) + [0]
        }
        return hex(try Digest.sha256(data))
    }

    /// Goes up with a change of the importer that systems imported before it are
    /// to have too (`FirmwareImporter.refresh`).
    private static let revision = 1

    init(_ folder: URL) throws {
        let unusable = FirmwareImportError.unreadable("support.json")
        let description = try FileSource(folder.appendingPathComponent("support.json")).contents(
            limit: 1 << 20, "support.json")
        guard let root = try? JSONSerialization.jsonObject(with: Data(description)) as? [String: Any],
            root["schema"] as? Int == 1, let sdk = root["sdk"] as? Int, let vendorAPI = root["vendor_api"] as? Int,
            let partitions = root["partitions"] as? [[String: Any]]
        else { throw unusable }
        self.sdk = sdk
        self.vendorAPI = vendorAPI
        images = [:]
        for item in partitions {
            guard let name = item["name"] as? String, let file = item["file"] as? String,
                let size = item["size"] as? Int,
                let digest = (item["sha256"] as? String).flatMap(Self.bytes), digest.count == 32, !file.contains("/")
            else { throw unusable }
            let source = try FileSource(folder.appendingPathComponent(file))
            guard source.size == Int64(size), size > 0 else { throw FirmwareImportError.unreadable(file) }
            images[name] = Image(source: source, sha256: digest)
        }
        for name in ["init_boot", "recovery", "vendor", "odm", "empty"] where images[name] == nil {
            throw FirmwareImportError.unreadable("support.json: \(name)")
        }
        // A pack that names none has an fstab without them.
        guard let optional = (root["optional_partitions"] ?? [String]()) as? [String], optional.count <= 64,
            optional.allSatisfy(Self.isPartitionName),
            !optional.contains(where: { name in SystemDisk.policy.contains { $0.name == name } })
        else { throw unusable }
        optionalPartitions = optional
        commandLine = try FileSource(folder.appendingPathComponent("kernel-command-line.txt")).contents(
            limit: 1 << 16, "kernel-command-line.txt")
    }

    /// What the reader of the layout accepts.
    private static func isPartitionName(_ name: String) -> Bool {
        guard let first = name.utf8.first, (97...122).contains(first) else { return false }
        return name.utf8.count <= 36
            && name.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 95 }
    }

    static func bytes(_ hex: String) -> [UInt8]? {
        let digits = hex.utf8.compactMap { Character(UnicodeScalar($0)).hexDigitValue }
        guard digits.count == hex.utf8.count, digits.count % 2 == 0 else { return nil }
        return stride(from: 0, to: digits.count, by: 2).map { UInt8(digits[$0] << 4 | digits[$0 + 1]) }
    }
}
