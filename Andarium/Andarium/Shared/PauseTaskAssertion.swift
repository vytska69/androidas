// SPDX-License-Identifier: GPL-2.0-or-later

import UIKit

/// A background-task assertion that keeps the process scheduled until it ends:
/// the caller ends it, or iOS expires it. Ending it twice is harmless.
@MainActor
final class PauseTaskAssertion {
    private var identifier = UIBackgroundTaskIdentifier.invalid

    /// `expired` is called when iOS gives no more time.
    init(named name: String, expired: (@MainActor @Sendable () -> Void)? = nil) {
        identifier = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            MainActor.assumeIsolated {
                expired?()
                self?.end()
            }
        }
    }

    func end() {
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
        identifier = .invalid
    }
}
