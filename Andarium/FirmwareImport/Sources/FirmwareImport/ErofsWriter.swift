// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// An EROFS image of folders with files in them, nothing compressed and every
/// file in whole blocks, as `Andarium/scripts/small_erofs.py` makes them. What
/// describes the files is behind their contents, so these can be written while
/// their number and sizes are not settled yet: the first block is for the
/// superblock, then come the files, then `metadata`.
enum ErofsWriter {
    struct File {
        var name: String
        var attributes: FileAttributes
        var size: Int64
        /// Where it is in the image: the start of a block.
        var place: Int64
    }

    struct Folder {
        var name: String
        var attributes: FileAttributes
        var files: [File]
    }

    static let block: Int64 = 4096
    private static let slot = 32
    private static let superblock = 1024

    private static func little(_ value: Int64, _ count: Int) -> [UInt8] {
        (0..<count).map { UInt8(truncatingIfNeeded: value >> Int64(8 * $0)) }
    }

    private static func pad(_ bytes: inout [UInt8], to alignment: Int) {
        let over = bytes.count % alignment
        if over > 0 { bytes += [UInt8](repeating: 0, count: alignment - over) }
    }

    /// The attribute "security.selinux" behind an inode.
    private static func attributes(_ label: [UInt8]?) -> [UInt8] {
        guard let label else { return [] }
        let name = Array("selinux".utf8)
        var entry = [UInt8](repeating: 0, count: 12) + [UInt8(name.count), 6] + little(Int64(label.count), 2)
        entry += name + label
        pad(&entry, to: 4)
        return entry
    }

    /// The blocks of a folder: its names in the order of their bytes.
    private static func listing(_ entries: [(name: String, number: Int64, kind: UInt8)]) -> [UInt8] {
        let sorted = entries.map { (name: Array($0.name.utf8), number: $0.number, kind: $0.kind) }.sorted {
            $0.name.lexicographicallyPrecedes($1.name)
        }
        var result: [UInt8] = []
        var rest = sorted[...]
        while !rest.isEmpty {
            var used = 0
            let part = rest.prefix {
                used += 12 + $0.name.count
                return used <= Int(block)
            }
            pad(&result, to: Int(block))
            var names: [UInt8] = []
            for entry in part {
                result += little(entry.number, 8) + little(Int64(part.count * 12 + names.count), 2) + [entry.kind, 0]
                names += entry.name
            }
            result += names
            rest = rest.dropFirst(part.count)
        }
        return result
    }

    /// The blocks that go to `place`, behind all files, and the image's first one.
    static func metadata(
        _ folders: [Folder], root: FileAttributes, at place: Int64
    ) -> (front: [UInt8], back: [UInt8]) {
        struct Node {
            var attributes: FileAttributes
            var isFolder: Bool
            var size: Int64 = 0
            var place: Int64 = 0
            var links = 1
            var number: Int64 = 0
        }
        // The root, then each folder with its files behind it. No inode has the
        // number 0, which programs take for a removed name.
        var nodes = [Node(attributes: root, isFolder: true, links: 2 + folders.count)]
        var own: [Int] = []
        for folder in folders {
            own.append(nodes.count)
            nodes.append(Node(attributes: folder.attributes, isFolder: true, links: 2))
            nodes += folder.files.map {
                Node(attributes: $0.attributes, isFolder: false, size: $0.size, place: $0.size > 0 ? $0.place : 0)
            }
        }
        var at = 2 * slot
        for index in nodes.indices {
            nodes[index].number = Int64(at / slot)
            at = Int(roundUp(Int64(at + 64 + attributes(nodes[index].attributes.label).count), to: Int64(slot)))
        }
        var blocks: [UInt8] = []
        let first = place + roundUp(Int64(at), to: block)
        func add(_ index: Int, parent: Int, _ entries: [(name: String, number: Int64, kind: UInt8)]) {
            let data = listing(
                [(".", nodes[index].number, 2), ("..", nodes[parent].number, 2)] + entries)
            nodes[index].size = Int64(data.count)
            nodes[index].place = first + Int64(blocks.count)
            blocks += data
            pad(&blocks, to: Int(block))
        }
        add(0, parent: 0, zip(folders, own).map { ($0.name, nodes[$1].number, 2) })
        for (folder, index) in zip(folders, own) {
            add(
                index, parent: 0,
                folder.files.enumerated().map { ($1.name, nodes[index + 1 + $0].number, 1) })
        }

        var back = [UInt8](repeating: 0, count: 2 * slot)
        for (index, node) in nodes.enumerated() {
            let more = attributes(node.attributes.label)
            // A long inode, flat and without a tail.
            back += little(1, 2) + little(more.isEmpty ? 0 : Int64((more.count - 12) / 4 + 1), 2)
            back += little(Int64((node.isFolder ? 0x4000 : 0x8000) | node.attributes.permissions & 0xfff), 2)
            back += little(0, 2) + little(node.size, 8) + little(node.place / block, 4) + little(Int64(index + 1), 4)
            back += little(Int64(node.attributes.user), 4) + little(Int64(node.attributes.group), 4)
            back += little(node.attributes.modified, 8) + little(0, 4) + little(Int64(node.links), 4)
            back += [UInt8](repeating: 0, count: 16) + more
            pad(&back, to: slot)
        }
        pad(&back, to: Int(block))
        back += blocks

        var front = [UInt8](repeating: 0, count: superblock)
        front += little(0xe0f5_e1e2, 4) + little(0, 4)
        // The inodes have times.
        front += little(2, 4) + [12, 0] + little(nodes[0].number, 2) + little(Int64(nodes.count), 8)
        front += little(root.modified, 8) + little(0, 4) + little((place + Int64(back.count)) / block, 4)
        front += little(place / block, 4)
        pad(&front, to: Int(block))
        return (front, back)
    }

    /// The size of an image with these folders, whatever the files' places.
    static func size(_ folders: [Folder], root: FileAttributes) -> Int64 {
        let files = folders.reduce(0) { $1.files.reduce($0) { $0 + roundUp($1.size, to: block) } }
        return block + files + Int64(metadata(folders, root: root, at: block).back.count)
    }
}
