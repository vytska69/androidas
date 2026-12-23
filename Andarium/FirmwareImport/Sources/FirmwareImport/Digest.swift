// SPDX-License-Identifier: GPL-2.0-or-later

import CFirmware

struct Digest {
    private final class Handle {
        var pointer: OpaquePointer?
        init(_ pointer: OpaquePointer?) { self.pointer = pointer }
        deinit { if let pointer { fw_digest_free(pointer) } }
    }

    private let handle: Handle
    private let size: Int

    private init(_ pointer: OpaquePointer?, size: Int) throws {
        guard pointer != nil else { throw FirmwareImportError.unreadable("memory") }
        handle = Handle(pointer)
        self.size = size
    }

    static func sha256() throws -> Digest { try Digest(fw_sha256_new(), size: 32) }
    static func md5() throws -> Digest { try Digest(fw_md5_new(), size: 16) }

    func update(_ data: UnsafeRawBufferPointer) {
        guard let pointer = handle.pointer, data.count > 0 else { return }
        fw_digest_update(pointer, data.baseAddress, data.count)
    }

    /// The digest; the value cannot be used afterwards.
    func finish() -> [UInt8] {
        var result = [UInt8](repeating: 0, count: size)
        if let pointer = handle.pointer { fw_digest_finish(pointer, &result) }
        handle.pointer = nil
        return result
    }

    static func sha256(_ bytes: [UInt8]) throws -> [UInt8] {
        let digest = try sha256()
        bytes.withUnsafeBytes { digest.update($0) }
        return digest.finish()
    }
}

func hex(_ bytes: some Sequence<UInt8>) -> String {
    let digits = Array("0123456789abcdef".utf8)
    var text: [UInt8] = []
    for byte in bytes {
        text.append(digits[Int(byte >> 4)])
        text.append(digits[Int(byte & 15)])
    }
    return String(decoding: text, as: UTF8.self)
}
