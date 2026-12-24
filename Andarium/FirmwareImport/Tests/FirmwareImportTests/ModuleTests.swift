// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import XCTest

@testable import FirmwareImport

/// The compressed modules of a system, unpacked into a partition of their own.
final class ModuleTests: XCTestCase {
    private func object(_ file: URL) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: try Data(contentsOf: file)) as? [String: Any])
    }

    private struct Result {
        var info: FirmwareInfo
        /// The image in the last partition.
        var image: URL
        var record: [String: [String]]?
    }

    /// Imports and holds the disk against its layout.
    private func run(_ name: String, support: URL? = nil) throws -> Result {
        let parent = Fixtures.temporary()
        let folder = parent.appendingPathComponent("system")
        let progress = Progress()
        let info = try FirmwareImporter.run(
            [try Fixtures.file(name)], support: try support ?? Fixtures.support(), into: folder,
            progress: progress.add, isCancelled: { false })
        let fractions = progress.all.map(\.fraction)
        XCTAssertEqual(fractions, fractions.sorted())
        let disk = folder.appendingPathComponent("guest/system.img")
        let layoutFile = folder.appendingPathComponent("guest/partition-layout.json")
        let tool = Fixtures.repository.appendingPathComponent("android/lineage-24/tools/ubd-disk.py")
        let (status, output) = try Fixtures.launch(
            "python3", [tool.path, "verify", "--layout", layoutFile.path, "--disk", disk.path, "--hash"])
        XCTAssertEqual(status, 0, output)
        let system = try XCTUnwrap(try object(layoutFile)["system_disk"] as? [String: Any])
        XCTAssertEqual(system["size_bytes"] as? Int, Int(info.bytesNeeded))
        let last = try XCTUnwrap((system["partitions"] as? [[String: Any]])?.last)
        let image = parent.appendingPathComponent("modules.img")
        try Data(
            try FileSource(disk).bytes(
                at: Int64(try XCTUnwrap(last["start_bytes"] as? Int)), count: try XCTUnwrap(last["image_bytes"] as? Int)
            )
        ).write(to: image)
        let origin = try object(folder.appendingPathComponent("release-manifest.json"))["import"] as? [String: Any]
        return Result(info: info, image: image, record: origin?["modules"] as? [String: [String]])
    }

    private func isEmptyImage(_ result: Result) throws -> Bool {
        try Data(contentsOf: result.image) == Data(contentsOf: try Fixtures.file("support/empty.img"))
    }

    /// The image has these folders and nothing else, by the tools of EROFS.
    private func check(_ image: URL, _ folders: [String: String]) throws {
        let out = image.deletingLastPathComponent().appendingPathComponent("extracted")
        let (status, output) = try Fixtures.launch("fsck.erofs", ["--extract=\(out.path)", image.path])
        if status == 127 { throw XCTSkip("fsck.erofs is missing") }
        XCTAssertEqual(status, 0, output)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: out.path).sorted(), folders.keys.sorted())
        for (folder, fixture) in folders {
            let (difference, text) = try Fixtures.launch(
                "diff", ["-r", out.appendingPathComponent(folder).path, try Fixtures.file("modules/" + fixture).path])
            XCTAssertEqual(difference, 0, text)
        }
    }

    func testModulesAreUnpackedBesideCopiesOfTheOthers() throws {
        let look = try FirmwareImporter.inspect(
            [try Fixtures.file("modules/good.zip")], support: try Fixtures.support(), isCancelled: { false })
        let result = try run("modules/good.zip")
        XCTAssertEqual(look, result.info)
        let empty = try Data(contentsOf: try Fixtures.file("support/empty.img")).count
        let image = try Data(contentsOf: result.image).count
        XCTAssertEqual(Int(result.info.bytesOptional), image - empty)
        try check(result.image, ["system": "system", "system_ext": "nested", "product": "product"])
        XCTAssertEqual(
            result.record,
            [
                "unpacked": [
                    "system/apex/com.android.full.capex", "system/apex/com.android.one.capex",
                    "system/apex/com.google.wifi_compressed.apex", "system_ext/apex/com.android.nested.capex",
                    "product/apex/com.android.product.capex",
                ], "kept": [],
            ])
        let reader = try FileSystems.open(try FileSource(result.image))
        for path in ["", "system", "system/com.android.one.apex"] {
            let label = try XCTUnwrap(try reader.attributes(path)?.label)
            XCTAssertEqual(String(decoding: label, as: UTF8.self), "u:object_r:system_file:s0\0", path)
        }
    }

    func testDoubtfulModulesStayAsTheyWere() throws {
        let result = try run("modules/doubtful.img")
        try check(result.image, ["system": "doubtful"])
        let kept = try FileManager.default.contentsOfDirectory(
            atPath: try Fixtures.file("modules/doubtful").path
        ).filter { !["good.apex", "clash.apex", "not-a-module.capex"].contains($0) }
        XCTAssertEqual(result.record?["unpacked"], ["system/apex/good.capex"])
        let paths = (kept + ["not-a-module.capex"]).map { "system/apex/" + $0 } + ["product/apex/bad.capex"]
        XCTAssertEqual(result.record?["kept"]?.sorted(), paths.sorted())
    }

    func testNoModuleThatIsWhatItShouldBe() throws {
        let result = try run("modules/hopeless.img")
        XCTAssertTrue(try isEmptyImage(result))
        XCTAssertEqual(result.record, ["unpacked": [], "kept": ["system/apex/bad.capex"]])
    }

    func testAFileLargerThanAnyModule() throws {
        let result = try run("modules/hole.img")
        XCTAssertTrue(try isEmptyImage(result))
        XCTAssertNil(result.record)
    }

    func testASystemWithoutCompressedModulesHasTheEmptyImage() throws {
        let result = try run("gsi.img")
        XCTAssertTrue(try isEmptyImage(result))
        XCTAssertEqual(result.info.bytesOptional, 0)
        XCTAssertNil(result.record)
    }

    /// A pack from before has no mounts for them.
    func testAPackWithoutThePartition() throws {
        let copy = Fixtures.temporary().appendingPathComponent("support")
        try FileManager.default.copyItem(at: try Fixtures.support(), to: copy)
        let file = copy.appendingPathComponent("support.json")
        var description = try object(file)
        description["optional_partitions"] = ["optics"]
        try JSONSerialization.data(withJSONObject: description).write(to: file)
        let result = try run("modules/good.zip", support: copy)
        XCTAssertTrue(try isEmptyImage(result))
        XCTAssertNil(result.record)
    }

    private func disk() throws -> (SystemDisk, URL, OutputFile) {
        let empty = try Fixtures.source("support/empty.img")
        let disk = try SystemDisk([("system", empty, nil), (UnpackedModules.partition, empty, nil)])
        let url = Fixtures.temporary().appendingPathComponent("disk")
        let file = try OutputFile(url, needed: 0)
        try disk.write(file, work: quiet)
        return (disk, url, file)
    }

    func testTooLittleSpaceIsNoError() throws {
        let modules = try XCTUnwrap(
            try UnpackedModules(["system": try Fixtures.source("modules/doubtful.img")], work: quiet))
        for free in [0, modules.imageBytes, .max] {
            var (disk, url, file) = try disk()
            let before = (disk.size, try Data(contentsOf: url))
            let record = try modules.write(to: &disk, at: url, file: file, free: free, work: quiet)
            XCTAssertEqual(record.unpacked.isEmpty, free < .max)
            XCTAssertTrue(record.kept.contains("system/apex/damaged.capex"))
            XCTAssertEqual(record.kept.contains("system/apex/good.capex"), free < .max)
            if free < .max {
                XCTAssertEqual(disk.size, before.0)
                XCTAssertEqual(try Data(contentsOf: url), before.1)
            }
        }
    }

    func testTheEmptyImageComesBack() throws {
        let (disk, url, file) = try disk()
        let before = try Data(contentsOf: url)
        try [UInt8](repeating: 7, count: 100_000).withUnsafeBytes {
            try file.write($0, at: disk.partitions[1].start)
        }
        try disk.restoreLast(UnpackedModules.partition, file: file, work: quiet)
        XCTAssertEqual(try Data(contentsOf: url), before)
    }

    func testCancelledWhileUnpacking() throws {
        final class Counter: @unchecked Sendable { var left = 0 }
        let source = try Fixtures.source("modules/doubtful.img")
        var count = 0
        var wasCancelled = true
        while wasCancelled {
            let counter = Counter()
            counter.left = count
            let work = Work(isCancelled: {
                counter.left -= 1
                return counter.left < 0
            })
            var (disk, url, file) = try disk()
            do {
                _ = try UnpackedModules(["system": source], work: work)?.write(
                    to: &disk, at: url, file: file, work: work)
                wasCancelled = false
            } catch { XCTAssertEqual(error as? FirmwareImportError, .cancelled) }
            count += max(1, count / 4)
        }
        XCTAssertGreaterThan(count, 20)
    }

    func testAttributes() throws {
        for name in ["labelled-ext4", "labelled-ext4-small", "labelled-erofs"] {
            let reader = try FileSystems.open(try Fixtures.source("modules/\(name).img"))
            let attributes = try XCTUnwrap(try reader.attributes("system/apex/a.apex"), name)
            XCTAssertEqual(
                attributes,
                FileAttributes(
                    permissions: 0o640, user: 1000, group: 2000, modified: 1_230_768_000,
                    label: Array("u:object_r:some_file:s0".utf8)), name)
            XCTAssertNil(try reader.attributes("system/apex/b.apex"))
            XCTAssertNil(try reader.stream("system/apex"))
        }
    }

    /// Every form of a file, read in parts that begin anywhere.
    func testFilesReadInParts() throws {
        let folder = try Fixtures.file("file-systems")
        for name in try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() {
            let reader = try FileSystems.open(try FileSource(folder.appendingPathComponent(name)))
            for file in try XCTUnwrap(try reader.folder("system/etc/data/2"), name) {
                let path = "system/etc/data/2/" + file
                let whole = try XCTUnwrap(try reader.file(path, limit: 1 << 20))
                let source = try XCTUnwrap(try reader.stream(path))
                XCTAssertEqual(source.size, Int64(whole.count))
                XCTAssertEqual(try source.bytes(at: 0, count: whole.count), whole, "\(name) \(path)")
                for start in [whole.count * 2 / 3, 1, whole.count / 2] where start < whole.count {
                    let count = min(70_001, whole.count - start)
                    XCTAssertEqual(
                        try source.bytes(at: Int64(start), count: count), Array(whole[start..<start + count]),
                        "\(name) \(path) \(start)")
                }
            }
        }
    }

    /// Damage in a module may cost it, but no more.
    func testDamagedModules() throws {
        let image = Array(try Data(contentsOf: try Fixtures.file("modules/product/com.android.product.apex")))
        var random = SystemRandomNumberGenerator()
        for _ in 0..<60 {
            var copy = image
            // Mostly in the tables: the end of the payload and the archive's list.
            for _ in 0..<3 {
                copy[Int.random(in: (Bool.random() ? copy.count - 6000 : 0)..<copy.count, using: &random)] =
                    .random(in: 0...255, using: &random)
            }
            let url = Fixtures.temporary().appendingPathComponent("a.apex")
            try Data(copy).write(to: url)
            do {
                let apex = try ApexFile(try FileSource(url), work: quiet)
                _ = try apex.isOriginal(of: apex, work: quiet)
            } catch { XCTAssertTrue(PhoneProperties.isAboutTheImage(error), "\(error)") }
        }
    }
}
