// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// The Android system of one virtual machine: the folder `system` beside its
/// data, which an import made (`FirmwareImport`). A new system arrives beside
/// the old one and takes its place by a rename, so that a process that ends at
/// any moment leaves a whole system or none.
///
/// The folder is never backed up, whatever the person chose for the virtual
/// machine: it can be imported again. It goes with the virtual machine, and
/// stays when only the data is erased.
public struct MachineSystem: Equatable, Sendable {
    public static let folderName = "system"
    /// Where an import puts a system that replaces another, until it is whole.
    static let stagedName = "system.new"
    /// The system a swap put aside, on its way out.
    static let retiredName = "system.old"
    /// The system there is with a newer support pack, until it is whole. It can
    /// take the old one's place at any time: the same data belongs to both.
    static let refreshedName = "system.update"
    /// What the importer adds to the folder it was given while it writes.
    static let partialSuffix = ".partial"
    static let manifestName = "release-manifest.json"

    /// The virtual machine's folder.
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    /// The system the virtual machine boots.
    public var folder: URL { directory.appendingPathComponent(Self.folderName, isDirectory: true) }
    /// Where the system that is to replace it is imported.
    public var staged: URL { directory.appendingPathComponent(Self.stagedName, isDirectory: true) }
    /// Where the system there is gets a newer support pack.
    public var refreshed: URL { directory.appendingPathComponent(Self.refreshedName, isDirectory: true) }
    private var retired: URL { directory.appendingPathComponent(Self.retiredName, isDirectory: true) }

    private var partials: [URL] {
        [Self.folderName, Self.stagedName, Self.refreshedName].map {
            directory.appendingPathComponent($0 + Self.partialSuffix, isDirectory: true)
        }
    }

    /// Whether the virtual machine has a system. The importer writes the
    /// folder under another name and renames it last, so its name says that it
    /// is whole; the manifest says that it is one.
    public var exists: Bool { Self.isSystem(folder) }

    private static func isSystem(_ folder: URL) -> Bool {
        FileManager.default.fileExists(atPath: folder.appendingPathComponent(manifestName).path)
    }

    /// What a start found of an import that an earlier process did not finish.
    public enum Recovery: Equatable, Sendable {
        case nothing
        /// The import had not finished: what it wrote is gone, and the system
        /// that was there, if any, stays.
        case interrupted
        /// The new system was whole and the old one already gone: it is in place.
        case completed
    }

    /// Settles what an earlier process left, before anything reads the
    /// system. A system that is whole but had not begun to replace the old one
    /// is given up: the data the old one wrote may still be there.
    @discardableResult
    public func recover() -> Recovery {
        let manager = FileManager.default
        var result = Recovery.nothing
        for partial in partials where manager.fileExists(atPath: partial.path) {
            try? manager.removeItem(at: partial)
            // The next start brings the system up to date again, so nobody has to
            // hear of one that was cut off.
            if partial.lastPathComponent != Self.refreshedName + Self.partialSuffix { result = .interrupted }
        }
        if manager.fileExists(atPath: refreshed.path) {
            if !manager.fileExists(atPath: folder.path), Self.isSystem(refreshed),
               (try? manager.moveItem(at: refreshed, to: folder)) != nil {
                excludeFromBackup()
            } else {
                try? manager.removeItem(at: refreshed)
            }
        }
        if manager.fileExists(atPath: staged.path) {
            if !manager.fileExists(atPath: folder.path), Self.isSystem(staged),
               (try? manager.moveItem(at: staged, to: folder)) != nil {
                excludeFromBackup()
                result = .completed
            } else {
                try? manager.removeItem(at: staged)
                result = .interrupted
            }
        }
        if manager.fileExists(atPath: retired.path) { try? manager.removeItem(at: retired) }
        return result
    }

    /// Puts the imported system in place of the one that is there. The caller
    /// has settled the data first.
    public func replaceWithStaged() throws { try replace(with: staged) }

    /// Puts the system with the newer support pack in place of the one it was
    /// made from. The data stays.
    public func replaceWithRefreshed() throws { try replace(with: refreshed) }

    private func replace(with new: URL) throws {
        guard Self.isSystem(new) else { throw CocoaError(.fileNoSuchFile) }
        try remove()
        try FileManager.default.moveItem(at: new, to: folder)
        excludeFromBackup()
    }

