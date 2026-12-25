// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import XCTest

@testable import FirmwareImport

/// The phone's properties that an import makes comments.
final class PropertyTests: XCTestCase {
    private let paths = ["system/build.prop", "system/system_ext/etc/build.prop", "system/product/etc/build.prop"]

    func testLines() {
        func check(_ text: String, _ expected: String, _ found: [String] = ["ro.bpf.kver_override"]) {
            let result = PhoneProperties.disable(in: Array(text.utf8))
            XCTAssertEqual(String(decoding: result.data, as: UTF8.self), expected)
            XCTAssertEqual(result.found, found)
        }
        check("ro.bpf.kver_override=5.10.239", "#o.bpf.kver_override=5.10.239")
        check("a=b\n\n \tro.bpf.kver_override =\n", "a=b\n\n \t#o.bpf.kver_override =\n")
        // A name once more counts again.
        check(
            "ro.bpf.kver_override=1\r\nro.bpf.kver_override=2\r\n",
            "#o.bpf.kver_override=1\r\n#o.bpf.kver_override=2\r\n")
        check(
            "ro.hardware.egl=adreno\nro.hardware=qcom\nro.sf.lcd_density=440\nro.hardware.egl=adreno\n",
            "#o.hardware.egl=adreno\nro.hardware=qcom\n#o.sf.lcd_density=440\n#o.hardware.egl=adreno\n",
            ["ro.hardware.egl", "ro.sf.lcd_density"])
        check(
            "persist.sys.fuse.bpf.override=true\npersist.sys.fuse.passthrough.enable=true\nro.fuse.bpf.enabled=true\n",
            "#ersist.sys.fuse.bpf.override=true\npersist.sys.fuse.passthrough.enable=true\n#o.fuse.bpf.enabled=true\n",
            ["persist.sys.fuse.bpf.override", "ro.fuse.bpf.enabled"])
        // As a Pixel's product partition has them.
        check(
            "persist.radio.multisim.config=dsds\npersist.radio.reboot_on_modem_change=false\n",
            "#ersist.radio.multisim.config=dsds\npersist.radio.reboot_on_modem_change=false\n",
            ["persist.radio.multisim.config"])
        // As HyperOS's system partition has it.
        check(
            "persist.debug.wfd.enable=1\npersist.sys.wfd.virtual=0\n",
            "#ersist.debug.wfd.enable=1\npersist.sys.wfd.virtual=0\n",
            ["persist.debug.wfd.enable"])
        // As its product partition has them; only the one that turns it on goes.
        check(
            "persist.sys.umms.v2=true\npersist.sys.mmms.switch=true\n",
            "#ersist.sys.umms.v2=true\npersist.sys.mmms.switch=true\n",
            ["persist.sys.umms.v2"])
        // As HyperOS's system_ext partition has it.
        check(
            "ro.miui.block_device_path=/dev/block/bootdevice/by-name\nro.miui.cust_erofs=1\n",
            "#o.miui.block_device_path=/dev/block/bootdevice/by-name\nro.miui.cust_erofs=1\n",
            ["ro.miui.block_device_path"])
        // The low-memory profile: a phone that sets it off has that made a comment, and
        // the value this machine wants is said elsewhere; a line that already says what
        // is wanted is left, so `say` does not meet its own value twice.
        check("ro.config.low_ram=false\n", "#o.config.low_ram=false\n", ["ro.config.low_ram"])
        check("ro.config.low_ram=true\n", "ro.config.low_ram=true\n", [])
        for text in [
            "", "#ro.bpf.kver_override=1\n", "ro.bpf.kver_overrides=1\n", "x=ro.bpf.kver_override=1\n",
            "ro.bpf.kver_override\n", "ro.build.fingerprint=a/b/c:17/ID/1:user/release-keys\n",
        ] { check(text, text, []) }
    }

