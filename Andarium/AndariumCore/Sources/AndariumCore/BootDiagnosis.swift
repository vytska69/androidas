// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import GuestHostCore

/// How far Android's own start has got, finer than the boot screen's steps
/// (`BootMilestone`): what a person is told of a system that does not start.
public enum BootStage: Int, Comparable, CaseIterable, Sendable {
    /// The kernel has written nothing.
    case nothing = 0
    case kernel
    case initProcess
    case bpfLoader
    case zygote
    case systemServer
    case completed

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    /// The stage's name in a report, which is in English.
    public var reportName: String {
        switch self {
        case .nothing: "no output"
        case .kernel: "kernel"
        case .initProcess: "init"
        case .bpfLoader: "bpfloader"
        case .zygote: "zygote"
        case .systemServer: "system_server"
        case .completed: "boot completed"
        }
    }
}

/// What the console said went wrong, where it said so.
public enum BootFault: Equatable, Sendable {
    /// The kernel stopped; the text is the kernel's own.
    case kernelPanic(String)
    /// init could not mount the system's partitions.
    case mountFailed
    /// A service that Android cannot start without failed, or keeps failing.
    case serviceFailed(String)

    var reportText: String {
        switch self {
        case .kernelPanic(let text): "kernel panic: \(text)"
        case .mountFailed: "init could not mount the partitions"
        case .serviceFailed(let name): "service \(name) failed"
        }
    }
}

/// Where a boot stands, without its log: what a screen compares and keeps. A
/// copy of the whole `BootDiagnosis` that is held makes the next line of the
/// console copy the log.
public struct BootStanding: Equatable, Sendable {
    /// The stage of the boot under way.
    public var stage: BootStage
    public var fault: BootFault?
    /// There is a log to share.
    public var hasLog: Bool

    public init(stage: BootStage = .nothing, fault: BootFault? = nil, hasLog: Bool = false) {
        self.stage = stage
        self.fault = fault
        self.hasLog = hasLog
    }
}

/// Reads a boot's console for the stage it reached and what stopped it, and
/// keeps the console's end for the person to share. It is fed what
/// `ConsoleScanner` is, and outlives the run, whose end is when it is read.
/// The stages and faults are read from every line; only the log leaves out what
/// one message repeats (`ConsoleRepeats`).
public struct BootDiagnosis: Sendable {
    /// The console's end that is kept. A foreign system's boot writes a few
    /// thousand lines before it gives up.
    public static let logLimit = 1 << 20
    /// The start of the console that is kept besides: the kernel's banner and
    /// its command line are not lost to a long boot.
    public static let headLimit = 1 << 16

    /// The stage of the boot under way.
    public private(set) var stage = BootStage.nothing
    /// The furthest stage of any boot of the run: a system that restarts in a
    /// loop ends at the start of one.
    public private(set) var furthest = BootStage.nothing
    public private(set) var fault: BootFault?
    /// The kernel of the boot under way panicked, whatever `fault` says: a
    /// reason that was known before it stays the fault.
    public private(set) var panicked = false
    /// How often Android had restarted before it was up when the runtime gave up.
    public private(set) var restartsInARow: Int?

    public var standing: BootStanding { BootStanding(stage: stage, fault: fault, hasLog: hasLog) }

    private var lines = ConsoleLineSplitter()
    private var head = Data()
    private var tail = Data()
    private var dropped = false
    private var repeats = ConsoleRepeats()
    private var restarts = 0
    private var exits: [String: Int] = [:]
    private var lastFailed: String?
    /// The fault is an earlier boot's: a new one says more of what is wrong now.
    private var faultIsOld = false
    /// init is ending the services, so that they end says nothing.
    private var isShuttingDown = false

    /// A service that ends this often before Android is up keeps failing.
    static let crashLimit = 4

    public init() {}

    public mutating func feed(_ data: Data) {
        keep(data)
        // The splitter is moved out while its callback changes this value.
        var splitter = ConsoleLineSplitter()
        swap(&splitter, &lines)
        splitter.feed(String(decoding: data, as: UTF8.self)) { read($0) }
        swap(&splitter, &lines)
    }

