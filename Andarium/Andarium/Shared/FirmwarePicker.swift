// SPDX-License-Identifier: GPL-2.0-or-later

import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// The system's document picker for a firmware, the one picker that opens the
/// originals: a phone's firmware is 3 to 15 GB, which has no room twice on
/// many devices. The access to them is held for one import, by the
/// application alone; the guest never sees it (`FirmwareFiles`). Every other
/// picker makes copies (`CopyDocumentPicker`), and so does this flow where the
/// system refuses the originals.
struct FirmwarePicker: UIViewControllerRepresentable {
    @Binding var isPresented: Bool
    let onPick: ([URL]) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIViewController(context: Context) -> UIViewController { UIViewController() }

    func updateUIViewController(_ anchor: UIViewController, context: Context) {
        context.coordinator.update(self, anchor: anchor)
    }

    @MainActor
    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private var owner: FirmwarePicker?
        private var picker: UIDocumentPickerViewController?

        func update(_ owner: FirmwarePicker, anchor: UIViewController) {
            self.owner = owner
            if owner.isPresented {
                guard picker == nil else { return }
                present(from: anchor)
            } else if let picker {
                self.picker = nil
                picker.delegate = nil
                picker.presentingViewController?.dismiss(animated: true)
            }
        }

        /// Any file: firmware comes with names the system has no type for
        /// (`.tar.md5`, `.tgz`, `.img`), and the importer reads what is inside.
        /// Several, for a phone's partitions as separate images.
        private func present(from anchor: UIViewController) {
            let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: false)
            picker.allowsMultipleSelection = true
            picker.delegate = self
            self.picker = picker
            // Not inside the view update that asked for it, and not before the
            // sheet it is shown over has settled.
            Task { @MainActor [weak self, weak anchor] in
                for _ in 0..<30 {
                    guard let self, self.picker === picker else { return }
                    var presenter = anchor
                    while let parent = presenter?.parent { presenter = parent }
                    if let presenter, presenter.viewIfLoaded?.window != nil, presenter.presentedViewController == nil,
                       !presenter.isBeingPresented {
                        presenter.present(picker, animated: true)
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(100))
                }
                self?.finish([])
            }
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard controller === picker else { return }
            finish(urls)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            guard controller === picker else { return }
            finish([])
        }

        private func finish(_ urls: [URL]) {
            picker = nil
            owner?.isPresented = false
            if !urls.isEmpty { owner?.onPick(urls) }
        }
    }
}
