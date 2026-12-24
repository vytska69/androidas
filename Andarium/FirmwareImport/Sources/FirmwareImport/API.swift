// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// What a firmware file holds, as far as the import is concerned.
public struct FirmwareInfo: Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable {
        /// An update package with `payload.bin`.
        case payload
        /// An image of the `super` partition.
        case `super`
        /// One image per partition.
        case images
        /// A generic system image: one system, everything else inside it or absent.
        case gsi
        /// A complete release of this project, imported unchanged.
        case release
    }

    /// The name of the file the user chose (of the first one, if several).
    public var fileName: String
    public var kind: Kind
    /// "HyperOS 4.0", "One UI 9.0", "Android 17".
    public var name: String
    public var brand: String?
    public var androidVersion: String?
    public var sdk: Int?
    /// The partitions taken from the firmware, in the order of the disk.
    public var partitions: [String]
    /// The size of the finished system disk.
    public var bytesNeeded: Int64
    /// The part of `bytesNeeded` that the import does without where there is no
    /// space for it.
    public var bytesOptional: Int64
    public var warnings: [FirmwareWarning]

    public init(
        fileName: String, kind: Kind, name: String, brand: String? = nil, androidVersion: String? = nil,
        sdk: Int? = nil, partitions: [String], bytesNeeded: Int64, bytesOptional: Int64 = 0,
        warnings: [FirmwareWarning] = []
    ) {
        self.fileName = fileName
        self.kind = kind
        self.name = name
        self.brand = brand
        self.androidVersion = androidVersion
        self.sdk = sdk
        self.partitions = partitions
        self.bytesNeeded = bytesNeeded
        self.bytesOptional = bytesOptional
        self.warnings = warnings
    }
}

/// What may keep an imported system from starting or from being usable. None
/// of them refuses the import.
public enum FirmwareWarning: Sendable, Equatable {
    /// The system has no SELinux mapping for the vendor side it gets. `found`
    /// is its SDK level, 0 when it names none.
    case olderAndroid(found: Int, needed: Int)
    /// The system's version could not be read.
    case unknownAndroid
    /// The firmware has neither a partition nor a folder in the system for these.
    case dynamicPartitionsMissing([String])
    /// The firmware has no screen reader, and the support pack none to add.
    case noScreenReader
    /// The firmware has no screen reader, and the import adds the support
    /// pack's with its speech engine.
    case screenReaderAdded
    /// The system has no 32-bit support, so applications made for 32-bit
    /// processors alone cannot be installed.
    case only64Bit
}

public enum FirmwareImportError: Error, Equatable, Sendable {
    case notFirmware(String)
    /// The package only changes another version of the firmware.
    case incremental
    case encrypted
    case damaged(String)
    case unsupported(String)
    case noSpace(needed: Int64, free: Int64)
    case missingPartition(String)
    case cancelled
    case unreadable(String)
    case write(String)
}

public struct FirmwareProgress: Sendable, Equatable {
    public enum Stage: Sendable, Equatable {
        case reading, partition(String), checking, finishing
    }

    public var stage: Stage
    /// From 0 to 1 over the whole import; it never goes back.
    public var fraction: Double

    public init(stage: Stage, fraction: Double) {
        self.stage = stage
        self.fraction = fraction
    }
}
