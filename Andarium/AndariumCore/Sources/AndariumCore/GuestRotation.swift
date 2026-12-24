// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

public enum GuestRotationPolicy: Equatable, Sendable {
    case guest, host

    /// Preserve the guest's rotation preferences across a host-owned period,
    /// including a host crash or a guest reboot. Never source this file as code.
    public var command: String {
        let state = #"""
        state=/data/local/tmp/andarium-rotation-state
        set -e
        wait_rotation() {
            remaining=50
            while [ "$(wm user-rotation)" != "$1" ]; do
                [ "$remaining" -gt 0 ] || return 1
                remaining=$((remaining - 1))
                sleep 0.05
            done
        }
        """# + "\n"
        let validate = #"""
        case "$automatic" in null|0|1) ;; *) exit 1 ;; esac
        case "$angle" in null|0|1|2|3) ;; *) exit 1 ;; esac
        case "$fixed" in default|disabled|enabled|enabled_if_no_auto_rotation) ;; *) exit 1 ;; esac
        """#
        switch self {
        case .host:
            return state + #"""
            if [ ! -f "$state" ]; then
                automatic=$(settings get system accelerometer_rotation)
                angle=$(settings get system user_rotation)
                fixed=$(wm fixed-to-user-rotation)
            """# + "\n" + validate + "\n" + #"""
                umask 077
                # An earlier attempt that the host gave up on may still be running:
                # what it saved came before its change, and stays.
                printf '%s\n%s\n%s\n' "$automatic" "$angle" "$fixed" > "$state.$$"
                [ -f "$state" ] || mv "$state.$$" "$state"
                rm -f "$state.$$"
            fi
            wm fixed-to-user-rotation enabled
            wm user-rotation lock 0
            wait_rotation 'lock 0'
            """#
        case .guest:
            return state + #"""
            if [ -f "$state" ]; then
                { read -r automatic; read -r angle; read -r fixed; } < "$state"
            """# + "\n" + validate + "\n" + #"""
                wm fixed-to-user-rotation "$fixed"
                target=$angle
                [ "$target" != null ] || target=0
                wm user-rotation lock "$target"
                wait_rotation "lock $target"
                if [ "$automatic" = 1 ]; then
                    wm user-rotation free
                    wait_rotation free
                fi
                if [ "$angle" = null ]; then settings delete system user_rotation; fi
                if [ "$automatic" = null ]; then settings delete system accelerometer_rotation; fi
                rm "$state"
            fi
            """#
        }
    }
}

/// One guest command at a time, coalescing geometry changes while adb is busy.
/// A boot or restart invalidates every completion from the previous guest.
///
/// A command that fails is tried again: right after a boot Android can be too
/// busy to answer in time, and much later on a slow device. Only a policy that
/// every attempt failed for is reported, once.
@MainActor
public final class GuestRotationController {
    /// How long to wait after each attempt that failed, about four minutes in all.
    public nonisolated static let retries: [Duration] = [5, 10, 20, 30, 60, 60, 60].map { .seconds($0) }

    public private(set) var applied: GuestRotationPolicy?
    private var desired = GuestRotationPolicy.guest
    private var failed: GuestRotationPolicy?
    private var epoch: UInt64 = 0
    private var task: Task<Void, Never>?
    /// Between two attempts, when no command is in flight.
    private var waiting = false
    private let retries: [Duration]
    private let apply: @MainActor (GuestRotationPolicy) async throws -> Void
    private let changed: @MainActor () -> Void
    private let failure: @MainActor (GuestRotationPolicy, Error) -> Void

    public init(
        retries: [Duration] = GuestRotationController.retries,
        apply: @escaping @MainActor (GuestRotationPolicy) async throws -> Void,
        changed: @escaping @MainActor () -> Void,
        failure: @escaping @MainActor (GuestRotationPolicy, Error) -> Void
    ) {
        self.retries = retries
        self.apply = apply
        self.changed = changed
        self.failure = failure
    }

    public func update(policy: GuestRotationPolicy, ready: Bool) {
        if policy != desired {
            failed = nil
            // The new policy does not wait for the old one's next attempt.
            if waiting { invalidate() }
        }
        desired = policy
        guard ready else {
            invalidate()
            applied = nil
            failed = nil
            return
        }
        guard task == nil, applied != desired, failed != desired else { return }
        let current = epoch
        task = Task { [weak self] in
            await self?.reconcile(epoch: current)
        }
    }

    private func invalidate() {
        epoch &+= 1
        task?.cancel()
        task = nil
        waiting = false
    }

    private func reconcile(epoch current: UInt64) async {
        var attempts = 0
        while current == epoch, applied != desired {
            let next = desired
            do {
                try await apply(next)
                guard !Task.isCancelled, current == epoch else { return }
                applied = next
                attempts = 0
                changed()
            } catch {
                guard !Task.isCancelled, current == epoch else { return }
                // A shell command may have changed one setting before
                // failing. The next policy must reconcile that state.
                applied = nil
                guard desired == next else {
                    attempts = 0
                    continue
                }
                guard attempts < retries.count else {
                    failed = next
                    failure(next, error)
                    if desired == next { break }
                    attempts = 0
                    continue
                }
                waiting = true
                try? await Task.sleep(for: retries[attempts])
                guard !Task.isCancelled, current == epoch else { return }
                waiting = false
                attempts += 1
            }
        }
        if current == epoch { task = nil }
    }
}
