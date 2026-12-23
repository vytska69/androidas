// SPDX-License-Identifier: GPL-2.0-or-later

import CFirmware
import Foundation
import XCTest

@testable import FirmwareImport

/// The parts below an import: streams read out of order, the digests, the LZ4
/// blocks and the file systems.
final class ReaderTests: XCTestCase {
    private func compare(_ source: ByteSource, _ expected: [UInt8], _ name: String) throws {
        XCTAssertEqual(source.size, Int64(expected.count), name)
        XCTAssertTrue(try source.bytes(at: 0, count: expected.count) == expected, name)
        var random = SystemRandomNumberGenerator()
        for _ in 0..<30 {
            let start = Int.random(in: 0..<expected.count, using: &random)
            let count = Int.random(in: 0...min(300_000, expected.count - start), using: &random)
            XCTAssertTrue(
                try source.bytes(at: Int64(start), count: count) == Array(expected[start..<start + count]),
                "\(name) \(start) \(count)")
        }
        XCTAssertThrowsError(try source.bytes(at: Int64(expected.count), count: 1))
    }

    func testStreamsOutOfOrder() throws {
        let sample = Array(try Data(contentsOf: try Fixtures.file("streams/sample")))
        let size = Int64(sample.count)
        let formats: [(String, fw_format, Int64?)] = [
            ("sample.deflate", fw_format_deflate, size), ("sample.gz", fw_format_gzip, nil),
            ("sample.xz", fw_format_xz, nil),
            ("sample.zst", fw_format_zstd, nil), ("sample.br", fw_format_brotli, size),
        ]
        for (name, format, size) in formats {
            let source = try StreamSource(
                try Fixtures.source("streams/" + name), format, size: size, what: name, work: quiet)
            try compare(source, sample, name)
        }
        for name in ["sample.lz4", "sample-linked.lz4"] {
            try compare(try Lz4Source(try Fixtures.source("streams/" + name), what: name, work: quiet), sample, name)
        }
    }

    func testSeekingInLargeStreams() throws {
        // Large enough for kept states of the decompressor, and for XZ blocks.
        let image = Array(try Data(contentsOf: try Fixtures.file("gsi.img")))
        try compare(
            try StreamSource(
                try Fixtures.source("gsi.img.blocks.xz"), fw_format_xz, size: nil, what: "xz", work: quiet), image,
            "xz blocks")
        let folder = Fixtures.temporary()
        let large = folder.appendingPathComponent("large")
        try (Data(image) + Data(image) + Data(image) + Data(image)).write(to: large)
        try Fixtures.launch("gzip", ["-1", "-k", large.path])
        let source = try StreamSource(
            try FileSource(URL(fileURLWithPath: large.path + ".gz")), fw_format_gzip, size: nil, what: "gz", work: quiet
        )
        try compare(source, image + image + image + image, "large gzip")
    }

    func testSizesThatDoNotMatchAreDamage() throws {
        let file = try Fixtures.source("streams/sample.deflate")
        let size = try Fixtures.source("streams/sample").size
        for wrong in [size - 1, size + 1, 0x7fff_ffff] {
            let source = try StreamSource(file, fw_format_deflate, size: wrong, what: "x", work: quiet)
            XCTAssertThrowsError(try readAll(source, count: wrong, work: quiet) { _ in })
        }
        let checked = try StreamSource(file, fw_format_deflate, size: size, crc: 1, what: "x", work: quiet)
        XCTAssertThrowsError(try checked.verify())
    }

