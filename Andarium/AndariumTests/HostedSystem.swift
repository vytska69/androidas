// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import Foundation
@testable import Andarium

/// The Android system the hosted tests run on. The application carries none:
/// it is the ordinary virtual machine's, imported or put into
/// `Library/Guest/system` of the test host before the tests run.
enum HostedSystem {
    struct Missing: Error, CustomStringConvertible {
        let folder: URL
        var description: String { "no Android system at \(folder.path); put an installed release there first" }
    }

    static func folder() throws -> URL {
        let system = MachineSystem(directory: AppEntry.guestDirectory())
        guard system.exists else { throw Missing(folder: system.folder) }
        return system.folder
    }

    /// Gives an isolated instance the same system: a clone, before its model is made.
    static func lend(toInstance name: String) throws {
        try lend(to: AppEntry.guestDirectory(instance: name))
    }

    /// The same for the folder of a virtual machine a test made.
    static func lend(to directory: URL) throws {
        let system = MachineSystem(directory: directory)
        guard !system.exists else { return }
        try FileManager.default.createDirectory(at: system.directory, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: folder(), to: system.folder)
    }
}
