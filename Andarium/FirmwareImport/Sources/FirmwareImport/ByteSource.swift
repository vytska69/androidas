// SPDX-License-Identifier: GPL-2.0-or-later

import CFirmware
import Foundation

/// Bytes that can be read anywhere: a file, a part of one, or what a
/// compressed or sparse file stands for. Firmware is a stack of these, so
/// nothing is unpacked to disk before the finished image is written.
protocol ByteSource: AnyObject {
    var size: Int64 { get }
    /// Fills the whole buffer. The caller stays within `size`; see `load`.
    func fill(_ buffer: UnsafeMutableRawBufferPointer, at offset: Int64) throws
}

extension ByteSource {
    /// Fills the whole buffer or says the data ends too early.
    func load(_ buffer: UnsafeMutableRawBufferPointer, at offset: Int64) throws {
        guard offset >= 0, offset <= size, Int64(buffer.count) <= size - offset else {
            throw FirmwareImportError.damaged("a part ends too early")
        }
        if buffer.count > 0 { try fill(buffer, at: offset) }
    }

    func bytes(at offset: Int64, count: Int) throws -> [UInt8] {
        // Before the memory is allocated: the count can come from a file.
        guard count >= 0, offset >= 0, offset <= size, Int64(count) <= size - offset else {
            throw FirmwareImportError.damaged("a part ends too early")
        }
        var result = [UInt8](repeating: 0, count: count)
        try result.withUnsafeMutableBytes { try load($0, at: offset) }
        return result
    }

    /// Up to `count` bytes, fewer at the end.
    func prefix(at offset: Int64 = 0, _ count: Int) throws -> [UInt8] {
        guard offset < size else { return [] }
        return try bytes(at: offset, count: Int(min(Int64(count), size - offset)))
    }

    /// The whole of a small file.
    func contents(limit: Int, _ what: String) throws -> [UInt8] {
        guard size <= Int64(limit) else { throw FirmwareImportError.damaged(what) }
        return try bytes(at: 0, count: Int(size))
    }

    func slice(_ offset: Int64, _ count: Int64, _ what: String) throws -> ByteSource {
        guard offset >= 0, count >= 0, offset <= size, count <= size - offset else {
            throw FirmwareImportError.damaged(what)
        }
        return SliceSource(self, offset, count)
    }
}

final class FileSource: ByteSource {
    let size: Int64
    private let descriptor: Int32
    private let name: String

    init(_ url: URL) throws {
        name = url.lastPathComponent
        descriptor = open(url.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else {
            size = 0
            throw FirmwareImportError.unreadable(name)
        }
        var details = stat()
        guard fstat(descriptor, &details) == 0, details.st_mode & S_IFMT == S_IFREG else {
            close(descriptor)
            size = 0
            throw FirmwareImportError.unreadable(name)
        }
        size = Int64(details.st_size)
    }

    deinit {
        if descriptor >= 0 { close(descriptor) }
    }

    func fill(_ buffer: UnsafeMutableRawBufferPointer, at offset: Int64) throws {
        var done = 0
        while done < buffer.count {
            let count = pread(descriptor, buffer.baseAddress! + done, buffer.count - done, off_t(offset + Int64(done)))
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw FirmwareImportError.unreadable(name) }
            done += count
        }
    }
}

final class SliceSource: ByteSource {
    let size: Int64
    private let base: ByteSource
    private let start: Int64

    init(_ base: ByteSource, _ start: Int64, _ size: Int64) {
        // A slice of a slice reads the base itself.
        if let inner = base as? SliceSource {
            self.base = inner.base
            self.start = inner.start + start
        } else {
            self.base = base
            self.start = start
        }
        self.size = size
    }

    func fill(_ buffer: UnsafeMutableRawBufferPointer, at offset: Int64) throws {
        try base.load(buffer, at: start + offset)
    }
}

/// Runs of other sources and of repeated values at given places; what lies
/// between them is zero.
final class SegmentSource: ByteSource {
    struct Segment {
        var start: Int64
        var length: Int64
        /// The source's index, or -1 for the four bytes of `value`.
        var source: Int32
        var value: Int64
    }

    let size: Int64
    private let segments: [Segment]
    private let sources: [ByteSource]
    private var last = 0