    /// The guest boots again in place: the stages are the new boot's. The log
    /// goes on, for the end of the old boot is often what matters, and so does
    /// the fault, until the new boot gets as far as Android's completion.
    public mutating func beginBoot() {
        lines.reset()
        store(repeats.reset())
        // The restart of a system that was up is not one of the row.
        restarts = stage == .completed ? 0 : restarts + 1
        stage = .nothing
        exits = [:]
        lastFailed = nil
        faultIsOld = true
        isShuttingDown = false
        panicked = false
    }

    /// The runtime ended the run because Android kept restarting. Its message is
    /// on the host's log, not on the console, so the restarts the diagnosis was
    /// told of are counted, and the one that was refused.
    public mutating func endInRestartLoop() {
        if restartsInARow == nil { restartsInARow = restarts + 1 }
    }

    /// Android is up and its screen is shown: the log is let go.
    public mutating func stopKeepingOutput() {
        guard stage == .completed else { return }
        head = Data()
        tail = Data()
        dropped = false
        repeats = ConsoleRepeats()
    }

    // MARK: Log

    private mutating func keep(_ data: Data) {
        guard stage != .completed else { return }
        store(repeats.take(data))
    }

    private mutating func store(_ data: Data) {
        var rest = data[...]
        if head.count < Self.headLimit {
            let part = rest.prefix(Self.headLimit - head.count)
            head.append(part)
            rest = rest.dropFirst(part.count)
        }
        tail.append(rest)
        // Cut seldom, not at each chunk.
        if tail.count > Self.logLimit + Self.logLimit / 4 {
            tail = Data(tail.suffix(Self.logLimit))
            dropped = true
        }
    }

    public var hasLog: Bool { !head.isEmpty || !repeats.ending.isEmpty }

    /// The console as text, with the characters a terminal would act on left
    /// out. `containers` are the application's folders, which are named by an
    /// identifier of this installation: each is replaced by its place in the list.
    public func log(hiding containers: [String] = []) -> String {
        var bytes = head
        if dropped { bytes.append(Data("\n[...]\n".utf8)) }
        bytes.append(tail)
        bytes.append(repeats.ending)
        var text = String(decoding: bytes.filter { $0 == 0x0a || $0 == 0x09 || $0 >= 0x20 && $0 != 0x7f }, as: UTF8.self)
        for (index, container) in containers.enumerated() where container.count > 1 {
            text = text.replacingOccurrences(of: container, with: "<container \(index + 1)>")
        }
        return text
    }

    /// The line a report carries: "Last stage: zygote; service zygote failed".
    public var reportLine: String {
        "Last stage: \(furthest.reportName)" + (fault.map { "; " + $0.reportText } ?? "")
            + (restartsInARow.map { "; restarted \($0) times in a row" } ?? "")
    }

    // MARK: Lines

    private mutating func read(_ line: String) {
        if let reached = Self.stage(in: line, after: stage), reached > stage {
            stage = reached
            furthest = max(furthest, reached)
            if reached == .completed {
                fault = nil
                restartsInARow = nil
            }
        }
        if let count = Self.restartLoop(in: line) { restartsInARow = count }
        let isKnown = fault != nil && !faultIsOld
        if let found = Self.fault(in: line) {
            // The kernel's panic follows init's own reason, which says more.
            if case .kernelPanic = found {
                panicked = true
                if isKnown { return }
            }
            // What init stops on its way down has not failed.
            if case .serviceFailed = found, isKnown, isShuttingDown { return }
            set(found)
        } else if stage < .completed, !isKnown, !isShuttingDown {
            if let name = Self.failedForGood(in: line) {
                set(.serviceFailed(name))
            } else if let name = Self.failedExit(in: line) {
                lastFailed = name
                exits[name, default: 0] += 1
                if exits[name, default: 0] >= Self.crashLimit { set(.serviceFailed(name)) }
            } else if line.contains("'reboot_on_failure' option failed"), let lastFailed {
                // This form of init's line does not name the service; the one
                // before it did.
                set(.serviceFailed(lastFailed))
            }
        }
        if line.contains("init: Got shutdown_command ") || line.contains("init: Entering shutdown mode") {
            isShuttingDown = true
        }
    }

