# SPDX-License-Identifier: GPL-2.0-or-later
"""Read and write small EROFS images without mkfs.erofs or root.

The reader returns every inode with its owner, mode, times and extended
attributes (the SELinux label among them), so an image made again from it keeps
them on macOS too. The data of a compressed file is not decoded. A node read
with `take` holds its stored blocks and their index instead, and the writer
copies both as they are, so no decompressor is needed; any other compressed
file the writer refuses. It stores everything else uncompressed, on 4 KiB
blocks, which suits a partition of a few hundred KiB.
"""

from __future__ import annotations

__import__("sys").dont_write_bytecode = True

import hashlib
import stat
import struct
from dataclasses import dataclass, field, replace

BLOCK = 4096
MAGIC = 0xE0F5E1E2
SUPERBLOCK_OFFSET = 1024
SUPERBLOCK_SIZE = 128
SLOT = 32
COMPACT_INODE = 32
EXTENDED_INODE = 64
DIRENT = 12
FLAT_PLAIN = 0
FLAT_INLINE = 2
COMPRESSED_COMPACT = 3
# What a compressed file's own header may say: the index has packs of 16
# clusters, and an extent may take more than one block. A tail kept in the
# index or in another file is not among them.
COMPACT_16 = 0x1
BIG_EXTENTS = 0x6
INCOMPAT_ZERO_PADDING = 0x1
INCOMPAT_CONFIGURATIONS = 0x2
MAP_HEADER = 8
COMPAT_MTIME = 0x2
XATTR_HEADER = 12
# The name prefixes an extended attribute is stored without.
XATTR_PREFIXES = {
    1: "user.",
    2: "system.posix_acl_access",
    3: "system.posix_acl_default",
    4: "trusted.",
    6: "security.",
}
FILE_TYPES = {
    stat.S_IFREG: 1,
    stat.S_IFDIR: 2,
    stat.S_IFLNK: 7,
}


class ErofsError(Exception):
    pass


@dataclass(frozen=True)
class Stored:
    """A compressed file as the image holds it: the header and the compact index
    that follow the inode, and the blocks both point to."""

    size: int
    index: bytes
    # Where each pack of the index has its block address, and the block that is
    # the file's first in the image it came from.
    addresses: tuple[int, ...]
    first: int
    # The index's place modulo the size of its largest pack decides its shape.
    phase: int
    blocks: bytes
    # What a kernel has to know of the image's algorithms.
    incompatible: int
    algorithms: int
    configurations: bytes


@dataclass(frozen=True)
class Node:
    mode: int
    uid: int = 0
    gid: int = 0
    mtime: int = 0
    xattrs: dict[str, bytes] = field(default_factory=dict)
    # A file's bytes or a link's target; None for a directory and for a file
    # stored compressed.
    data: bytes | None = None
    stored: Stored | None = None

    @property
    def kind(self) -> int:
        return stat.S_IFMT(self.mode)


