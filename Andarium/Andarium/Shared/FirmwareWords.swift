// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import FirmwareImport
import Foundation

/// The words of choosing and importing a firmware, and of a system that does
/// not start. The importer has none of its own.
enum FirmwareWords {
    static var choose: String { String(localized: "Choose firmware") }
    static var failed: String { String(localized: "The firmware could not be imported") }
    static var cancelling: String { String(localized: "Cancelling\u{2026}") }
    static var cancelled: String { String(localized: "Import cancelled") }
    static var noSupport: String {
        String(localized: "This copy of Andarium does not carry the parts an imported system needs. Install Andarium again.")
    }
    static var finished: String { String(localized: "Import finished") }
    static var interrupted: String { String(localized: "The firmware import was interrupted") }
    static var interruptedText: String {
        String(localized: "Andarium was closed before the import ended. What it had written was removed; the firmware file was not changed. Import it again.")
    }
    static func goesOn(_ percent: Int) -> String {
        String(localized: "Andarium is still working: \(percent) percent.")
    }
    static func wasHeldUp(_ percent: Int) -> String {
        String(localized: "iOS had paused Andarium in the background. It goes on now: \(percent) percent.")
    }

    // MARK: A newer support pack

    static var updating: String { String(localized: "Bringing Android up to date") }
    static var updatingText: String {
        String(localized: "This version of Andarium has newer parts for the imported system and adds them now. This can take a few minutes. Your apps and files stay, and Android starts by itself afterwards.")
    }
    static var updateStopped: String {
        String(localized: "Update cancelled. The next start uses the system as it was.")
    }

    /// Why the system is not up to date, and what that means for the person.
    static func updateFailure(_ error: any Error, isMissing: Bool) -> FirmwareModel.Failure {
        let importFailure = failure(error)
        var text = isMissing
            ? String(localized: "The Android system of this virtual machine cannot be used (\(error.localizedDescription)). Import it again.")
            : String(localized: "Nothing was changed. Android starts as before, with your apps and files, but without the improvements of this version. Andarium tries again when you next open it. You can also import the firmware again, but that erases the data of this virtual machine.")
        if case let .noSpace(needed, free)? = error as? FirmwareImportError {
            text = String(localized: "Andarium needs \(Formats.size(bytes: UInt64(max(needed, 0)))) of free space for this, and \(Formats.size(bytes: UInt64(max(free, 0)))) is free.") + " " + text
        }
        return FirmwareModel.Failure(
            title: String(localized: "The system could not be brought up to date"), text: text,
            detail: importFailure.detail, isUpdate: true)
    }

    static func percent(_ percent: Int) -> String { String(localized: "\(percent) percent") }

    /// "HyperOS 3.0.1", "Samsung One UI 9": the brand only where the name lacks it.
    static func name(_ info: FirmwareInfo) -> String {
        let name = info.name.isEmpty ? info.fileName : info.name
        guard let brand = info.brand, !brand.isEmpty, name.range(of: brand, options: .caseInsensitive) == nil else { return name }
        return "\(brand) \(name)"
    }

    static func android(_ info: FirmwareInfo) -> String {
        info.androidVersion.map { String(localized: "Android \($0)") } ?? String(localized: "Unknown")
    }

    static func kind(_ info: FirmwareInfo) -> String {
        info.kind == .release ? String(localized: "Andarium system") : String(localized: "Phone firmware")
    }

    /// What the import is writing, under its bar.
    static func part(_ stage: FirmwareProgress.Stage) -> String {
        switch stage {
        case .reading: String(localized: "Reading the firmware")
        case .partition(let name): String(localized: "Partition \(name)")
        case .checking: String(localized: "Checking the system")
        case .finishing: String(localized: "Finishing")
        }
    }

    static func warning(_ warning: FirmwareWarning) -> String {
        switch warning {
        case let .olderAndroid(found, needed) where found < 1 || found >= needed:
            // The level is unknown, or is not what is wrong.
            String(localized: "This firmware lacks what joins it to Andarium\u{2019}s own part of Android, so it will probably not start.")
        case let .olderAndroid(found, needed):
            String(localized: "This firmware is made for Android API level \(found). Andarium is made for level \(needed), so it may not start.")
        case .unknownAndroid:
            String(localized: "The Android version could not be read, so it is not known whether this firmware can start.")
        case .dynamicPartitionsMissing(let names):
            String(localized: "These partitions are missing: \(ListWords.join(names)). Some features may not work, or Android may not start.")
        case .noScreenReader:
            String(localized: "No screen reader was found in this firmware. VoiceOver cannot read inside Android, so Android may be silent.")
        case .screenReaderAdded:
            String(localized: "This firmware has no screen reader, so Andarium adds TalkBack with the eSpeak NG voice. If VoiceOver is on when you start Android, TalkBack turns on by itself.")
        case .only64Bit:
            String(localized: "This system runs only 64-bit apps. Apps made only for older 32-bit phones can\u{2019}t be installed. Most current apps are not affected.")
        }
    }

