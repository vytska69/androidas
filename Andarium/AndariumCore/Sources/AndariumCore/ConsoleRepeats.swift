// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// Leaves out of a kept console what one message floods it with. A message
/// that is written ten thousand times a second pushes everything else out of
/// a log of a fixed size within seconds.
///
/// Lines are alike when they differ only in the kernel's "[time][Tn]" and in
/// their numbers. The first of them are kept, then one in many, so that the log
/// still shows how long the flood went on. It runs for every byte the guest
/// writes, on a phone, so it works on bytes and makes no text of them.
struct ConsoleRepeats: Sendable {
    /// So many lines alike are kept before any is left out.
    static let keptAtFirst = 64
    /// After those, one line in so many is kept.
    static let keptOneIn = 256
    /// So many different lines are counted; then the count starts again.
    static let keyLimit = 4096
    /// A line longer than this is kept as it comes: a console without line
    /// ends must not wait for one.
    static let lineLimit = 4096
    /// The lines after a panic or a call trace begins, which are kept whatever
    /// they say: registers and stacks are alike but for their numbers.
    static let traceLines = 64

    private var counts: [UInt64: Int] = [:]
    /// The line whose end has not come.
    private var partial = Data()
    /// The start of the line under way is in the log already.
    private var isInLongLine = false
    /// Lines left out that no note has told of.
    private var untold = 0
    private var traceLeft = 0

    /// What of `data`, and of the line it completes, goes into the log.
    mutating func take(_ data: Data) -> Data {
        var kept = Data()
        data.withUnsafeBytes { take($0, into: &kept) }
        return kept
    }

    /// What the log ends with besides: how many lines were left out since the
    /// last note, and the line whose end has not come.
    var ending: Data {
        guard untold > 0 else { return partial }
        return Data((isInLongLine ? "\n" : "").utf8) + Self.note(untold, "earlier lines") + partial
    }

    /// Another boot begins: its lines are counted anew. Returns the ending.
    mutating func reset() -> Data {
        let rest = ending
        self = Self()
        return rest
    }

    private static func note(_ count: Int, _ like: String) -> Data {
        Data("[... \(count) more like \(like) left out]\n".utf8)
    }

    private mutating func take(_ bytes: UnsafeRawBufferPointer, into kept: inout Data) {
        // Lines that are kept one after another are copied in one piece.
        var pieceStart = 0
        var start = 0
        while start < bytes.count {
            guard let end = Self.lineEnd(in: bytes, from: start) else { break }
            defer { start = end }
            if isInLongLine {
                isInLongLine = false
                continue
            }
            let decision: Decision
            if partial.isEmpty {
                decision = decide(UnsafeRawBufferPointer(rebasing: bytes[start..<end]))
            } else {
                // Only the first line of a chunk can have begun before it.
                partial.append(contentsOf: bytes[start..<end])
                var line = Data()
                swap(&line, &partial)
                decision = line.withUnsafeBytes { decide($0) }
                if decision == .keepWithNote { kept.append(Self.note(Self.keptOneIn - 1, "the next line")) }
                if decision != .leaveOut { kept.append(line) }
                pieceStart = end
                continue
            }
            guard decision != .keep else { continue }
            kept.append(contentsOf: bytes[pieceStart..<start])
            pieceStart = start
            if decision == .keepWithNote {
                kept.append(Self.note(Self.keptOneIn - 1, "the next line"))
            } else {
                pieceStart = end
            }
        }
        if isInLongLine {
            start = bytes.count
        }
        kept.append(contentsOf: bytes[pieceStart..<start])
        partial.append(contentsOf: bytes[start...])
        if partial.count > Self.lineLimit {
            kept.append(partial)
            partial = Data()
            isInLongLine = true
        }
    }

    /// The place after the next line feed.
    private static func lineEnd(in bytes: UnsafeRawBufferPointer, from start: Int) -> Int? {
        guard let base = bytes.baseAddress, let found = memchr(base + start, 0x0a, bytes.count - start) else { return nil }
        return UnsafeRawPointer(found) - base + 1
    }

    private enum Decision { case keep, keepWithNote, leaveOut }

