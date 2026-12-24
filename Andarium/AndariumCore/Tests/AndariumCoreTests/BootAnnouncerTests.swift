// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import Foundation
import Testing

struct BootAnnouncerTests {
    private func at(_ stage: BootStage, _ fault: BootFault? = nil) -> BootStanding {
        BootStanding(stage: stage, fault: fault)
    }

    @Test func eachStageIsSaidOnceAsItIsReached() {
        var announcer = BootAnnouncer()
        #expect(announcer.words(for: at(.nothing), at: 0) == [])
        #expect(announcer.words(for: at(.kernel), at: 1) == [.stage(.kernel)])
        #expect(announcer.words(for: at(.kernel), at: 2) == [])
        // One look can miss a stage: what is said is where the start is.
        #expect(announcer.words(for: at(.zygote), at: 9) == [.stage(.zygote)])
        #expect(announcer.words(for: at(.completed), at: 20) == [])
    }

    @Test func aSystemThatRestartsBeforeItIsUpIsNotReadOutAgain() {
        var announcer = BootAnnouncer()
        _ = announcer.words(for: at(.zygote), at: 5)
        for stage in [BootStage.nothing, .kernel, .initProcess, .zygote] {
            #expect(announcer.words(for: at(stage), at: 10) == [])
        }
        #expect(announcer.words(for: at(.systemServer), at: 11) == [.stage(.systemServer)])
    }

    @Test func whatWentWrongIsSaidOnce() {
        var announcer = BootAnnouncer()
        let zygote = BootFault.serviceFailed("zygote")
        #expect(announcer.words(for: at(.zygote, zygote), at: 5) == [.stage(.zygote), .fault(zygote)])
        #expect(announcer.words(for: at(.zygote, zygote), at: 6) == [])
        #expect(announcer.words(for: at(.zygote, .kernelPanic("x")), at: 7) == [.fault(.kernelPanic("x"))])
    }

    @Test func whileNothingChangesItSaysThatItGoesOnEveryTwoMinutesAndNoMore() {
        var announcer = BootAnnouncer()
        var said: [Int: [BootAnnouncer.Word]] = [:]
        for second in 0...600 {
            let words = announcer.words(for: at(second < 30 ? .nothing : .kernel), at: second)
            if !words.isEmpty { said[second] = words }
        }
        #expect(said == [
            30: [.stage(.kernel)], 150: [.stillStarting(minutes: 2)], 270: [.stillStarting(minutes: 4)],
            390: [.stillStarting(minutes: 6)], 510: [.stillStarting(minutes: 8)],
        ])
    }

    @Test func anotherWordAboutTheStartPutsTheNextOneOff() {
        var announcer = BootAnnouncer()
        _ = announcer.words(for: nil, at: 0)
        announcer.spoke(at: 100)
        #expect(announcer.words(for: nil, at: 219) == [])
        #expect(announcer.words(for: nil, at: 220) == [.stillStarting(minutes: 3)])
    }
}
