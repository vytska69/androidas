// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// The properties of a phone's build that are wrong for this virtual machine.
/// Each is made a comment in the imported system's `build.prop` files. The vendor
/// side cannot answer them: init reads the product partition's file last, and a
/// property whose name begins with "ro." is set once, so the `setprop` of
/// `init.vendor.rc` comes too late (init/property_service.cpp).
enum PhoneProperties {
    /// Only what describes the phone's hardware or kernel and is shown by
    /// Android's source to break something here; nothing of a system's identity,
    /// integrity, DRM or licences belongs here.
    static let disabled = [
        // Phones with an old kernel name its version here, and the network's BPF
        // code believes it over the running kernel: netd then expects the old
        // kernel's answers, fails its test and restarts the system.
        // Connectivity: bpf/headers/include/bpf/KernelUtils.h, BpfHandler.cpp.
        "ro.bpf.kver_override",
        // The name of the phone's OpenGL ES driver, or the APEX it is in. The
        // loader tries the first of these that is set and then ends the process,
        // be it the zygote or SurfaceFlinger.
        // frameworks/native: opengl/libs/EGL/Loader.cpp.
        "persist.graphics.egl", "ro.hardware.egl", "ro.egl.apex",
        // The same for Vulkan, which applications would find missing.
        // frameworks/native: vulkan/libvulkan/driver.cpp.
        "ro.hardware.vulkan", "ro.vulkan.apex",
        // The density of the phone's screen, in place of the one the host
        // application passes for its own (`init.vendor.rc`).
        "ro.sf.lcd_density",
        // Whether the phone's kernel has fuse-bpf, which ours has not. vold believes
        // it and leaves out the mounts of Android/data and Android/obb, but the
        // FUSE daemon finds no program and refuses applications these folders.
        // Without the properties both ask the kernel.
        // vold: Utils.cpp, model/EmulatedVolume.cpp; MediaProvider: jni/FuseDaemon.cpp.
        "persist.sys.fuse.bpf.override", "ro.fuse.bpf.enabled",
        // How many SIM cards the phone works with at once. With two the phone
        // process asks the radio, which is not here, for the data connection again
        // without a pause; with one it never asks. The support pack takes the
        // telephony features away, and then the phone process has no phones, but
        // a system can be built with features that cannot be taken away.
        // frameworks/opt/telephony: data/PhoneSwitcher.java; Telephony:
        // PhoneGlobals.java; frameworks/base: SystemConfig.java, RoSystemFeatures.
        "persist.radio.multisim.config",
        // Turns wireless displays on, whatever the system's resources say. They
        // need Wi-Fi Direct, which the virtual machine's network has not, and the
        // system server ends when it registers them. HyperOS has it. The vendor
        // side may not set it (persist_debug_prop).
        // frameworks/base: DisplayManagerService.java, WifiDisplayAdapter.java.
        "persist.debug.wfd.enable",
    ]

    /// The room a partition keeps behind its image for changed copies of files.
    static let room: Int64 = 256 << 10

    /// Where init looks in each of the partitions, and in a system that has the
    /// others as folders.
    private static let files = ["", "system/", "system/system_ext/", "system/product/"].flatMap {
        [$0 + "etc/build.prop", $0 + "build.prop"]
    }

    /// What was done, for the manifest.
    struct Record {
        var partition: String
        /// Nil where the partition's files could not be read.
        var file: String?
        var properties: [String]
        var isDone: Bool

        var json: [String: Any] {
            var result: [String: Any] = ["partition": partition, "properties": properties]
            result["file"] = file
            return result
        }
    }

    /// The same text with the lines of the properties made comments, by a "#"
    /// in place of a name's first letter, and the properties found.
    static func disable(in data: [UInt8]) -> (data: [UInt8], found: [String]) {
        var result = data
        var found: [String] = []
        // As init reads a line: spaces around the name do not count.
        for line in data.split(separator: 0x0a) {
            let text = line.drop { $0 == 0x20 || (0x09...0x0d).contains($0) }
            guard let equals = text.firstIndex(of: 0x3d) else { continue }
            let name = String(decoding: text[..<equals], as: UTF8.self).trimmingCharacters(
                in: .whitespacesAndNewlines)
            guard disabled.contains(name) else { continue }
            result[text.startIndex] = 0x23
            if !found.contains(name) { found.append(name) }
        }
        return (result, found)
    }

    /// Changes the written partitions. What cannot be changed stays and is
    /// recorded; only cancelling and a failing disk end it.
    static func disable(
        in disk: inout SystemDisk, partitions: [String], written: ByteSource, file: OutputFile, work: Work
    ) throws -> [Record] {
        var records: [Record] = []
        for name in partitions {
            guard let partition = disk.partitions.first(where: { $0.name == name }) else { continue }
            let source = try written.slice(partition.start, partition.size, name)
            var room = partition.contentBytes..<partition.size
            do {
                let reader = try FileSystems.open(source)
                for path in files {
                    try work.check()
                    guard let old = try reader.file(path, limit: 4 << 20) else { continue }
                    let (new, found) = disable(in: old)
                    guard !found.isEmpty else { continue }
                    var record = Record(partition: name, file: path, properties: found, isDone: false)
                    do {
                        let edits = try reader.replace(path, old, with: new, room: room, work: work)
                        try disk.edit(name, edits, written: written, file: file)
                        let end = edits.map { $0.offset + Int64($0.bytes.count) }.max() ?? 0
                        room = max(room.lowerBound, end)..<room.upperBound
                        record.isDone = true
                    } catch let error where isAboutTheImage(error) {}
                    records.append(record)
                }
            } catch let error where isAboutTheImage(error) {
                records.append(Record(partition: name, properties: disabled, isDone: false))
            }
        }
        return records
    }

    static func isAboutTheImage(_ error: Error) -> Bool {
        switch error as? FirmwareImportError {
        case .damaged, .unsupported: true
        default: false
        }
    }
}
