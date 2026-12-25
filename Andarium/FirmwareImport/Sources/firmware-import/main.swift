// SPDX-License-Identifier: GPL-2.0-or-later

// firmware-import inspect --support DIR FILE...
// firmware-import run --support DIR --out DIR FILE...
// firmware-import refresh --support DIR --out DIR SYSTEM-FOLDER

import FirmwareImport
import Foundation

func fail(_ message: String, _ status: Int32) -> Never {
    FileHandle.standardError.write(Data("firmware-import: \(message)\n".utf8))
    exit(status)
}

let usage = "usage: firmware-import inspect|run|refresh --support DIR [--out DIR] FILE..."
var arguments = Array(CommandLine.arguments.dropFirst())
guard let command = arguments.first, ["inspect", "run", "refresh"].contains(command) else { fail(usage, 64) }
arguments.removeFirst()
var options: [String: URL] = [:]
while let option = arguments.first, option == "--support" || option == "--out" {
    guard arguments.count >= 2 else { fail(usage, 64) }
    options[option] = URL(fileURLWithPath: arguments[1])
    arguments.removeFirst(2)
}
let files = arguments.map { URL(fileURLWithPath: $0) }
guard !files.isEmpty, let support = options["--support"] else { fail(usage, 64) }

do {
    if command == "refresh" {
        guard let output = options["--out"], files.count == 1 else { fail(usage, 64) }
        print("outdated:", FirmwareImporter.isOutdated(files[0], support: support))
        try FirmwareImporter.refresh(
            files[0], support: support, into: output,
            progress: { print(String(format: "%5.1f%%", $0.fraction * 100), $0.stage) }, isCancelled: { false })
        exit(0)
    }
    let info: FirmwareInfo
    if command == "run" {
        guard let output = options["--out"] else { fail(usage, 64) }
        info = try FirmwareImporter.run(
            files, support: support, into: output,
            progress: { print(String(format: "%5.1f%%", $0.fraction * 100), $0.stage) }, isCancelled: { false })
    } else {
        info = try FirmwareImporter.inspect(files, support: support, isCancelled: { false })
    }
    dump(info)
} catch {
    fail("\(error)", 1)
}
