// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import FirmwareImport
import SwiftUI
import UniformTypeIdentifiers

/// Choosing a firmware and importing it: the files, what they hold and what
/// importing them does, the import with its progress, and how it ended. One
/// screen at a time; VoiceOver moves to the heading of each as it comes.
struct FirmwareSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @AccessibilityFocusState private var headingFocused: Bool
    @State private var confirming = false

    var body: some View {
        @Bindable var firmware = model.firmware
        NavigationStack {
            List { content(firmware) }
                .navigationTitle(firmware.target?.otherName ?? String(localized: "Firmware"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        // While the files are read or written, the screen's own Cancel is the way out.
                        if !firmware.isWorking {
                            Button("Close") { dismiss() }
                                .accessibilityIdentifier("firmware-close")
                        }
                    }
                }
        }
        .background {
            FirmwarePicker(isPresented: $firmware.picking) { firmware.picked($0) }
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }
        .documentCopyPicker(isPresented: $firmware.pickingCopies, types: [.item], allowsMultipleSelection: true) {
            firmware.pickedCopies($0)
        }
        .presentationSizing(.form)
        .interactiveDismissDisabled(firmware.isWorking)
        .task(id: firmware.stage.screen) {
            // Once the new screen is laid out. The system picker keeps
            // VoiceOver while it is up.
            guard !firmware.picking else { return }
            headingFocused = false
            // A later screen took its place: the focus is that one's.
            guard (try? await Task.sleep(for: .milliseconds(500))) != nil else { return }
            headingFocused = true
        }
        .onDisappear { firmware.closed() }
    }

    @ViewBuilder
    private func content(_ firmware: FirmwareModel) -> some View {
        switch firmware.stage {
        case .choosing: choosing(firmware)
        case .reading: reading(firmware)
        case .summary(let info, let plan): summary(info, plan: plan, firmware: firmware)
        case .importing(let info): importing(info, firmware: firmware)
        case .finished(let info): finished(info, firmware: firmware)
        case .failed(let failure): failed(failure, firmware: firmware)
        case .updating: updating(firmware)
        }
    }

    private func heading(_ text: String) -> some View {
        Text(text)
            .font(.title3.weight(.bold))
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
            .accessibilityFocused($headingFocused)
    }

    /// A message that is the screen: its title and text are one element, which
    /// VoiceOver reads whole when it lands there.
    private func message(_ title: String, _ text: String, symbol: String, color: Color) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.title3.weight(.bold))
                Text(text.keepingTogether)
            }
            .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: symbol).foregroundStyle(color)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: "\(title). \(text)"))
        .accessibilityAddTraits(.isHeader)
        .accessibilityFocused($headingFocused)
    }

    // MARK: Screens

    @ViewBuilder
    private func choosing(_ firmware: FirmwareModel) -> some View {
        Section {
            heading(String(localized: "Choose a phone\u{2019}s firmware"))
            Text("Andarium runs the Android system inside a firmware file, such as Xiaomi HyperOS or Samsung One UI. Download the full firmware from the maker first, then choose it here.")
            Text("ZIP, TGZ, TAR.MD5 and IMG files work. If the firmware came as several files, choose them all together. The file stays where it is and is only read.")
                .foregroundStyle(.secondary)
        }
        Section {
            Button("Choose file") { firmware.pick() }
                .font(.body.weight(.semibold))
                .accessibilityHint("Opens Files.")
                .accessibilityIdentifier("firmware-choose-file")
        }
    }

    @ViewBuilder
    private func reading(_ firmware: FirmwareModel) -> some View {
        Section {
            HStack(spacing: 12) {
                heading(String(localized: "Reading the firmware"))
                Spacer()
                ProgressView().accessibilityHidden(true)
            }
            Text("This can take a few minutes for a large file, and longer if it is still in iCloud.")
                .foregroundStyle(.secondary)
        }
        Section { cancelButton(firmware) }
    }

    @ViewBuilder
    private func summary(_ info: FirmwareInfo, plan: SystemImportPlan, firmware: FirmwareModel) -> some View {
        Section {
            heading(FirmwareWords.name(info))
            LabeledContent("Android version", value: FirmwareWords.android(info))
            LabeledContent("Kind", value: FirmwareWords.kind(info))
            LabeledContent("Space needed", value: Formats.size(bytes: UInt64(max(info.bytesNeeded, 0))))
            LabeledContent("File", value: info.fileName)
            // What the import does for the person, and no reason to worry.
            if info.warnings.contains(.screenReaderAdded) {
                note(FirmwareWords.warning(.screenReaderAdded), symbol: "speaker.wave.2.fill", color: .green)
            }
        }
        let warnings = info.warnings.filter { $0 != .screenReaderAdded }
        if !warnings.isEmpty {
            Section("Warnings") {
                ForEach(Array(warnings.enumerated()), id: \.offset) { _, warning in
                    note(FirmwareWords.warning(warning), symbol: "exclamationmark.triangle.fill", color: .orange)
                }
            }
        }
        let consequence = FirmwareWords.consequence(plan)
        let room = FirmwareWords.room(plan.room, device: model.host.name)
        if consequence != nil || room != nil {
            Section("Before you import") {
                if let consequence { note(consequence, symbol: "exclamationmark.triangle.fill", color: plan.erasesData ? .red : .orange) }
                if let room { note(room, symbol: "externaldrive.badge.exclamationmark", color: .orange) }
            }
        }
        Section {
            Button(plan.erasesData ? "Erase data and import" : "Import", role: plan.erasesData ? .destructive : nil) {
                if plan.erasesData || plan.replacesSystem { confirming = true } else { firmware.startImport() }
            }
            .font(.body.weight(.semibold))
            .disabled(!plan.fits)
            .accessibilityIdentifier("firmware-import")
            .alert("Replace the system?", isPresented: $confirming) {
                Button(plan.erasesData ? "Erase data and import" : "Import", role: .destructive) { firmware.startImport() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text([consequence, room].compactMap { $0 }.joined(separator: "\n\n"))
            }
            Button("Choose another file") { firmware.pick() }
                .accessibilityIdentifier("firmware-choose-another")
        } footer: {
            Text("An import takes about 10 to 30 minutes. Keep Andarium open until it ends; the screen stays on.")
        }
    }

    @ViewBuilder
    private func importing(_ info: FirmwareInfo, firmware: FirmwareModel) -> some View {
        Section {
            heading(String(localized: "Importing \(FirmwareWords.name(info))"))
            HStack(spacing: 12) {
                ProgressBar(value: firmware.fraction, label: String(localized: "Import progress"))
                Text(verbatim: "\(firmware.percent)%")
                    .monospacedDigit()
                    // The bar says it.
                    .accessibilityHidden(true)
            }
            if let part = firmware.part {
                Text(part).foregroundStyle(.secondary)
            }
        } footer: {
            Text("Keep Andarium open and the device charged. The screen stays on.")
        }
        Section { cancelButton(firmware) }
    }

    @ViewBuilder
    private func updating(_ firmware: FirmwareModel) -> some View {
        Section {
            message(
                FirmwareWords.updating, FirmwareWords.updatingText,
                symbol: "arrow.triangle.2.circlepath", color: .accentColor)
            HStack(spacing: 12) {
                ProgressBar(value: firmware.fraction, label: String(localized: "Progress"))
                Text(verbatim: "\(firmware.percent)%")
                    .monospacedDigit()
                    // The bar says it.
                    .accessibilityHidden(true)
            }
            if let part = firmware.part {
                Text(part).foregroundStyle(.secondary)
            }
        } footer: {
            Text("Keep Andarium open and the device charged. The screen stays on.")
        }
        Section { cancelButton(firmware) }
    }

    @ViewBuilder
    private func finished(_ info: FirmwareInfo, firmware: FirmwareModel) -> some View {
        Section {
            message(FirmwareWords.finished, firmware.next(info), symbol: "checkmark.circle.fill", color: .accentColor)
        } footer: {
            Text("The first start takes long, and a phone\u{2019}s firmware may not start at all: it was not made for Andarium.")
        }
        Section {
            Button("Done") { dismiss() }
                .font(.body.weight(.semibold))
                .accessibilityIdentifier("firmware-done")
        }
    }

    @ViewBuilder
    private func failed(_ failure: FirmwareModel.Failure, firmware: FirmwareModel) -> some View {
        Section {
            message(failure.title, failure.text, symbol: "xmark.octagon.fill", color: .red)
            if let detail = failure.detail {
                LabeledContent("Details") { Text(verbatim: detail).textSelection(.enabled) }
            }
        } footer: {
            if model.systemMissing, firmware.target?.isInUse == true {
                Text("This virtual machine has no system now.")
            }
        }
        if failure.isUpdate, !model.systemMissing {
            Section {
                Button("Start Android") { firmware.startWithoutSheet() }
                    .font(.body.weight(.semibold))
                    .accessibilityIdentifier("firmware-start-anyway")
            }
        }
        Section {
            if firmware.canRetry {
                Button("Try again") { firmware.retry() }
                    .accessibilityIdentifier("firmware-retry")
            }
            Button("Choose another file") { firmware.pick() }
                .accessibilityIdentifier("firmware-choose-another")
            if failure.offersCopy {
                Button("Choose and copy the file first") { firmware.pickCopies() }
                    .accessibilityHint("iOS copies the file to Andarium, which needs its size in free space.")
                    .accessibilityIdentifier("firmware-choose-copy")
            }
        }
    }

    // MARK: Parts

    private func cancelButton(_ firmware: FirmwareModel) -> some View {
        Button(firmware.isCancelling ? FirmwareWords.cancelling : String(localized: "Cancel"), role: .cancel) {
            firmware.cancelWork()
        }
        .disabled(firmware.isCancelling)
        .accessibilityIdentifier("firmware-cancel")
    }

    /// The mark repeats what the text says, so VoiceOver reads the text alone.
    private func note(_ text: String, symbol: String, color: Color) -> some View {
        Label {
            Text(text.keepingTogether).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: symbol).foregroundStyle(color).accessibilityHidden(true)
        }
    }
}

