// SPDX-License-Identifier: GPL-2.0-or-later

@testable import AndariumCore
import Foundation
import Testing

struct StartLogKeeperTests {
    private func rig() -> (records: URL, keeper: StartLogKeeper) {
        let records = FileManager.default.temporaryDirectory.appendingPathComponent("start-log-\(UUID().uuidString)")
        return (records, StartLogKeeper(records: records))
    }

    private func diagnosis(_ text: String) -> BootDiagnosis {
        var result = BootDiagnosis()
        result.feed(Data(text.utf8))
        return result
    }

    private func shared(_ keeper: StartLogKeeper, in records: URL) async throws -> String {
        let file = records.appendingPathComponent("shared/log.txt")
        try await keeper.export(to: file)
        return try String(contentsOf: file, encoding: .utf8)
    }

    @Test func theLogOutlivesTheProcessAndHidesTheContainers() async throws {
        let (records, keeper) = rig()
        defer { try? FileManager.default.removeItem(at: records) }
        #expect(!keeper.hasLog)
        keeper.begin()
        keeper.keep(diagnosis("Linux version 6\n"), heading: "H\n", hiding: [])
        keeper.keep(diagnosis("Linux version 6\nat /var/A1/x\n"), heading: "H\n", hiding: ["/var/A1"])
        await keeper.settle()
        // Another process reads what this one left.
        let next = StartLogKeeper(records: records)
        #expect(next.hasLog)
        #expect(try await shared(next, in: records) == "H\nLinux version 6\nat <container 1>/x\n")
        #expect(next.hasLog, "sharing took the kept log")
    }

    @Test func theLastStartAndTheOneBeforeAreKeptAndNoMore() async throws {
        let (records, keeper) = rig()
        defer { try? FileManager.default.removeItem(at: records) }
        for text in ["one\n", "two\n", "three\n"] {
            keeper.begin()
            keeper.keep(diagnosis(text), heading: "", hiding: [])
        }
        #expect(try await shared(keeper, in: records) == "three\n\n\n\(StartLogKeeper.earlierHeading)\n\ntwo\n")
        // A start that wrote nothing: two logs are left, and then one.
        keeper.begin()
        #expect(try await shared(keeper, in: records) == "\(StartLogKeeper.earlierHeading)\n\nthree\n")
        keeper.begin()
        #expect(try await shared(keeper, in: records) == "\(StartLogKeeper.earlierHeading)\n\nthree\n")
    }

    @Test func aStartWithNoOutputWritesNothingAndRemoveTakesAll() async throws {
        let (records, keeper) = rig()
        defer { try? FileManager.default.removeItem(at: records) }
        keeper.keep(BootDiagnosis(), heading: "H", hiding: [])
        await keeper.settle()
        #expect(!keeper.hasLog)
        await #expect(throws: (any Error).self) { try await shared(keeper, in: records) }
        keeper.keep(diagnosis("x\n"), heading: "", hiding: [])
        keeper.removeAll()
        await keeper.settle()
        #expect(!keeper.hasLog)
    }

    @Test func aLogLongerThanAFileMayBeKeepsBothEnds() {
        let data = Data("start".utf8) + Data(repeating: 0x78, count: 5_000) + Data("end".utf8)
        let cut = StartLogKeeper.limited(data, to: 1_000)
        #expect(cut.count == 1_000)
        #expect(cut.starts(with: Data("start".utf8)) && cut.suffix(3) == Data("end".utf8))
        #expect(StartLogKeeper.limited(data, to: 6_000) == data)
    }
}
