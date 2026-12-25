// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import XCTest

@testable import FirmwareImport

/// An imported system that gets the support pack of another build. What it has to
/// be is what an import of the same firmware with that pack makes.
final class RefreshTests: XCTestCase {
    private func object(_ file: URL) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: try Data(contentsOf: file)) as? [String: Any])
    }

    private func save(_ object: [String: Any], _ file: URL) throws {
        try JSONSerialization.data(withJSONObject: object).write(to: file)
    }

    /// The fixtures' pack as an earlier build could have had it.
    private func pack(
        vendor change: (inout Data) -> Void = { $0[5000] ^= 1 }, without optional: Set<String> = [],
        adding additions: [String] = []
    ) throws -> URL {
        let copy = Fixtures.temporary().appendingPathComponent("support")
        try FileManager.default.copyItem(at: try Fixtures.support(), to: copy)
        try Data("quiet=1 earlier\n".utf8).write(to: copy.appendingPathComponent("kernel-command-line.txt"))
        let vendor = copy.appendingPathComponent("vendor.img")
        var data = try Data(contentsOf: vendor)
        change(&data)
        try data.write(to: vendor)
        let file = copy.appendingPathComponent("support.json")
        var description = try object(file)
        var partitions = try XCTUnwrap(description["partitions"] as? [[String: Any]])
        let index = try XCTUnwrap(partitions.firstIndex { $0["name"] as? String == "vendor" })
        partitions[index]["size"] = data.count
        partitions[index]["sha256"] = hex(try Digest.sha256(Array(data)))
        description["partitions"] = partitions
        let names = try XCTUnwrap(description["optional_partitions"] as? [String])
        description["optional_partitions"] = names.filter { !optional.contains($0) } + additions
        try save(description, file)
        return copy
    }

    private func run(_ name: String, _ support: URL) throws -> URL {
        let folder = Fixtures.temporary().appendingPathComponent("system")
        _ = try FirmwareImporter.run(
            [try Fixtures.file(name)], support: support, into: folder, progress: { _ in }, isCancelled: { false })
        return folder
    }

    private func refresh(_ folder: URL, _ support: URL? = nil, isClone: Bool = false) throws -> URL {
        let new = Fixtures.temporary().appendingPathComponent("system.update")
        let progress = Progress()
        XCTAssertTrue(FirmwareImporter.isOutdated(folder, support: try support ?? Fixtures.support()))
        try FirmwareImporter.refresh(
            folder, support: try support ?? Fixtures.support(), into: new, progress: progress.add,
            isCancelled: { false }
        ) {
            // As on APFS, but for the space: everything is there, and what is not
            // written stays.
            isClone && (try? FileManager.default.copyItem(at: $0, to: $1)) != nil
        }
        XCTAssertFalse(FirmwareImporter.isOutdated(new, support: try support ?? Fixtures.support()))
        let fractions = progress.all.map(\.fraction)
        XCTAssertEqual(fractions, fractions.sorted())
        XCTAssertEqual(fractions.last, 1)
        // As strict about the places as the runtime (darwin/device/block/android_layout.cpp).
        let tool = Fixtures.repository.appendingPathComponent("android/lineage-24/tools/ubd-disk.py")
        let (status, output) = try Fixtures.launch(
            "python3",
            [
                tool.path, "verify", "--layout", new.appendingPathComponent("guest/partition-layout.json").path,
                "--disk", new.appendingPathComponent("guest/system.img").path, "--hash",
            ])
        XCTAssertEqual(status, 0, output)
        return new
    }

    private func entries(_ folder: URL) throws -> [[String: Any]] {
        let disk = try object(folder.appendingPathComponent("guest/partition-layout.json"))["system_disk"]
        return try XCTUnwrap((disk as? [String: Any])?["partitions"] as? [[String: Any]])
    }

    /// Every partition without the zeros at its end, by its name.
    private func contents(_ folder: URL) throws -> [String: String] {
        let disk = try FileSource(folder.appendingPathComponent("guest/system.img"))
        var result: [String: String] = [:]
        for entry in try entries(folder) {
            let bytes = try disk.bytes(
                at: Int64(try XCTUnwrap(entry["start_bytes"] as? Int)),
                count: try XCTUnwrap(entry["size_bytes"] as? Int))
            let end = (bytes.lastIndex { $0 != 0 } ?? -1) + 1
            result[try XCTUnwrap(entry["name"] as? String)] = hex(try Digest.sha256(Array(bytes[..<end])))
        }
        return result
    }

    private func used(_ folder: URL) throws -> [String: String] {
        try contents(folder).filter { !$0.key.hasPrefix("spare_") }
    }

    /// The manifest without what names the disk and says how long it took.
    private func comparable(_ folder: URL) throws -> NSDictionary {
        var manifest = try object(folder.appendingPathComponent("release-manifest.json"))
        manifest["release_id"] = nil
        var origin = try XCTUnwrap(manifest["import"] as? [String: Any])
        for key in ["seconds", "refreshed_seconds", "bytes"] { origin[key] = nil }
        manifest["import"] = origin
        return manifest as NSDictionary
    }

    func testItIsWhatAnImportWithThePackMakes() throws {
        let earlier = try pack()
        for name in [
            "payload.zip", "samsung.zip", "gsi.img", "old.img", "policy.zip", "policy-broken.zip", "modules/good.zip",
        ] {
            let old = try run(name, earlier)
            let want = try run(name, try Fixtures.support())
            let got = try refresh(old, isClone: name != "payload.zip")
            for file in ["guest/system.img", "guest/partition-layout.json", "boot/kernel-command-line.txt"] {
                XCTAssertTrue(
                    FileManager.default.contentsEqual(
                        atPath: got.appendingPathComponent(file).path, andPath: want.appendingPathComponent(file).path),
                    "\(name): \(file)")
            }
            XCTAssertEqual(try comparable(got), try comparable(want), name)
            // The data on the other disk goes by this.
            func release(_ folder: URL) throws -> String? {
                try object(folder.appendingPathComponent("release-manifest.json"))["release_id"] as? String
            }
            XCTAssertEqual(try release(got), try release(old), name)
        }
    }

    /// A larger image of the pack moves, and what it leaves is no hole.
    func testAPackThatGrowsAndShrinks() throws {
        for (name, isClone) in [("modules/good.zip", true), ("gsi.img", false)] {
            let small = try pack(vendor: { $0 = Data($0.prefix(8192)) + Data("small".utf8) })
            let large = try pack(vendor: { $0 += Data(repeating: 7, count: 300_001) })
            let first = try run(name, small)
            let second = try refresh(first, isClone: isClone)
            XCTAssertEqual(try used(second), try contents(run(name, Fixtures.support())), name)
            let third = try refresh(second, large, isClone: isClone)
            XCTAssertEqual(try used(third), try contents(run(name, large)), name)
            let last = try refresh(third, small, isClone: isClone)
            XCTAssertEqual(try used(last), try contents(first), name)
            XCTAssertLessThan(try entries(last).count, try entries(first).count + 5)
        }
    }

    /// A pack from before the makers' partitions and the unpacked modules.
    func testAPackWithMorePartitions() throws {
        let earlier = try pack(without: ["apex_unpacked", "mi_product", "optics"])
        for name in ["modules/good.zip", "payload.zip"] {
            for isClone in [false, true] {
                let old = try run(name, earlier)
                let want = try run(name, try Fixtures.support())
                let got = try refresh(old, isClone: isClone)
                XCTAssertEqual(try used(got), try contents(want), name)
                XCTAssertEqual(try entries(got).last?["name"] as? String, UnpackedModules.partition)
                XCTAssertEqual(try comparable(got), try comparable(want), name)
            }
        }
    }

    /// A pack that adds one small partition the earlier one lacked. On a clone
    /// the disk grows by less than the backup table, so the old backup table
    /// has to go, or it is left in the slack beyond the new last partition.
    func testACloneThatAddsASmallPartition() throws {
        let earlier = try pack(without: ["mipatch"])
        let newer = try pack()
        for name in ["modules/good.zip", "payload.zip"] {
            let old = try run(name, earlier)
            let want = try run(name, newer)
            let got = try refresh(old, newer, isClone: true)
            XCTAssertEqual(try used(got), try contents(want), name)
            XCTAssertEqual(try comparable(got), try comparable(want), name)
        }
    }

    /// The importer of a later build takes away more of the phone's properties: a
    /// copy of the file goes behind the one that an earlier import wrote.
    func testAPropertyThatWasLeft() throws {
        let old = try run("payload.zip", try pack())
        let clean = try contents(old)
        let disk = old.appendingPathComponent("guest/system.img")
        let layout = old.appendingPathComponent("guest/partition-layout.json")
        let entry = try XCTUnwrap(try entries(old).first { $0["name"] as? String == "product" })
        let start = try XCTUnwrap(entry["start_bytes"] as? Int), size = try XCTUnwrap(entry["size_bytes"] as? Int)
        var bytes = try Data(contentsOf: disk)
        let reader = try FileSystems.open(try FileSource(disk).slice(Int64(start), Int64(size), "product"))
        let path = try XCTUnwrap(try ["etc/build.prop", "build.prop"].first { try reader.exists($0) })
        let text = try XCTUnwrap(try reader.file(path, limit: 1 << 20))
        // What an import that does not know the property leaves: the file as it is.
        let line = Array("ro.sf.lcd_density=480\n".utf8)
        var changed = text
        changed.replaceSubrange(0..<line.count, with: line)
        for edit in try reader.replace(
            path, text, with: changed, room: Int64(size) - PhoneProperties.room..<Int64(size), work: quiet)
        {
            bytes.replaceSubrange(
                start + Int(edit.offset)..<start + Int(edit.offset) + edit.bytes.count, with: edit.bytes)
        }
        try bytes.write(to: disk)
        var root = try object(layout)
        var system = try XCTUnwrap(root["system_disk"] as? [String: Any])
        system["partitions"] = try entries(old).map { entry in
            guard entry["name"] as? String == "product" else { return entry }
            return entry.merging(["sha256": hex(try Digest.sha256(Array(bytes[start..<start + size])))]) { $1 }
        }
        root["system_disk"] = system
        try save(root, layout)

        let got = try refresh(old)
        let written = try FileSource(got.appendingPathComponent("guest/system.img"))
        let new = try FileSystems.open(try written.slice(Int64(start), Int64(size), "product"))
        changed[0] = 0x23
        XCTAssertEqual(try new.file(path, limit: 1 << 20), changed)
        XCTAssertEqual(try contents(got)["system"], clean["system"])
        let origin = try object(got.appendingPathComponent("release-manifest.json"))["import"] as? [String: Any]
        let disabled = try XCTUnwrap(origin?["properties_disabled"] as? [[String: Any]])
        XCTAssertEqual(disabled.last?["partition"] as? String, "product")
        XCTAssertEqual(disabled.last?["properties"] as? [String], ["ro.sf.lcd_density"])
    }

    func testDamageAndForeignSystemsAreRefused() throws {
        let old = try run("payload.zip", try pack())
        let disk = old.appendingPathComponent("guest/system.img")
        let entry = try XCTUnwrap(try entries(old).first { $0["name"] as? String == "system" })
        let whole = try Data(contentsOf: disk)
        func refuse(_ expected: FirmwareImportError) {
            let parent = Fixtures.temporary()
            XCTAssertThrowsError(
                try FirmwareImporter.refresh(
                    old, support: try Fixtures.support(), into: parent.appendingPathComponent("new"),
                    progress: { _ in }, isCancelled: { false })
            ) { XCTAssertEqual($0 as? FirmwareImportError, expected) }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: parent.path), [])
        }
        var bytes = whole
        bytes[try XCTUnwrap(entry["start_bytes"] as? Int) + 200_000] ^= 1
        try bytes.write(to: disk)
        refuse(.damaged("system"))
        try whole.dropLast(4096).write(to: disk)
        refuse(.damaged("guest/partition-layout.json"))
        try whole.write(to: disk)

        // A release of the project's own has its own vendor side.
        let file = old.appendingPathComponent("release-manifest.json")
        var manifest = try object(file)
        let origin = try XCTUnwrap(manifest["import"] as? [String: Any])
        XCTAssertEqual((origin["seconds"] as? [String: Int])?.keys.contains("total"), true)
        XCTAssertEqual(origin["bytes"] as? Int, whole.count)
        manifest["import"] = origin.filter { $0.key != "support" }
        try save(manifest, file)
        XCTAssertTrue(FirmwareImporter.isOutdated(old, support: try Fixtures.support()))
        manifest["product_family"] = "lineage-24-mainline-6.18-4k"
        try save(manifest, file)
        XCTAssertFalse(FirmwareImporter.isOutdated(old, support: try Fixtures.support()))
        refuse(.unsupported("release-manifest.json"))
        XCTAssertFalse(FirmwareImporter.isOutdated(Fixtures.temporary(), support: try Fixtures.support()))
    }

    func testCancelAnywhereLeavesTheOldSystem() throws {
        final class Counter: @unchecked Sendable {
            var left: Int
            init(_ left: Int) { self.left = left }
        }
        let old = try run("modules/good.zip", try pack(without: ["apex_unpacked"]))
        let before = try contents(old)
        var count = 0
        var wasCancelled = true
        while wasCancelled {
            let counter = Counter(count)
            let parent = Fixtures.temporary()
            do {
                try FirmwareImporter.refresh(
                    old, support: try Fixtures.support(), into: parent.appendingPathComponent("new"),
                    progress: { _ in },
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
        XCTAssertEqual(try contents(old), before)
    }
}
