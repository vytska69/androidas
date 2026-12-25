// SPDX-License-Identifier: GPL-2.0-or-later

@testable import AndariumCore
import Foundation
import Testing

struct ConsoleRepeatsTests {
    private func time(_ index: Int) -> String { "[  \(100 + index / 1000).\(100_000 + index % 1000)][  T\(200 + index % 7)] " }

    /// One line of a flood: only its time, thread and numbers change.
    private func flood(_ index: Int) -> String {
        time(index) + "Shelf: [take:582] bad address: 0xb4007f1a0\(String(0x13ec700 + index * 64, radix: 16))\n"
    }

    /// A word of its own for each number.
    private func word(_ index: Int) -> String {
        String(String(index, radix: 2).map { $0 == "0" ? Character("o") : "l" })
    }

    private func log(_ text: String, chunk: Int = .max) -> String {
        var result = BootDiagnosis()
        var rest = Data(text.utf8)[...]
        while !rest.isEmpty {
            result.feed(Data(rest.prefix(chunk)))
            rest = rest.dropFirst(chunk)
        }
        return result.log()
    }

    private func lines(_ text: String) -> [Substring] { text.split(separator: "\n") }

    @Test func aFloodKeepsItsFirstLinesAndThenOneInMany() {
        let all = (0..<(64 + 256 * 2 + 10)).map(flood)
        let kept = lines(log(all.joined()))
        #expect(kept.count == 64 + 2 * 2 + 1)
        #expect(kept[..<64].map { $0 + "\n" } == Array(all[..<64]))
        #expect(kept[64] == "[... 255 more like the next line left out]")
        #expect(kept[65] + "\n" == all[64 + 255])
        #expect(kept[67] + "\n" == all[64 + 511])
        #expect(kept[68] == "[... 10 more like earlier lines left out]")
    }

    @Test func whatCameBeforeAndBetweenTheFloodStays() {
        var text = "Linux version 6.18.54\n"
        for index in 0..<60_000 {
            text += flood(index) + time(index) + "Shelf: \n"
            if index % 1000 == 0 {
                text += time(index) + "init: starting service 'name\(String(repeating: "x", count: index / 1000))'...\n"
            }
        }
        let kept = log(text)
        #expect(text.utf8.count > 4 << 20)
        #expect(kept.utf8.count < 100_000)
        #expect(kept.hasPrefix("Linux version 6.18.54\n"))
        #expect(!kept.contains("\n[...]\n"))
        #expect(lines(kept).filter { $0.contains("starting service") }.count == 60)
    }

    @Test func theChunksDoNotMatter() {
        var text = ""
        for index in 0..<700 { text += flood(index) + (index % 50 == 0 ? "\r\nstep \(index)\r\n" : "") }
        text += "no end yet"
        let whole = log(text)
        #expect(whole.hasSuffix("no end yet"))
        for chunk in [1, 7, 80, 81, 1000] { #expect(log(text, chunk: chunk) == whole) }
    }

    @Test func linesThatDifferInAWordAreNotAlike() {
        let text = (0..<300).map { "init: starting service '\(word($0))'...\n" }.joined()
        #expect(log(text) == text)
        // Letters that could be a number's are a word without a digit.
        let words = (0..<100).map { $0 % 2 == 0 ? "a bad face\n" : "a dead cafe\n" }.joined()
        #expect(log(words) == words)
        // A command line as audit writes it.
        let titles = (0..<100).map { "audit: proctitle=2F73797374656D2F62696E2F\(String(0x6100 + $0, radix: 16))\n" }.joined()
        #expect(log(titles) == titles)
    }

    @Test func aConsoleWithoutLineEndsIsKeptAndShownAtOnce() {
        let short = String(repeating: ".", count: 100)
        #expect(log(short) == short)
        let long = String(repeating: "0123456789", count: 3000)
        for chunk in [1, 999, Int.max] {
            #expect(log(long, chunk: chunk) == long)
            // The next line is a line again.
            let after = long + "\n" + (0..<100).map(flood).joined()
            #expect(lines(log(after, chunk: chunk)).count == 1 + 64 + 1)
        }
    }

    @Test func panicsAndTracesAreKeptWhole() {
        for start in ["Kernel panic - not syncing: no init", "Call trace:", "Call Trace:"] {
            var text = ""
            for index in 0..<200 {
                text += time(index) + start + "\n"
                for depth in 0..<20 { text += time(index) + " step+0x\(depth)/0x40\n" }
            }
            #expect(log((0..<500).map(flood).joined() + text).contains(text))
        }
    }

    @Test func aNewBootIsCountedAnew() {
        let part = (0..<70).map(flood).joined()
        var result = BootDiagnosis()
        result.feed(Data((part + "cut").utf8))
        result.beginBoot()
        result.feed(Data(("\n" + part).utf8))
        let kept = lines(result.log())
        #expect(kept.count == 64 + 2 + 64 + 1)
        #expect(kept[64] == "[... 6 more like earlier lines left out]")
        #expect(kept[65] == "cut")
    }

    @Test func theCountOfDifferentLinesIsBounded() {
        // Twice as many as are counted: the first is forgotten in between.
        var repeats = ConsoleRepeats()
        let line = Data("again\n".utf8)
        for _ in 0..<100 { _ = repeats.take(line) }
        #expect(repeats.take(line).isEmpty)
        for index in 0..<ConsoleRepeats.keyLimit {
            let other = Data((word(index) + "\n").utf8)
            #expect(repeats.take(other) == other)
        }
        #expect(repeats.take(line) == line)
    }

    /// The log leaves lines out; the reading of the boot does not.
    @Test func theDiagnosisReadsEveryLine() {
        var result = BootDiagnosis()
        for index in 0..<300 { result.feed(Data(flood(index).utf8)) }
        let crash = "init: Service 'zygote' (pid 431) received signal 0\n"
        for _ in 0..<100 { result.feed(Data(crash.replacingOccurrences(of: "signal 0", with: "signal 9").utf8)) }
        #expect(result.fault == nil)
        for _ in 0..<4 { result.feed(Data(crash.replacingOccurrences(of: "signal 0", with: "signal 6").utf8)) }
        #expect(!result.log().contains("signal 6"))
        #expect(result.fault == .serviceFailed("zygote"))
    }
}
