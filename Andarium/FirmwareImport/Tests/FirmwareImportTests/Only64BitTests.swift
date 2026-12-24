// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import XCTest

@testable import FirmwareImport

/// Systems without 32-bit support and the vendor side they get.
final class Only64BitTests: XCTestCase {
    private func program(_ bits: UInt8, _ machine: UInt8) -> [UInt8] {
        [0x7f, 0x45, 0x4c, 0x46, bits, 1, 1] + [UInt8](repeating: 0, count: 9) + [3, 0, machine, 0]
    }

    func testPrograms() {
        let arm64 = program(2, 183), arm = program(1, 40)
        func check(_ files: [String: [UInt8]], _ expected: Bool?, line: UInt = #line) {
            XCTAssertEqual(Only64Bit.isNeeded { files[$0] }, expected, line: line)
        }
        check(["app_process64": arm64], true)
        check(["app_process64": arm64, "app_process32": arm, "bootstrap/linker": arm], false)
        check(["app_process64": arm64, "app_process32": arm, "linker": arm], false)
        check(["app_process64": arm64, "app_process32": arm], true)
        check(["app_process64": arm64, "bootstrap/linker": arm], true)
        // Both programs, but init finds a script for the 64-bit zygote alone.
        let both = ["app_process64": arm64, "app_process32": arm, "linker": arm]
        XCTAssertEqual(Only64Bit.isNeeded(scripts: ["init.rc", "init.zygote64.rc"]) { both[$0] }, true)
        for scripts in [["init.zygote64.rc", "init.zygote64_32.rc"], ["init.zygote64_32.rc"], ["init.rc"]] {
            XCTAssertEqual(Only64Bit.isNeeded(scripts: scripts) { both[$0] }, false)
        }
        // Programs in name only.
        check(["app_process64": arm64, "app_process32": arm64, "bootstrap/linker": arm], true)
        check(["app_process64": arm64, "app_process32": Array("#!/bin/sh".utf8), "bootstrap/linker": arm], true)
        check(["app_process64": arm64, "app_process32": arm, "bootstrap/linker": program(1, 3)], true)
        // Nothing is known of a system without the 64-bit zygote.
        check([:], nil)
        check(["app_process32": arm, "bootstrap/linker": arm], nil)
        check(["app_process64": Array(arm64.prefix(19))], nil)
    }

    func testMarks() {
        let text = "a=b\n#only-64-bit ro.zygote=zygote64\n #only-64-bit c=d\n#only-64-bit x\n#only-64-bit e="
        let (data, found) = Only64Bit.enable(in: Array(text.utf8))
        XCTAssertEqual(
            String(decoding: data, as: UTF8.self),
            "a=b\n             ro.zygote=zygote64\n #only-64-bit c=d\n#only-64-bit x\n             e=")
        XCTAssertEqual(found, ["ro.zygote", "e"])
    }

    /// The mark is the one the pack is made with.
    func testTheMarkIsThePacks() throws {
        let script = try String(
            contentsOf: Fixtures.repository.appendingPathComponent("Andarium/scripts/make-support-pack.py"),
            encoding: .utf8)
        XCTAssertTrue(script.contains("ODM_64_BIT_MARK = \"\(String(decoding: Only64Bit.mark, as: UTF8.self))\"\n"))
        XCTAssertTrue(script.contains("\"\(Only64Bit.property)\": \"zygote64\""))
    }

    private struct Imported {
        var info: FirmwareInfo
        var odm: URL
        var manifest: [String: Any]
        var origin: [String: Any]
        var warnings: [String]
    }