    init(size: Int64, segments: [Segment], sources: [ByteSource], what: String) throws {
        let sorted = segments.filter { $0.length > 0 }.sorted { $0.start < $1.start }
        var end: Int64 = 0
        for segment in sorted {
            guard segment.start >= end, segment.length <= size, segment.start <= size - segment.length else {
                throw FirmwareImportError.damaged(what)
            }
            if segment.source >= 0 {
                let available = sources[Int(segment.source)].size
                guard segment.value >= 0, segment.length <= available, segment.value <= available - segment.length
                else {
                    throw FirmwareImportError.damaged(what)
                }
            }
            end = segment.start + segment.length
        }
        self.size = size
        self.segments = sorted
        self.sources = sources
    }

    /// The first segment that ends after `offset`.
    private func find(_ offset: Int64) -> Int {
        for index in [last, last + 1] where index < segments.count {
            let begin = index == 0 ? 0 : segments[index - 1].start + segments[index - 1].length
            if offset >= begin, offset < segments[index].start + segments[index].length { return index }
        }
        var low = 0
        var high = segments.count
        while low < high {
            let middle = (low + high) / 2
            if segments[middle].start + segments[middle].length <= offset { low = middle + 1 } else { high = middle }
        }
        return low
    }

    func fill(_ buffer: UnsafeMutableRawBufferPointer, at offset: Int64) throws {
        var index = find(offset)
        var done = 0
        while done < buffer.count {
            let position = offset + Int64(done)
            let left = buffer.count - done
            guard index < segments.count else {
                zero(buffer, done, left)
                break
            }
            let segment = segments[index]
            if position < segment.start {
                let count = Int(min(Int64(left), segment.start - position))
                zero(buffer, done, count)
                done += count
                continue
            }
            let inside = position - segment.start
            let count = Int(min(Int64(left), segment.length - inside))
            let part = UnsafeMutableRawBufferPointer(rebasing: buffer[done..<done + count])
            if segment.source >= 0 {
                try sources[Int(segment.source)].load(part, at: segment.value + inside)
            } else {
                for place in 0..<count {
                    part[place] = UInt8(truncatingIfNeeded: segment.value >> (8 * ((inside + Int64(place)) & 3)))
                }
            }
            done += count
            last = index
            if inside + Int64(count) == segment.length { index += 1 }
        }
    }
}

func zero(_ buffer: UnsafeMutableRawBufferPointer, _ start: Int, _ count: Int) {
    if count > 0 { memset(buffer.baseAddress! + start, 0, count) }
}

/// What a compressed stream unpacks to. Reading forward goes on where it was;
/// reading back starts from the nearest kept state of the decompressor, or
/// from the beginning where the format has none.
final class StreamSource: ByteSource {
    private final class Decoder {
        let pointer: OpaquePointer
        init(_ pointer: OpaquePointer) { self.pointer = pointer }
        deinit { fw_stream_free(pointer) }
    }

    /// A place to start from: after `output` bytes, with the input at `input`.
    private struct Start {
        var output: Int64
        var input: Int64
        /// Nil begins with a new decoder, given `header` first.
        var decoder: Decoder?
    }

    private static let window = 1 << 20
    private static let inputSize = 1 << 18
    /// 64 GiB: no phone's firmware unpacks to more, a bomb does.
    private static let largest: Int64 = 64 << 30

    private(set) var size: Int64
    private let base: ByteSource
    private let format: fw_format
    private let what: String
    private let work: Work
    private var starts: [Start]
    /// The stream header an XZ block needs before it.
    private var header: [UInt8] = []
    private let interval: Int64 = 32 << 20

    private var decoder: Decoder?
    private var input = [UInt8](repeating: 0, count: StreamSource.inputSize)
    private var inputAt = 0
    private var inputEnd = 0
    private var inputNext: Int64 = 0
    /// Decoding began at a later XZ block, whose stream index does not match.
    private var isPartial = false
    private var ended = false

    private var output = [UInt8](repeating: 0, count: StreamSource.window)
    private var outputStart: Int64 = 0
    private var outputCount = 0

    private let crc: UInt32?
    private var crcValue: UInt32 = 0
    private var crcDone: Int64 = 0

    /// `size` nil reads the whole stream once to learn it. `crc` is the
    /// checksum an archive records for the unpacked bytes.
    init(_ base: ByteSource, _ format: fw_format, size: Int64?, crc: UInt32? = nil, what: String, work: Work) throws {
        self.base = base
        self.format = format
        self.crc = crc
        self.what = what
        self.work = work
        self.size = size ?? Self.largest
        starts = [Start(output: 0, input: 0, decoder: nil)]
        if let size {
            guard size >= 0, size <= Self.largest else { throw FirmwareImportError.damaged(what) }
        } else if format == fw_format_xz, let index = try XzIndex(base) {
            self.size = index.size
            header = index.header
            starts += index.blocks.dropFirst().map { Start(output: $0.output, input: $0.input, decoder: nil) }
        } else {
            try begin(starts[0])
            while !ended { try decodeWindow() }
            self.size = outputStart + Int64(outputCount)
        }
    }

