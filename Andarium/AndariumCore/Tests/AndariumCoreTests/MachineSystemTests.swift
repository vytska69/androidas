// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import Foundation
import Testing

struct MachineSystemTests {
    /// A virtual machine's folder of its own, removed with the test.
    private final class Machine {
        let system: MachineSystem

        init() throws {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("MachineSystemTests-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            system = MachineSystem(directory: directory)
        }

        deinit { try? FileManager.default.removeItem(at: system.directory) }

        func put(_ name: String, id: String?) throws {
            let folder = system.directory.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(repeating: 1, count: 8192).write(to: folder.appendingPathComponent("system.img"))
            if let id { try Data(id.utf8).write(to: folder.appendingPathComponent("release-manifest.json")) }
        }

        var names: [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: system.directory.path)) ?? []).sorted()
        }

        var id: String? {
            (try? Data(contentsOf: system.folder.appendingPathComponent("release-manifest.json")))
                .map { String(decoding: $0, as: UTF8.self) }
        }
    }

    @Test func aFolderWithoutAManifestIsNoSystem() throws {
        let machine = try Machine()
        #expect(!machine.system.exists)
        #expect(machine.system.allocatedBytes() == 0)
        try machine.put("system", id: nil)
        #expect(!machine.system.exists)
        try machine.put("system", id: "a")
        #expect(machine.system.exists)
        #expect(machine.system.allocatedBytes() >= 8192)
    }

    @Test func aStartWithNothingLeftChangesNothing() throws {
        let machine = try Machine()
        try machine.put("system", id: "a")
        try Data().write(to: machine.system.directory.appendingPathComponent("data.img"))
        #expect(machine.system.recover() == .nothing)
        #expect(machine.names == ["data.img", "system"])
    }

    @Test(arguments: ["system.partial", "system.new.partial"])
    func aCutOffImportIsRemovedAndTheOldSystemStays(_ partial: String) throws {
        let machine = try Machine()
        try machine.put("system", id: "a")
        try machine.put(partial, id: nil)
        #expect(machine.system.recover() == .interrupted)
        #expect(machine.names == ["system"])
        #expect(machine.id == "a")
    }

    @Test func aWholeNewSystemIsGivenUpWhileTheOldOneIsThere() throws {
        let machine = try Machine()
        try machine.put("system", id: "a")
        try machine.put("system.new", id: "b")
        #expect(machine.system.recover() == .interrupted)
        #expect(machine.names == ["system"])
        #expect(machine.id == "a")
    }

    @Test func aSwapThatEndedHalfwayIsFinished() throws {
        let machine = try Machine()
        try machine.put("system.old", id: "a")
        try machine.put("system.new", id: "b")
        #expect(machine.system.recover() == .completed)
        #expect(machine.names == ["system"])
        #expect(machine.id == "b")
    }

    @Test func aNewSystemWithoutAManifestIsNeverPutInPlace() throws {
        let machine = try Machine()
        try machine.put("system.new", id: nil)
        #expect(machine.system.recover() == .interrupted)
        #expect(machine.names.isEmpty)
        #expect(throws: (any Error).self) { try machine.system.replaceWithStaged() }
    }

    @Test func theStagedSystemReplacesTheOldOne() throws {
        let machine = try Machine()
        try machine.put("system", id: "a")
        try machine.put("system.old", id: "older")
        try machine.put("system.new", id: "b")
        try machine.system.replaceWithStaged()
        #expect(machine.names == ["system"])
        #expect(machine.id == "b")
        try machine.system.remove()
        #expect(machine.names.isEmpty)
        try machine.system.remove()
    }

    @Test func aSystemWithANewerPackTakesThePlaceOfItsOwn() throws {
        let machine = try Machine()
        try machine.put("system", id: "a")
        #expect(throws: (any Error).self) { try machine.system.replaceWithRefreshed() }
        #expect(machine.id == "a")
        try machine.put("system.update", id: "a2")
        try machine.system.replaceWithRefreshed()
        #expect(machine.names == ["system"])
        #expect(machine.id == "a2")
    }

    /// A process that ended in the middle of it leaves a system, and no word of an import.
    @Test func anUpdateThatWasCutOffIsQuiet() throws {
        let machine = try Machine()
        try machine.put("system", id: "a")
        try machine.put("system.update.partial", id: nil)
        #expect(machine.system.recover() == .nothing)
        try machine.put("system.update", id: "a2")
        #expect(machine.system.recover() == .nothing)
        #expect(machine.names == ["system"])
        #expect(machine.id == "a")

        try FileManager.default.moveItem(
            at: machine.system.folder, to: machine.system.directory.appendingPathComponent("system.old"))
        try machine.put("system.update", id: "a2")
        #expect(machine.system.recover() == .nothing)
        #expect(machine.names == ["system"])
        #expect(machine.id == "a2")
    }

    @Test func anImportThatFailedLeavesNothingOfItsOwn() throws {
        let machine = try Machine()
        try machine.put("system", id: "a")
        try machine.put("system.new", id: "b")
        try machine.put("system.new.partial", id: nil)
        try machine.put("system.partial", id: nil)
        try machine.put("system.update", id: "a2")
        machine.system.discardStaged()
        #expect(machine.names == ["system"])
    }
}