/// Home while the virtual machine in use has no system: Choose firmware is the
/// first thing on it, and nothing else can be asked of the virtual machine.
struct NoSystemView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let firmware = model.firmware
        VStack(spacing: 0) {
            Spacer(minLength: 20)
            StackMark(lit: false, width: 150)
                .padding(.bottom, 34)
                .accessibilityHidden(true)
            if firmware.isWorking {
                Button {
                    model.sheet = .firmware
                } label: {
                    label(String(localized: "Show the import"))
                }
                .buttonStyle(.glassProminent)
                .accessibilityValue(FirmwareWords.percent(firmware.percent))
                .accessibilityIdentifier("home-show-import")
            } else {
                Button {
                    model.openFirmware(picks: true)
                } label: {
                    label(FirmwareWords.choose)
                }
                .buttonStyle(.glassProminent)
                .disabled(!model.host.runsGuestGraphics)
                .accessibilityHint("Opens Files to choose the firmware of a phone, whose Android then runs here.")
                .accessibilityIdentifier("home-choose-firmware")
            }
            Text("No Android system yet")
                .font(.title2.weight(.bold))
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
                .padding(.top, 28)
            Text(explanation)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 400)
                .padding(.top, 8)
            if firmware.wasInterrupted {
                InterruptedImportCard()
                    .frame(maxWidth: 400)
                    .padding(.top, 20)
            }
            if !model.host.runsGuestGraphics {
                NoticeCard(
                    symbol: "cpu", color: .orange,
                    title: DeviceRequirement.title,
                    text: DeviceRequirement.explanation(deviceName: model.host.name)
                )
                .frame(maxWidth: 400)
                .padding(.top, 20)
            }
            // The way to a virtual machine that has one.
            ProfileLaunchCapsule()
                .frame(maxWidth: 400)
                .padding(.top, 28)
            Spacer(minLength: 20)
            Label("\(Formats.size(bytes: model.host.freeStorageBytes)) free on this \(model.host.name)", systemImage: "internaldrive")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .padding(.bottom, 12)
        }
        .padding(.horizontal, 24)
        .scrollsWhenTall(always: true)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onCardHalf(.welcome)
    }

    private var explanation: String {
        model.guest == nil
            ? String(localized: "Andarium brings no Android of its own. Choose the firmware file of a phone, and its Android runs here.")
            : String(localized: "The data of this virtual machine is still here, but its Android system is not. Import the Andarium system it used to keep the data. A phone\u{2019}s firmware erases it.")
    }

    private func label(_ text: String) -> some View {
        Text(text)
            .font(.body.weight(.semibold))
            .frame(minWidth: 220, minHeight: 50)
            .padding(.horizontal, 12)
    }
}

