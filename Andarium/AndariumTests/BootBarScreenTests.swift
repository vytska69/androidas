// SPDX-License-Identifier: GPL-2.0-or-later
import AndariumCore
import AndariumCoreTestSupport
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import Andarium

/// The boot screen's bar in the application's window: what it says with its
/// details closed, that it leaves Android's screen in sight and out of reach
/// of touches, and what shows under it though the details are closed.
///
/// SwiftUI publishes its accessibility elements only while application
/// accessibility is on (the Simulator preference `ApplicationAccessibilityEnabled`);
/// a run without it finds none and the tests say so.
@Suite(.serialized)
@MainActor
struct BootBarScreenTests {
    private let host = HostDevice(
        name: "iPhone", processorCount: 6, memory: MemoryPolicy(maximumsMiB: [4096]), freeStorageBytes: 41_000_000_000)

    private func rig() -> (model: AppModel, driver: StubDriver) {
        let system = SystemInfo(
            version: "17", release: "r2", kernel: "Linux 6.18", architecture: "arm64, 4 KiB pages", appVersion: "1.0 (9)")
        let model = AppModel(
            guest: Guest.fresh(on: host), host: host, system: system, capabilities: .device, createRequirementBytes: 1)
        let driver = StubDriver(plan: .normal)
        model.driver = driver
        model.phase = .booting(.normal)
        return (model, driver)
    }

    private func root(_ model: AppModel, lease: HostWindow.Lease) -> UIView {
        let controller = AndariumHostingController(
            rootView: RootView(entry: AppEntry(overrides: LaunchOverrides())).environment(model), model: model)
        lease.window.rootViewController = controller
        controller.view.layoutIfNeeded()
        return controller.view
    }

    private func eventually(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(8)
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }

    private func labelled(_ part: String, in view: UIView) -> NSObject? {
        ScreenTree.first(in: view) { $0.accessibilityLabel?.contains(part) == true }
    }

    @Test func closedItSaysWhereTheStartIsAndSharesTheLogFromItsFirstLine() async throws {
        let (model, driver) = rig()
        let lease = try await HostWindow.take()
        defer { lease.give() }
        let view = root(model, lease: lease)
        guard await eventually({ ScreenTree.button(labelled: "Show details", in: view) != nil }) else {
            Issue.record("the bar was not found: is application accessibility on in this Simulator?")
            return
        }
        #expect(ScreenTree.button(labelled: "Show details", in: view)?.accessibilityValue == "Collapsed")
        #expect(ScreenTree.button(labelled: "Share console log", in: view) == nil, "a log to share before there is one")

        var diagnosis = BootDiagnosis()
        diagnosis.feed(Data("Linux version 6.18\ninit: starting service 'zygote'...\n".utf8))
        driver.diagnosis = diagnosis
        #expect(await eventually { labelled("Android is starting its app process (zygote)", in: view) != nil })
        let share = ScreenTree.button(labelled: "Share console log", in: view)
        #expect(share != nil, "the log is not offered before the notice of a slow start")
        #expect((share?.accessibilityFrame.height ?? 0) >= 43.5)

        diagnosis.feed(Data("[ 3.0] Kernel panic - not syncing: no init\n".utf8))
        driver.diagnosis = diagnosis
        #expect(await eventually { labelled("The kernel stopped: no init", in: view) != nil })
    }

    @Test func theButtonOpensTheDetailsAndClosesThemAgain() async throws {
        let (model, _) = rig()
        let lease = try await HostWindow.take()
        defer { lease.give() }
        let view = root(model, lease: lease)
        guard await eventually({ ScreenTree.button(labelled: "Show details", in: view) != nil }) else {
            Issue.record("the bar was not found: is application accessibility on in this Simulator?")
            return
        }
        let button = try #require(ScreenTree.button(labelled: "Show details", in: view))
        #expect(button.accessibilityFrame.height >= 43.5, "under the touch target")
        #expect(labelled("Linux kernel", in: view) == nil || labelled("Storage", in: view) == nil, "the steps show")
        #expect(button.accessibilityActivate())
        #expect(model.bootDetailsOpen)
        #expect(await eventually { labelled("Linux kernel", in: view) != nil && labelled("Storage", in: view) != nil })
        let hide = try #require(ScreenTree.button(labelled: "Hide details", in: view))
        #expect(hide.accessibilityValue == "Expanded")
        #expect(hide.accessibilityActivate())
        #expect(!model.bootDetailsOpen)
    }

