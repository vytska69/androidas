// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// Cancelling, progress and the time limit of one import. Everything that
/// takes long calls `check` or `advance` at least once per mebibyte.
final class Work {
    /// Reading went on past `deadline`: only the look at a file in a stream
    /// that cannot seek is given one.
    struct TooSlow: Error {}

    private let isCancelled: () -> Bool
    private let progress: (FirmwareProgress) -> Void
    private var stage = FirmwareProgress.Stage.reading
    private var fraction = 0.0
    private var reported = (stage: FirmwareProgress.Stage.finishing, at: Date.distantPast)
    private var phase = (start: 0.0, length: 0.0, total: Int64(1), done: Int64(0))
    private let began = Date()
    private var part = (name: "reading", since: Date())
    private var parts: [String: TimeInterval] = [:]
    var deadline: Date?

    init(isCancelled: @escaping () -> Bool, progress: @escaping (FirmwareProgress) -> Void = { _ in }) {
        self.isCancelled = isCancelled
        self.progress = progress
    }

    func check() throws {
        if isCancelled() { throw FirmwareImportError.cancelled }
    }

    /// Starts a part of the work: `total` bytes that take the progress from
    /// where it is to `end`.
    func begin(_ stage: FirmwareProgress.Stage, until end: Double, total: Int64) throws {
        try check()
        enter(stage)
        phase = (fraction, max(0, end - fraction), max(1, total), 0)
        report()
    }

    /// Keeps the part of the work but names what it is at now.
    func rename(_ stage: FirmwareProgress.Stage) {
        enter(stage)
        report()
    }

    func advance(_ bytes: Int) throws {
        try check()
        phase.done += Int64(bytes)
        move(Double(phase.done) / Double(phase.total))
    }

    /// The look through a compressed stream: `part` of it is behind.
    func scanned(_ part: Double) throws {
        try check()
        if stage == .reading { move(part) }
    }

    private func move(_ part: Double) {
        fraction = max(fraction, min(1, phase.start + phase.length * min(1, part)))
        report()
    }

    private func report() {
        let now = Date()
        if stage == reported.stage, now.timeIntervalSince(reported.at) < 0.2 { return }
        reported = (stage, now)
        progress(FirmwareProgress(stage: stage, fraction: fraction))
    }

    /// The time before goes to the part of the work that it was spent in.
    private func enter(_ stage: FirmwareProgress.Stage) {
        self.stage = stage
        let name =
            switch stage {
            case .reading: "reading"
            case .partition: "writing"
            case .checking: "checking"
            case .finishing: "finishing"
            }
        let now = Date()
        parts[part.name, default: 0] += now.timeIntervalSince(part.since)
        part = (name, now)
    }

    /// For the manifest: the whole seconds so far, and those of each part. Time in
    /// which iOS kept the application from running counts, for the person waited.
    var seconds: [String: Int] {
        enter(stage)
        var result = parts.mapValues { Int(max(0, $0).rounded()) }
        result["total"] = Int(max(0, Date().timeIntervalSince(began)).rounded())
        return result
    }

    func finish() {
        fraction = 1
        reported.at = .distantPast
        report()
    }
}

/// The largest number a size, offset or count in a file may have. Two of them
/// can be added without a check.
let largestNumber: Int64 = 1 << 56

func product(_ a: Int64, _ b: Int64, _ what: String) throws -> Int64 {
    let (value, overflow) = a.multipliedReportingOverflow(by: b)
    guard !overflow, value >= 0, value <= largestNumber else { throw FirmwareImportError.damaged(what) }
    return value
}

func roundUp(_ value: Int64, to alignment: Int64) -> Int64 {
    (value + alignment - 1) / alignment * alignment
}

/// Little-endian (or big-endian) fields of a table that came from a file: a
/// read past its end is damage, never a crash.
struct Fields {
    let bytes: [UInt8]
    let what: String

    init(_ bytes: [UInt8], _ what: String) {
        self.bytes = bytes
        self.what = what
    }

    var damaged: FirmwareImportError { .damaged(what) }

    func slice(_ at: Int, _ count: Int) throws -> ArraySlice<UInt8> {
        guard at >= 0, count >= 0, at <= bytes.count, count <= bytes.count - at else { throw damaged }
        return bytes[at..<at + count]
    }

    private func little(_ at: Int, _ count: Int) throws -> UInt64 {
        var value: UInt64 = 0
        for byte in try slice(at, count).reversed() { value = value << 8 | UInt64(byte) }
        return value
    }

    func u8(_ at: Int) throws -> Int { Int(try little(at, 1)) }
    func u16(_ at: Int) throws -> Int { Int(try little(at, 2)) }
    func u32(_ at: Int) throws -> Int { Int(try little(at, 4)) }
    func raw64(_ at: Int) throws -> UInt64 { try little(at, 8) }

    /// A 64-bit size, offset or count.
    func u64(_ at: Int) throws -> Int64 {
        let value = try little(at, 8)
        guard value <= UInt64(largestNumber) else { throw damaged }
        return Int64(value)
    }

    func big(_ at: Int, _ count: Int) throws -> UInt64 {
        var value: UInt64 = 0
        for byte in try slice(at, count) { value = value << 8 | UInt64(byte) }
        return value
    }

    /// Text up to the first zero byte.
    func text(_ at: Int, _ count: Int) throws -> String {
        String(decoding: try slice(at, count).prefix { $0 != 0 }, as: UTF8.self)
    }
}