    /// Removes the system: its name goes at once, and its files after it.
    public func remove() throws {
        let manager = FileManager.default
        guard manager.fileExists(atPath: folder.path) else { return }
        if manager.fileExists(atPath: retired.path) { try manager.removeItem(at: retired) }
        try manager.moveItem(at: folder, to: retired)
        try? manager.removeItem(at: retired)
    }

    /// Removes what an import that ended with an error or was cancelled left.
    public func discardStaged() {
        for url in partials + [staged, refreshed] { try? FileManager.default.removeItem(at: url) }
    }

    /// Keeps the system, and what an import writes, out of every backup.
    public func excludeFromBackup() {
        #if canImport(Darwin)
        var excluded = URLResourceValues()
        excluded.isExcludedFromBackup = true
        for url in partials + [folder, staged, refreshed] where FileManager.default.fileExists(atPath: url.path) {
            var target = url
            try? target.setResourceValues(excluded)
        }
        #endif
    }

    /// The bytes the system's files hold on the disk.
    public func allocatedBytes() -> UInt64 {
        guard exists, let files = FileManager.default.enumerator(atPath: folder.path) else { return 0 }
        var total: UInt64 = 0
        for case let name as String in files {
            var status = stat()
            guard lstat(folder.appendingPathComponent(name).path, &status) == 0 else { continue }
            total += UInt64(clamping: Int64(status.st_blocks) * 512)
        }
        return total
    }
}

/// What an import does to a virtual machine, decided before it begins so that
/// the person agrees to it.
public struct SystemImportPlan: Equatable, Sendable {
    public enum Room: Equatable, Sendable {
        case enough
        /// The new system fits only once the old one is gone: a failed import
        /// then leaves the virtual machine without a system.
        case afterRemovingOld
        /// It does not fit either way.
        case short(needed: UInt64, free: UInt64)
    }

    /// The virtual machine has a system, which the new one replaces.
    public var replacesSystem: Bool
    /// The data of the virtual machine is erased: another system wrote it.
    public var erasesData: Bool
    public var room: Room

    /// The import can be done, whether or not the old system goes first.
    public var fits: Bool {
        if case .short = room { return false }
        return true
    }

    /// The prefix of the release identifiers that an import makes of a phone's
    /// firmware (`release_id` of the manifest).
    public static let importedPrefix = "imported-"

    /// Whether two systems, by their release identifiers, may use one data
    /// disk one after the other. A phone's firmware has no such relation to any
    /// other system, not even to a later one of the same phone: nothing here
    /// can say that its data would be understood. Two releases of Andarium's
    /// own Android are judged by `InstanceRules`.
    public static func mayShareData(_ first: String, _ second: String) -> Bool {
        first == second || !(first.hasPrefix(importedPrefix) || second.hasPrefix(importedPrefix))
    }

    /// - Parameters:
    ///   - dataRelease: the release that wrote the data; nil where no record says.
    ///   - original: the file is a release of Andarium's own Android, not a phone's firmware.
    ///   - needed: the bytes the import needs.
    ///   - free: the bytes that are free, with the old system in place.
    ///   - oldSystemBytes: the bytes the old system holds.
    public init(
        hasSystem: Bool, hasData: Bool, dataRelease: String?, original: Bool,
        needed: UInt64, free: UInt64, oldSystemBytes: UInt64
    ) {
        replacesSystem = hasSystem
        let keeps = original && dataRelease.map { !$0.hasPrefix(Self.importedPrefix) } ?? false
        erasesData = hasData && !keeps
        if free >= needed {
            room = .enough
        } else if hasSystem, free.addingReportingOverflow(oldSystemBytes).partialValue >= needed {
            room = .afterRemovingOld
        } else {
            room = .short(needed: needed, free: free)
        }
    }
}

/// When the progress of a long import is spoken: at each whole tenth, once.
public struct ProgressAnnouncer: Equatable, Sendable {
    private var spoken = 0

    public init() {}

    /// The percentage to say for `fraction` (0 to 1), or nil for nothing. The
    /// end says itself, so the last tenth is not said.
    public mutating func percent(at fraction: Double) -> Int? {
        guard fraction.isFinite else { return nil }
        let tenth = Int(min(max(fraction, 0), 1) * 10 + 1e-9)
        guard tenth > spoken else { return nil }
        spoken = tenth
        return tenth < 10 ? tenth * 10 : nil
    }
}
