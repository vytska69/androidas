// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// What a system says about itself, read from its partitions.
struct SystemFacts {
    /// Whether the system partition's files could be read at all.
    var isReadable = false
    var name = "Android"
    var brand: String?
    var version: String?
    var sdk: Int?
    var abis: [String] = []
    var fingerprint: String?
    var buildID: String?
    var securityPatch: String?
    /// Whether the system's SELinux policy can be joined with the vendor's.
    var hasMapping: Bool?
    var hasScreenReader: Bool?
    /// Whether the system runs 64-bit code alone; nil where it does not say.
    var isOnly64Bit: Bool?
    /// The partitions whose content is a folder of the system instead.
    var nested: Set<String> = []

    /// The folders of a partition where applications are.
    private static let appFolders = ["app", "priv-app"]
    private static let readerNames = ["talkback", "accessibilitysuite", "marvin", "screenreader"]

    init() {}

    /// Reads what it can; only cancelling and a file that cannot be read any
    /// more end it.
    init(partitions: [String: ByteSource], vendorAPI: Int, work: Work) throws {
        do {
            try read(partitions, vendorAPI: vendorAPI, work: work)
        } catch let error as FirmwareImportError {
            switch error {
            case .cancelled, .unreadable: throw error
            default: break
            }
        } catch is Work.TooSlow {}
        interpret()
    }

    private var properties: [String: [String: String]] = [:]

    private mutating func read(_ partitions: [String: ByteSource], vendorAPI: Int, work: Work) throws {
        guard let source = partitions["system"] else { return }
        let system = try FileSystems.open(source)
        // The partition is the root folder since Android 10.
        let base = try system.folder("system") != nil ? "system/" : ""
        guard let own = try system.file(base + "build.prop", limit: 4 << 20) else { return }
        properties["system"] = Self.parse(own)
        isReadable = true

        var apps = [String]()
        func addApps(_ reader: some FolderReader, _ prefix: String) throws {
            for folder in Self.appFolders { apps += try reader.folder(prefix + folder) ?? [] }
        }
        func add(_ name: String, _ reader: some FolderReader, _ prefix: String) throws {
            for path in ["etc/build.prop", "build.prop"] {
                guard let data = try reader.file(prefix + path, limit: 4 << 20) else { continue }
                properties[name, default: [:]].merge(Self.parse(data)) { first, _ in first }
            }
            try addApps(reader, prefix)
        }
        try addApps(system, base)
        // Init needs both to join the policies, the second since 202504.
        var policies = ["mapping/\(vendorAPI).cil"]
        if vendorAPI >= 202504 { policies.append("plat_sepolicy_genfs_\(vendorAPI).cil") }
        hasMapping = try policies.allSatisfy { try system.exists(base + "etc/selinux/" + $0) }
        for name in ["system_ext", "product"] where try system.folder(base + name)?.isEmpty == false {
            nested.insert(name)
            if partitions[name] == nil { try add(name, system, base + name + "/") }
        }
        var isWhole = true
        for (name, source) in partitions.sorted(by: { $0.key < $1.key }) where name != "system" {
            try work.check()
            do {
                let reader = try FileSystems.open(source)
                try add(name, reader, "")
                // mi_ext and the like repeat the other partitions' folders.
                for inner in ["product/", "system_ext/", "system/"] { try addApps(reader, inner) }
            } catch let error as FirmwareImportError {
                if case .cancelled = error { throw error }
                isWhole = false
            }
        }
        let hasReader = apps.contains { app in
            let folder = app.lowercased()
            return Self.readerNames.contains { folder.contains($0) }
        }
        if hasReader || isWhole { hasScreenReader = hasReader }
        isOnly64Bit = try Only64Bit.isNeeded(scripts: try system.folder(base + "etc/init/hw") ?? []) {
            try system.file(base + "bin/" + $0, limit: 32 << 20)
        }
    }