    func testWhatIsSaid() {
        // say() overwrites the start of a comment line long enough to hold "<prop>\n#",
        // one comment per property, in the order of the list and of the document, and
        // keeps the file's length. Each property must be said, and the length held.
        let long = "# " + String(repeating: "x", count: 40)
        let other = "# " + String(repeating: "y", count: 40)
        func check(_ text: String, _ said: [String]) {
            let result = PhoneProperties.say(in: PhoneProperties.disable(in: Array(text.utf8)).data)
            let out = String(decoding: result.data, as: UTF8.self)
            XCTAssertEqual(result.said, said, text)
            XCTAssertEqual(result.data.count, text.utf8.count, text)
            for prop in said { XCTAssertTrue(out.contains(prop + "\n"), "\(prop) in \(out)") }
        }
        // Two comments long enough: both are said, in the list's order.
        check("\(long)\n\(other)\na=b\n", ["sys.use_memfd=true", "ro.config.low_ram=true"])
        // One: only the first fits; the rest of the comment it takes is not reused.
        check("\(long)\na=b\n", ["sys.use_memfd=true"])
        // None long enough, or nothing to say: the text is left.
        for text in ["", "a=b\n", "# short\n", "sys.use_memfd=true\nro.config.low_ram=true\n\(long)\n"] {
            check(text, [])
        }
        // A line that says one of them something else is made a comment, and the value
        // is then said in a comment slot.
        let result = PhoneProperties.say(
            in: PhoneProperties.disable(in: Array("\(long)\nsys.use_memfd=false\n\(other)\n".utf8)).data)
        let out = String(decoding: result.data, as: UTF8.self)
        XCTAssertTrue(out.contains("sys.use_memfd=true\n"), out)
        XCTAssertTrue(out.contains("#ys.use_memfd=false\n"), out)
    }

    /// Nothing that says what a system is, or vouches for it, may be in the list.
    func testTheListNamesNoIdentity() {
        for name in PhoneProperties.disabled + PhoneProperties.said {
            for part in [
                "fingerprint", "product.", "build.", "boot.", "serial", "verified", "vbmeta", "crypto", "drm", "secure",
                "debuggable", "license", "oem", "attest",
            ] { XCTAssertFalse(name.contains(part), name) }
        }
    }