/// An import that ended with an earlier process: iOS closed Andarium, or the
/// person did.
struct InterruptedImportCard: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        NoticeCard(
            symbol: "exclamationmark.triangle.fill", color: .orange,
            title: FirmwareWords.interrupted, text: FirmwareWords.interruptedText,
            onClose: { withAnimation { model.firmware.wasInterrupted = false } }
        )
        .accessibilityIdentifier("home-import-interrupted")
    }
}

/// The next start brings the imported system up to date first
/// (`FirmwareModel.updatesFirst`): said before the person presses Start.
struct OutdatedSystemCard: View {
    var body: some View {
        NoticeCard(
            symbol: "arrow.triangle.2.circlepath", color: .accentColor,
            title: String(localized: "Newer parts for this Android"),
            text: String(localized: "The next start first adds the newer parts of this version of Andarium to the imported system. This can take a few minutes. Your apps and files stay.")
        )
        .accessibilityIdentifier("home-system-outdated")
    }
}

/// Home's row that names the system and changes it.
struct SystemFirmwareCard: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if model.firmware.isOffered {
            Button {
                model.openFirmware()
            } label: {
                HStack(spacing: 12) {
                    IconTile(symbol: "square.and.arrow.down.fill")
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Change Android system")
                        Text(verbatim: "\(model.system.releaseRevision) \u{00B7} Android \(model.system.version)")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .padding(.horizontal, 16)
                .frame(minHeight: 54)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 26))
            .accessibilityElement(children: .combine)
            .accessibilityHint("Imports another firmware for this virtual machine. Its data is usually erased.")
            .accessibilityIdentifier("home-change-system")
        }
    }
}