    private func run(_ name: String, support: URL? = nil) throws -> Imported {
        let support = try support ?? Fixtures.support()
        let parent = Fixtures.temporary()
        let folder = parent.appendingPathComponent("system")
        let file = try Fixtures.file(name)
        let info = try FirmwareImporter.run(
            [file], support: support, into: folder, progress: { _ in }, isCancelled: { false })
        XCTAssertEqual(try FirmwareImporter.inspect([file], support: support, isCancelled: { false }), info)
        let layout = folder.appendingPathComponent("guest/partition-layout.json")
        let disk = folder.appendingPathComponent("guest/system.img")
        let tool = Fixtures.repository.appendingPathComponent("android/lineage-24/tools/ubd-disk.py")
        let (status, output) = try Fixtures.launch(
            "python3", [tool.path, "verify", "--layout", layout.path, "--disk", disk.path, "--hash"])
        XCTAssertEqual(status, 0, output)
        func object(_ file: URL) throws -> [String: Any] {
            try XCTUnwrap(try JSONSerialization.jsonObject(with: try Data(contentsOf: file)) as? [String: Any])
        }
        let system = try XCTUnwrap(try object(layout)["system_disk"] as? [String: Any])
        let entries = try XCTUnwrap(system["partitions"] as? [[String: Any]])
        let entry = try XCTUnwrap(entries.first { $0["name"] as? String == "odm" })
        let odm = parent.appendingPathComponent("odm.img")
        try Data(
            try FileSource(disk).bytes(
                at: Int64(try XCTUnwrap(entry["start_bytes"] as? Int)),
                count: try XCTUnwrap(entry["image_bytes"] as? Int))
        ).write(to: odm)
        try FileManager.default.removeItem(at: disk)
        let manifest = try object(folder.appendingPathComponent("release-manifest.json"))
        let origin = try XCTUnwrap(manifest["import"] as? [String: Any])
        let warnings = try XCTUnwrap(origin["warnings"] as? [[String: Any]])
        return Imported(
            info: info, odm: odm, manifest: manifest, origin: origin,
            warnings: warnings.compactMap { $0["kind"] as? String })
    }

    private func abis(_ manifest: [String: Any]) -> [String]? {
        (manifest["android"] as? [String: Any])?["abi_list"] as? [String]
    }

    func testSystemsWithoutTheOtherHalf() throws {
        for name in ["only64", "only64-linker", "only64-zygote", "only64-script"] {
            let result = try run(name + ".img")
            XCTAssertTrue(result.info.warnings.contains(.only64Bit), name)
            XCTAssertTrue(result.warnings.contains("only64Bit"), name)
            XCTAssertFalse(result.warnings.contains("propertiesKept"), name)
            XCTAssertEqual(abis(result.manifest), ["arm64-v8a"], name)
            let reader = try FileSystems.open(try FileSource(result.odm))
            let text = String(
                decoding: try XCTUnwrap(try reader.file("etc/build.prop", limit: 1 << 20)), as: UTF8.self)
            XCTAssertTrue(text.contains("\n             ro.zygote=zygote64\n"), name)
            XCTAssertTrue(text.contains("\n             ro.odm.product.cpu.abilist32=\n"), name)
            XCTAssertFalse(text.contains("#"), name)
            // These get the screen reader's image, whose other files stay.
            XCTAssertEqual(try reader.file("app/a", limit: 1 << 20), [UInt8](repeating: 0, count: 300_000), name)
            let (status, output) = try Fixtures.launch("fsck.erofs", ["--extract", result.odm.path])
            XCTAssertEqual(status, 0, "\(name): \(output)")
        }
    }

    func testASystemWithBothKeepsTheVendorSide() throws {
        let result = try run("both.img")
        XCTAssertFalse(result.info.warnings.contains(.only64Bit))
        XCTAssertFalse(result.warnings.contains("only64Bit"))
        XCTAssertEqual(abis(result.manifest), ["arm64-v8a", "armeabi-v7a", "armeabi"])
        let original = try Data(contentsOf: try Fixtures.file("support/odm.img"))
        let odm = try Data(contentsOf: result.odm)
        XCTAssertEqual(odm.prefix(original.count), original)
        XCTAssertTrue(odm.dropFirst(original.count).allSatisfy { $0 == 0 })
    }

    /// A pack from before the marks: the manifest says what the start will meet.
    func testAPackWithoutTheMarks() throws {
        let copy = Fixtures.temporary().appendingPathComponent("support")
        try FileManager.default.copyItem(at: try Fixtures.support(), to: copy)
        let file = copy.appendingPathComponent("support.json")
        var description = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: try Data(contentsOf: file)) as? [String: Any])
        var partitions = try XCTUnwrap(description["partitions"] as? [[String: Any]])
        partitions.removeAll { ["odm", "odm_screen_reader"].contains($0["name"] as? String) }
        // An image without the file.
        var odm = try XCTUnwrap(partitions.first { $0["name"] as? String == "vendor" })
        odm["name"] = "odm"
        description["partitions"] = partitions + [odm]
        try JSONSerialization.data(withJSONObject: description).write(to: file)
        let result = try run("only64.img", support: copy)
        XCTAssertTrue(result.warnings.contains("only64Bit"))
        XCTAssertTrue(result.warnings.contains("propertiesKept"))
    }
}
