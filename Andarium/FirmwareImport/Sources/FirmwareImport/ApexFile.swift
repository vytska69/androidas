// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// An Android module (`.apex`): a ZIP archive with a file system image in it. A
/// compressed one has the whole module as its entry `original_apex` instead,
/// whatever its own name; `apexd` unpacks it into the data partition at the
/// first start.
struct ApexFile {
    static let original = "original_apex"
    private static let what = "APEX"

    var name: String
    var version: UInt64
    /// The digest that a compressed module states for the unpacked one: that of
    /// the root of its hash tree.
    var originalDigest: String?
    var publicKey: [UInt8]
    private var members: [String: Member]

    var unpacked: Member? { members[Self.original] }

    init(_ source: ByteSource, work: Work) throws {
        let damaged = FirmwareImportError.damaged(Self.what)
        var members: [String: Member] = [:]
        for member in try ZipArchive.members(source, Self.what, work: work) {
            guard members.updateValue(member, forKey: member.path) == nil else { throw damaged }
        }
        self.members = members
        func small(_ path: String) throws -> [UInt8] {
            guard let member = members[path] else { throw damaged }
            let (source, check) = try member.open()
            let bytes = try source.contents(limit: 1 << 20, path)
            try check?.run()
            return bytes
        }
        let publicKey = try small("apex_pubkey")
        // The fields of system/apex/proto/apex_manifest.proto.
        let manifest = try small("apex_manifest.pb")
        var fields = Payload.Message(manifest)
        var name: String?
        var version: UInt64 = 0
        while let (field, value) = try fields.next() {
            switch (field, value) {
            case (1, .range(let range)): name = String(decoding: manifest[range], as: UTF8.self)
            case (2, .number(let number)): version = number
            case (12, .range(let range)):
                var compressed = Payload.Message(manifest, range)
                while let (field, value) = try compressed.next() {
                    if field == 1, case .range(let range) = value {
                        originalDigest = String(decoding: manifest[range], as: UTF8.self)
                    }
                }
            default: break
            }
        }
        guard let name, !name.isEmpty, !publicKey.isEmpty else { throw damaged }
        self.name = name
        self.version = version
        self.publicKey = publicKey
    }

    /// Whether this is the module that `compressed` stands for: `apexd` asks the
    /// same before it uses what it unpacked (apexd.cpp, ValidateDecompressedApex),
    /// and dm-verity the last one of each block it then reads.
    func isOriginal(of compressed: ApexFile, work: Work) throws -> Bool {
        guard unpacked == nil, name == compressed.name, version == compressed.version,
            publicKey == compressed.publicKey, let stated = compressed.originalDigest,
            let payload = try members["apex_payload.img"]?.open().source
        else { return false }
        let tree = try HashTree(payload)
        guard tree.publicKey == publicKey, hex(tree.root) == stated.lowercased() else { return false }
        return try tree.computed(work: work) == tree.root
    }
}

/// The dm-verity hash tree of an image with an AVB footer
/// (external/avb/libavb), whose root the signed descriptor holds.
private struct HashTree {
    var publicKey: [UInt8]
    var root: [UInt8]
    private var salt: [UInt8]
    private var image: ByteSource

    private static let block = 4096
    private static let what = "APEX: AVB"

    init(_ payload: ByteSource) throws {
        let footer = Fields(try payload.bytes(at: payload.size - 64, count: 64), Self.what)
        func number(_ fields: Fields, _ at: Int) throws -> Int64 {
            let value = try fields.big(at, 8)
            guard value <= UInt64(largestNumber) else { throw fields.damaged }
            return Int64(value)
        }
        guard try footer.text(0, 4) == "AVBf" else { throw footer.damaged }
        let block = Fields(
            try payload.slice(try number(footer, 20), try number(footer, 28), Self.what).contents(
                limit: 1 << 20, Self.what), Self.what)
        guard try block.text(0, 4) == "AVB0" else { throw block.damaged }
        let more = 256 + (try number(block, 12))
        publicKey = Array(
            try block.slice(Int(more + (try number(block, 64))), Int(try number(block, 72))))
        let descriptors = Fields(
            Array(try block.slice(Int(more + (try number(block, 96))), Int(try number(block, 104)))), Self.what)
        var found: (root: [UInt8], salt: [UInt8], size: Int64)?
        var at = 0
        while at < descriptors.bytes.count {
            let length = Int(try number(descriptors, at + 8))
            if try descriptors.big(at, 8) == 1 {
                let item = Fields(Array(try descriptors.slice(at + 16, length)), Self.what)
                let version = try item.big(0, 4)
                let sizes = (try item.big(28, 4), try item.big(32, 4))
                guard found == nil, version == 1, sizes == (4096, 4096), try item.text(56, 32) == "sha256" else {
                    throw FirmwareImportError.unsupported(Self.what)
                }
                let lengths = try [88, 92, 96].map { Int(try item.big($0, 4)) }
                let saltAt = 164 + lengths[0]
                found = (
                    Array(try item.slice(saltAt + lengths[1], lengths[2])), Array(try item.slice(saltAt, lengths[1])),
                    try number(item, 4)
                )
            }
            at += 16 + length
        }
        guard let found, found.root.count == 32, found.size > 0, found.size % Int64(Self.block) == 0 else {
            throw block.damaged
        }
        root = found.root
        salt = found.salt
        image = try payload.slice(0, found.size, Self.what)
    }

    /// The root for the image as it is.
    func computed(work: Work) throws -> [UInt8] {
        func digest(_ data: UnsafeRawBufferPointer) throws -> [UInt8] {
            let digest = try Digest.sha256()
            salt.withUnsafeBytes { digest.update($0) }
            digest.update(data)
            return digest.finish()
        }
        // Each level's unfinished block, and how many digests it had in all.
        var levels: [(block: [UInt8], count: Int)] = []
        func add(_ value: [UInt8], _ level: Int) throws {
            if level == levels.count { levels.append(([], 0)) }
            levels[level].block += value
            levels[level].count += 1
            if levels[level].block.count == Self.block { try close(level) }
        }
        func close(_ level: Int) throws {
            let missing = Self.block - levels[level].block.count
            let block = levels[level].block + [UInt8](repeating: 0, count: missing)
            levels[level].block = []
            try add(try block.withUnsafeBytes(digest), level + 1)
        }
        try readAll(image, count: image.size, work: work) { data in
            for start in stride(from: 0, to: data.count, by: Self.block) {
                try add(try digest(UnsafeRawBufferPointer(rebasing: data[start..<start + Self.block])), 0)
            }
        }
        var level = 0
        while levels[level].count > 1 {
            if !levels[level].block.isEmpty { try close(level) }
            level += 1
        }
        return levels[level].block
    }
}
