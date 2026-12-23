// SPDX-License-Identifier: GPL-2.0-or-later

import CFirmware
import Dispatch
import Foundation

/// `payload.bin` of an update package. The field numbers are those of
/// update_metadata.proto in system/update_engine.
struct Payload {
    struct Partition {
        var source: ByteSource
        var sha256: [UInt8]?
    }

    static let magic = Array("CrAU".utf8)

    /// The protobuf wire format: fields in order, whatever their meaning.
    private struct Message {
        enum Value {
            case number(UInt64)
            case range(Range<Int>)
        }

        let bytes: [UInt8]
        var at: Int
        let end: Int
        static let damaged = FirmwareImportError.damaged("payload.bin")

        init(_ bytes: [UInt8], _ range: Range<Int>? = nil) {
            self.bytes = bytes
            at = range?.lowerBound ?? 0
            end = range?.upperBound ?? bytes.count
        }

        private mutating func varint() throws -> UInt64 {
            var value: UInt64 = 0
            for shift in stride(from: 0, to: 70, by: 7) {
                guard at < end else { throw Self.damaged }
                let byte = bytes[at]
                at += 1
                value |= UInt64(byte & 0x7f) << UInt64(shift)
                if byte & 0x80 == 0 { return value }
            }
            throw Self.damaged
        }

        mutating func next() throws -> (field: Int, value: Value)? {
            guard at < end else { return nil }
            let key = try varint()
            guard key >> 3 <= 1 << 29 else { throw Self.damaged }
            let field = Int(key >> 3)
            switch key & 7 {
            case 0: return (field, .number(try varint()))
            case 1, 5:
                let count = key & 7 == 1 ? 8 : 4
                guard count <= end - at else { throw Self.damaged }
                defer { at += count }
                return (field, .range(at..<at + count))
            case 2:
                let count = try varint()
                guard count <= UInt64(end - at) else { throw Self.damaged }
                defer { at += Int(count) }
                return (field, .range(at..<at + Int(count)))
            default: throw Self.damaged
            }
        }
    }

    private static func size(_ value: UInt64) throws -> Int64 {
        guard value <= UInt64(largestNumber) else { throw Message.damaged }
        return Int64(value)
    }

    /// The partitions `isWanted` asks for.
    static func partitions(_ source: ByteSource, work: Work, isWanted: (String) -> Bool) throws -> [String: Partition] {
        let header = Fields(try source.bytes(at: 0, count: 24), "payload.bin")
        guard Array(header.bytes[0..<4]) == magic else { throw header.damaged }
        guard try header.big(4, 8) == 2 else { throw FirmwareImportError.unsupported("payload version") }
        let manifestSize = try size(try header.big(12, 8))
        let signatureSize = Int64(try header.big(20, 4))
        guard manifestSize <= 48 << 20, manifestSize <= source.size - 24 else { throw header.damaged }
        let dataStart = 24 + manifestSize + signatureSize
        let bytes = try source.bytes(at: 24, count: Int(manifestSize))
        let data = try source.slice(dataStart, source.size - dataStart, "payload.bin")

        var block: Int64 = 4096
        var updates: [Range<Int>] = []
        var manifest = Message(bytes)
        while let (field, value) = try manifest.next() {
            switch (field, value) {
            case (3, .number(let number)): block = try size(number)
            case (12, .number(let number)): if number != 0 { throw FirmwareImportError.incremental }
            case (13, .range(let range)): updates.append(range)
            default: break
            }
        }
        guard block >= 512, block <= 1 << 20, block % 512 == 0, updates.count <= 512 else { throw header.damaged }
        var result: [String: Partition] = [:]
        for range in updates {
            try work.check()
            guard let (name, partition) = try partition(bytes, range, block, data, work, isWanted) else { continue }
            guard result[name] == nil else { throw header.damaged }
            result[name] = partition
        }
        return result
    }