/// Shares the console of the last start and of the one before it, kept since
/// they ran (`StartLogKeeper`).
struct ShareLastStartLogButton: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Button {
            model.shareLastStartLog()
        } label: {
            Label("Share the last start\u{2019}s log", systemImage: "square.and.arrow.up")
                .frame(minHeight: 30)
        }
        .accessibilityHint("Shares what the kernel and Android wrote during the last start and the one before it, as a text file.")
        .accessibilityIdentifier("share-last-start-log")
    }
}

/// Home's row for the log of the last start, where there is one: a start that
/// ended Andarium with it left no other screen to share it from.
struct StartLogCard: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if model.startLogKept {
            ShareLastStartLogButton()
                .labelStyle(StartLogRowStyle())
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 26))
        }
    }
}

/// The button's label as a row like the one for the system above it.
private struct StartLogRowStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 12) {
            IconTile(symbol: "square.and.arrow.up")
                .accessibilityHidden(true)
            configuration.title
            Spacer()
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 54)
        .contentShape(Rectangle())
    }
}

/// What is known of a boot that does not come to its end: the last stage, the
/// reason where the console gave one, and the console to share.
struct BootDiagnosisView: View {
    @Environment(AppModel.self) private var model
    let diagnosis: BootDiagnosis
    /// The log's button is here; the boot screen's bar has one of its own.
    var sharesLog = true

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(FirmwareWords.boot(diagnosis))
                .font(.subheadline)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("boot-last-stage")
            if sharesLog, diagnosis.hasLog { ShareConsoleButton() }
        }
    }
}

/// Shares the console of the start under way, or of the one that just ended.
struct ShareConsoleButton: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Button {
            model.shareConsoleLog()
        } label: {
            Label("Share console log", systemImage: "square.and.arrow.up")
                .frame(minHeight: 30)
        }
        .buttonStyle(.bordered)
        .accessibilityHint("Shares what the kernel and Android wrote during this start, as a text file.")
        .accessibilityIdentifier("boot-share-console")
    }
}
