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
    var commandLine: [UInt8]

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
        commandLine = try FileSource(folder.appendingPathComponent("kernel-command-line.txt")).contents(
            limit: 1 << 16, "kernel-command-line.txt")
    }

    private static func bytes(_ hex: String) -> [UInt8]? {
        let digits = hex.utf8.compactMap { Character(UnicodeScalar($0)).hexDigitValue }
        guard digits.count == hex.utf8.count, digits.count % 2 == 0 else { return nil }
        return stride(from: 0, to: digits.count, by: 2).map { UInt8(digits[$0] << 4 | digits[$0 + 1]) }
    }
}
