// swift-tools-version: 6.0
// SPDX-License-Identifier: GPL-2.0-or-later

import PackageDescription

// Turns a firmware file into the system folder a virtual machine boots. No
// UIKit and no Andarium module: `swift test` runs it on macOS and on Linux.
// zlib and bzip2 are the system's; the other decompressors and the compiler of
// SELinux policies are carried under Sources/CFirmware/third_party.
let package = Package(
    name: "FirmwareImport",
    platforms: [.macOS("15.0"), .iOS("26.0")],
    products: [
        .library(name: "FirmwareImport", targets: ["FirmwareImport"])
    ],
    targets: [
        .target(
            name: "CFirmware",
            exclude: [
                "third_party/README.md",
                "third_party/brotli/LICENSE",
                "third_party/libsepol/LICENSE",
                "third_party/xz/COPYING",
                "third_party/zstd/LICENSE",
            ],
            cSettings: [
                .headerSearchPath("third_party/brotli/include"),
                .headerSearchPath("third_party/libsepol/include"),
                .headerSearchPath("third_party/libsepol/cil/include"),
                .define("XZ_USE_CRC64"),
                .define("XZ_DEC_ANY_CHECK"),
                .define("XZ_DEC_MICROLZMA"),
                .define("XZ_DEC_ARM"),
                .define("XZ_DEC_ARMTHUMB"),
                .define("XZ_DEC_ARM64"),
                .define("XZ_DEC_X86"),
                .define("ZSTD_DISABLE_ASM", to: "1"),
                .define("ZSTD_LEGACY_SUPPORT", to: "0"),
                .define("ZSTD_TRACE", to: "0"),
            ],
            linkerSettings: [.linkedLibrary("z"), .linkedLibrary("bz2")]
        ),
        .target(name: "FirmwareImport", dependencies: ["CFirmware"]),
        // For tests and for trying a file on a computer; no application links it.
        .executableTarget(name: "firmware-import", dependencies: ["FirmwareImport"]),
        .testTarget(name: "FirmwareImportTests", dependencies: ["FirmwareImport", "CFirmware"]),
    ]
)