    private mutating func set(_ fault: BootFault) {
        self.fault = fault
        faultIsOld = false
    }

    static func stage(in line: String, after current: BootStage) -> BootStage? {
        if line.contains(ConsoleScanner.bootCompletedLine) || line.contains(ConsoleScanner.apexCompletedLine) {
            return .completed
        }
        // Nothing names the process as it starts; what it asks of init and
        // what the kernel says of it does. Before the zygote the name appears
        // only in the policy init loads.
        if current >= .zygote, line.contains("system_server") { return .systemServer }
        if line.contains("init: starting service 'zygote") { return .zygote }
        if line.contains("init: starting service 'bpfloader'") || line.contains("NetBpfLoad") { return .bpfLoader }
        if line.contains("init: init first stage started!") || line.contains("init: init second stage started!") {
            return .initProcess
        }
        if line.hasPrefix("Linux version ") || line.contains("] Linux version ") { return .kernel }
        return nil
    }

    static func fault(in line: String) -> BootFault? {
        if let range = line.range(of: "Kernel panic - not syncing: ") {
            return .kernelPanic(String(line[range.upperBound...].prefix(160)))
        }
        guard line.contains("init: ") else { return nil }
        // The imported system's fstab names partitions few phones have, and init
        // says of each that it goes on without it.
        if line.contains("Failed to mount required partitions")
            || line.contains("init: Failed to mount /") && !line.contains(", ignoring mount") {
            return .mountFailed
        }
        if line.contains("process with updatable components"),
           let name = quoted(in: line, after: "process with updatable components ") {
            return .serviceFailed(name)
        }
        if line.contains("reboot,bpfloader-failed") { return .serviceFailed("bpfloader") }
        return nil
    }

    /// The service that init restarts the system for: "init: Service netd1shot has
    /// 'reboot_on_failure' option and failed, shutting down system."
    static func failedForGood(in line: String) -> String? {
        guard let start = line.range(of: "init: Service "),
              let end = line.range(of: " has 'reboot_on_failure' option and failed", range: start.upperBound..<line.endIndex)
        else { return nil }
        let name = line[start.upperBound..<end.lowerBound].trimmingCharacters(in: CharacterSet(charactersIn: "'"))
        return name.isEmpty || name.count > 64 ? nil : name
    }

    /// The runtime's last word on a system that keeps restarting: "Kernarium: the
    /// guest restarted 8 times in a row, each before it finished booting ...".
    static func restartLoop(in line: String) -> Int? {
        guard line.hasPrefix("Kernarium: "), let start = line.range(of: "the guest restarted "),
              let end = line.range(of: " times in a row", range: start.upperBound..<line.endIndex)
        else { return nil }
        return Int(line[start.upperBound..<end.lowerBound])
    }

    /// The service of init's record that one ended by a signal or with an
    /// error: "init: Service 'zygote' (pid 431) received signal 6", or
    /// "received SIGABRT".
    static func failedExit(in line: String) -> String? {
        guard let name = quoted(in: line, after: "init: Service "),
              line.contains(" received signal ") || line.contains(" received SIG")
                || line.contains(" exited with status ")
        else { return nil }
        // Signals 9 and 15 are init's own ways of stopping a service, and
        // status 0 is a service that has done its work.
        for ending in [
            " exited with status 0", " received signal 9", " received signal 15", " received SIGKILL", " received SIGTERM",
        ] {
            guard let range = line.range(of: ending) else { continue }
            if range.upperBound == line.endIndex || !line[range.upperBound].isNumber { return nil }
        }
        return name
    }

    /// The text in the first pair of single quotes after `marker`.
    private static func quoted(in line: String, after marker: String) -> String? {
        var rest = line[...]
        if !marker.isEmpty {
            guard let range = rest.range(of: marker) else { return nil }
            rest = rest[range.upperBound...]
        }
        guard let open = rest.firstIndex(of: "'") else { return nil }
        let after = rest[rest.index(after: open)...]
        guard let close = after.firstIndex(of: "'") else { return nil }
        let name = after[..<close]
        guard !name.isEmpty, name.count <= 64 else { return nil }
        return String(name)
    }
}
