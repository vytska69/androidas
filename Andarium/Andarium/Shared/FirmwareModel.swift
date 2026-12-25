// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import FirmwareImport
import Foundation
import Observation
import os
import UIKit

/// The files of one pick, readable until this lets go of them. An original is
/// read where it is, which the system allows only between the start and the
/// end of the access it granted; a copy lives in a folder of ours.
@MainActor
final class FirmwareFiles {
    let urls: [URL]
    private var scoped: [URL]
    private var copies: PickedFolder?

    /// The originals. Access that is refused shows when they are read: a file
    /// of Andarium's own folder needs none.
    init(inPlace urls: [URL]) {
        self.urls = urls
        scoped = urls.filter { $0.startAccessingSecurityScopedResource() }
    }

    init(copies: PickedCopies) {
        urls = copies.urls
        scoped = []
        self.copies = copies.folder
    }

    func release() {
        for url in scoped { url.stopAccessingSecurityScopedResource() }
        scoped = []
        copies?.discard()
        copies = nil
    }
}

/// Whether the person cancelled, read by the thread that imports.
nonisolated final class FirmwareCancel: Sendable {
    nonisolated private struct State {
        var isCancelled = false
        /// What waits for a file that is not on the device.
        var coordinator: NSFileCoordinator?
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    var isCancelled: Bool { state.withLockUnchecked { $0.isCancelled } }

    func cancel() {
        let waiting = state.withLockUnchecked { state in
            state.isCancelled = true
            return state.coordinator
        }
        waiting?.cancel()
    }

    /// Waits until `url` is on the device: a file of iCloud Drive or of another
    /// provider may not be, and can take hours. `cancel` ends the wait.
    func fetch(_ url: URL) throws {
        let coordinator = NSFileCoordinator()
        let begins = state.withLockUnchecked { state in
            if !state.isCancelled { state.coordinator = coordinator }
            return !state.isCancelled
        }
        guard begins else { throw FirmwareImportError.cancelled }
        defer { state.withLockUnchecked { $0.coordinator = nil } }
        var failure: NSError?
        coordinator.coordinate(readingItemAt: url, options: .withoutChanges, error: &failure) { _ in }
        if isCancelled { throw FirmwareImportError.cancelled }
        if let failure { throw FirmwareImportError.unreadable(failure.localizedDescription) }
    }
}

/// The firmware the person gives a virtual machine: what they chose, what it
/// holds, what importing it does to the virtual machine, and the import. One
/// import runs at a time, off the main thread; the screens (`FirmwareSheet`,
/// Home without a system) read this.
@MainActor @Observable
final class FirmwareModel {
    /// The virtual machine an import is for.
    struct Target: Equatable {
        var system: MachineSystem
        /// The name of a virtual machine other than the one in use; nil for that one.
        var otherName: String?
        var isInUse: Bool { otherName == nil }
    }

    /// Why an import did not come to an end, as the screen says it.
    struct Failure: Equatable {
        var title: String
        var text: String
        /// The importer's own words, in English, for a person who reports it.
        var detail: String?
        /// The original could not be read: a copy may be.
        var offersCopy = false
        /// It was the update of the system that is there, which still starts.
        var isUpdate = false
    }

    enum Stage: Equatable {
        case choosing
        /// The files are read to say what they are.
        case reading
        case summary(FirmwareInfo, SystemImportPlan)
        case importing(FirmwareInfo)
        case finished(FirmwareInfo)
        case failed(Failure)
        /// The system there is gets the newer support pack, before a start.
        case updating

        /// Which screen it is: VoiceOver moves to its heading when it changes.
        var screen: Int {
            switch self {
            case .choosing: 0
            case .reading: 1
            case .summary: 2
            case .importing: 3
            case .finished: 4
            case .failed: 5
            case .updating: 6
            }
        }
    }

    /// What the import asks of the outside: the importer, and the space on the device.
    struct Services {
        var inspect: @Sendable ([URL], URL, @escaping @Sendable () -> Bool) throws -> FirmwareInfo = {
            try FirmwareImporter.inspect($0, support: $1, isCancelled: $2)
        }
        var run: @Sendable (
            [URL], URL, URL, @escaping @Sendable (FirmwareProgress) -> Void, @escaping @Sendable () -> Bool
        ) throws -> FirmwareInfo = {
            try FirmwareImporter.run($0, support: $1, into: $2, progress: $3, isCancelled: $4)
        }
        var refresh: @Sendable (
            URL, URL, URL, @escaping @Sendable (FirmwareProgress) -> Void, @escaping @Sendable () -> Bool
        ) throws -> Void = {
            try FirmwareImporter.refresh($0, support: $1, into: $2, progress: $3, isCancelled: $4)
        }
        var freeBytes: () -> UInt64 = { HostStorage.freeBytes() }
        /// The parts every imported system needs, which Andarium carries.
        var support: URL? = Bundle.main.resourceURL?.appendingPathComponent("andarium-support", isDirectory: true)
    }

    @ObservationIgnored weak var app: AppModel?
    @ObservationIgnored var services = Services()
    /// The folder of the virtual machine in use; nil where no firmware is
    /// offered (the Simulator preview, a test's model).
    var machine: MachineSystem?
    /// Takes the system just put in the folder of the virtual machine in use
    /// into this process, so that it starts without opening Andarium again.
    @ObservationIgnored var adopt: @MainActor () throws -> Void = {}
    /// Erases the data where no runtime does it: a virtual machine that has
    /// data and no system yet.
    @ObservationIgnored var eraseWithoutRuntime: @MainActor () async throws -> Void = {}

    private(set) var stage = Stage.choosing {
        didSet {
            // A device that locks itself suspends Andarium, and with it the
            // import, or the wait for a file of iCloud Drive.
            let works = isWorking
            if works != wasWorking { UIApplication.shared.isIdleTimerDisabled = works }
            wasWorking = works
            if !works { endBackgroundTime() }
        }
    }
    @ObservationIgnored private var wasWorking = false
    private(set) var target: Target?
    /// How far the import is, from 0 to 1.
    private(set) var fraction = 0.0
    private(set) var part: String?
    private(set) var isCancelling = false
    /// An import that an earlier process did not finish was removed at this start.
    var wasInterrupted = false
    /// The system was imported with an older support pack than Andarium carries,
    /// and the next start brings it up to date first. Off again once that failed
    /// or was cancelled: a start is never held up twice.
    private(set) var isOutdated = false
    /// The system picker is up, for the originals or for copies of them.
    var picking = false
    var pickingCopies = false

    @ObservationIgnored private var files: FirmwareFiles?
    @ObservationIgnored private var cancel = FirmwareCancel()
    @ObservationIgnored private var announcer = ProgressAnnouncer()
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var startAfterUpdate: @MainActor () -> Void = {}
    /// What is said around a stay in the background, and the time iOS gives there.
    @ObservationIgnored private var voice = ImportVoice()
    @ObservationIgnored private var endWords = ""
    @ObservationIgnored private var backgroundTime: PauseTaskAssertion?
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []

    isolated deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    /// Firmware is offered here.
    var isOffered: Bool { machine != nil }

    var isImporting: Bool {
        if case .importing = stage { return true }
        return false
    }

    /// The files are read or written: the sheet stays.
    var isWorking: Bool { isImporting || stage == .reading || stage == .updating }

    var percent: Int { Int((fraction * 100).rounded(.down)) }

    // MARK: Choosing

    /// Begins a choice for the virtual machine in use, or for `other`, which
    /// was just made. An import under way goes on, and its screen shows.
    func begin(for other: VirtualMachine? = nil, picks: Bool) {
        guard !isWorking else { return }
        letGo()
        target = if let other {
            Target(system: MachineSystem(directory: other.directory), otherName: other.name)
        } else {
            machine.map { Target(system: $0) }
        }
        stage = .choosing
        picking = picks && target != nil
    }

    func pick() { picking = true }
    func pickCopies() { pickingCopies = true }

    /// The originals the person picked. The access to them is held from here
    /// to the end of the import.
    func picked(_ urls: [URL]) {
        guard !urls.isEmpty, !isWorking else { return }
        letGo()
        files = FirmwareFiles(inPlace: urls)
        read()
    }

    func pickedCopies(_ result: Result<PickedCopies, any Error>) {
        guard !isWorking else { return }
        switch result {
        case .success(let copies):
            letGo()
            files = FirmwareFiles(copies: copies)
            read()
        case .failure(let error):
            fail(Failure(title: FirmwareWords.failed, text: error.localizedDescription))
        }
    }

    /// Reads the files again: after an error, with the same choice.
    func retry() {
        if files == nil { pick() } else { read() }
    }

    var canRetry: Bool { files != nil }

    /// The sheet is gone. What was chosen is let go, unless an import runs.
    func closed() {
        guard !isWorking else { return }
        letGo()
        stage = .choosing
    }

    private func letGo() {
        files?.release()
        files = nil
        fraction = 0
        part = nil
    }

    // MARK: Reading

    private func read() {
        guard let files, target != nil else { return }
        guard let support = services.support, FileManager.default.fileExists(atPath: support.path) else {
            return fail(Failure(title: FirmwareWords.failed, text: FirmwareWords.noSupport))
        }
        begun()
        stage = .reading
        cancel = FirmwareCancel()
        let token = cancel
        let urls = files.urls
        let inspect = services.inspect
        task = Task {
            do {
                let info = try await Self.offMain {
                    for url in urls { try token.fetch(url) }
                    return try inspect(urls, support) { token.isCancelled }
                }
                guard !token.isCancelled else { return stopped() }
                stage = .summary(info, makePlan(for: info))
            } catch {
                ended(with: error)
            }
        }
    }

    private func makePlan(for info: FirmwareInfo) -> SystemImportPlan {
        guard let target else {
            return SystemImportPlan(
                hasSystem: false, hasData: false, dataRelease: nil, original: false, needed: 0, free: 0, oldSystemBytes: 0)
        }
        let locations = GuestLocations(directory: target.system.directory)
        let manager = FileManager.default
        let hasData = manager.fileExists(atPath: locations.data.path) || manager.fileExists(atPath: locations.instance.path)
            || (target.isInUse && app?.guest != nil)
        let record = try? InstanceFiles(directory: locations.directory).readState()
        return SystemImportPlan(
            hasSystem: manager.fileExists(atPath: target.system.folder.path), hasData: hasData,
            dataRelease: record?.releaseID, original: info.kind == .release,
            needed: UInt64(max(info.bytesNeeded - info.bytesOptional, 0)), free: services.freeBytes(),
            oldSystemBytes: target.system.allocatedBytes())
    }

    // MARK: Importing

    /// Imports what the summary shows. The person has agreed to what the plan
    /// says of the old system and of the data.
    func startImport() {
        guard case let .summary(info, plan) = stage, let target, let files, let support = services.support else { return }
        if case .short = plan.room { return }
        begun()
        stage = .importing(info)
        wasInterrupted = false
        cancel = FirmwareCancel()
        let token = cancel
        task = Task {
            do {
                let made = try await carryOut(plan, target: target, urls: files.urls, support: support, token: token)
                over()
                letGo()
                stage = .finished(made)
                sayEnd(FirmwareWords.finished + ". " + next(made))
            } catch {
                target.system.discardStaged()
                over()
                ended(with: error)
            }
        }
    }

    private func carryOut(
        _ plan: SystemImportPlan, target: Target, urls: [URL], support: URL, token: FirmwareCancel
    ) async throws -> FirmwareInfo {
        let system = target.system
        try FileManager.default.createDirectory(at: system.directory, withIntermediateDirectories: true)
        system.discardStaged()
        // Where both do not fit, the old system goes first, with its data.
        let removesFirst = plan.room == .afterRemovingOld
        if removesFirst {
            if plan.erasesData { try await eraseData(of: target) }
            try system.remove()
            if target.isInUse { app?.systemMissing = true }
        }
        let inPlace = removesFirst || !plan.replacesSystem
        let destination = inPlace ? system.folder : system.staged
        let run = services.run
        let report: @Sendable (FirmwareProgress) -> Void = { [weak self] progress in
            guard let self else { return }
            // In order: the main queue keeps it.
            DispatchQueue.main.async { MainActor.assumeIsolated { self.progressed(progress, token: token) } }
        }
        let made = try await Self.offMain { try run(urls, support, destination, report) { token.isCancelled } }
        // Cancelled as the last file was put in place: the data is not erased.
        if token.isCancelled {
            if inPlace { try? system.remove() }
            throw FirmwareImportError.cancelled
        }
        if plan.erasesData, !removesFirst { try await eraseData(of: target) }
        if !inPlace { try system.replaceWithStaged() }
        system.excludeFromBackup()
        if target.isInUse { try adopt() }
        return made
    }

    /// What a finished import leads to.
    func next(_ info: FirmwareInfo) -> String {
        if let name = target?.otherName {
            return String(localized: "\(FirmwareWords.name(info)) is the system of \u{201C}\(name)\u{201D} now. Close and reopen Andarium to use it.")
        }
        if app?.guest == nil {
            return String(localized: "\(FirmwareWords.name(info)) is ready. Next, set up the virtual machine.")
        }
        return String(localized: "\(FirmwareWords.name(info)) is ready to start.")
    }

    private func eraseData(of target: Target) async throws {
        if target.isInUse, let app {
            try await app.eraseForNewSystem(withoutRuntime: eraseWithoutRuntime)
        } else {
            try InstanceFiles(directory: target.system.directory).removeAll()
            StartLogKeeper(records: target.system.directory).removeAll()
            let settings = GuestLocations(directory: target.system.directory).settings
            if FileManager.default.fileExists(atPath: settings.path) { try FileManager.default.removeItem(at: settings) }
        }
    }

    private func progressed(_ progress: FirmwareProgress, token: FirmwareCancel) {
        guard isImporting || stage == .updating, token === cancel, !token.isCancelled else { return }
        let next = min(max(progress.fraction, fraction), 1)
        // A screen that is drawn again for each block would cost more than the block.
        if next >= 1 || Int(next * 1000) > Int(fraction * 1000) { fraction = next }
        let words = FirmwareWords.part(progress.stage)
        if words != part { part = words }
        if let percent = announcer.percent(at: next) {
            VoiceOver.announce(FirmwareWords.percent(percent), queued: true)
        }
    }

    func cancelWork() {
        guard isWorking, !isCancelling else { return }
        isCancelling = true
        cancel.cancel()
        VoiceOver.announce(FirmwareWords.cancelling)
    }

    /// The import ended, however it did.
    private func over() {
        app?.host.freeStorageBytes = services.freeBytes()
    }

    private func stopped() {
        isCancelling = false
        letGo()
        stage = .choosing
        sayEnd(FirmwareWords.cancelled)
    }

    private func ended(with error: any Error) {
        if (error as? FirmwareImportError) == .cancelled || cancel.isCancelled { return stopped() }
        fail(FirmwareWords.failure(error))
    }

    private func fail(_ failure: Failure) {
        isCancelling = false
        stage = .failed(failure)
        sayEnd("\(failure.title). \(failure.text)")
    }

    // MARK: A newer support pack

    /// Looks whether the system in use was imported with an older support pack.
    func checkSupport() {
        guard let machine, let support = services.support else { return }
        isOutdated = FirmwareImporter.isOutdated(machine.folder, support: support)
    }

    /// Brings an outdated system up to date and then calls `start`; false where
    /// there is nothing to do. The data and the firmware's own part stay, and
    /// the firmware's file is not needed. Where it fails, the system is as it
    /// was, and the next start takes it so.
    func updatesFirst(then start: @escaping @MainActor () -> Void) -> Bool {
        guard isOutdated, !isWorking, let app, let machine, let support = services.support else { return false }
        letGo()
        target = Target(system: machine)
        startAfterUpdate = start
        begun()
        stage = .updating
        cancel = FirmwareCancel()
        let token = cancel
        task = Task {
            do {
                try await update(machine, support: support, token: token)
                isOutdated = false
                over()
                // A start in the background would be paused at once.
                while UIApplication.shared.applicationState == .background {
                    try? await Task.sleep(for: .milliseconds(300))
                }
                begun()
                stage = .choosing
                startWithoutSheet()
            } catch {
                machine.discardStaged()
                isOutdated = false
                over()
                if (error as? FirmwareImportError) == .cancelled || token.isCancelled {
                    isCancelling = false
                    stage = .choosing
                    app.sheet = nil
                    sayEnd(FirmwareWords.updateStopped)
                } else {
                    fail(FirmwareWords.updateFailure(error, isMissing: app.systemMissing))
                }
            }
        }
        app.presentFirmware()
        return true
    }

    private func update(_ system: MachineSystem, support: URL, token: FirmwareCancel) async throws {
        system.discardStaged()
        let refresh = services.refresh
        let (old, new) = (system.folder, system.refreshed)
        let report: @Sendable (FirmwareProgress) -> Void = { [weak self] progress in
            guard let self else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { self.progressed(progress, token: token) } }
        }
        try await Self.offMain { try refresh(old, support, new, report) { token.isCancelled } }
        if token.isCancelled { throw FirmwareImportError.cancelled }
        do {
            try system.replaceWithRefreshed()
        } catch {
            // It ended halfway: the whole one takes the place, as at a launch.
            system.recover()
        }
        try adopt()
    }

    /// Starts the system as it is, from the screen that says the update failed.
    func startWithoutSheet() {
        app?.sheet = nil
        let start = startAfterUpdate
        startAfterUpdate = {}
        Task {
            try? await Task.sleep(for: .milliseconds(800))
            start()
        }
    }

    // MARK: Around a stay in the background

    /// Work begins, in front.
    private func begun() {
        voice.begin()
        announcer = ProgressAnnouncer()
        fraction = 0
        part = nil
        isCancelling = false
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) {
                [weak self] _ in MainActor.assumeIsolated { self?.leftForeground() }
            },
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) {
                [weak self] _ in MainActor.assumeIsolated { self?.returned() }
            },
        ]
    }

    /// The work goes on for the time iOS gives, and waits after that.
    private func leftForeground() {
        guard isWorking else { return }
        voice.left()
        endBackgroundTime()
        backgroundTime = PauseTaskAssertion(named: "firmware-import") { [weak self] in self?.voice.timeRanOut() }
    }

    private func endBackgroundTime() {
        backgroundTime?.end()
        backgroundTime = nil
    }

    private func returned() {
        endBackgroundTime()
        let words = switch voice.returned(percent: isWorking && stage != .reading ? percent : nil) {
        case .goesOn(let percent): FirmwareWords.goesOn(percent)
        case .wasHeldUp(let percent): FirmwareWords.wasHeldUp(percent)
        case .ended: endWords
        case nil: ""
        }
        sayLater(words, after: .seconds(1))
    }

    /// How it ended, at once or on the return: whole, as an announcement of high
    /// priority can take the place of what VoiceOver says of the new screen.
    private func sayEnd(_ words: String) {
        endWords = words
        if voice.ended() { VoiceOver.announce(words, priority: .high) }
    }

    /// Says `words` once VoiceOver is done with the screen that came up.
    private func sayLater(_ words: String, after delay: Duration) {
        guard !words.isEmpty else { return }
        Task {
            try? await Task.sleep(for: delay)
            VoiceOver.announce(words, priority: .high)
        }
    }

    /// An earlier process did not finish an import: Home's card, and its words
    /// once Home is up.
    func reportInterruption() {
        wasInterrupted = true
        sayLater("\(FirmwareWords.interrupted). \(FirmwareWords.interruptedText)", after: .seconds(2))
    }

    /// Runs `work`, which blocks for as long as it takes, on a thread that may.
    nonisolated private static func offMain<Value: Sendable>(
        _ work: @escaping @Sendable () throws -> Value
    ) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result(catching: work))
            }
        }
    }

    // MARK: A launch that states its firmware

    /// Imports `urls` with no screen, for a harness's launch; false where it
    /// did not come to an end.
    func importStated(_ urls: [URL]) async -> Bool {
        begin(picks: false)
        picked(urls)
        await task?.value
        startImport()
        await task?.value
        switch stage {
        case .finished: return true
        case .failed(let failure):
            print("Andarium: the firmware was not imported: \(failure.text) \(failure.detail ?? "")")
            return false
        default: return false
        }
    }
}

extension AppModel {
    /// Shows the firmware sheet for the virtual machine in use, or for
    /// `machine`. `afterDialog` waits for the dialog or the sheet that asked
    /// to go: a sheet asked for under it would be refused.
    func openFirmware(for machine: VirtualMachine? = nil, picks: Bool = false, afterDialog: Bool = false) {
        guard firmware.isOffered else { return }
        firmware.begin(for: machine, picks: picks && !afterDialog)
        presentFirmware(afterDialog: afterDialog)
    }

    /// Shows the firmware sheet, after the sheet or the dialog there is.
    func presentFirmware(afterDialog: Bool = false) {
        guard afterDialog || sheet != nil else {
            sheet = .firmware
            return
        }
        sheet = nil
        Task {
            try? await Task.sleep(for: .milliseconds(800))
            sheet = .firmware
        }
    }
}
