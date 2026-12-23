// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import Foundation
import Testing

struct BootDiagnosisTests {
    private func diagnosis(_ lines: [String]) -> BootDiagnosis {
        var result = BootDiagnosis()
        for line in lines { result.feed(Data((line + "\r\n").utf8)) }
        return result
    }

    private let boot = [
        "Linux version 6.18.54 (builder@host)",
        "[    1.100000] init: init first stage started!",
        "[    9.100000][    T1] init: starting service 'bpfloader'...",
        "[   20.100000][    T1] init: starting service 'zygote'...",
        "[   60.100000][    T1] init: Received control message 'interface_start' from pid: 700 (system_server)",
        "[   99.100000][    T1] init: processing action (sys.boot_completed=1) from (/system/etc/init/hw/init.rc:1)",
    ]

    @Test func eachStageIsReachedByItsLine() {
        for (count, stage) in BootStage.allCases.enumerated() {
            #expect(diagnosis(Array(boot.prefix(count))).stage == stage)
        }
    }

    @Test func chunksThatSplitLinesReadTheSame() {
        var result = BootDiagnosis()
        for byte in Data(boot.prefix(4).joined(separator: "\n").utf8) + Data("\n".utf8) { result.feed(Data([byte])) }
        #expect(result.stage == .zygote)
    }

    @Test func systemServerCountsOnlyAfterTheZygote() {
        #expect(diagnosis([boot[0], "[ 2.0] SELinux: type system_server"]).stage == .kernel)
    }

    @Test func aServiceInitGivesUpOnIsNamed() {
        let bpf = diagnosis(Array(boot.prefix(3)) + [
            "[   10.0][    T1] init: Service 'bpfloader' (pid 300) exited with status 24 oneshot service took 0.9 seconds",
            "[   10.1][    T1] init: Service with 'reboot_on_failure' option failed, shutting down system.",
        ])
        #expect(bpf.stage == .bpfLoader)
        #expect(bpf.fault == .serviceFailed("bpfloader"))
        #expect(bpf.reportLine == "Last stage: bpfloader; service bpfloader failed")

        let updatable = diagnosis(Array(boot.prefix(4)) + [
            "[   30.0][    T1] init: process with updatable components 'zygote' exited 4 times before boot completed",
        ])
        #expect(updatable.fault == .serviceFailed("zygote"))
    }

    @Test func aServiceThatKeepsCrashingIsNamedAndACleanEndIsNot() {
        let crash = "[   30.0][    T1] init: Service 'zygote' (pid 431) received signal 6"
        #expect(diagnosis(boot.prefix(4) + Array(repeating: crash, count: 3)).fault == nil)
        #expect(diagnosis(boot.prefix(4) + Array(repeating: crash, count: 4)).fault == .serviceFailed("zygote"))
        for calm in [
            "init: Service 'exec 5 (/system/bin/x)' (pid 4) exited with status 0 waiting took 0.1 seconds",
            "init: Service 'audio' (pid 4) received signal 9",
            "init: Service 'audio' (pid 4) received signal 15",
        ] {
            #expect(diagnosis(Array(repeating: calm, count: 9)).fault == nil)
        }
    }

    @Test func thePanicIsQuotedAndDoesNotHideInitsReason() {
        let panic = "[    3.0] Kernel panic - not syncing: VFS: Unable to mount root fs on unknown-block(0,0)"
        #expect(diagnosis([boot[0], panic]).fault == .kernelPanic("VFS: Unable to mount root fs on unknown-block(0,0)"))
        let mount = "[    2.0] init: Failed to mount required partitions early ..."
        #expect(diagnosis([boot[0], boot[1], mount, panic]).fault == .mountFailed)
    }

    @Test func aBootThatCompletesHasNoFaultAndKeepsNoLogOnceShown() {
        var result = diagnosis([boot[0], "init: Failed to mount /mnt/x"] + boot.dropFirst())
        #expect(result.stage == .completed)
        #expect(result.fault == nil)
        #expect(result.hasLog)
        result.stopKeepingOutput()
        #expect(!result.hasLog)
    }

    @Test func aRestartReadsTheNewBootAndKeepsTheLogOfTheOld() {
        var result = diagnosis(Array(boot.prefix(4)))
        result.beginBoot()
        #expect(result.stage == .nothing)
        #expect(result.furthest == .zygote)
        #expect(result.reportLine == "Last stage: zygote")
        result.feed(Data((boot[0] + "\n").utf8))
        #expect(result.stage == .kernel)
        #expect(result.log().contains("starting service 'zygote'"))
        result.stopKeepingOutput()
        #expect(result.hasLog)
    }

    @Test func theLogKeepsBothEndsWithinItsLimit() {
        var result = BootDiagnosis()
        result.feed(Data("Linux version 6.18.54\n".utf8))
        let line = Data((String(repeating: "x", count: 1023) + "\n").utf8)
        for _ in 0..<4096 { result.feed(line) }
        result.feed(Data("the last line\u{1B}[0m at /var/Containers/A1/Library\n".utf8))
        let log = result.log(hiding: ["/var/Containers/A1"])
        #expect(log.hasPrefix("Linux version 6.18.54\n"))
        #expect(log.hasSuffix("the last line[0m at <container 1>/Library\n"))
        #expect(log.contains("\n[...]\n"))
        #expect(log.utf8.count < BootDiagnosis.logLimit * 3 / 2)
    }
}