    private static func partition(
        _ bytes: [UInt8], _ range: Range<Int>, _ block: Int64, _ data: ByteSource, _ work: Work,
        _ isWanted: (String) -> Bool
    ) throws -> (String, Partition)? {
        var name = ""
        var info: Range<Int>?
        var operations: [Range<Int>] = []
        var isIncremental = false
        var hasTree = false
        var update = Message(bytes, range)
        while let (field, value) = try update.next() {
            guard case .range(let part) = value else { continue }
            switch field {
            case 1: name = String(decoding: bytes[part], as: UTF8.self)
            // Information about the old partition: this changes one.
            case 6: isIncremental = !part.isEmpty
            case 7: info = part
            case 8: operations.append(part)
            case 11, 15: hasTree = hasTree || !part.isEmpty
            default: break
            }
        }
        guard isWanted(name) else { return nil }
        guard !isIncremental else { throw FirmwareImportError.incremental }
        guard let info else { throw FirmwareImportError.damaged(name) }
        var total: Int64 = 0
        var sha256: [UInt8]?
        var fields = Message(bytes, info)
        while let (field, value) = try fields.next() {
            switch (field, value) {
            case (1, .number(let number)): total = try size(number)
            case (2, .range(let range)): sha256 = Array(bytes[range])
            default: break
            }
        }
        guard sha256 == nil || sha256?.count == 32 else { throw FirmwareImportError.damaged(name) }
        let source = try PayloadSource(
            name: name, size: total, block: block, data: data,
            operations: try operations.map { try operation(bytes, $0, block) }, work: work)
        if !source.isComplete {
            guard !hasTree else { throw FirmwareImportError.unsupported("\(name): hash tree made on the device") }
            guard sha256 != nil else { throw FirmwareImportError.damaged(name) }
        }
        return (name, Partition(source: source, sha256: sha256))
    }

    fileprivate struct Operation {
        var type = 0
        var offset: Int64 = 0
        var length: Int64 = 0
        var sha256: Range<Int>?
        var hash: [UInt8]?
        /// Byte ranges of the partition, in the order of the unpacked data.
        var targets: [(start: Int64, length: Int64)] = []
        var output: Int64 = 0
    }

    private static func operation(_ bytes: [UInt8], _ range: Range<Int>, _ block: Int64) throws -> Operation {
        var result = Operation()
        var message = Message(bytes, range)
        while let (field, value) = try message.next() {
            switch (field, value) {
            case (1, .number(let number)): result.type = Int(truncatingIfNeeded: number)
            case (2, .number(let number)): result.offset = try size(number)
            case (3, .number(let number)): result.length = try size(number)
            case (4, .range): throw FirmwareImportError.incremental
            case (6, .range(let part)):
                var extent = Message(bytes, part)
                var start: Int64 = 0
                var count: Int64 = 0
                while let (field, value) = try extent.next() {
                    if case .number(let number) = value {
                        if field == 1 { start = try size(number) }
                        if field == 2 { count = try size(number) }
                    }
                }
                let target = (
                    start: try product(start, block, "payload.bin"), length: try product(count, block, "payload.bin")
                )
                result.targets.append(target)
                result.output += target.length
                guard result.output <= largestNumber else { throw Message.damaged }
            case (8, .range(let part)): result.hash = Array(bytes[part])
            default: break
            }
        }
        return result
    }
}

/// One partition of a payload. Operations are unpacked when they are read, a
/// few at a time on several cores while the partition is copied.
private final class PayloadSource: ByteSource {
    private enum Method: Sendable {
        case plain, bzip2, xz, zstd
    }

    private struct Blob {
        var offset: Int64
        var length: Int
        var output: Int
        var hash: [UInt8]?
        var method: Method
    }

    private struct Segment {
        var start: Int64
        var length: Int64
        /// The blob, or -1 for zeros.
        var blob: Int
        var offset: Int
    }

    private static let largestBlob: Int64 = 64 << 20
    private static let batchBytes = 24 << 20
    private static let batch = min(4, max(1, ProcessInfo.processInfo.activeProcessorCount))

    let size: Int64
    /// Whether the operations write every byte.
    let isComplete: Bool
    private let name: String
    private let data: ByteSource
    private let work: Work
    private var blobs: [Blob] = []
    private var segments: [Segment] = []
    /// Unpacked blobs, the last used at the end.
    private var cache: [(blob: Int, bytes: [UInt8])] = []

    init(name: String, size: Int64, block: Int64, data: ByteSource, operations: [Payload.Operation], work: Work) throws
    {
        let damaged = FirmwareImportError.damaged(name)
        self.name = name
        self.size = size
        self.data = data
        self.work = work
        for operation in operations {
            let method: Method?
            switch operation.type {
            case 0: method = .plain
            case 1: method = .bzip2
            case 6, 7: method = nil
            case 8: method = .xz
            case 14: method = .zstd
            case 2...5, 9...13: throw FirmwareImportError.incremental
            default: throw FirmwareImportError.unsupported("payload operation \(operation.type)")
            }
            var blob = -1
            if let method {
                guard operation.length <= Self.largestBlob, operation.output <= Self.largestBlob else {
                    throw FirmwareImportError.unsupported("payload operation size")
                }
                guard operation.hash?.count ?? 32 == 32, operation.length <= data.size,
                    operation.offset <= data.size - operation.length
                else {
                    throw damaged
                }
                blob = blobs.count
                blobs.append(
                    Blob(
                        offset: operation.offset, length: Int(operation.length), output: Int(operation.output),
                        hash: operation.hash,
                        method: method))
            }
            var offset = 0
            for target in operation.targets where target.length > 0 {
                segments.append(Segment(start: target.start, length: target.length, blob: blob, offset: offset))
                if blob >= 0 { offset += Int(target.length) }
            }
        }
        segments.sort { $0.start < $1.start }
        var end: Int64 = 0
        var complete = true
        for segment in segments {
            guard segment.start >= end else { throw damaged }
            if segment.start > end { complete = false }
            end = segment.start + segment.length
        }
        guard end <= roundUp(size, to: block) else { throw damaged }
        isComplete = complete && end >= size
    }