    private mutating func decide(_ line: UnsafeRawBufferPointer) -> Decision {
        guard line.count <= Self.lineLimit else { return .keep }
        let (key, beginsTrace) = Self.key(of: line)
        if beginsTrace {
            traceLeft = Self.traceLines
            return .keep
        }
        if traceLeft > 0 {
            traceLeft -= 1
            return .keep
        }
        if counts.count >= Self.keyLimit, counts[key] == nil { counts.removeAll(keepingCapacity: true) }
        let count = counts[key, default: 0] + 1
        counts[key] = count
        if count <= Self.keptAtFirst { return .keep }
        if (count - Self.keptAtFirst) % Self.keptOneIn == 0 {
            untold -= Self.keptOneIn - 1
            return .keepWithNote
        }
        untold += 1
        return .leaveOut
    }

    /// A hash of the line without its time and thread, in which every number
    /// is the same, and whether a panic or a call trace begins with it.
    private static func key(of line: UnsafeRawBufferPointer) -> (UInt64, beginsTrace: Bool) {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        func mix(_ byte: UInt8) { hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3 }
        let classes = classes
        var beginsTrace = false
        var index = prefixEnd(of: line)
        while index < line.count {
            let byte = line[index]
            let kind = classes[Int(byte)]
            if kind == .plain {
                mix(byte)
                index += 1
            } else if kind == .blank {
                // Columns are padded to the width of their numbers.
                while index < line.count, classes[Int(line[index])] == .blank { index += 1 }
                mix(0x20)
            } else if kind == .marker {
                if !beginsTrace { beginsTrace = isTraceStart(line, at: index) }
                mix(byte)
                index += 1
            } else {
                // Letters up to f are a number's only where a digit is among them.
                if byte == 0x43, !beginsTrace { beginsTrace = isTraceStart(line, at: index) }
                let start = index
                var hasDigit = false
                while index < line.count {
                    let kind = classes[Int(line[index])]
                    guard kind == .digit || kind == .hexLetter else { break }
                    if kind == .digit { hasDigit = true }
                    index += 1
                }
                // More digits than an address has are a text: audit writes a
                // command line so.
                if hasDigit, index - start <= 16 {
                    mix(0x23)
                } else {
                    for place in start..<index { mix(line[place]) }
                }
            }
        }
        return (hash, beginsTrace)
    }

    /// Where the text begins after "[   12.345678][  T123] ".
    private static func prefixEnd(of line: UnsafeRawBufferPointer) -> Int {
        var end = 0
        for _ in 0..<2 {
            guard end < line.count, line[end] == 0x5b else { break }
            var index = end + 1
            while index < line.count, line[index] == 0x20 { index += 1 }
            // A thread is T and its number, an interrupt C and its processor's.
            if index < line.count, line[index] == 0x54 || line[index] == 0x43 { index += 1 }
            let digits = index
            while index < line.count, classes[Int(line[index])] == .digit || line[index] == 0x2e { index += 1 }
            guard index > digits, index < line.count, line[index] == 0x5d else { break }
            end = index + 1
        }
        return end
    }

    private static func isTraceStart(_ line: UnsafeRawBufferPointer, at index: Int) -> Bool {
        traceStarts.contains { start in
            guard line.count - index >= start.count else { return false }
            for place in start.indices where line[index + place] != start[place] { return false }
            return true
        }
    }

    /// arm64 and the other architectures differ in the capital.
    private static let traceStarts = [
        "Kernel panic", "Call trace:", "Call Trace:", "Internal error:", "Unable to handle kernel",
    ].map { Array($0.utf8) }

    private enum ByteClass { case plain, blank, digit, hexLetter, marker }

    private static let classes: [ByteClass] = (0...255).map { byte in
        switch UInt8(byte) {
        case 0x30...0x39: .digit
        case 0x41...0x46, 0x61...0x66: .hexLetter
        // The first letters of `traceStarts`, but for C, which is a hex letter.
        case 0x4b, 0x49, 0x55: .marker
        // Blanks and what a terminal acts on.
        case 0...0x20, 0x7f: .blank
        default: .plain
        }
    }
}