    private func begin(_ start: Start) throws {
        if let kept = start.decoder {
            guard let copy = fw_stream_copy(kept.pointer) else { throw FirmwareImportError.unreadable("memory") }
            decoder = Decoder(copy)
        } else {
            guard let new = fw_stream_new(format) else { throw FirmwareImportError.unreadable("memory") }
            decoder = Decoder(new)
        }
        inputAt = 0
        inputEnd = 0
        inputNext = start.input
        outputStart = start.output
        outputCount = 0
        ended = false
        isPartial = start.decoder == nil && start.output > 0
        if isPartial {
            input.replaceSubrange(0..<header.count, with: header)
            inputEnd = header.count
        }
    }

    private func decodeWindow() throws {
        guard let decoder else { return }
        outputStart += Int64(outputCount)
        outputCount = 0
        if outputStart >= starts.last!.output + interval, let copy = fw_stream_copy(decoder.pointer) {
            starts.append(
                Start(output: outputStart, input: inputNext - Int64(inputEnd - inputAt), decoder: Decoder(copy)))
        }
        while outputCount < Self.window, !ended {
            if inputAt == inputEnd, inputNext < base.size {
                let count = Int(min(Int64(Self.inputSize), base.size - inputNext))
                try input.withUnsafeMutableBytes {
                    try base.load(UnsafeMutableRawBufferPointer(rebasing: $0[0..<count]), at: inputNext)
                }
                inputAt = 0
                inputEnd = count
                inputNext += Int64(count)
                // Input can also go on for long without any output.
                try work.scanned(Double(inputNext) / Double(max(1, base.size)))
            }
            var consumed = 0
            var produced = 0
            var room = Self.window - outputCount
            if isPartial { room = Int(min(Int64(room), size - outputStart - Int64(outputCount))) }
            let result = input.withUnsafeBufferPointer { from in
                output.withUnsafeMutableBufferPointer { to in
                    fw_stream_run(
                        decoder.pointer, from.baseAddress! + inputAt, inputEnd - inputAt, &consumed,
                        to.baseAddress! + outputCount, room, &produced)
                }
            }
            inputAt += consumed
            outputCount += produced
            // The index that follows describes blocks this decoder has not seen.
            if isPartial, outputStart + Int64(outputCount) == size {
                ended = true
                break
            }
            let hasMore = inputAt < inputEnd || inputNext < base.size
            switch result {
            case 1:
                // A Zstandard file can hold more than one frame.
                ended = !(format == fw_format_zstd && hasMore)
            case 0:
                if consumed == 0, produced == 0, !hasMore { throw FirmwareImportError.damaged(what) }
            case -2: throw FirmwareImportError.unsupported("\(what): window")
            default: throw FirmwareImportError.damaged(what)
            }
        }
        let end = outputStart + Int64(outputCount)
        guard end <= size, !ended || size == Self.largest || end == size else {
            throw FirmwareImportError.damaged(what)
        }
        if crc != nil, crcDone >= outputStart, crcDone < end {
            let from = Int(crcDone - outputStart)
            crcValue = output.withUnsafeBytes { fw_crc32(crcValue, $0.baseAddress! + from, outputCount - from) }
            crcDone = end
        }
        if ended, let crc, crcDone == end, crcValue != crc { throw FirmwareImportError.damaged(what) }
        try work.scanned(Double(inputNext) / Double(max(1, base.size)))
    }

    /// Makes the window hold `offset`.
    private func seek(_ offset: Int64) throws {
        let position = outputStart + Int64(outputCount)
        if decoder != nil, offset >= outputStart, offset < position { return }
        // The last start at or before the offset.
        var low = 0
        var high = starts.count
        while low + 1 < high {
            let middle = (low + high) / 2
            if starts[middle].output <= offset { low = middle } else { high = middle }
        }
        if decoder == nil || offset < outputStart || starts[low].output > position {
            try begin(starts[low])
        }
        while offset >= outputStart + Int64(outputCount) {
            guard !ended else { throw FirmwareImportError.damaged(what) }
            if let deadline = work.deadline, Date() > deadline { throw Work.TooSlow() }
            try decodeWindow()
        }
    }