    private func unpacked(_ wanted: Int, segment: Int, isCopy: Bool) throws -> [UInt8] {
        if let index = cache.lastIndex(where: { $0.blob == wanted }) {
            let hit = cache.remove(at: index)
            cache.append(hit)
            return hit.bytes
        }
        var batch = [wanted]
        var total = blobs[wanted].length + blobs[wanted].output
        if isCopy {
            for next in segments[(segment + 1)...].prefix(4 * Self.batch) where batch.count < Self.batch {
                guard next.blob >= 0, !batch.contains(next.blob), !cache.contains(where: { $0.blob == next.blob })
                else { continue }
                total += blobs[next.blob].length + blobs[next.blob].output
                if total > Self.batchBytes { break }
                batch.append(next.blob)
            }
        }
        try work.check()
        // What was read before goes first, so the two never add up.
        while cache.count + batch.count > 2 * Self.batch
            || cache.reduce(total, { $0 + $1.bytes.count }) > 2 * Self.batchBytes
        {
            if cache.isEmpty { break }
            cache.removeFirst()
        }
        let jobs = try batch.map { index in
            Job(blob: blobs[index], input: try data.bytes(at: blobs[index].offset, count: blobs[index].length))
        }
        if jobs.count == 1 {
            jobs[0].run()
        } else {
            DispatchQueue.concurrentPerform(iterations: jobs.count) { jobs[$0].run() }
        }
        for (index, job) in zip(batch, jobs).reversed() {
            guard let output = job.output else { throw FirmwareImportError.damaged(name) }
            cache.append((index, output))
        }
        return cache[cache.count - 1].bytes
    }

    /// One blob to unpack. Each is touched by one thread at a time.
    private final class Job: @unchecked Sendable {
        let blob: Blob
        var input: [UInt8]
        var output: [UInt8]?

        init(blob: Blob, input: [UInt8]) {
            self.blob = blob
            self.input = input
        }

        func run() {
            if let hash = blob.hash, (try? Digest.sha256(input)) != hash { return }
            let count = blob.output
            if blob.method == .plain {
                guard input.count <= count else { return }
                output = input.count == count ? input : input + [UInt8](repeating: 0, count: count - input.count)
                input = []
                return
            }
            // A blob may be shorter than its blocks; the rest stays zero.
            var result = [UInt8](repeating: 0, count: count)
            let produced: Int
            switch blob.method {
            case .bzip2: produced = fw_bzip2_block(input, input.count, &result, count)
            case .xz: produced = fw_xz_block(input, input.count, &result, count)
            default: produced = fw_zstd_block(input, input.count, &result, count, 0)
            }
            input = []
            if produced >= 0 { output = result }
        }
    }

    func fill(_ buffer: UnsafeMutableRawBufferPointer, at offset: Int64) throws {
        var low = 0
        var high = segments.count
        while low < high {
            let middle = (low + high) / 2
            if segments[middle].start + segments[middle].length <= offset { low = middle + 1 } else { high = middle }
        }
        var done = 0
        while done < buffer.count {
            let position = offset + Int64(done)
            let left = buffer.count - done
            guard low < segments.count else {
                zero(buffer, done, left)
                break
            }
            let segment = segments[low]
            if position < segment.start {
                let count = Int(min(Int64(left), segment.start - position))
                zero(buffer, done, count)
                done += count
                continue
            }
            let inside = position - segment.start
            let count = Int(min(Int64(left), segment.length - inside))
            if segment.blob < 0 {
                zero(buffer, done, count)
            } else {
                let bytes = try unpacked(segment.blob, segment: low, isCopy: buffer.count >= 1 << 18)
                bytes.withUnsafeBytes {
                    _ = memcpy(buffer.baseAddress! + done, $0.baseAddress! + segment.offset + Int(inside), count)
                }
            }
            done += count
            low += 1
        }
    }
}
