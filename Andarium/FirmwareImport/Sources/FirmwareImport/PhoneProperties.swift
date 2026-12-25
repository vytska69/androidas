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
        // HyperOS's memory manager. It wants 123 MB free, does not count the file
        // cache, which Linux gives back when asked, and takes memory back by Xiaomi's
        // kernel. Here that gives nothing, so it ended more than 60 processes in a
        // start with 4.6 GB of cache, some of them again and again. Without the
        // property HyperOS leaves it out, and Android's own lmkd stays. The vendor
        // side may not set it (system_prop).
        // miui-services: SystemServerImpl, UnifiedMemoryManagementConfigs.
        "persist.sys.umms.v2",
        // Where HyperOS looks for the partitions of its phones that hold a carrier's
        // or a shop's files. None is here, and init waits five seconds for one at
        // every start. Without the property the command fails at once, and the one
        // library that asks for it takes the same folder by itself.
        // system/core: init/util.cpp, ExpandProps; HyperOS: init.miui.opconfig.rc.
        "ro.miui.block_device_path",
        // This machine has 4 GB, and the host cannot always commit even that: a start
        // that reached the setup wizard froze when the screen reader added its overlays,
        // as the GPU's buffers could not be had. Android's low-memory profile trims the
        // graphics caches, holds fewer cached processes and turns lmkd to its low-memory
        // kill strategy, which is what a machine this size wants. The phone says false or
        // nothing; init reads a "ro." property once, before the zygote and lmkd, so the
        // value cannot be set later and must be in build.prop. Where the phone sets it,
        // it is made a comment here, and the value this machine wants is said below, so
        // only ours is left for init to read.
        // frameworks/base: ActivityManagerService.isLowRamDeviceStatic; lmkd: README.md.
        "ro.config.low_ram",
    ]

    /// What the release says in its own product partition, which an imported system
    /// replaces, and init lets the vendor side say none of it.
    static let said = [
        // The shared memory of an application for Android 16 or earlier is ashmem
        // where this is not said, and this kernel has only memfd: the application
        // ends when it shares a picture, as Google's setup does at its start.
        // system/core: libcutils/ashmem-dev.cpp.
        "sys.use_memfd=true",
        // Turns the low-memory profile on; the "ro.config.low_ram" note in `disabled`
        // has the reason. Whatever the phone set is a comment by now, so this is the
        // only value init finds. It is written where init reads a property first, the
        // system partition's own build.prop (`place`).
        "ro.config.low_ram=true",
    ]

    /// Where it is said: init reads this file first, and a line in another one
    /// that says something else becomes a comment.
    private static let place = (partition: "system", file: "system/build.prop")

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
        /// The properties are now said, not made comments.
        var isSaid = false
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
            guard disabled.contains(name) || said.contains(where: { $0.hasPrefix(name + "=") }),
                !said.contains(where: { line.elementsEqual($0.utf8) })
            else { continue }
            result[text.startIndex] = 0x23
            if !found.contains(name) { found.append(name) }
        }
        return (result, found)
    }

    /// The same text with what is not said in it yet at the start of a comment, one
    /// for each line. The length stays, as a file in ext4 is changed in place.
    static func say(in data: [UInt8]) -> (data: [UInt8], said: [String]) {
        var result = data
        var added: [String] = []
        let lines = data.split(separator: 0x0a)
        var comments = lines.filter { $0.first == 0x23 }
        for line in said where !lines.contains(where: { $0.elementsEqual(line.utf8) }) {
            let new = Array(line.utf8) + [0x0a, 0x23]
            guard let index = comments.firstIndex(where: { $0.count >= new.count }) else { continue }
            let start = comments.remove(at: index).startIndex
            result.replaceSubrange(start..<start + new.count, with: new)
            added.append(line)
        }
        return (result, added)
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
            var room = partition.room
            do {
                let reader = try FileSystems.open(source)
                for path in files {
                    try work.check()
                    guard let old = try reader.file(path, limit: 4 << 20) else { continue }
                    var (new, found) = disable(in: old)
                    var added: [String] = []
                    if (name, path) == place { (new, added) = say(in: new) }
                    guard new != old else { continue }
                    var isDone = false
                    do {
                        let edits = try reader.replace(path, old, with: new, room: room, work: work)
                        try disk.edit(name, edits, written: written, file: file)
                        let end = edits.map { $0.offset + Int64($0.bytes.count) }.max() ?? 0
                        room = max(room.lowerBound, end)..<room.upperBound
                        isDone = true
                    } catch let error where isAboutTheImage(error) {}
                    for (properties, isSaid) in [(found, false), (added, true)] where !properties.isEmpty {
                        records.append(
                            .init(
                                partition: name, file: path, properties: properties, isSaid: isSaid, isDone: isDone))
                    }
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