    func testInputWithoutOutputCanBeCancelled() throws {
        // Empty gzip members, one behind the other.
        let member: [UInt8] = [0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 3, 3, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        let file = Fixtures.temporary().appendingPathComponent("empty.gz")
        try Data([[UInt8]](repeating: member, count: 100_000).joined()).write(to: file)
        var questions = 0
        let work = Work(isCancelled: {
            questions += 1
            return questions > 4
        })
        XCTAssertThrowsError(
            try StreamSource(try FileSource(file), fw_format_gzip, size: nil, what: "gz", work: work)
        ) { XCTAssertEqual($0 as? FirmwareImportError, .cancelled) }
    }

    func testExtentsOfOnePlaceAreDamage() throws {
        // The last leaf of a file's tree again and again would be read as often.
        let file = Fixtures.temporary().appendingPathComponent("image")
        var data = Array(try Data(contentsOf: try Fixtures.file("file-systems/ext4.img")))
        func number(_ at: Int, _ count: Int) -> Int { (0..<count).reduce(0) { $0 | Int(data[at + $1]) << (8 * $1) } }
        // The root folder's inode: one extent, made two of the same.
        let table = number(4096 + 8, 4) * 4096
        let map = table + number(1024 + 88, 2) + 40
        XCTAssertEqual(number(map, 2), 0xf30a)
        XCTAssertEqual(number(map + 2, 2), 1)
        data[map + 2] = 2
        data.replaceSubrange(map + 24..<map + 36, with: data[map + 12..<map + 24])
        try Data(data).write(to: file)
        XCTAssertThrowsError(try FileSystems.open(try FileSource(file)).folder("")) {
            XCTAssertEqual($0 as? FirmwareImportError, .damaged("ext4"))
        }
    }

    func testDigests() throws {
        for count in [0, 1, 55, 56, 63, 64, 65, 119, 120, 1000, 100_000] {
            let data = [UInt8]((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31) })
            let file = Fixtures.temporary().appendingPathComponent("data")
            try Data(data).write(to: file)
            let code =
                "import hashlib,sys;d=open(sys.argv[1],'rb').read();print(hashlib.sha256(d).hexdigest(),hashlib.md5(d).hexdigest())"
            let (_, output) = try Fixtures.launch("python3", ["-c", code, file.path])
            let md5 = try Digest.md5()
            data.withUnsafeBytes { all in
                // In uneven steps.
                var at = 0
                while at < all.count {
                    let step = min(37, all.count - at)
                    md5.update(UnsafeRawBufferPointer(rebasing: all[at..<at + step]))
                    at += step
                }
            }
            XCTAssertEqual(output, "\(hex(try Digest.sha256(data))) \(hex(md5.finish()))\n", "\(count)")
        }
        XCTAssertEqual(fw_xxh32([], 0), 0x02cc_5d05)
        XCTAssertEqual(fw_xxh32(Array("abc".utf8), 3), 0x32d1_53ff)
    }

    func testLz4Limits() {
        // One literal, then a match reaching before the start.
        var output = [UInt8](repeating: 0, count: 64)
        XCTAssertEqual(fw_lz4_block([0x10, 0x41, 2, 0], 4, &output, 64, 0, 0), -1)
        XCTAssertEqual(fw_lz4_block([0x10, 0x41, 0, 0], 4, &output, 64, 0, 0), -1)
        // A length that goes on past the input.
        XCTAssertEqual(fw_lz4_block([0xf0, 0xff], 2, &output, 64, 0, 0), -1)
        // "A" ten times: a match overlapping itself.
        XCTAssertEqual(fw_lz4_block([0x15, 0x41, 1, 0, 0], 5, &output, 64, 0, 0), 10)
        XCTAssertEqual(Array(output[0..<10]), [UInt8](repeating: 0x41, count: 10))
        XCTAssertEqual(fw_lz4_block([0x15, 0x41, 1, 0, 0], 5, &output, 9, 0, 0), -1)
        XCTAssertEqual(fw_lz4_block([0x15, 0x41, 1, 0, 0], 5, &output, 9, 0, 1), 9)
    }