    func fill(_ buffer: UnsafeMutableRawBufferPointer, at offset: Int64) throws {
        var done = 0
        while done < buffer.count {
            let position = offset + Int64(done)
            try seek(position)
            let inside = Int(position - outputStart)
            let count = min(buffer.count - done, outputCount - inside)
            output.withUnsafeBytes { _ = memcpy(buffer.baseAddress! + done, $0.baseAddress! + inside, count) }
            done += count
        }
    }

    /// Unpacks what no one has read yet, for the archive's checksum.
    func verify() throws {
        if size == 0 {
            guard crc == nil || crc == 0 else { throw FirmwareImportError.damaged(what) }
            return
        }
        guard crc != nil, crcDone < size || !ended else { return }
        try seek(min(crcDone, size - 1))
        while !ended { try decodeWindow() }
    }
}

/// The blocks of an XZ file, from the index at its end.
private struct XzIndex {
    struct Block {
        var output: Int64
        var input: Int64
    }

    var size: Int64 = 0
    var header: [UInt8]
    var blocks: [Block] = []

    /// Nil for a file this cannot tell: several streams, padding, damage. It
    /// is then read from the beginning.
    init?(_ base: ByteSource) throws {
        guard base.size >= 32 else { return nil }
        header = try base.bytes(at: 0, count: 12)
        let footer = try base.bytes(at: base.size - 12, count: 12)
        guard footer[10] == 0x59, footer[11] == 0x5a else { return nil }
        let count = (Int64(try Fields(footer, "xz").u32(4)) + 1) * 4
        guard count <= 64 << 20, count <= base.size - 24 else { return nil }
        let index = try base.bytes(at: base.size - 12 - count, count: Int(count))
        var at = 1
        func number() -> Int64? {
            var value: Int64 = 0
            for shift in stride(from: 0, to: 63, by: 7) {
                guard at < index.count else { return nil }
                let byte = index[at]
                at += 1
                value |= Int64(byte & 0x7f) << Int64(shift)
                if byte & 0x80 == 0 { return value <= largestNumber ? value : nil }
            }
            return nil
        }
        guard index[0] == 0, let records = number(), records > 0, records <= count / 2 else { return nil }
        var input: Int64 = 12
        for _ in 0..<records {
            guard let packed = number(), let unpacked = number(), packed > 0 else { return nil }
            blocks.append(Block(output: size, input: input))
            size += unpacked
            input += roundUp(packed, to: 4)
            guard size <= largestNumber, input <= base.size else { return nil }
        }
        guard input == base.size - 12 - count else { return nil }
    }
}

/// An LZ4 frame. Its blocks are listed without unpacking them, so a large
/// image inside can be read anywhere.
final class Lz4Source: ByteSource {
    private struct Block {
        var input: Int64
        var count: Int32
        var isPacked: Bool
    }

    private static let history = 1 << 16
    let size: Int64
    private let base: ByteSource
    private let what: String
    private let work: Work
    private let blockSize: Int
    private let isIndependent: Bool
    private let hasChecksums: Bool
    private var blocks: [Block] = []
    /// The history before some blocks, where blocks need it.
    private var kept: [Int: [UInt8]] = [:]

    /// 64 KiB of history, then the unpacked block `current`.
    private var output: [UInt8]
    private var outputCount = 0
    private var current = -1

