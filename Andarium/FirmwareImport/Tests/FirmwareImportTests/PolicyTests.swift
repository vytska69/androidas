// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import XCTest

@testable import FirmwareImport

/// The SELinux policy compiled for the imported system.
final class PolicyTests: XCTestCase {
    /// Whether the manifest says there is a policy, and the odm image.
    private func run(_ name: String) throws -> (hasPolicy: Bool?, odm: URL) {
        let parent = Fixtures.temporary()
        let folder = parent.appendingPathComponent("system")
        _ = try FirmwareImporter.run(
            [try Fixtures.file(name)], support: try Fixtures.support(), into: folder, progress: { _ in },
            isCancelled: { false })
        func object(_ path: String) throws -> [String: Any] {
            let data = try Data(contentsOf: folder.appendingPathComponent(path))
            return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
        let layout = try XCTUnwrap(try object("guest/partition-layout.json")["system_disk"] as? [String: Any])
        let entries = try XCTUnwrap(layout["partitions"] as? [[String: Any]])
        let entry = try XCTUnwrap(entries.first { $0["name"] as? String == "odm" })
        let odm = parent.appendingPathComponent("odm.img")
        let disk = try FileSource(folder.appendingPathComponent("guest/system.img"))
        try Data(
            try disk.bytes(
                at: Int64(try XCTUnwrap(entry["start_bytes"] as? Int)),
                count: try XCTUnwrap(entry["image_bytes"] as? Int))
        ).write(to: odm)
        let origin = try object("release-manifest.json")["import"] as? [String: Any]
        return (origin?["policy_precompiled"] as? Bool, odm)
    }

    private func file(_ odm: URL, _ suffix: String = "") throws -> [UInt8] {
        let reader = try FileSystems.open(try FileSource(odm))
        return try XCTUnwrap(try reader.file(PrecompiledPolicy.file + suffix, limit: 1 << 20))
    }

    func testThePolicyIsWhatSecilcMakes() throws {
        let (hasPolicy, odm) = try run("policy.zip")
        XCTAssertEqual(hasPolicy, true)
        for (part, digit) in [("plat", "1"), ("system_ext", "2"), ("product", "3")] {
            XCTAssertEqual(
                try file(odm, ".\(part)_sepolicy_and_mapping.sha256"),
                Array((String(repeating: digit, count: 64) + "\n").utf8), part)
        }
        let policy = try file(odm)
        // The magic number of a kernel policy and its name.
        XCTAssertEqual(Array(policy.prefix(16)), [0x8c, 0xff, 0x7c, 0xf9, 8, 0, 0, 0] + Array("SE Linux".utf8))
        XCTAssertEqual(policy[16], 30)
        let (status, output) = try Fixtures.launch("fsck.erofs", ["--extract", odm.path])
        XCTAssertEqual(status, 0, output)
        // Of the same files, from the secilc of Android 17 and init's options.
        XCTAssertEqual(
            hex(try Digest.sha256(policy)), "14b50923a8273de18b56cc09a5301940f164143f8a3d8cb5db549dbfdaec8c99")
    }

    /// Init compiles the policy itself where one of the files is empty.
    func testOthersAreLeftToInit() throws {
        for name in ["old", "broken", "damaged", "no-hash", "no-mapping"] {
            let (hasPolicy, odm) = try run("policy-\(name).zip")
            XCTAssertEqual(hasPolicy, false, name)
            for suffix in ["", ".plat", ".system_ext", ".product"] {
                let end = suffix.isEmpty ? "" : "_sepolicy_and_mapping.sha256"
                XCTAssertEqual(try file(odm, suffix + end).count, 0, name + suffix)
            }
        }
    }

    /// The files' names are the pack's.
    func testTheFilesAreThePacks() throws {
        let script = try String(
            contentsOf: Fixtures.repository.appendingPathComponent("Andarium/scripts/make-support-pack.py"),
            encoding: .utf8)
        XCTAssertTrue(script.contains("\nPRECOMPILED = \"\(PrecompiledPolicy.file)\"\n"))
    }
}
