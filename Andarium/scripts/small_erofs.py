# SPDX-License-Identifier: GPL-2.0-or-later
"""Read and write small EROFS images without mkfs.erofs or root.

The reader returns every inode with its owner, mode, times and extended
attributes (the SELinux label among them), so an image made again from it keeps
them on macOS too. The data of a compressed file is not decoded: its node says
so, and the writer refuses it. The writer stores everything uncompressed, on 4
KiB blocks, which suits a partition of a few hundred KiB.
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
class Node:
    mode: int
    uid: int = 0
    gid: int = 0
    mtime: int = 0
    xattrs: dict[str, bytes] = field(default_factory=dict)
    # A file's bytes or a link's target; None for a directory and for a file
    # stored compressed.
    data: bytes | None = None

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

    def node(self, nid: int) -> tuple[Node, bytes | None]:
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
        return replace(node, data=data), None

    def walk(self, nid: int, path: str, nodes: dict[str, Node], above: tuple[int, ...]) -> None:
        if nid in above:
            raise ErofsError("the EROFS image has a directory loop")
        node, listing = self.node(nid)
        nodes[path] = node
        if listing is None:
            return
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


def _attributes(xattrs: dict[str, bytes]) -> bytes:
    if not xattrs:
        return b""
    body = bytearray(XATTR_HEADER)
    for name, value in sorted(xattrs.items()):
        found = [item for item in XATTR_PREFIXES.items() if name.startswith(item[1])]
        if not found:
            raise ErofsError(f"no prefix for the extended attribute {name}")
        index, prefix = found[0]
        rest = name[len(prefix) :].encode("ascii")
        body += struct.pack("<BBH", len(rest), index, len(value)) + rest + value
        body += bytes(-len(body) % 4)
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
    """An uncompressed EROFS image of the nodes, the same bytes for the same nodes."""
    if "" not in nodes or nodes[""].kind != stat.S_IFDIR:
        raise ErofsError("the tree has no root directory")
    children: dict[str, dict[str, str]] = {
        path: {} for path, node in nodes.items() if node.kind == stat.S_IFDIR
    }
    for path, node in nodes.items():
        if node.kind not in FILE_TYPES:
            raise ErofsError(f"{path} is not a file, a directory or a link")
        if node.kind != stat.S_IFDIR and node.data is None:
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
    cursor = SUPERBLOCK_OFFSET + SUPERBLOCK_SIZE
    for path in paths:
        head = EXTENDED_INODE + len(attributes[path])
        if head > BLOCK:
            raise ErofsError(f"{path} has too many extended attributes")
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
    for number, path in enumerate(paths, 1):
        node = nodes[path]
        data = data_of(path, nids)
        stored = data[: len(data) // BLOCK * BLOCK] if inline[path] else data
        address = len(image) // BLOCK if stored else 0
        image += stored + bytes(-len(stored) % BLOCK)
        links = 1
        if node.kind == stat.S_IFDIR:
            links = 2 + sum(nodes[child].kind == stat.S_IFDIR for child in children[path].values())
        count = (len(attributes[path]) - XATTR_HEADER) // 4 + 1 if attributes[path] else 0
        layout = FLAT_INLINE if inline[path] else FLAT_PLAIN
        inode = struct.pack(
            "<HHHHQIIIIQII16x",
            layout << 1 | 1,
            count,
            node.mode,
            0,
            len(data),
            address,
            number,
            node.uid,
            node.gid,
            node.mtime,
            0,
            links,
        )
        whole = inode + attributes[path] + data[len(stored) :]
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
    image[SUPERBLOCK_OFFSET + 48 : SUPERBLOCK_OFFSET + 64] = hashlib.sha256(image).digest()[:16]
    return bytes(image)