struct SystemImportPlanTests {
    private func plan(
        hasSystem: Bool = true, hasData: Bool = true, dataRelease: String? = "20261109-los24-r20", original: Bool = false,
        needed: UInt64 = 10, free: UInt64 = 20, old: UInt64 = 5
    ) -> SystemImportPlan {
        SystemImportPlan(
            hasSystem: hasSystem, hasData: hasData, dataRelease: dataRelease, original: original,
            needed: needed, free: free, oldSystemBytes: old)
    }

    @Test func dataIsKeptOnlyBetweenReleasesOfAndariumsOwnAndroid() {
        #expect(plan().erasesData)
        #expect(!plan(original: true).erasesData)
        #expect(plan(dataRelease: "imported-0123456789abcdef", original: true).erasesData)
        #expect(plan(dataRelease: nil, original: true).erasesData)
        #expect(!plan(hasData: false, dataRelease: nil).erasesData)
    }

    @Test func theOldSystemMakesRoomOnlyWhereItHas() {
        #expect(plan().room == .enough)
        #expect(plan(needed: 24).room == .afterRemovingOld)
        #expect(plan(needed: 26).room == .short(needed: 26, free: 20))
        #expect(plan(hasSystem: false, needed: 24, old: 0).room == .short(needed: 24, free: 20))
    }

    @Test func foreignSystemsNeverShareData() {
        #expect(SystemImportPlan.mayShareData("20261109-los24-r20", "20261214-los24-r39"))
        #expect(SystemImportPlan.mayShareData("imported-a", "imported-a"))
        #expect(!SystemImportPlan.mayShareData("imported-a", "imported-b"))
        #expect(!SystemImportPlan.mayShareData("20261109-los24-r20", "imported-b"))
        #expect(!SystemImportPlan.mayShareData("imported-b", "20261109-los24-r20"))
    }

    @Test func progressIsSaidAtEachTenthOnce() {
        var announcer = ProgressAnnouncer()
        var said: [Int] = []
        for step in 0...1000 { if let percent = announcer.percent(at: Double(step) / 1000) { said.append(percent) } }
        #expect(said == [10, 20, 30, 40, 50, 60, 70, 80, 90])
        var jumps = ProgressAnnouncer()
        #expect(jumps.percent(at: 0.35) == 30)
        #expect(jumps.percent(at: 0.2) == nil)
        #expect(jumps.percent(at: .nan) == nil)
        #expect(jumps.percent(at: 7) == nil)
    }
}
