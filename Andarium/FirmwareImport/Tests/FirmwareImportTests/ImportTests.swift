// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import XCTest

@testable import FirmwareImport

/// Whole imports: each kind of file to a finished system folder, held against
/// `ubd-disk.py verify` and against the images the fixtures were made from.
final class ImportTests: XCTestCase {
    private let phone = ["system", "system_ext", "product", "mi_ext"]

    private func inspect(_ names: [String]) throws -> FirmwareInfo {
        try FirmwareImporter.inspect(
            try names.map(Fixtures.file), support: try Fixtures.support(), isCancelled: { false })
    }

    /// Imports, checks the folder and compares the partitions with `expected`,
    /// a fixture's name for each.
    @discardableResult
    private func check(
        _ names: [String], kind: FirmwareInfo.Kind, name: String, brand: String?, expected: [String: String],
        warnings: [FirmwareWarning] = [], seen: ((FirmwareInfo) -> Void)? = nil
    ) throws -> URL {
        let first = try inspect(names)
        let folder = Fixtures.temporary().appendingPathComponent("system")
        let progress = Progress()
        let info = try FirmwareImporter.run(
            try names.map(Fixtures.file), support: try Fixtures.support(), into: folder, progress: progress.add,
            isCancelled: { false })
        XCTAssertEqual(info.kind, kind)
        XCTAssertEqual(info.name, name)
        XCTAssertEqual(info.brand, brand)
        XCTAssertEqual(Set(info.partitions), Set(expected.keys))
        XCTAssertEqual(info.warnings, warnings)
        XCTAssertEqual(info.fileName, URL(fileURLWithPath: names[0]).lastPathComponent)
        XCTAssertEqual(first, info, "the first look differs from the import")

        let fractions = progress.all.map(\.fraction)
        XCTAssertEqual(fractions, fractions.sorted())
        XCTAssertEqual(fractions.last, 1)
        XCTAssertTrue(progress.all.contains { $0.stage == .checking })

        let layoutFile = folder.appendingPathComponent("guest/partition-layout.json")
        let disk = folder.appendingPathComponent("guest/system.img")
        let tool = Fixtures.repository.appendingPathComponent("android/lineage-24/tools/ubd-disk.py")
        let (status, output) = try Fixtures.launch(
            "python3", [tool.path, "verify", "--layout", layoutFile.path, "--disk", disk.path, "--hash"])
        XCTAssertEqual(status, 0, output)

        let files = try FileManager.default.subpathsOfDirectory(atPath: folder.path).sorted()
        XCTAssertEqual(
            files,
            [
                "boot", "boot/kernel-command-line.txt", "guest", "guest/partition-layout.json", "guest/system.img",
                "release-manifest.json",
            ])
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path + ".partial"))

        let layout = try object(layoutFile)
        let system = try XCTUnwrap(layout["system_disk"] as? [String: Any])
        XCTAssertEqual(system["size_bytes"] as? Int, Int(info.bytesNeeded))
        let entries = try XCTUnwrap(system["partitions"] as? [[String: Any]])
        // The support pack's fstab names these, so none may be absent.
        let optional = ["mi_ext", "mi_product", "mipatch", "my_product", "optics", "prism"]
        let last = UnpackedModules.partition
        XCTAssertEqual(
            entries.compactMap { $0["name"] as? String },
            ["init_boot", "recovery", "system", "system_ext", "product", "vendor", "odm"]
                + Set(expected.keys.filter(Firmware.isExtra)).union(optional).sorted() + [last])
        let written = try FileSource(disk)
        for entry in entries {
            let partition = try XCTUnwrap(entry["name"] as? String)
            var fixture = "support/\(partition).img"
            if let own = expected[partition] {
                fixture = own
            } else if partition == "odm", warnings.contains(.screenReaderAdded) {
                fixture = "support/odm_screen_reader.img"
            } else if (["system_ext", "product", last] + optional).contains(partition) {
                fixture = "support/empty.img"
            }
            let want = try Data(contentsOf: try Fixtures.file(fixture))
            let got = try written.bytes(
                at: Int64(try XCTUnwrap(entry["start_bytes"] as? Int)),
                count: try XCTUnwrap(entry["image_bytes"] as? Int))
            // A super partition is rounded up.
            XCTAssertEqual(Data(got.prefix(want.count)), want, partition)
            XCTAssertTrue(got.dropFirst(want.count).allSatisfy { $0 == 0 }, partition)
        }
        return folder
    }

    private func object(_ file: URL) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: try Data(contentsOf: file)) as? [String: Any])
    }

    private var phoneImages: [String: String] {
        Dictionary(uniqueKeysWithValues: phone.map { ($0, "expected/\($0).img") })
    }

    private func checkPhone(_ names: String..., kind: FirmwareInfo.Kind) throws {
        try check(names, kind: kind, name: "HyperOS 4.0", brand: "Xiaomi", expected: phoneImages)
    }

    func testPayloadStoredInZip() throws { try checkPhone("payload.zip", kind: .payload) }
    func testPayloadDeflatedInZip64() throws { try checkPhone("payload-deflated.zip", kind: .payload) }
    func testPayloadAlone() throws { try checkPhone("payload.bin", kind: .payload) }
    func testSuper() throws { try checkPhone("super.img", kind: .super) }
    func testSparseSuperTakesFirstSlot() throws { try checkPhone("super-a.img", kind: .super) }
    func testSparseSuperTakesSecondSlot() throws { try checkPhone("super-b.img", kind: .super) }
    func testFastbootPackage() throws { try checkPhone("fastboot.tgz", kind: .super) }
    func testSamsungArchive() throws { try checkPhone("AP_TEST.tar.md5", kind: .super) }

    func testSuperInPieces() throws {
        // Not in order, and 10 and 11 sort behind 9.
        let names = [3, 11, 0, 7, 10, 2, 5, 1, 9, 4, 8, 6].map { "pieces/super.img_sparsechunk.\($0)" }
        try check(names, kind: .super, name: "HyperOS 4.0", brand: "Xiaomi", expected: phoneImages)
    }

    func testSamsungZipWithCarrierFiles() throws {
        var expected = phoneImages
        expected["prism"] = "expected/prism.img"
        try check(["samsung.zip"], kind: .super, name: "HyperOS 4.0", brand: "Xiaomi", expected: expected)
    }

    func testBlockImages() throws {
        var expected = phoneImages
        expected["mi_ext"] = nil
        try check(["blocks.zip"], kind: .images, name: "Android 17", brand: "Xiaomi", expected: expected)
    }

    func testImagesInNestedZip() throws {
        var expected = phoneImages
        expected["mi_ext"] = nil
        try check(["factory.zip"], kind: .images, name: "Android 17", brand: "Xiaomi", expected: expected)
    }

    func testSeveralChosenImages() throws {
        try check(
            ["expected/system.img", "expected/product.img", "expected/system_ext.img", "expected/mi_ext.img"],
            kind: .images,
            name: "HyperOS 4.0", brand: "Xiaomi", expected: phoneImages)
    }

    /// The firmware's own patches take the place of the empty image, and what
    /// signs them stays the partition's last bytes.
    func testPatchesOfTheFirmware() throws {
        var expected = phoneImages
        expected["mipatch"] = "expected/mipatch.img"
        let folder = try check(
            (phone + ["mipatch"]).map { "expected/\($0).img" }, kind: .images, name: "HyperOS 4.0", brand: "Xiaomi",
            expected: expected)
        let layout = try object(folder.appendingPathComponent("guest/partition-layout.json"))
        let entries = try XCTUnwrap((layout["system_disk"] as? [String: Any])?["partitions"] as? [[String: Any]])
        let entry = try XCTUnwrap(entries.first { $0["name"] as? String == "mipatch" })
        let image = try Data(contentsOf: try Fixtures.file("expected/mipatch.img"))
        XCTAssertEqual(image.count % Int(SystemDisk.alignment), 0)
        XCTAssertEqual(entry["image_bytes"] as? Int, image.count)
    }

    func testOneSlotOfImages() throws {
        var expected = phoneImages
        expected["mi_ext"] = nil
        for name in ["slots.zip", "slots-second.zip"] {
            try check([name], kind: .images, name: "Android 17", brand: "Xiaomi", expected: expected)
        }
        // The files unpacked from a super: those of the other slot can be empty.
        let names = ["system_b", "system_a", "product_a", "system_ext_a"].map { "unpacked/\($0).img" }
        try check(names, kind: .images, name: "Android 17", brand: "Xiaomi", expected: expected)
    }

    func testSecondSlotFromItsOwnTable() throws { try checkPhone("super-stale.img", kind: .super) }

    func testMissingPiece() throws {
        let names = (0..<12).filter { $0 != 5 }.map { "pieces/super.img_sparsechunk.\($0)" }
        XCTAssertThrowsError(try inspect(names)) {
            XCTAssertEqual($0 as? FirmwareImportError, .missingPartition("super.img (5)"))
        }
    }

    func testGenericImages() throws {
        for name in [
            "gsi.img", "lineage-24-gsi.img.gz", "lineage-24-gsi.img.xz", "gsi.img.blocks.xz", "gsi.img.zst", "gsi.zip",
        ] {
            try check(
                [name], kind: .gsi, name: "LineageOS 24.0", brand: "Lineage", expected: ["system": "expected/gsi.img"],
                warnings: [.screenReaderAdded])
        }
    }

    func testOlderSystem() throws {
        try check(
            ["old.img"], kind: .gsi, name: "One UI 5.1", brand: "generic", expected: ["system": "old.img"],
            warnings: [
                .olderAndroid(found: 33, needed: 37), .dynamicPartitionsMissing(["system_ext", "product"]),
                .screenReaderAdded,
            ])
    }

    func testSystemWithHalfTheMapping() throws {
        XCTAssertTrue(try inspect(["no-genfs.img"]).warnings.contains(.olderAndroid(found: 37, needed: 37)))
    }

    func testUnknownSystem() throws {
        try check(
            ["unknown.img"], kind: .gsi, name: "Android", brand: nil, expected: ["system": "unknown.img"],
            warnings: [.unknownAndroid, .dynamicPartitionsMissing(["system_ext", "product"]), .screenReaderAdded])
    }

    func testManifestAndRelease() throws {
        let folder = try check(
            ["payload.zip"], kind: .payload, name: "HyperOS 4.0", brand: "Xiaomi", expected: phoneImages)
        let manifestFile = folder.appendingPathComponent("release-manifest.json")
        let manifest = try object(manifestFile)
        let layout = try object(folder.appendingPathComponent("guest/partition-layout.json"))
        let sha = try XCTUnwrap((layout["system_disk"] as? [String: Any])?["sha256"] as? String)
        XCTAssertEqual(manifest["product_family"] as? String, "imported-android")
        XCTAssertEqual(manifest["release_id"] as? String, "imported-\(sha.prefix(16))")
        let android = try XCTUnwrap(manifest["android"] as? [String: Any])
        XCTAssertEqual(android["major"] as? Int, 17)
        XCTAssertEqual(android["build_number"] as? Int, 1)
        XCTAssertEqual(android["security_patch"] as? String, "2026-11-05")
        for feature in ["boot_options", "speech", "media_bridge", "display_edges"] { XCTAssertNil(android[feature]) }
        let origin = try XCTUnwrap(manifest["import"] as? [String: Any])
        XCTAssertEqual(origin["file"] as? String, "payload.zip")
        XCTAssertEqual(origin["kind"] as? String, "payload")
        XCTAssertEqual(origin["partitions"] as? [String], phone)

        // The same folder as the archive of a release comes back unchanged.
        let parent = folder.deletingLastPathComponent()
        for (name, arguments) in [("release.tar.gz", ["-czf"]), ("release.tar", ["--format=pax", "-cf"])] {
            let archive = parent.appendingPathComponent(name)
            let (status, output) = try Fixtures.launch("tar", arguments + [archive.path, "-C", parent.path, "system"])
            XCTAssertEqual(status, 0, output)
            let copy = parent.appendingPathComponent("copy-\(name)")
            // No support pack is needed for it.
            let nowhere = parent.appendingPathComponent("nowhere")
            let look = try FirmwareImporter.inspect([archive], support: nowhere, isCancelled: { false })
            let info = try FirmwareImporter.run(
                [archive], support: nowhere, into: copy, progress: { _ in }, isCancelled: { false })
            XCTAssertEqual(look, info)
            XCTAssertEqual(info.kind, .release)
            XCTAssertEqual(info.warnings, [])
            let (difference, text) = try Fixtures.launch("diff", ["-r", folder.path, copy.path])
            XCTAssertEqual(difference, 0, text)
        }
    }

    func testDataDiskAndGuidsAreThePolicys() throws {
        let policy = try object(
            Fixtures.repository.appendingPathComponent("android/lineage-24/support/image/disk-policy.json"))
        XCTAssertEqual(policy["data_disk"] as? NSDictionary, SystemDisk.dataDisk as NSDictionary)
        let system = try XCTUnwrap(policy["system_disk"] as? [String: Any])
        XCTAssertEqual(system["disk_guid"] as? String, SystemDisk.diskGuid)
        let entries = try ["boot_partitions", "filesystem_partitions"].flatMap {
            try XCTUnwrap(system[$0] as? [[String: String]])
        }
        XCTAssertEqual(entries.map { $0["name"] }, SystemDisk.policy.map(\.name))
        XCTAssertEqual(entries.map { $0["unique_guid"] }, SystemDisk.policy.map(\.guid))
        XCTAssertEqual(Set(entries.map { $0["type_guid"] }), [SystemDisk.typeGuid])
    }

    // MARK: Refusals

    /// `inspect` refuses with the error, or finds nothing when `late`; `run`
    /// refuses always and leaves nothing behind.
    private func refuse(_ name: String, _ expected: FirmwareImportError, late: Bool = false) throws {
        if late {
            XCTAssertNoThrow(try inspect([name]), name)
        } else {
            XCTAssertThrowsError(try inspect([name]), name) {
                XCTAssertEqual($0 as? FirmwareImportError, expected, name)
            }
        }
        let parent = Fixtures.temporary()
        XCTAssertThrowsError(
            try FirmwareImporter.run(
                [try Fixtures.file(name)], support: try Fixtures.support(),
                into: parent.appendingPathComponent("system"), progress: { _ in },
                isCancelled: { false }), name
        ) { XCTAssertEqual($0 as? FirmwareImportError, expected, name) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: parent.path), [], name)
    }

    func testRefusals() throws {
        try refuse("payload-delta.bin", .incremental)
        try refuse("payload-partial.bin", .incremental)
        try refuse("blocks-delta.zip", .incremental)
        try refuse("encrypted.zip", .encrypted)
        try refuse("phone.ozip", .encrypted)
        try refuse("photo.jpg", .notFirmware("photo.jpg"))
        try refuse("documents.zip", .notFirmware("documents.zip"))
        try refuse("vendor.zip", .missingPartition("system"))
        try refuse("large-blocks.img", .notFirmware("large-blocks.img"))
        try refuse("super-greedy.img", .damaged("super.img"))
        try refuse("payload-no-system.bin", .missingPartition("system"))
        try refuse("truncated.img.gz", .damaged("truncated.img.gz"))
        try refuse("x86.img", .unsupported("x86_64"))
        try refuse("payload-wrong.bin", .damaged("system"), late: true)
        try refuse("AP_WRONG.tar.md5", .damaged("AP_WRONG.tar.md5"), late: true)
        try refuse("gsi-wrong.zip", .damaged("system.img"), late: true)
        try refuse("missing.img", .unreadable("missing.img"))
        XCTAssertThrowsError(
            try FirmwareImporter.run(
                [try Fixtures.file("payload-damaged.bin")], support: try Fixtures.support(),
                into: Fixtures.temporary().appendingPathComponent("system"), progress: { _ in }, isCancelled: { false })
        ) {
            guard case .damaged = $0 as? FirmwareImportError else { return XCTFail("\($0)") }
        }
    }

    func testDamagedSupportPack() throws {
        let copy = Fixtures.temporary().appendingPathComponent("support")
        try FileManager.default.copyItem(at: try Fixtures.support(), to: copy)
        let vendor = copy.appendingPathComponent("vendor.img")
        var data = try Data(contentsOf: vendor)
        data[5000] ^= 1
        try data.write(to: vendor)
        XCTAssertThrowsError(
            try FirmwareImporter.run(
                [try Fixtures.file("gsi.img")], support: copy,
                into: Fixtures.temporary().appendingPathComponent("system"), progress: { _ in },
                isCancelled: { false })
        ) { XCTAssertEqual($0 as? FirmwareImportError, .damaged("vendor")) }
    }

    func testOptionalPartitionsOfTheSupportPack() throws {
        let copy = Fixtures.temporary().appendingPathComponent("support")
        try FileManager.default.copyItem(at: try Fixtures.support(), to: copy)
        let file = copy.appendingPathComponent("support.json")
        var description = try object(file)
        func names(_ value: Any?) throws -> [String] {
            description["optional_partitions"] = value
            try JSONSerialization.data(withJSONObject: description).write(to: file)
            return try SupportPack(copy).optionalPartitions
        }
        XCTAssertEqual(try names(nil), [])
        XCTAssertEqual(try names(["my_stock", "optics"]), ["my_stock", "optics"])
        for bad: Any in [["vendor"], ["My"], [""], ["../a"], [String(repeating: "a", count: 37)], [1], "optics"] {
            XCTAssertThrowsError(try names(bad), "\(bad)")
        }
    }

    /// A pack without one, as every pack was before, leaves the firmware silent
    /// and says so.
    func testSupportPackWithoutAScreenReader() throws {
        let copy = Fixtures.temporary().appendingPathComponent("support")
        try FileManager.default.copyItem(at: try Fixtures.support(), to: copy)
        let file = copy.appendingPathComponent("support.json")
        var description = try object(file)
        let partitions = try XCTUnwrap(description["partitions"] as? [[String: Any]])
        description["partitions"] = partitions.filter { $0["name"] as? String != "odm_screen_reader" }
        try JSONSerialization.data(withJSONObject: description).write(to: file)
        let folder = Fixtures.temporary().appendingPathComponent("system")
        let info = try FirmwareImporter.run(
            [try Fixtures.file("gsi.img")], support: copy, into: folder, progress: { _ in }, isCancelled: { false })
        XCTAssertEqual(info.warnings, [.noScreenReader])
        let layout = try object(folder.appendingPathComponent("guest/partition-layout.json"))
        let entries = try XCTUnwrap((layout["system_disk"] as? [String: Any])?["partitions"] as? [[String: Any]])
        let odm = try XCTUnwrap(entries.first { $0["name"] as? String == "odm" })
        // Without the other image there is no room kept for it.
        XCTAssertEqual(
            odm["image_bytes"] as? Int,
            try Data(contentsOf: copy.appendingPathComponent("odm.img")).count
                + Int(PrecompiledPolicy.room + Only64Bit.room))
    }

    func testTheAddedImageIsChecked() throws {
        let copy = Fixtures.temporary().appendingPathComponent("support")
        try FileManager.default.copyItem(at: try Fixtures.support(), to: copy)
        let image = copy.appendingPathComponent("odm_screen_reader.img")
        var data = try Data(contentsOf: image)
        data[data.count - 1] ^= 1
        try data.write(to: image)
        XCTAssertThrowsError(
            try FirmwareImporter.run(
                [try Fixtures.file("gsi.img")], support: copy,
                into: Fixtures.temporary().appendingPathComponent("system"), progress: { _ in },
                isCancelled: { false })
        ) { XCTAssertEqual($0 as? FirmwareImportError, .damaged("odm")) }
    }

    func testExistingSystemStays() throws {
        let folder = Fixtures.temporary()
        XCTAssertThrowsError(
            try FirmwareImporter.run(
                [try Fixtures.file("gsi.img")], support: try Fixtures.support(), into: folder, progress: { _ in },
                isCancelled: { false })
        ) { XCTAssertEqual($0 as? FirmwareImportError, .write(folder.lastPathComponent)) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path))
    }

    /// Cancelling at every question asked, from the first on.
    func testCancelAnywhere() throws {
        final class Counter: @unchecked Sendable {
            var left: Int
            init(_ left: Int) { self.left = left }
        }
        let files = [try Fixtures.file("samsung.zip")]
        let support = try Fixtures.support()
        var count = 0
        var wasCancelled = true
        while wasCancelled {
            let counter = Counter(count)
            let parent = Fixtures.temporary()
            do {
                _ = try FirmwareImporter.run(
                    files, support: support, into: parent.appendingPathComponent("system"), progress: { _ in },
                    isCancelled: {
                        counter.left -= 1
                        return counter.left < 0
                    })
                wasCancelled = false
            } catch {
                XCTAssertEqual(error as? FirmwareImportError, .cancelled)
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: parent.path), [])
            }
            try FileManager.default.removeItem(at: parent)
            count += max(1, count / 4)
        }
        XCTAssertGreaterThan(count, 20)
    }
}