class _Reader:
    def __init__(self, image: bytes) -> None:
        self.image = image
        block = image[SUPERBLOCK_OFFSET : SUPERBLOCK_OFFSET + SUPERBLOCK_SIZE]
        if len(block) != SUPERBLOCK_SIZE or struct.unpack_from("<I", block)[0] != MAGIC:
            raise ErofsError("not an EROFS image")
        if block[12] != 12:
            raise ErofsError("the EROFS image is not on 4 KiB blocks")
        self.root = struct.unpack_from("<H", block, 14)[0]
        self.build_time = struct.unpack_from("<Q", block, 24)[0]
        self.meta, self.xattr = struct.unpack_from("<II", block, 40)
        self.incompatible, self.algorithms = struct.unpack_from("<IH", block, 80)
        self.configurations_at = SUPERBLOCK_OFFSET + SUPERBLOCK_SIZE + block[13] * 16

    def take(self, offset: int, size: int) -> bytes:
        data = self.image[offset : offset + size]
        if len(data) != size:
            raise ErofsError("the EROFS image is cut short")
        return data

    def attribute(self, offset: int) -> tuple[str, bytes, int]:
        """An attribute entry: its full name, its value and the entry's size."""
        length, index, value_size = struct.unpack("<BBH", self.take(offset, 4))
        prefix = XATTR_PREFIXES.get(index)
        if prefix is None:
            raise ErofsError(f"unknown extended attribute prefix {index}")
        name = self.take(offset + 4, length).decode("ascii")
        value = self.take(offset + 4 + length, value_size)
        return prefix + name, value, (4 + length + value_size + 3) & ~3

    def configurations(self) -> bytes:
        """The settings of each algorithm the image uses, one behind the other."""
        start = cursor = self.configurations_at
        if self.incompatible & INCOMPAT_CONFIGURATIONS:
            for _ in range(self.algorithms.bit_count()):
                cursor += 2 + struct.unpack("<H", self.take(cursor, 2))[0]
        return self.take(start, cursor - start)

    def stored(self, end: int, size: int, blocks: int) -> Stored:
        """The compressed file whose inode and attributes end at `end`."""
        if self.incompatible & ~(INCOMPAT_ZERO_PADDING | INCOMPAT_CONFIGURATIONS):
            raise ErofsError("the EROFS image is compressed in an unknown way")
        start = (end + 7) & ~7
        tail, advice, _, bits = struct.unpack("<IHBB", self.take(start, MAP_HEADER))
        if tail or advice & ~(COMPACT_16 | BIG_EXTENTS) or bits or not size or not blocks:
            raise ErofsError("a compressed file of the EROFS image has an unknown layout")
        clusters = (size + BLOCK - 1) // BLOCK
        cursor = start + MAP_HEADER
        initial = min(clusters, (32 - cursor % 32) // 4 % 8)
        packed = (clusters - initial) // 16 if advice & COMPACT_16 else 0
        rest = clusters - initial - packed * 16
        addresses = []
        at = MAP_HEADER
        for count, length in ((-(-initial // 2), 8), (packed, 32), (-(-rest // 2), 8)):
            for _ in range(count):
                at += length
                addresses.append(at - 4)
        index = self.take(start, at)
        # Without big extents a pack names the block before its first one.
        ahead = 0 if advice & BIG_EXTENTS else 1
        values = [struct.unpack_from("<I", index, place)[0] + ahead for place in addresses]
        first = values[0]
        if any(not first <= value <= first + blocks for value in values):
            raise ErofsError("the blocks of a compressed file are not in one piece")
        return Stored(
            size,
            index,
            tuple(addresses),
            first,
            start % 32,
            self.take(first * BLOCK, blocks * BLOCK),
            self.incompatible,
            self.algorithms,
            self.configurations(),
        )

    def node(self, nid: int, compressed: bool = False) -> tuple[Node, bytes | None]:
        """The node, and a directory's own data."""
        start = self.meta * BLOCK + nid * SLOT
        form, count, mode = struct.unpack("<HHH", self.take(start, 6))
        if form & 1:
            size = struct.unpack("<Q", self.take(start + 8, 8))[0]
            first, _, uid, gid, mtime = struct.unpack("<IIIIQ", self.take(start + 16, 24))
            end = start + EXTENDED_INODE
        else:
            size = struct.unpack("<I", self.take(start + 8, 4))[0]
            first, _, uid, gid = struct.unpack("<IIHH", self.take(start + 16, 12))
            mtime = self.build_time
            end = start + COMPACT_INODE
        xattrs = {}
        if count:
            limit = end + XATTR_HEADER + (count - 1) * 4
            shared = self.take(end + 4, 1)[0]
            cursor = end + XATTR_HEADER
            for _ in range(shared):
                number = struct.unpack("<I", self.take(cursor, 4))[0]
                name, value, _ = self.attribute(self.xattr * BLOCK + number * 4)
                xattrs[name] = value
                cursor += 4
            while cursor < limit:
                name, value, taken = self.attribute(cursor)
                xattrs[name] = value
                cursor += taken
            end = limit
        layout = form >> 1 & 7
        data = None
        if layout == FLAT_PLAIN:
            data = self.take(first * BLOCK, size)
        elif layout == FLAT_INLINE:
            whole = size // BLOCK * BLOCK
            data = (self.take(first * BLOCK, whole) if whole else b"") + self.take(
                end, size - whole
            )
        node = Node(mode, uid, gid, mtime, xattrs)
        if node.kind == stat.S_IFDIR:
            if data is None:
                raise ErofsError("a directory of the EROFS image is not flat")
            return node, data
        if compressed and layout == COMPRESSED_COMPACT:
            return replace(node, stored=self.stored(end, size, first)), None
        return replace(node, data=data), None

    def names(self, listing: bytes) -> dict[str, int]:
        """The node ids in a directory by name, without itself and its parent."""
        found = {}
        for base in range(0, len(listing), BLOCK):
            block = listing[base : base + BLOCK]
            first = struct.unpack_from("<H", block, 8)[0]
            offsets = [
                struct.unpack_from("<QH", block, position) for position in range(0, first, DIRENT)
            ]
            for index, (child, offset) in enumerate(offsets):
                stop = offsets[index + 1][1] if index + 1 < len(offsets) else len(block)
                name = block[offset:stop].split(b"\0", 1)[0].decode("utf-8")
                if name not in (".", ".."):
                    found[name] = child
        return found

    def walk(self, nid: int, path: str, nodes: dict[str, Node], above: tuple[int, ...]) -> None:
        if nid in above:
            raise ErofsError("the EROFS image has a directory loop")
        node, listing = self.node(nid)
        nodes[path] = node
        if listing is None:
            return
        for name, child in self.names(listing).items():
            self.walk(child, f"{path}/{name}" if path else name, nodes, (*above, nid))


def read(image: bytes) -> dict[str, Node]:
    """Every inode by its path from the root, whose own path is empty."""
    reader = _Reader(image)
    nodes: dict[str, Node] = {}
    try:
        reader.walk(reader.root, "", nodes, ())
    except (struct.error, UnicodeError) as error:
        raise ErofsError(f"the EROFS image is damaged: {error}") from error
    return nodes


def take(image, path: str) -> Node:
    """One file or link of an image, compressed or not. `image` may be anything
    that gives bytes for a slice, such as a mapped file."""
    reader = _Reader(image)
    try:
        nid = reader.root
        for name in path.split("/"):
            listing = reader.node(nid)[1]
            children = reader.names(listing) if listing is not None else {}
            if name not in children:
                raise ErofsError(f"the EROFS image has no {path}")
            nid = children[name]
        return reader.node(nid, compressed=True)[0]
    except (struct.error, UnicodeError) as error:
        raise ErofsError(f"the EROFS image is damaged: {error}") from error


def _entry(name: str, value: bytes) -> bytes:
    found = [item for item in XATTR_PREFIXES.items() if name.startswith(item[1])]
    if not found:
        raise ErofsError(f"no prefix for the extended attribute {name}")
    index, prefix = found[0]
    rest = name[len(prefix) :].encode("ascii")
    entry = struct.pack("<BBH", len(rest), index, len(value)) + rest + value
    return entry + bytes(-len(entry) % 4)


def _attributes(xattrs: dict[str, bytes]) -> bytes:
    if not xattrs:
        return b""
    body = bytearray(XATTR_HEADER)
    for name, value in sorted(xattrs.items()):
        body += _entry(name, value)
    return bytes(body)


def _listing(entries: list[tuple[bytes, int, int]]) -> bytes:
    """A directory's data: entries sorted by name, packed into blocks."""
    blocks: list[bytes] = []
    pending: list[tuple[bytes, int, int]] = []

    def flush() -> None:
        offset = DIRENT * len(pending)
        head, names = b"", b""
        for name, nid, kind in pending:
            head += struct.pack("<QHBB", nid, offset + len(names), kind, 0)
            names += name
        blocks.append(head + names)

    size = 0
    for entry in sorted(entries):
        if size + DIRENT + len(entry[0]) > BLOCK:
            flush()
            pending.clear()
            size = 0
        pending.append(entry)
        size += DIRENT + len(entry[0])
    flush()
    return b"".join(block.ljust(BLOCK, b"\0") for block in blocks[:-1]) + blocks[-1]


def write(nodes: dict[str, Node]) -> bytes:
    """An EROFS image of the nodes, the same bytes for the same nodes."""
    if "" not in nodes or nodes[""].kind != stat.S_IFDIR:
        raise ErofsError("the tree has no root directory")
    children: dict[str, dict[str, str]] = {
        path: {} for path, node in nodes.items() if node.kind == stat.S_IFDIR
    }
    for path, node in nodes.items():
        if node.kind not in FILE_TYPES:
            raise ErofsError(f"{path} is not a file, a directory or a link")
        if node.kind != stat.S_IFDIR and node.data is None and node.stored is None:
            raise ErofsError(f"{path} is stored compressed and cannot be copied")
        if path:
            parent, _, name = path.rpartition("/")
            if parent not in children:
                raise ErofsError(f"{path} has no directory above it")
            children[parent][name] = path
    paths = sorted(nodes)

    def data_of(path: str, nids: dict[str, int]) -> bytes:
        node = nodes[path]
        if node.kind != stat.S_IFDIR:
            return node.data or b""
        above = path.rpartition("/")[0]
        entries = [(b".", nids[path], 2), (b"..", nids[above], 2)]
        for name, child in children[path].items():
            entries.append((name.encode("utf-8"), nids[child], FILE_TYPES[nodes[child].kind]))
        return _listing(entries)

    # The size of a directory does not depend on the node ids in it.
    unknown = dict.fromkeys(paths, 0)
    attributes = {path: _attributes(nodes[path].xattrs) for path in paths}
    nids: dict[str, int] = {}
    inline: dict[str, bool] = {}
    compressed = [path for path in paths if nodes[path].stored is not None]
    origins = {
        (item.incompatible, item.algorithms, item.configurations)
        for item in (nodes[path].stored for path in compressed)
    }
    if len(origins) > 1:
        raise ErofsError("the compressed files come from images of different settings")
    incompatible, algorithms, configurations = next(iter(origins), (0, 0, b""))
    front = bytearray(configurations + bytes(-len(configurations) % 4))
    # A compressed file has its attributes in the shared area, as mkfs.erofs has
    # them, which keeps the index at the place that its shape depends on.
    shared: dict[tuple[str, bytes], int] = {}
    for path in compressed:
        numbers = []
        for name, value in sorted(nodes[path].xattrs.items()):
            if (name, value) not in shared:
                shared[name, value] = (SUPERBLOCK_OFFSET + SUPERBLOCK_SIZE + len(front)) // 4
                front += _entry(name, value)
            numbers.append(shared[name, value])
        if numbers:
            attributes[path] = struct.pack(f"<IB7x{len(numbers)}I", 0, len(numbers), *numbers)
    if SUPERBLOCK_OFFSET + SUPERBLOCK_SIZE + len(front) > BLOCK:
        raise ErofsError("the shared attributes do not fit into the first block")
    cursor = SUPERBLOCK_OFFSET + SUPERBLOCK_SIZE + len(front)
    cursor += -cursor % SLOT
    for path in paths:
        head = EXTENDED_INODE + len(attributes[path])
        if head > BLOCK:
            raise ErofsError(f"{path} has too many extended attributes")
        stored = nodes[path].stored
        if stored is not None:
            inline[path] = False
            if (head + 7 & ~7) % 32 != stored.phase:
                raise ErofsError(f"{path} has attributes that would move its index")
            need = (head + 7 & ~7) + len(stored.index)
            if cursor % BLOCK + head > BLOCK:
                cursor += -cursor % BLOCK
            nids[path] = cursor // SLOT
            cursor += need + -need % SLOT
            continue
        size = len(data_of(path, unknown))
        tail = size % BLOCK
        inline[path] = bool(tail) and head + tail <= BLOCK
        need = head + (tail if inline[path] else 0)
        if cursor % BLOCK + need > BLOCK:
            cursor += -cursor % BLOCK
        nids[path] = cursor // SLOT
        cursor += need + -need % SLOT
    if nids[""] > 0xFFFF:
        raise ErofsError("the root is beyond the reach of the superblock")
    first_data = (cursor + BLOCK - 1) // BLOCK
    image = bytearray(first_data * BLOCK)
    base = SUPERBLOCK_OFFSET + SUPERBLOCK_SIZE
    image[base : base + len(front)] = front
    for number, path in enumerate(paths, 1):
        node = nodes[path]
        head = EXTENDED_INODE + len(attributes[path])
        if node.stored is not None:
            size, layout = node.stored.size, COMPRESSED_COMPACT
            index = bytearray(node.stored.index)
            moved = len(image) // BLOCK - node.stored.first
            for place in node.stored.addresses:
                value = struct.unpack_from("<I", index, place)[0]
                struct.pack_into("<I", index, place, value + moved & 0xFFFFFFFF)
            address = len(node.stored.blocks) // BLOCK
            image += node.stored.blocks
            behind = bytes(-head % 8) + bytes(index)
        else:
            data = data_of(path, nids)
            size, layout = len(data), FLAT_INLINE if inline[path] else FLAT_PLAIN
            whole = data[: size // BLOCK * BLOCK] if inline[path] else data
            address = len(image) // BLOCK if whole else 0
            image += whole + bytes(-len(whole) % BLOCK)
            behind = data[len(whole) :]
        links = 1
        if node.kind == stat.S_IFDIR:
            links = 2 + sum(nodes[child].kind == stat.S_IFDIR for child in children[path].values())
        count = (len(attributes[path]) - XATTR_HEADER) // 4 + 1 if attributes[path] else 0
        inode = struct.pack(
            "<HHHHQIIIIQII16x",
            layout << 1 | 1,
            count,
            node.mode,
            0,
            size,
            address,
            number,
            node.uid,
            node.gid,
            node.mtime,
            0,
            links,
        )
        whole = inode + attributes[path] + behind
        start = nids[path] * SLOT
        image[start : start + len(whole)] = whole
    struct.pack_into(
        "<IIIBBHQQIIII",
        image,
        SUPERBLOCK_OFFSET,
        MAGIC,
        0,
        COMPAT_MTIME,
        12,
        0,
        nids[""],
        len(paths),
        nodes[""].mtime,
        0,
        len(image) // BLOCK,
        0,
        0,
    )
    struct.pack_into("<IH", image, SUPERBLOCK_OFFSET + 80, incompatible, algorithms)
    image[SUPERBLOCK_OFFSET + 48 : SUPERBLOCK_OFFSET + 64] = hashlib.sha256(image).digest()[:16]
    return bytes(image)