    private func object(_ file: URL) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: try Data(contentsOf: file)) as? [String: Any])
    }

    private struct Imported {
        var image: URL
        var origin: [String: Any]
        var warnings: [String]
    }

    /// Imports a file, verifies the folder and takes a partition out of it.
    private func run(_ file: URL, _ partition: String = "system", keep: Bool = false) throws -> Imported {
        let parent = Fixtures.temporary()
        let folder = parent.appendingPathComponent("system")
        let first = try FirmwareImporter.inspect([file], support: try Fixtures.support(), isCancelled: { false })
        let info = try FirmwareImporter.run(
            [file], support: try Fixtures.support(), into: folder, progress: { _ in }, isCancelled: { false })
        XCTAssertEqual(first, info)
        let layoutFile = folder.appendingPathComponent("guest/partition-layout.json")
        let disk = folder.appendingPathComponent("guest/system.img")
        let tool = Fixtures.repository.appendingPathComponent("android/lineage-24/tools/ubd-disk.py")
        let (status, output) = try Fixtures.launch(
            "python3", [tool.path, "verify", "--layout", layoutFile.path, "--disk", disk.path, "--hash"])
        XCTAssertEqual(status, 0, output)
        let layout = try XCTUnwrap(try object(layoutFile)["system_disk"] as? [String: Any])
        let entries = try XCTUnwrap(layout["partitions"] as? [[String: Any]])
        let entry = try XCTUnwrap(entries.first { $0["name"] as? String == partition })
        let bytes = try FileSource(disk).bytes(
            at: Int64(try XCTUnwrap(entry["start_bytes"] as? Int)),
            count: try XCTUnwrap(entry["image_bytes"] as? Int))
        try FileManager.default.removeItem(at: disk)
        let image = parent.appendingPathComponent("\(partition).img")
        try Data(bytes).write(to: image)
        let manifest = try object(folder.appendingPathComponent("release-manifest.json"))
        XCTAssertEqual(
            manifest["release_id"] as? String, "imported-\(try XCTUnwrap(layout["sha256"] as? String).prefix(16))")
        let origin = try XCTUnwrap(manifest["import"] as? [String: Any])
        let warnings = try XCTUnwrap(origin["warnings"] as? [[String: Any]])
        return Imported(image: image, origin: origin, warnings: warnings.compactMap { $0["kind"] as? String })
    }

    private func changes(_ origin: [String: Any]) throws -> [String] {
        try (origin["properties_disabled"] as? [[String: Any]] ?? []).map {
            XCTAssertEqual($0["properties"] as? [String], ["ro.bpf.kver_override"])
            XCTAssertEqual($0["partition"] as? String, "system")
            return try XCTUnwrap($0["file"] as? String)
        }
    }

    /// The tree as every file but the three is, which are what `disable` says.
    private func expected() throws -> [String: [UInt8]] {
        let tree = try Fixtures.file("properties-tree").resolvingSymlinksInPath()
        var result: [String: [UInt8]] = [:]
        let files = try XCTUnwrap(FileManager.default.enumerator(at: tree, includingPropertiesForKeys: nil))
        for case let file as URL in files {
            var isFolder: ObjCBool = false
            guard FileManager.default.fileExists(atPath: file.path, isDirectory: &isFolder), !isFolder.boolValue else {
                continue
            }
            let path = String(file.path.dropFirst(tree.path.count + 1))
            var data = Array(try Data(contentsOf: file))
            if paths.contains(path) {
                data = PhoneProperties.disable(in: data).data
                if path == paths[0] { data = PhoneProperties.say(in: data).data }
                XCTAssertEqual(
                    String(decoding: data, as: UTF8.self).contains("sys.use_memfd=true\n"), path == paths[0])
                XCTAssertEqual(
                    String(decoding: data, as: UTF8.self).contains("ro.config.low_ram=true\n"), path == paths[0])
                XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("\nro.bpf.kver_override="))
            }
            result[path] = data
        }
        XCTAssertGreaterThan(result.count, 15)
        return result
    }

    private func compare(_ image: URL, _ files: [String: [UInt8]], _ name: String) throws {
        let reader = try FileSystems.open(try FileSource(image))
        for (path, data) in files {
            XCTAssertTrue(try reader.file(path, limit: 1 << 20) == data, "\(name) \(path)")
        }
    }

    func testEveryFileSystem() throws {
        let files = try expected()
        let images = try FileManager.default.contentsOfDirectory(atPath: try Fixtures.file("properties").path).sorted()
        XCTAssertGreaterThan(images.count, 18)
        for name in images where name != "ext4-shared.img" {
            let result = try run(try Fixtures.file("properties/" + name))
            XCTAssertEqual(try changes(result.origin), [paths[0], paths[1], paths[2]], name)
            let said = try XCTUnwrap(result.origin["properties_said"] as? [[String: Any]])
            XCTAssertEqual(said.map { $0["file"] as? String }, [paths[0]], name)
            XCTAssertEqual(
                said.first?["properties"] as? [String], ["sys.use_memfd=true", "ro.config.low_ram=true"], name)
            XCTAssertFalse(result.warnings.contains("propertiesKept"), name)
            try compare(result.image, files, name)
            // The file system's own tool finds nothing wrong, its checksums included.
            let isExt4 = name.hasPrefix("ext4")
            let (status, output) = try Fixtures.launch(
                isExt4 ? "e2fsck" : "fsck.erofs",
                isExt4 ? ["-fn", result.image.path] : ["--extract", result.image.path])
            XCTAssertEqual(status, 0, "\(name): \(output)")
            try mount(result.image, files, name)
            try FileManager.default.removeItem(at: result.image)
        }
    }

    /// As this computer's kernel reads it, where a test may mount.
    private func mount(_ image: URL, _ files: [String: [UInt8]], _ name: String) throws {
        #if os(Linux)
        guard getuid() == 0, ProcessInfo.processInfo.environment["FIRMWARE_MOUNT"] != nil else { return }
        let folder = Fixtures.temporary()
        let (status, output) = try Fixtures.launch("mount", ["-o", "ro,loop", image.path, folder.path])
        XCTAssertEqual(status, 0, "\(name): \(output)")
        guard status == 0 else { return }
        defer { _ = try? Fixtures.launch("umount", [folder.path]) }
        for (path, data) in files {
            XCTAssertTrue(
                Array(try Data(contentsOf: folder.appendingPathComponent(path))) == data, "\(name) \(path) mounted")
        }
        #endif
    }

    /// A block another file has too stays, and the import goes on.
    func testSharedBlocksAreLeft() throws {
        let result = try run(try Fixtures.file("properties/ext4-shared.img"))
        XCTAssertEqual(try changes(result.origin), [paths[1], paths[2]])
        XCTAssertTrue(result.warnings.contains("propertiesKept"))
        let warnings = try XCTUnwrap(result.origin["warnings"] as? [[String: Any]])
        XCTAssertEqual(warnings.last?["file"] as? String, paths[0])
        var files = try expected()
        files[paths[0]] = Array(
            try Data(contentsOf: try Fixtures.file("properties-tree").appendingPathComponent(paths[0])))
        try compare(result.image, files, "shared")
    }

    func testAFileLargerThanTheRoomIsLeft() throws {
        let folder = Fixtures.temporary()
        let etc = folder.appendingPathComponent("tree/system")
        try FileManager.default.createDirectory(at: etc, withIntermediateDirectories: true)
        let text = "ro.bpf.kver_override=5.10\n" + String(repeating: "# comment\n", count: 30_000)
        try Data(text.utf8).write(to: etc.appendingPathComponent("build.prop"))
        let image = folder.appendingPathComponent("large.img")
        let (status, output) = try Fixtures.launch(
            "mkfs.erofs", ["-zlz4hc", image.path, folder.appendingPathComponent("tree").path])
        XCTAssertEqual(status, 0, output)
        let result = try run(image)
        XCTAssertEqual(try changes(result.origin), [])
        XCTAssertTrue(result.warnings.contains("propertiesKept"))
        let original = try Data(contentsOf: image)
        XCTAssertEqual(try Data(contentsOf: result.image).prefix(original.count), original)
    }

    /// A system without the properties is on the disk as it is in the firmware.
    func testNothingToChange() throws {
        let result = try run(try Fixtures.file("gsi.img"))
        XCTAssertNil(result.origin["properties_disabled"])
        XCTAssertNil(result.origin["properties_said"])
        XCTAssertFalse(result.warnings.contains("propertiesKept"))
        let original = try Data(contentsOf: try Fixtures.file("gsi.img"))
        let image = try Data(contentsOf: result.image)
        XCTAssertEqual(image.prefix(original.count), original)
        XCTAssertTrue(image.dropFirst(original.count).allSatisfy { $0 == 0 })
    }

    /// The bytes read back must be those written: the original's where nothing
    /// changed, the edit's where something did.
    func testDamageBesideAndInsideAnEditIsFound() throws {
        let folder = Fixtures.temporary()
        let original = [UInt8]((0..<20_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        let source = folder.appendingPathComponent("source")
        try Data(original).write(to: source)
        for damage in [nil, 5, 100, 20_500, 21_000] as [Int?] {
            var disk = try SystemDisk(
                [(name: "system", source: try FileSource(source), expected: try Digest.sha256(original))],
                room: ["system": 40_000])
            let url = folder.appendingPathComponent("disk-\(damage ?? 0)")
            let file = try OutputFile(url, needed: disk.size)
            try disk.write(file, work: quiet)
            let written = try FileSource(url)
            // Two of the same bytes, and one behind the image.
            try disk.edit(
                "system",
                [
                    Edit(offset: 100, bytes: [1, 2, 3]), Edit(offset: 101, bytes: [9]),
                    Edit(offset: 20_480, bytes: [UInt8](repeating: 5, count: 100)),
                ], written: written, file: file)
            let place = disk.partitions[0].start
            XCTAssertEqual(try written.bytes(at: place + 100, count: 3), [1, 9, 3])
            guard let damage else {
                XCTAssertNoThrow(try disk.digests(written, work: quiet))
                continue
            }
            try [UInt8(77)].withUnsafeBytes { try file.write($0, at: place + Int64(damage)) }
            // Zeros behind everything are not an image's: only the digests of
            // the layout tell what is there.
            if damage == 21_000 {
                XCTAssertNoThrow(try disk.digests(written, work: quiet))
            } else {
                XCTAssertThrowsError(try disk.digests(written, work: quiet), "\(damage)")
            }
        }
    }
}