    /// The notice of a slow start is one of the details; with them closed the
    /// bar says it, and Stop's question is asked all the same.
    @Test func closedItSaysThatTheStartIsSlowAndStillAsksAboutStop() async throws {
        let (model, driver) = rig()
        model.clock = { 1_200 }
        model.slowStart.begin(at: 1_000)
        model.updateSlowStart()
        let lease = try await HostWindow.take()
        defer { lease.give() }
        let view = root(model, lease: lease)
        guard await eventually({ labelled("Starting is taking longer than usual", in: view) != nil }) else {
            Issue.record("the bar was not found: is application accessibility on in this Simulator?")
            return
        }
        #expect(ScreenTree.button(labelled: "Stop", in: view) == nil)
        model.askToStop()
        #expect(await eventually { PresentedAlert.top?.title == "Stop the virtual machine?" })
        model.stopStart()
        #expect(driver.guestStops == 1)
        #expect(await eventually { !PresentedAlert.isUp })
    }

    /// Below the bar is the guest's display, with nothing over it, and no
    /// touch reaches it before Android has started.
    @Test func androidsScreenIsLeftInSightAndTakesNoTouchBeforeTheRun() async throws {
        let (model, _) = rig()
        model.bootDetailsOpen = true
        let lease = try await HostWindow.take()
        defer { lease.give() }
        let view = root(model, lease: lease)
        func guest(in view: UIView) -> GuestMetalView? {
            if let found = view as? GuestMetalView { return found }
            for child in view.subviews {
                if let found = guest(in: child) { return found }
            }
            return nil
        }
        try #require(await eventually { guest(in: view)?.bounds.height ?? 0 > 0 }, "the display is not laid out")
        let display = try #require(guest(in: view))
        let point = CGPoint(x: view.bounds.midX, y: view.bounds.height * 0.7)
        func reaches() -> Bool {
            guard let hit = lease.window.hitTest(view.convert(point, to: lease.window), with: nil) else { return false }
            return hit.isDescendant(of: display)
        }
        #expect(!reaches(), "a touch reached Android while it starts")
        model.phase = .running(.normal)
        #expect(await eventually { reaches() }, "no touch reaches Android in a run")
        #expect(guest(in: view) === display, "the display was made anew")
    }

    // MARK: What VoiceOver hears

    @Test func voiceOverHearsWordsAPersonUnderstands() {
        #expect(BootView.words(for: .stage(.kernel)) == "The Linux kernel is starting")
        #expect(BootView.words(for: .fault(.kernelPanic("no init"))) == "The kernel stopped: no init")
        #expect(BootView.words(for: .stillStarting(minutes: 4)) == "Still starting: 4 minutes")
        #expect(BootView.words(for: .stillStarting(minutes: 62)) == "Still starting: 1 hour, 2 minutes")
    }

    // MARK: How much of the screen it takes

    @Test func openItTakesPartOfTheScreenOnly() {
        // An iPhone upright: less than half, so that the middle stays free.
        #expect(BootView.barLimit(in: 760) == 342)
        // On its side: enough to read, and still some of Android's screen.
        #expect(BootView.barLimit(in: 370) == 260)
        #expect(BootView.barLimit(in: 300) == 225)
        // A question's buttons get more: Android waits for the answer.
        #expect(BootView.barLimit(in: 760, asking: true) == 570)
        #expect(BootBarHeights.of([110], limit: 342) == [110])
        #expect(BootBarHeights.of([110, 150], limit: 342) == [110, 150])
        #expect(BootBarHeights.of([110, 600], limit: 342) == [110, 232])
        // The largest text: the head scrolls, and what is open can still be read.
        #expect(BootBarHeights.of([500, 600], limit: 260) == [260, 120])
    }
}