    init(_ base: ByteSource, what: String, work: Work) throws {
        self.base = base
        self.what = what
        self.work = work
        let header = Fields(try base.prefix(19), what)
        let flags = try header.u8(4)
        guard flags >> 6 == 1, flags & 2 == 0 else { throw FirmwareImportError.damaged(what) }
        guard flags & 1 == 0 else { throw FirmwareImportError.unsupported("LZ4 dictionary") }
        isIndependent = flags & 0x20 != 0
        hasChecksums = flags & 0x10 != 0
        let code = try header.u8(5) >> 4 & 7
        guard code >= 4 else { throw FirmwareImportError.damaged(what) }
        blockSize = 1 << (2 * code + 8)
        let headerSize = flags & 8 != 0 ? 14 : 6
        let checked = Array(try header.slice(4, headerSize - 4))
        guard try header.u8(headerSize) == Int(fw_xxh32(checked, checked.count) >> 8 & 0xff) else {
            throw FirmwareImportError.damaged(what)
        }
        var at = Int64(headerSize + 1)
        while true {
            if blocks.count % 256 == 0 { try work.scanned(Double(at) / Double(base.size)) }
            let word = try Fields(try base.bytes(at: at, count: 4), what).u32(0)
            at += 4
            if word == 0 { break }
            let count = word & 0x7fff_ffff
            guard count > 0, count <= blockSize, Int64(count) <= base.size - at else {
                throw FirmwareImportError.damaged(what)
            }
            blocks.append(Block(input: at, count: Int32(count), isPacked: word >> 31 == 0))
            at += Int64(count) + (hasChecksums ? 4 : 0)
        }
        output = [UInt8](repeating: 0, count: Self.history + blockSize)
        // Every block but the last is full; `unpack` holds the file to it.
        if flags & 8 != 0 {
            size = try header.u64(6)
            let most = Int64(blocks.count) * Int64(blockSize)
            guard size <= most, size > most - Int64(blockSize) || blocks.isEmpty else {
                throw FirmwareImportError.unsupported("LZ4 with short blocks")
            }
        } else if let last = blocks.last, isIndependent {
            var scratch = [UInt8](repeating: 0, count: blockSize)
            let tail = try Self.unpack(
                last, base, into: &scratch, at: 0, limit: blockSize, history: 0, hasChecksums, what)
            size = Int64(blocks.count - 1) * Int64(blockSize) + Int64(tail)
        } else if !blocks.isEmpty {
            throw FirmwareImportError.unsupported("LZ4 without a size")
        } else {
            size = 0
        }
    }

    private static func unpack(
        _ block: Block, _ base: ByteSource, into output: inout [UInt8], at place: Int, limit: Int, history: Int,
        _ hasChecksums: Bool, _ what: String
    ) throws -> Int {
        let count = Int(block.count)
        let data = try base.bytes(at: block.input, count: count + (hasChecksums ? 4 : 0))
        if hasChecksums, try Fields(data, what).u32(count) != Int(fw_xxh32(data, count)) {
            throw FirmwareImportError.damaged(what)
        }
        guard block.isPacked else {
            guard count <= limit else { throw FirmwareImportError.damaged(what) }
            output.replaceSubrange(place..<place + count, with: data[0..<count])
            return count
        }
        let result = output.withUnsafeMutableBufferPointer {
            fw_lz4_block(data, count, $0.baseAddress! + place, limit, history, 0)
        }
        guard result >= 0 else { throw FirmwareImportError.damaged(what) }
        return result
    }

    private func select(_ index: Int) throws {
        guard index != current else { return }
        var next = index
        if !isIndependent, index != current + 1 || current < 0 {
            next = kept.keys.filter { $0 <= index }.max() ?? 0
            if current >= 0, current < index, current + 1 > next {
                next = current + 1
            } else {
                output.replaceSubrange(0..<Self.history, with: kept[next] ?? [UInt8](repeating: 0, count: Self.history))
                current = -1
            }
        }
        while next <= index {
            if next % 8 == 0 { try work.check() }
            if !isIndependent, current >= 0 {
                // Every block but the last is at least 64 KiB, the history's size.
                output.withUnsafeMutableBytes {
                    _ = memmove($0.baseAddress!, $0.baseAddress! + outputCount, Self.history)
                }
            }
            if !isIndependent, next > 0, next % max(64, blocks.count / 128) == 0, kept[next] == nil {
                kept[next] = Array(output[0..<Self.history])
            }
            current = -1
            outputCount = try Self.unpack(
                blocks[next], base, into: &output, at: Self.history, limit: blockSize,
                history: isIndependent ? 0 : Int(min(Int64(Self.history), Int64(next) * Int64(blockSize))),
                hasChecksums, what)
            let expected = min(Int64(blockSize), size - Int64(next) * Int64(blockSize))
            guard Int64(outputCount) == expected else { throw FirmwareImportError.damaged(what) }
            current = next
            next += 1
        }
    }

    func fill(_ buffer: UnsafeMutableRawBufferPointer, at offset: Int64) throws {
        var done = 0
        while done < buffer.count {
            let position = offset + Int64(done)
            try select(Int(position / Int64(blockSize)))
            let inside = Int(position % Int64(blockSize))
            let count = min(buffer.count - done, outputCount - inside)
            output.withUnsafeBytes {
                _ = memcpy(buffer.baseAddress! + done, $0.baseAddress! + Self.history + inside, count)
            }
            done += count
        }
    }
}
