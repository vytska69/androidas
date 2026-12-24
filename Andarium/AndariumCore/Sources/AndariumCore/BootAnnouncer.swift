// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// What VoiceOver is told of a start while it goes on: each stage as Android
/// reaches it, what went wrong, and, while nothing changes, now and then that
/// it still goes on. It decides when; the words are the application's.
public struct BootAnnouncer: Sendable {
    public enum Word: Equatable, Sendable {
        case stage(BootStage)
        case fault(BootFault)
        /// Nothing was said for `quiet` seconds; the start has run this long.
        case stillStarting(minutes: Int)
    }

    /// The seconds without a word after which a start says that it goes on.
    public static let quiet = 120

    /// The furthest stage that was said: Android that restarts before it is up
    /// goes through the same ones again, which is no news.
    private var said = BootStage.nothing
    private var fault: BootFault?
    /// The start's time at the last word, or at the first look.
    private var lastWord: Int?

    public init() {}

    /// Something else was said of the start at `seconds`, such as the notice
    /// of a slow one: the quiet begins anew.
    public mutating func spoke(at seconds: Int) { lastWord = seconds }

    /// What to say now, in this order. `seconds` is how long the start has run.
    public mutating func words(for standing: BootStanding?, at seconds: Int) -> [Word] {
        var words: [Word] = []
        if let standing {
            // The session's own sentence says that Android is up.
            if standing.stage > said, standing.stage < .completed {
                said = standing.stage
                words.append(.stage(standing.stage))
            }
            if let found = standing.fault, found != fault { words.append(.fault(found)) }
            fault = standing.fault ?? fault
        }
        guard let last = lastWord, words.isEmpty else {
            lastWord = seconds
            return words
        }
        // A clock that was set back (another start's) begins the quiet anew.
        if seconds < last { lastWord = seconds }
        guard seconds - last >= Self.quiet else { return [] }
        lastWord = seconds
        return [.stillStarting(minutes: seconds / 60)]
    }
}