    /// What the import does to the virtual machine, before the person agrees.
    static func consequence(_ plan: SystemImportPlan) -> String? {
        switch (plan.replacesSystem, plan.erasesData) {
        case (_, true):
            String(localized: "Everything in this virtual machine is erased: its apps, files, settings and snapshots. Another system cannot use them. This can\u{2019}t be undone.")
        case (true, false):
            String(localized: "The system of this virtual machine is replaced.")
        case (false, false):
            nil
        }
    }

    static func room(_ room: SystemImportPlan.Room, device: String) -> String? {
        switch room {
        case .enough: nil
        case .afterRemovingOld:
            String(localized: "There is not enough space for both systems, so the old one is deleted first. If the import then fails, the virtual machine has no system until you import one.")
        case let .short(needed, free):
            String(localized: "The import needs \(Formats.size(bytes: needed)) and \(Formats.size(bytes: free)) is free on this \(device). Delete something and try again.")
        }
    }

    static func failure(_ error: any Error) -> FirmwareModel.Failure {
        guard let error = error as? FirmwareImportError else {
            return FirmwareModel.Failure(title: failed, text: error.localizedDescription)
        }
        var detail: String?
        var offersCopy = false
        let text: String
        switch error {
        case .notFirmware(let reason):
            text = String(localized: "This file is not a phone firmware that Andarium knows. Choose the whole file the phone\u{2019}s maker offers: a ZIP, TGZ, TAR.MD5 or IMG file.")
            detail = reason
        case .incremental:
            text = String(localized: "This file holds only the changes from one version to the next. Choose the full firmware (full OTA) instead.")
        case .encrypted:
            text = String(localized: "This file is encrypted, and Andarium cannot open it. Choose the decrypted firmware.")
        case .damaged(let reason):
            text = String(localized: "The file is damaged or not whole. Download it again and try once more.")
            detail = reason
        case .unsupported(let reason):
            text = String(localized: "This firmware uses something Andarium does not support yet.")
            detail = reason
        case let .noSpace(needed, free):
            text = String(localized: "The import needs \(Formats.size(bytes: UInt64(max(needed, 0)))) and \(Formats.size(bytes: UInt64(max(free, 0)))) is free. Delete something and try again.")
        case .missingPartition(let name):
            text = String(localized: "The firmware has no \(name) partition, which Android needs to start. If it came as several files, choose them all together.")
        case .cancelled:
            text = cancelled
        case .unreadable(let reason):
            text = String(localized: "The file could not be read. Try again, or let iOS copy it to Andarium first, which needs its size in free space.")
            detail = reason
            offersCopy = true
        case .write(let reason):
            text = String(localized: "The system could not be written to this device.")
            detail = reason
        }
        return FirmwareModel.Failure(
            title: failed, text: text, detail: detail.flatMap { $0.isEmpty ? nil : $0 }, offersCopy: offersCopy)
    }

    // MARK: A system that does not start

    static func lastStage(_ stage: BootStage) -> String {
        let reached = switch stage {
        case .nothing: String(localized: "the kernel has written nothing yet")
        case .kernel: String(localized: "the Linux kernel started, Android did not")
        case .initProcess: String(localized: "Android\u{2019}s first process (init) started")
        case .bpfLoader: String(localized: "Android was loading its network programs (bpfloader)")
        case .zygote: String(localized: "Android was starting its app process (zygote)")
        case .systemServer: String(localized: "Android was starting its system services (system_server)")
        case .completed: String(localized: "Android started")
        }
        return String(localized: "Last stage reached: \(reached).")
    }

    /// The stage a start is in now, as the boot screen's bar shows it and
    /// VoiceOver hears it: what a person understands first, then the name a
    /// report has.
    static func stage(_ stage: BootStage) -> String {
        switch stage {
        case .nothing: String(localized: "Waiting for the kernel")
        case .kernel: String(localized: "The Linux kernel is starting")
        case .initProcess: String(localized: "Android is preparing its files (init)")
        case .bpfLoader: String(localized: "Android is loading its network programs (bpfloader)")
        case .zygote: String(localized: "Android is starting its app process (zygote)")
        case .systemServer: String(localized: "Android is starting its system services (system_server)")
        case .completed: String(localized: "Android started")
        }
    }

    static func fault(_ fault: BootFault) -> String {
        switch fault {
        case .kernelPanic(let text): String(localized: "The kernel stopped: \(text)")
        case .mountFailed: String(localized: "Android could not open the system\u{2019}s partitions.")
        case .serviceFailed(let name): String(localized: "The Android service \(name) failed.")
        }
    }

    /// The stage, the reason where there is one, and that Android kept
    /// restarting, as one passage.
    static func boot(_ diagnosis: BootDiagnosis) -> String {
        var parts = [lastStage(diagnosis.furthest)]
        if let fault = diagnosis.fault { parts.append(Self.fault(fault)) }
        if let count = diagnosis.restartsInARow {
            parts.append(String(localized: "Android restarted each time before it was up. Restarts in a row: \(count)."))
        }
        return parts.joined(separator: " ")
    }
}
