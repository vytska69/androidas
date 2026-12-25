// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import Testing

struct ImportVoiceTests {
    @Test func theEndIsSaidAtOnceInFront() {
        var voice = ImportVoice()
        voice.begin()
        #expect(voice.ended() == true)
        #expect(voice.returned(percent: nil) == nil)
    }

    @Test func anEndInTheBackgroundIsSaidOnTheReturnOnce() {
        var voice = ImportVoice()
        voice.left()
        #expect(voice.ended() == false)
        #expect(voice.returned(percent: nil) == .ended)
        #expect(voice.returned(percent: nil) == nil)
    }

    @Test func theReturnSaysWhetherItWasHeldUp() {
        var voice = ImportVoice()
        voice.left()
        #expect(voice.returned(percent: 40) == .goesOn(percent: 40))
        voice.left()
        voice.timeRanOut()
        #expect(voice.returned(percent: 41) == .wasHeldUp(percent: 41))
        // The next stay outside begins anew, and the end of it is said in front.
        voice.left()
        #expect(voice.returned(percent: 60) == .goesOn(percent: 60))
        #expect(voice.ended() == true)
    }

    @Test func leavingWithNothingUnderWaySaysNothing() {
        var voice = ImportVoice()
        voice.left()
        #expect(voice.returned(percent: nil) == nil)
        // The time that ends in front holds nothing up.
        voice.timeRanOut()
        voice.left()
        #expect(voice.returned(percent: 5) == .goesOn(percent: 5))
    }
}