    private static func parse(_ data: [UInt8]) -> [String: String] {
        var result: [String: String] = [:]
        for line in data.split(whereSeparator: { $0 == 0x0a || $0 == 0x0d }) {
            guard let equals = line.firstIndex(of: 0x3d), line.first != 0x23 else { continue }
            let key = String(decoding: line[..<equals], as: UTF8.self).trimmingCharacters(in: .whitespaces)
            let text = String(decoding: line[(equals + 1)...], as: UTF8.self)
            // Shown to people and written to the manifest: one short plain line.
            let value = String(
                String.UnicodeScalarView(text.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7f })
            )
            .trimmingCharacters(in: .whitespaces)
            if !value.isEmpty, value.count <= 256, result[key] == nil { result[key] = value }
        }
        return result
    }

    /// The first partition that has any of the properties.
    private func property(_ keys: String...) -> String? {
        let order = ["system"] + properties.keys.filter { $0 != "system" }.sorted()
        for key in keys {
            for partition in order {
                if let value = properties[partition]?[key] { return value }
            }
        }
        return nil
    }

    private mutating func interpret() {
        guard isReadable else { return }
        sdk = property("ro.build.version.sdk", "ro.system.build.version.sdk").flatMap { Int($0) }.flatMap {
            (1...999).contains($0) ? $0 : nil
        }
        version = property("ro.build.version.release", "ro.system.build.version.release")
        abis = (property("ro.product.cpu.abilist", "ro.system.product.cpu.abilist") ?? "").split(separator: ",").map(
            String.init)
        if isOnly64Bit == true { abis.removeAll { !$0.contains("64") } }
        fingerprint = property("ro.build.fingerprint", "ro.system.build.fingerprint")
        buildID = property("ro.build.id", "ro.system.build.id")
        securityPatch = property("ro.build.version.security_patch")
        // The product partition names the phone; the system can be generic.
        brand = property("ro.product.product.brand", "ro.product.brand", "ro.product.system.brand")
        name = skin ?? version.map { "Android \($0)" } ?? "Android"
    }

    private var skin: String? {
        /// "OS4.0" or "V15.0.0": the number after the letters.
        func number(_ text: String) -> String { String(text.drop { !("0"..."9").contains($0) }) }
        if let text = property("ro.mi.os.version.name"), !number(text).isEmpty { return "HyperOS \(number(text))" }
        if let text = property("ro.miui.ui.version.name"), !number(text).isEmpty { return "MIUI \(number(text))" }
        if let text = property("ro.build.version.oneui"), let value = Int(text), value >= 10000 {
            let minor = value / 100 % 100
            return "One UI \(value / 10000)" + (minor > 0 ? ".\(minor)" : "")
        }
        if let text = property("ro.build.version.oplusrom"), !number(text).isEmpty {
            let isOnePlus = brand?.lowercased() == "oneplus"
            return
                "\(isOnePlus ? "OxygenOS" : brand?.lowercased() == "realme" ? "realme UI" : "ColorOS") \(number(text))"
        }
        if let text = property("ro.lineage.build.version"), !number(text).isEmpty { return "LineageOS \(number(text))" }
        return nil
    }

    func warnings(taken: Set<String>, neededSDK: Int, canAddReader: Bool) -> [FirmwareWarning] {
        var result: [FirmwareWarning] = []
        if !isReadable || sdk == nil { result.append(.unknownAndroid) }
        if hasMapping == false { result.append(.olderAndroid(found: sdk ?? 0, needed: neededSDK)) }
        let missing = ["system_ext", "product"].filter { !taken.contains($0) && !nested.contains($0) }
        if !missing.isEmpty { result.append(.dynamicPartitionsMissing(missing)) }
        if hasScreenReader == false { result.append(canAddReader ? .screenReaderAdded : .noScreenReader) }
        if isOnly64Bit == true { result.append(.only64Bit) }
        return result
    }
}
