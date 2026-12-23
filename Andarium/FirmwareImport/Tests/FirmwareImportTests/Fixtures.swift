// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import XCTest

@testable import FirmwareImport

/// The synthetic firmware of `Tests/make-fixtures.py`, made once for a run, or
/// taken from `FIRMWARE_FIXTURES`.
enum Fixtures {
    static let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    static let folder: Result<URL, Error> = Result {
        if let path = ProcessInfo.processInfo.environment["FIRMWARE_FIXTURES"] { return URL(fileURLWithPath: path) }
        let folder = temporary().appendingPathComponent("fixtures")
        let script = repository.appendingPathComponent("Andarium/FirmwareImport/Tests/make-fixtures.py")
        let (status, output) = try launch("python3", ["-I", script.path, folder.path])
        if status != 0 {
            guard output.contains("is missing") else { throw Failure(output) }
            throw XCTSkip(output)
        }
        return folder
    }

    struct Failure: Error, CustomStringConvertible {
        var description: String
        init(_ description: String) { self.description = description }
    }

    static func file(_ name: String) throws -> URL { try folder.get().appendingPathComponent(name) }
    static func support() throws -> URL { try file("support") }

    private static let base: URL = {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("firmware-import-\(getpid())")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        atexit { Fixtures.removeAll() }
        return folder
    }()

    static func removeAll() { try? FileManager.default.removeItem(at: base) }

    /// A new folder, removed at the end of the run.
    static func temporary() -> URL {
        let folder = base.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    @discardableResult
    static func launch(_ tool: String, _ arguments: [String]) throws -> (Int32, String) {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [tool] + arguments
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: output, as: UTF8.self))
    }

    static func source(_ name: String) throws -> FileSource { try FileSource(try file(name)) }
}

var quiet: Work { Work(isCancelled: { false }) }

final class Progress: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [FirmwareProgress] = []
    func add(_ value: FirmwareProgress) { lock.withLock { values.append(value) } }
    var all: [FirmwareProgress] { lock.withLock { values } }
}
