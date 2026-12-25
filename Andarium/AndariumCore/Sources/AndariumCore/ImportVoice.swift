// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// When a person who cannot see the screen hears how an import goes on, while
/// Andarium is left and opened again. VoiceOver speaks only for the application
/// in front, so what happens in the background is said on the return.
public struct ImportVoice: Equatable, Sendable {
    public enum Words: Equatable, Sendable {
        /// It went on in the background.
        case goesOn(percent: Int)
        /// iOS had stopped Andarium in the background, and it goes on now.
        case wasHeldUp(percent: Int)
        /// It ended, well or not: the caller has the words for that.
        case ended
    }

    private var isAway = false
    private var isHeldUp = false
    private var owesEnd = false

    public init() {}

    /// Another import begins, with Andarium in front.
    public mutating func begin() { self = ImportVoice() }

    public mutating func left() { isAway = true }

    /// iOS gives no more time in the background.
    public mutating func timeRanOut() { isHeldUp = isAway }

    /// The import ended: whether that is to be said now.
    public mutating func ended() -> Bool {
        owesEnd = isAway
        return !isAway
    }

    /// Andarium is in front again: what is to be said, if anything. `percent` is
    /// nil when nothing is under way.
    public mutating func returned(percent: Int?) -> Words? {
        guard isAway else { return nil }
        defer { self = ImportVoice() }
        if owesEnd { return .ended }
        return percent.map { isHeldUp ? .wasHeldUp(percent: $0) : .goesOn(percent: $0) }
    }
}
