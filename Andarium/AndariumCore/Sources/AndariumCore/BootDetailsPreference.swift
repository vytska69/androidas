// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// Whether the boot screen's bar shows its details, kept for the install
/// (`UserDefaults`). Closed until the person opens them, so that Android's
/// screen is in sight while it starts.
public struct BootDetailsPreference {
    /// The stored value's key in the defaults database.
    public static let key = "andarium.bootDetailsOpen"

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public var isOpen: Bool { defaults.bool(forKey: Self.key) }

    public func keep(_ open: Bool) {
        defaults.set(open, forKey: Self.key)
    }
}
