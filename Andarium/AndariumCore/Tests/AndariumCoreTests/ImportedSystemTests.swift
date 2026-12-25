// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import AndariumCore

/// A system made of a phone's firmware: what names it, and that its data is
/// nobody else's.
struct ImportedSystemTests {
    private func manifest(_ source: String) -> Data {
        Data("""
        {"product_family": "imported-android", "release_id": "imported-0123456789abcdef",
         "android": {"major": 17, "fingerprint": "Brand/device/device:17/BUILD/1:user/release-keys",
                     "build_number": 1, "security_patch": "2026-11-01"},
         "kernel": {"release": "6.18.54-g4bcc3653b86a", "page_size": 4096},
         "import": \(source)}
        """.utf8)
    }

    private let layout = Data("""
        {"system_disk": {"sha256": "\(String(repeating: "ab", count: 32))", "size_bytes": 4096},
         "data_disk": {"layout_version": 1, "capacity_gib": {"minimum": 8, "default": 16, "maximum": 64}}}
        """.utf8)

    @Test func theFirmwareNamesTheSystem() throws {
        let system = try SystemInfo(
            manifest: manifest(#"{"schema": 1, "file": "ota.zip", "name": "HyperOS 3.0.1", "android": "17.1", "sdk": 37}"#),
            appVersion: "1.0 (1)")
        #expect(system.isImported)
        #expect(system.importedName == "HyperOS 3.0.1")
        #expect(system.version == "17.1")
        #expect(system.buildLabel == "HyperOS 3.0.1")
        #expect(system.releaseRevision == "HyperOS 3.0.1")
        #expect(system.release == "imported-0123456789abcdef")
        #expect(system.displayEdges == 0)
        #expect(system.mediaBridge == nil)
        #expect(!system.supportsHostSpeech)
    }

    @Test(arguments: [
        (#"{"file": "ota.zip"}"#, "ota.zip"), (#"{"name": "  ", "file": "ota.zip"}"#, "ota.zip"),
        ("{}", "imported-0123456789abcdef"), ("7", "imported-0123456789abcdef"),
    ])
    func aFirmwareWithoutANameIsCalledByWhatIsThere(_ source: String, _ name: String) throws {
        let system = try SystemInfo(manifest: manifest(source), appVersion: "1")
        #expect(system.importedName == name)
        #expect(system.version == "17")
    }

    @Test func theIdentityIsReadAsAnyReleases() throws {
        let identity = try ReleaseIdentity(manifest: manifest("{}"), layout: layout)
        #expect(identity.releaseID == "imported-0123456789abcdef")
        #expect(identity.minimumGiB == 8)
        #expect(!identity.isUnsignedProof)
    }

    @Test(arguments: [
        ("{}", "Imported; support pack without a name"),
        (#"{"support": "85b46d992c1557c960ee", "bytes": 6965821440, "seconds": {"total": 812, "reading": 3, "writing": 640, "checking": 160, "finishing": 0}}"#,
         "Imported in 812 s (reading 3, writing 640, checking 160), 6965 MB; support pack 85b46d992c15"),
        (#"{"support": "85b46d992c1557c960ee", "refreshed_seconds": {"total": 14}}"#,
         "Imported; support pack 85b46d992c15, put in later in 14 s"),
    ])
    func theLogSaysHowTheImportWent(_ source: String, _ line: String) throws {
        #expect(try SystemInfo(manifest: manifest(source), appVersion: "1").importLine == line)
    }

    private func release(_ id: String, build: Int, disk: String = "a") -> ReleaseIdentity {
        ReleaseIdentity(
            releaseID: id, buildFingerprint: "f", buildNumber: build, securityPatch: "2026-11-01",
            systemDiskSHA256: String(repeating: disk, count: 64), dataLayout: 1, minimumGiB: 4, defaultGiB: 8, maximumGiB: 64)
    }

    private func state(_ id: String, build: Int) -> InstanceState {
        InstanceState(
            dataLayout: 1, releaseID: id, buildFingerprint: "f", buildIncremental: String(build),
            systemDiskSHA256: String(repeating: "a", count: 64), createdWith: id, lastBooted: "2026-10-01T00:00:00Z")
    }

    @Test(arguments: [
        ("imported-a", "imported-b"), ("20261109-los24-r20", "imported-b"), ("imported-a", "20261109-los24-r20"),
    ])
    func aNewerBuildNumberIsNoUpdateOfAForeignSystem(_ wrote: String, _ starts: String) {
        for builds in [(1, 2), (2, 1)] {
            let decision = InstanceRules.decide(
                state: state(wrote, build: builds.0), dataDiskExists: true, snapshotExists: false,
                release: release(starts, build: builds.1))
            #expect(decision.action == .refuseConflict)
        }
        // With its data gone the machine is made anew.
        #expect(InstanceRules.decide(
            state: state(wrote, build: 1), dataDiskExists: false, snapshotExists: false,
            release: release(starts, build: 2)).action == .create)
    }

    /// The support pack changes the disk, not whose data it is.
    @Test func anImportedSystemWithAnotherDiskKeepsItsData() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = InstanceFiles(directory: directory)
        let first = release("imported-a", build: 1)
        try files.apply(InstanceDecision(.create, ""), release: first)
        try Data("data".utf8).write(to: files.data)

        let second = release("imported-a", build: 1, disk: "b")
        let decision = try files.decide(for: second)
        #expect(decision.action == .boot)
        #expect(try files.apply(decision, release: second).systemDiskSHA256 == second.systemDiskSHA256)
        #expect(try files.readState()?.systemDiskSHA256 == second.systemDiskSHA256)
        #expect(try Data(contentsOf: files.data) == Data("data".utf8))

        // Andarium's own releases have one disk each.
        #expect(InstanceRules.decide(
            state: state("20261109-los24-r20", build: 1), dataDiskExists: true, snapshotExists: false,
            release: release("20261109-los24-r20", build: 1, disk: "b")).action == .refuseConflict)
    }

    @Test func theSameFirmwareBootsAndAndariumsOwnReleasesStillUpdate() {
        #expect(InstanceRules.decide(
            state: state("imported-a", build: 1), dataDiskExists: true, snapshotExists: false,
            release: release("imported-a", build: 1)).action == .boot)
        #expect(InstanceRules.decide(
            state: state("20261109-los24-r20", build: 1), dataDiskExists: true, snapshotExists: false,
            release: release("20261214-los24-r39", build: 2)).action == .update)
    }
}