    func testFileSystems() throws {
        let tree = try Fixtures.file("tree").resolvingSymlinksInPath()
        let paths = try XCTUnwrap(
            FileManager.default.enumerator(
                at: tree, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        )
        .compactMap { ($0 as? URL)?.path }.map { String($0.dropFirst(tree.path.count + 1)) }
        XCTAssertGreaterThan(paths.count, 60)
        let images = try FileManager.default.contentsOfDirectory(atPath: try Fixtures.file("file-systems").path)
            .sorted()
        XCTAssertGreaterThan(images.count, 15)
        for image in images {
            do {
                let reader = try FileSystems.open(try Fixtures.source("file-systems/" + image))
                for path in paths {
                    let url = tree.appendingPathComponent(path)
                    let type = try FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType
                    XCTAssertTrue(try reader.exists(path), "\(image) \(path)")
                    if type == .typeDirectory {
                        XCTAssertEqual(
                            try reader.folder(path),
                            try FileManager.default.contentsOfDirectory(atPath: url.path).sorted())
                        XCTAssertNil(try reader.file(path, limit: 1 << 20))
                    } else if type == .typeRegular {
                        let expected = Array(try Data(contentsOf: url))
                        XCTAssertTrue(try reader.file(path, limit: 1 << 20) == expected, "\(image) \(path)")
                    }
                }
                XCTAssertNil(try reader.file("system/nothing", limit: 1))
                XCTAssertNil(try reader.folder("no/folder"))
            } catch { XCTFail("\(image): \(error)") }
        }
    }

    /// Any change to a file is refused or imported; it never ends the process.
    /// `FIRMWARE_FUZZ` is the number of changed copies of each file.
    func testDamagedFilesDoNotCrash() throws {
        let rounds = ProcessInfo.processInfo.environment["FIRMWARE_FUZZ"].flatMap { Int($0) } ?? 12
        let seed = ProcessInfo.processInfo.environment["FIRMWARE_FUZZ_SEED"].flatMap { UInt64($0) } ?? 1
        var random = Steps(state: seed)
        let folder = Fixtures.temporary()
        let support = try Fixtures.support()
        var names = [
            "payload.zip", "payload.bin", "super-a.img", "fastboot.tgz", "AP_TEST.tar.md5", "samsung.zip", "blocks.zip",
            "factory.zip",
            "gsi.img.blocks.xz", "gsi.img.zst", "old.img", "encrypted.zip",
            // Their files are changed as well.
            "properties/erofs-lz4.img", "properties/ext4-shared.img", "properties/ext4-inline.img",
        ]
        names += try FileManager.default.contentsOfDirectory(atPath: try Fixtures.file("file-systems").path)
            .filter { !$0.hasPrefix("ext4") || $0 == "ext4-1k.img" }.sorted().map { "file-systems/" + $0 }
        for name in names {
            let original = Array(try Data(contentsOf: try Fixtures.file(name)))
            // Where the tables are: the changes go there more often.
            let tables = Self.tables(original)
            for round in 0..<rounds {
                var data = original
                for _ in 0..<Int.random(in: 1...6, using: &random) {
                    let area = round % 4 == 0 ? 0..<data.count : tables.randomElement(using: &random)!
                    let at = Int.random(in: area, using: &random)
                    switch Int.random(in: 0..<5, using: &random) {
                    case 0: data[at] = UInt8.random(in: 0...255, using: &random)
                    case 1: data[at] ^= 1 << UInt8.random(in: 0..<8, using: &random)
                    case 2: for place in at..<min(at + 4, data.count) { data[place] = 0xff }
                    case 3: for place in at..<min(at + 8, data.count) { data[place] = 0 }
                    default: data[at] = data[at] &+ 1
                    }
                }
                if round % 9 == 8 { data.removeLast(Int.random(in: 0..<data.count, using: &random)) }
                let file = folder.appendingPathComponent(URL(fileURLWithPath: name).lastPathComponent)
                try Data(data).write(to: file)
                let output = folder.appendingPathComponent("system")
                do {
                    _ = try FirmwareImporter.inspect([file], support: support, isCancelled: { false })
                    if round % 3 == 0 {
                        _ = try FirmwareImporter.run(
                            [file], support: support, into: output, progress: { _ in }, isCancelled: { false })
                    }
                } catch { XCTAssertTrue(error is FirmwareImportError, "\(name): \(error)") }
                try? FileManager.default.removeItem(at: output)
                // Every file of a changed file system, not only the few an import reads.
                if name.hasPrefix("file-systems/"), let reader = try? FileSystems.open(try FileSource(file)) {
                    Self.walk(reader, "", depth: 0)
                }
            }
        }
    }

    private static func walk(_ reader: FolderReader, _ path: String, depth: Int) {
        guard depth < 6, let names = try? reader.folder(path) else { return }
        for name in names.prefix(200) {
            let inner = path.isEmpty ? name : path + "/" + name
            _ = try? reader.file(inner, limit: 1 << 20)
            walk(reader, inner, depth: depth + 1)
        }
    }

    private static func tables(_ data: [UInt8]) -> [Range<Int>] {
        [
            0..<min(256, data.count), 0..<min(4096, data.count), 1024..<max(1025, min(1200, data.count)),
            0..<min(20000, data.count),
            max(0, data.count - 2000)..<data.count,
        ].filter { !$0.isEmpty && $0.upperBound <= data.count }
    }

    /// Repeatable, so that a failure can be made again.
    private struct Steps: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9e37_79b9_7f4a_7c15
            var value = state
            value = (value ^ value >> 30) &* 0xbf58_476d_1ce4_e5b9
            value = (value ^ value >> 27) &* 0x94d0_49bb_1331_11eb
            return value ^ value >> 31
        }
    }
}
