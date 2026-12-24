// SPDX-License-Identifier: GPL-2.0-or-later
import AndariumCore
import AndariumCoreTestSupport
import Foundation
import Testing
@testable import Andarium

/// The console of a start, kept beside the session records as the model does
/// it: written while Android starts, there for the next launch to share, with
/// the same left out as in the log that is shared at once, and gone with the
/// virtual machine. A stub stands for the runtime.
@Suite(.serialized)
@MainActor
struct StartLogTests {
    private func launched(in records: URL, containers: [String] = []) -> (AppModel, StubDriver) {
        let host = HostDevice(
            name: "iPhone", processorCount: 6, memory: MemoryPolicy(maximumsMiB: [4096]), freeStorageBytes: 41_000_000_000)
        let system = SystemInfo(
            version: "17", release: "r2", kernel: "Linux 6.18", architecture: "arm64, 4 KiB pages", appVersion: "1.0 (9)")
        let model = AppModel(
            guest: Guest.fresh(on: host), host: host, system: system, capabilities: .device, createRequirementBytes: 1)
        let driver = StubDriver(plan: .normal)
        model.driver = driver
        model.plan = .normal
        model.adoptDiagnostics(in: records, containers: containers, endedOutOfForeground: false)
        return (model, driver)
    }

    private func withRecords(_ body: (URL) async throws -> Void) async throws {
        let records = FileManager.default.temporaryDirectory
            .appendingPathComponent("andarium-start-log-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: records, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: records) }
        try await body(records)
    }

    private func console(_ text: String) -> BootDiagnosis {
        var diagnosis = BootDiagnosis()
        diagnosis.feed(Data(text.utf8))
        return diagnosis
    }

    private func eventually(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<500 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    /// Shares the last start's log and gives back what the sheet got.
    private func shared(from model: AppModel) async throws -> String {
        var offered: URL?
        var text: String?
        var finished: (@MainActor () -> Void)?
        model.presentShare = { url, done in
            offered = url
            text = try? String(contentsOf: url, encoding: .utf8)
            finished = done
            return true
        }
        model.shareLastStartLog()
        #expect(await eventually { offered != nil })
        finished?()
        let url = try #require(offered)
        #expect(!FileManager.default.fileExists(atPath: url.path), "the copy for the sheet stayed")
        return try #require(text)
    }

    @Test func aStartsLogIsThereAfterAndariumEndedWithIt() async throws {
        try await withRecords { records in
            let container = "/var/mobile/Containers/Data/Application/6F1C"
            let (model, driver) = launched(in: records, containers: [container])
            #expect(!model.startLogKept)
            model.start(.normal)
            guard case .booting = model.phase else {
                Issue.record("the start did not begin")
                return
            }
            driver.diagnosis = console("Linux version 6.18\nlocking \"\(container)/data.img\"\nKernel panic - not syncing: no init\n")
            model.keepStartLog()
            #expect(model.startLogKept)
            await model.startLogs?.settle()

            // The process ended here: another launch reads the files alone.
            let (again, _) = launched(in: records, containers: [container])
            #expect(again.startLogKept)
            let text = try await shared(from: again)
            #expect(text.contains("Kernel panic - not syncing: no init") && text.contains("Andarium 1.0 (9)"))
            #expect(!text.contains("6F1C"), "the log names the application's folder")
            // The kept file stays: it can be shared again.
            #expect(try await shared(from: again) == text)
        }
    }

    @Test func theEndOfAStartIsKeptAndTheOneBeforeStaysBesideIt() async throws {
        try await withRecords { records in
            let (model, driver) = launched(in: records)
            model.start(.normal)
            driver.diagnosis = console("the first start\n")
            // A clean end gives Home back, for another start in this process.
            model.runEnded(RunEnd(result: 0), uptimeSeconds: 5)
            driver.diagnosis = nil
            model.start(.normal)
            driver.diagnosis = console("the second start\n")
            model.runEnded(RunEnd(result: -11), uptimeSeconds: 5)
            let text = try await shared(from: model)
            let second = try #require(text.range(of: "the second start"))
            let first = try #require(text.range(of: "the first start"))
            #expect(second.lowerBound < first.lowerBound, "the last start is not first")
        }
    }

    @Test func aRunAfterItsStartWritesNothing() async throws {
        try await withRecords { records in
            let (model, driver) = launched(in: records)
            driver.diagnosis = console("a running system\n")
            model.phase = .running(.normal)
            model.keepStartLog()
            await model.startLogs?.settle()
            #expect(!model.startLogKept)
            #expect(model.startLogs?.hasLog == false)
        }
    }

    @Test func theLogsGoWithTheVirtualMachine() async throws {
        try await withRecords { records in
            let (model, driver) = launched(in: records)
            model.start(.normal)
            driver.diagnosis = console("a start\n")
            model.runEnded(RunEnd(result: 0), uptimeSeconds: 5)
            await model.startLogs?.settle()
            #expect(model.startLogs?.hasLog == true)
            model.erase()
            #expect(await eventually { model.busy == nil && model.guest == nil })
            await model.startLogs?.settle()
            #expect(model.startLogs?.hasLog == false)
            #expect(!model.startLogKept)
        }
    }

    @Test func aLogThatIsGoneSaysSo() async throws {
        try await withRecords { records in
            let (model, _) = launched(in: records)
            model.shareLastStartLog()
            #expect(await eventually { model.alert != nil })
            #expect(model.alert?.title == "The console log could not be shared")
        }
    }
}
