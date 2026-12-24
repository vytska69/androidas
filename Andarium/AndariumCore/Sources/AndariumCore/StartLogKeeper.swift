// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// The console of the last start and of the one before it, as files beside the
/// virtual machine's session records, so that the person can share them after
/// Andarium was closed or ended by itself: a guest kernel that panics ends the
/// whole process, and what `BootDiagnosis` holds goes with it.
///
/// Every call returns at once and the files are changed in the order of the
/// calls, on a queue of their own.
public final class StartLogKeeper: @unchecked Sendable {
    public static let directoryName = "start-logs"
    static let lastName = "last-start.txt"
    static let earlierName = "earlier-start.txt"
    /// The most a file holds. `BootDiagnosis` keeps less than this, but bytes
    /// that are no text grow as they become text.
    static let limit = 1 << 21
    /// What stands between the two logs in what is shared.
    static let earlierHeading = "===== The start before that ====="

    public let directory: URL
    private var last: URL { directory.appendingPathComponent(Self.lastName) }
    private var earlier: URL { directory.appendingPathComponent(Self.earlierName) }
    /// The start waits for the log's first lines most when the processors are
    /// busiest, and the process may end soon after them.
    private let queue = DispatchQueue(label: "andarium.start-log", qos: .userInitiated)

    /// `records` is the folder of the virtual machine's session records.
    public init(records: URL) {
        directory = records.appendingPathComponent(Self.directoryName, isDirectory: true)
    }

    /// Whether there is a log to share, as the files are now.
    public var hasLog: Bool {
        [last, earlier].contains { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// A start begins: the log of the one before goes aside. A start that
    /// never wrote anything leaves the log aside as it is.
    public func begin() {
        queue.async { [self] in
            let manager = FileManager.default
            guard manager.fileExists(atPath: last.path) else { return }
            try? manager.removeItem(at: earlier)
            try? manager.moveItem(at: last, to: earlier)
        }
    }

    /// Writes the log of the start under way in place of what was written of
    /// it before. `containers` are left out of it as from a log that is shared
    /// (`BootDiagnosis.log`).
    public func keep(_ diagnosis: BootDiagnosis, heading: String, hiding containers: [String]) {
        guard diagnosis.hasLog else { return }
        queue.async { [self] in
            let data = Self.limited(Data((heading + diagnosis.log(hiding: containers)).utf8))
            guard (try? prepareDirectory()) != nil else { return }
            try? data.write(to: last, options: .atomic)
        }
    }

    /// Removes both logs: they are of a virtual machine or a system that is gone.
    public func removeAll() {
        queue.async { [self] in try? FileManager.default.removeItem(at: directory) }
    }

    /// Writes what is shared to `file`: the last start's log and, after it,
    /// the one before. The kept files stay. Throws where there is none.
    public func export(to file: URL) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            queue.async { [self] in
                continuation.resume(with: Result {
                    let newest = try? Data(contentsOf: last)
                    let older = try? Data(contentsOf: earlier)
                    guard newest != nil || older != nil else { throw CocoaError(.fileNoSuchFile) }
                    var text = newest ?? Data()
                    if let older {
                        text.append(Data(((newest == nil ? "" : "\n\n") + Self.earlierHeading + "\n\n").utf8))
                        text.append(older)
                    }
                    try FileManager.default.createDirectory(
                        at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try text.write(to: file, options: .atomic)
                })
            }
        }
    }

    /// Waits until what was asked for before has been done.
    public func settle() async {
        await withCheckedContinuation { continuation in queue.async { continuation.resume() } }
    }

    /// The start of `data` and its end, where it is longer than a file may be.
    static func limited(_ data: Data, to limit: Int = StartLogKeeper.limit) -> Data {
        guard data.count > limit else { return data }
        let mark = Data("\n[...]\n".utf8)
        let head = min(BootDiagnosis.headLimit, limit / 4)
        return data.prefix(head) + mark + data.suffix(limit - head - mark.count)
    }

    /// The folder is left out of backups, and with it what an atomic write
    /// replaces in it.
    private func prepareDirectory() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var target = directory
        var excluded = URLResourceValues()
        excluded.isExcludedFromBackup = true
        try? target.setResourceValues(excluded)
    }
}
