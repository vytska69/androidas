#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Make small synthetic firmware for FirmwareImport's tests.

Every file is made here from generated text and random bytes; nothing comes
from a real firmware. Needs mkfs.erofs, mke2fs and debugfs, and the shared libraries of
Brotli, Zstandard and LZ4 for the formats Python cannot write.
"""

from __future__ import annotations

import bz2
import ctypes
import ctypes.util
import gzip
import hashlib
import io
import json
import lzma
import os
import random
import shutil
import stat
import struct
import subprocess
import sys
import tarfile
import zipfile
import zlib
from pathlib import Path

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
import small_erofs  # noqa: E402

BLOCK = 4096
WORDS = "alpha bravo charlie delta echo foxtrot golf hotel india juliett kilo lima".split()
RANDOM = random.Random(24)


def library(name: str) -> ctypes.CDLL:
    found = ctypes.util.find_library(name)
    if found is None:
        raise SystemExit(f"make-fixtures: lib{name} is missing")
    return ctypes.CDLL(found)


def packed(function, bound: int, *arguments) -> bytes:
    output = ctypes.create_string_buffer(bound)
    function.restype = ctypes.c_size_t
    count = function(output, ctypes.c_size_t(bound), *arguments)
    if not 0 < count <= bound:
        raise SystemExit("make-fixtures: a compressor failed")
    return output.raw[:count]


def zstd(data: bytes) -> bytes:
    size = ctypes.c_size_t(len(data))
    return packed(library("zstd").ZSTD_compress, len(data) + 65536, data, size, 3)


def lz4(data: bytes, *, linked: bool = False, block: int = 6) -> bytes:
    """A frame as Samsung's tools write it: its size recorded, 1 MiB blocks."""
    # LZ4F_preferences_t, with LZ4F_frameInfo_t first.
    preferences = struct.pack(
        "<IIIIQIIiIII12x", block, 0 if linked else 1, 1, 0, len(data), 0, 1, 0, 0, 0, 0
    )
    size = ctypes.c_size_t(len(data))
    return packed(library("lz4").LZ4F_compressFrame, len(data) * 2 + 65536, data, size, preferences)


def brotli(data: bytes) -> bytes:
    output = ctypes.create_string_buffer(len(data) + 65536)
    size = ctypes.c_size_t(len(output))
    function = library("brotlienc").BrotliEncoderCompress
    if not function(5, 22, 0, ctypes.c_size_t(len(data)), data, ctypes.byref(size), output):
        raise SystemExit("make-fixtures: Brotli failed")
    return output.raw[: size.value]


# --- folder trees ------------------------------------------------------------


def text(size: int) -> bytes:
    words = []
    length = 0
    while length < size:
        word = RANDOM.choice(WORDS)
        words.append(word)
        length += len(word) + 1
    return " ".join(words).encode()[:size]


def build_prop(extra: dict[str, str]) -> bytes:
    lines = ["# begin", "", *(f"{key}={value}" for key, value in extra.items())]
    # Long enough to take several blocks, with what matters at the end.
    return (
        "\n".join(["# " + text(9000).decode(), *lines, "# " + text(3000).decode()]) + "\n"
    ).encode()


def write(folder: Path, files: dict[str, bytes]) -> Path:
    for name, data in files.items():
        path = folder / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)
    return folder


def filler(count: int) -> dict[str, bytes]:
    files = {}
    for index in range(count):
        size = RANDOM.choice([0, 1, 40, 4095, 4096, 4097, 12288, 30000, 90001, 200000])
        kind = index % 3
        data = text(size) if kind == 0 else RANDOM.randbytes(size)
        if kind == 2:
            data = b"\0" * (size // 2) + text(size - size // 2)
        files[f"etc/data/{index % 4}/file{index}"] = data
    return files


def props(sdk: int, release: str, **extra: str) -> dict[str, str]:
    return {
        "ro.build.version.sdk": str(sdk),
        "ro.build.version.release": release,
        "ro.build.version.security_patch": "2026-11-05",
        "ro.build.id": "CP2A.260605.016",
        "ro.build.fingerprint": f"test/generic/generic:{release}/CP2A.260605.016/1:user/release-keys",
        "ro.product.cpu.abilist": "arm64-v8a",
        "ro.product.system.brand": "generic",
        # An import says these for a system that does not, and changes nothing else in
        # these; those of `phone_properties` do not say them.
        "sys.use_memfd": "true",
        "ro.config.low_ram": "true",
        **{key.replace("__", "."): value for key, value in extra.items()},
    }


def system_tree(
    folder: Path,
    properties: dict[str, str],
    *,
    mapping: bool = True,
    extra: dict[str, bytes] | None = None,
) -> Path:
    files = {f"system/{name}": data for name, data in filler(60).items()}
    files["system/build.prop"] = build_prop(properties)
    files["system/app/Clock/Clock.apk"] = RANDOM.randbytes(5000)
    if mapping:
        files["system/etc/selinux/mapping/202604.cil"] = text(20000)
        files["system/etc/selinux/plat_sepolicy_genfs_202604.cil"] = text(500)
    files.update(extra or {})
    write(folder, files)
    (folder / "product").symlink_to("/system/product")
    return folder


# --- file systems --------------------------------------------------------------


def run(*command: object) -> None:
    completed = subprocess.run(
        [str(part) for part in command], capture_output=True, text=True, check=False
    )
    if completed.returncode != 0:
        raise SystemExit(f"make-fixtures: {command[0]}: {completed.stdout}{completed.stderr}")


def erofs(image: Path, tree: Path, *options: str) -> bytes:
    image.unlink(missing_ok=True)
    run("mkfs.erofs", "-T0", "--all-root", *options, image, tree)
    return image.read_bytes()


def ext4(image: Path, tree: Path, size_kib: int, *options: str) -> bytes:
    image.unlink(missing_ok=True)
    run("mke2fs", "-q", "-t", "ext4", "-d", tree, *options, image, f"{size_kib}k")
    return image.read_bytes()


# --- containers ----------------------------------------------------------------


def sparse(data: bytes, start: int = 0, end: int | None = None) -> bytes:
    """An Android sparse image, or the piece of one between two blocks."""
    total = len(data) // BLOCK
    end = total if end is None else end
    chunks: list[tuple[int, int, bytes]] = []

    def add(kind: int, count: int, body: bytes) -> None:
        if chunks and chunks[-1][0] == kind and (kind != 0xCAC2 or chunks[-1][2] == body):
            last = chunks.pop()
            body = last[2] + body if kind == 0xCAC1 else body
            count += last[1]
        chunks.append((kind, count, body))

    if start:
        add(0xCAC3, start, b"")
    for index in range(start, end):
        block = data[index * BLOCK : (index + 1) * BLOCK]
        if block == block[:4] * (BLOCK // 4):
            add(0xCAC2, 1, block[:4])
        else:
            add(0xCAC1, 1, block)
    if end < total:
        add(0xCAC3, total - end, b"")
    output = struct.pack("<IHHHHIIII", 0xED26FF3A, 1, 0, 28, 12, BLOCK, total, len(chunks), 0)
    for kind, count, body in chunks:
        output += struct.pack("<HHII", kind, 0, count, 12 + len(body)) + body
    return output


def lp_table(partitions: list[tuple[str, list[tuple[int, int, int]]]], size: int) -> bytes:
    entries = extents = b""
    number = 0
    for name, runs in partitions:
        entries += struct.pack("<36sIIII", name.encode(), 1, number, len(runs), 0)
        for sectors, kind, start in runs:
            extents += struct.pack("<QIQI", sectors, kind, start, 0)
        number += len(runs)
    groups = struct.pack("<36sIQ", b"default", 0, 0)
    devices = struct.pack("<QIIQ36sI", 2048, 1 << 20, 0, size, b"super", 0)
    tables = entries + extents + groups + devices
    descriptors = b""
    offset = 0
    for body, width in ((entries, 52), (extents, 24), (groups, 48), (devices, 64)):
        descriptors += struct.pack("<III", offset, len(body) // width, width)
        offset += len(body)
    head = struct.pack("<IHHI", 0x414C5030, 10, 2, 256)
    tail = struct.pack("<I", len(tables)) + hashlib.sha256(tables).digest() + descriptors
    header = (head + bytes(32) + tail).ljust(256, b"\0")
    return header[:12] + hashlib.sha256(header).digest() + header[44:] + tables


def super_image(
    slots: list[dict[str, bytes]], *, split: bool = False, stale: bool = False
) -> bytes:
    """`slots` is one dictionary (no slots) or one for _a and one for _b. With
    `stale`, the first slot's table has old places for the second's partitions."""
    metadata_size = 65536
    geometry = struct.pack("<II32sIII", 0x616C4467, 52, bytes(32), metadata_size, len(slots), BLOCK)
    geometry = (geometry[:8] + hashlib.sha256(geometry).digest() + geometry[40:]).ljust(4096, b"\0")
    data = b""
    at = 1 << 20
    partitions = []
    for number, slot in enumerate(slots):
        for name, content in slot.items():
            label = name if len(slots) == 1 else f"{name}_{'ab'[number]}"
            runs = []
            pieces = [content]
            if split and len(content) > 3 * BLOCK:
                pieces = [content[: 2 * BLOCK], content[2 * BLOCK :]]
            for piece in pieces:
                if piece:
                    runs.append((len(piece) // 512, 0, (at + len(data)) // 512))
                    data += piece + bytes(-len(piece) % (1 << 16)) + bytes(1 << 16)
            partitions.append((label, runs))
    size = at + len(data) + (1 << 20)
    table = lp_table(partitions, size).ljust(metadata_size, b"\0")
    tables = table * len(slots)
    if stale:
        old = [
            (name, [(count, kind, start + 8) for count, kind, start in runs])
            if name.endswith("_b")
            else (name, runs)
            for name, runs in partitions
        ]
        tables = lp_table(old, size).ljust(metadata_size, b"\0") + table
    head = bytes(4096) + geometry * 2 + tables * 2
    return head.ljust(at, b"\0") + data + bytes(1 << 20)


def varint(value: int) -> bytes:
    output = b""
    while value > 0x7F:
        output += bytes([value & 0x7F | 0x80])
        value >>= 7
    return output + bytes([value])


def field(number: int, value: int | bytes) -> bytes:
    if isinstance(value, int):
        return varint(number << 3) + varint(value)
    return varint(number << 3 | 2) + varint(len(value)) + value


def payload(
    partitions: dict[str, bytes], *, minor: int = 0, delta: bool = False, wrong_hash: bool = False
) -> bytes:
    chunk = 32 * BLOCK
    blobs = b""
    manifest = field(3, BLOCK) + field(12, minor)
    for name, data in partitions.items():
        operations = []
        for index, start in enumerate(range(0, len(data), chunk)):
            piece = data[start : start + chunk]
            blocks = len(piece) // BLOCK
            if not any(piece):
                kind, body = 6 + index % 2, b""
            else:
                kind, body = [
                    (0, piece),
                    (1, bz2.compress(piece)),
                    (8, lzma.compress(piece, check=lzma.CHECK_CRC32)),
                    (14, zstd(piece)),
                ][index % 4]
            half = blocks // 2
            extents = [(start // BLOCK, blocks)]
            if index % 5 == 0 and half:
                extents = [(start // BLOCK, half), (start // BLOCK + half, blocks - half)]
            operation = field(1, kind)
            if body:
                operation += (
                    field(2, len(blobs))
                    + field(3, len(body))
                    + field(8, hashlib.sha256(body).digest())
                )
            for first, count in extents:
                operation += field(6, field(1, first) + field(2, count))
            blobs += body
            operations.append(field(8, operation))
        digest = hashlib.sha256(data + (b"x" if wrong_hash else b"")).digest()
        update = field(1, name.encode())
        if delta:
            update += field(6, field(1, len(data)) + field(2, digest))
        # The order of the operations is not that of the partition.
        update += field(7, field(1, len(data)) + field(2, digest)) + b"".join(reversed(operations))
        manifest += field(13, update)
    signature = b"signature"
    return (
        b"CrAU"
        + struct.pack(">QQI", 2, len(manifest), len(signature))
        + manifest
        + signature
        + blobs
    )


def transfer(data: bytes) -> tuple[bytes, bytes]:
    """transfer.list and new.dat, leaving out the blocks of zeros."""
    runs: list[list[int]] = []
    zeros: list[list[int]] = []
    for index in range(len(data) // BLOCK):
        target = runs if any(data[index * BLOCK : (index + 1) * BLOCK]) else zeros
        if target and target[-1][1] == index:
            target[-1][1] += 1
        else:
            target.append([index, index + 1])

    def ranges(items: list[list[int]]) -> str:
        numbers = [str(number) for item in items for number in item]
        return ",".join([str(len(numbers)), *numbers])

    lines = ["4", str(len(data) // BLOCK), "0", "0"]
    if zeros:
        lines.append(f"erase {ranges(zeros)}")
    half = max(1, len(runs) // 2)
    lines += [f"new {ranges(part)}" for part in (runs[:half], runs[half:]) if part]
    if zeros:
        lines.append(f"zero {ranges(zeros)}")
    new = b"".join(data[first * BLOCK : last * BLOCK] for first, last in runs)
    return "\n".join(lines).encode() + b"\n", new


def tar(files: dict[str, bytes], kind: int = tarfile.GNU_FORMAT) -> bytes:
    output = io.BytesIO()
    with tarfile.open(fileobj=output, mode="w", format=kind) as archive:
        for name, data in files.items():
            info = tarfile.TarInfo(name)
            info.size = len(data)
            archive.addfile(info, io.BytesIO(data))
    return output.getvalue()


def archive(
    path: Path | io.BytesIO,
    files: dict[str, bytes],
    stored: tuple[str, ...] = (),
    zip64: bool = False,
) -> None:
    with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as output:
        for name, data in files.items():
            info = zipfile.ZipInfo(name)
            info.compress_type = zipfile.ZIP_STORED if name in stored else zipfile.ZIP_DEFLATED
            with output.open(info, "w", force_zip64=zip64) as member:
                member.write(data)


def encrypted_zip(path: Path) -> None:
    archive(path, {"payload.bin": b"x" * 100})
    data = bytearray(path.read_bytes())
    data[6] |= 1
    data[data.index(b"PK\x01\x02") + 8] |= 1
    path.write_bytes(data)


# --- the fixtures ----------------------------------------------------------------


def program(bits: int) -> bytes:
    """The head of an ELF file for arm64 or arm, and something behind it."""
    head = b"\x7fELF" + bytes([bits // 32, 1, 1]) + bytes(9)
    return head + struct.pack("<HH", 3, 183 if bits == 64 else 40) + RANDOM.randbytes(6000)


def programs(folder: Path, *, linker: bool, zygote: bool) -> Path:
    """A system's programs, the 32-bit ones as wanted."""
    files = {"app_process64": program(64), "bootstrap/linker64": program(64)}
    if linker:
        files["bootstrap/linker"] = program(32)
    if zygote:
        files["app_process32"] = program(32)
    write(folder / "system/bin", files)
    # Links into an APEX, which can be there without their target.
    for name in ("linker", "linker64"):
        (folder / "system/bin" / name).symlink_to(f"/apex/com.android.runtime/bin/{name}")
    return folder


# As make-support-pack.py ends the file.
ODM_PROP = b"""ro.odm.product.cpu.abilist=arm64-v8a,armeabi-v7a,armeabi
ro.odm.product.cpu.abilist32=armeabi-v7a,armeabi
#only-64-bit ro.odm.product.cpu.abilist=arm64-v8a
#only-64-bit ro.odm.product.cpu.abilist32=
#only-64-bit ro.zygote=zygote64
"""


SELINUX = "etc/selinux/"
PRECOMPILED = SELINUX + "precompiled_sepolicy"


def policy_hash(part: str) -> str:
    return f"{part}_sepolicy_and_mapping.sha256"


# A small SELinux policy, in the files that Android has it in: the platform's half
# in the firmware, the vendor's in the pack.
POLICY = {
    "system": {
        "plat_sepolicy.cil": b"""(handleunknown allow)
(mls true)
(sid kernel)
(sidorder (kernel))
(class file (read write))
(classorder (file))
(sensitivity s0)
(sensitivityorder (s0))
(category c0)
(categoryorder (c0))
(sensitivitycategory s0 (c0))
(role object_r)
(role r)
(user u)
(userrole u r)
(userrole u object_r)
(userlevel u (s0))
(userrange u ((s0) (s0 (c0))))
(typeattribute domain)
(type init)
(roletype r init)
(roletype object_r init)
(typeattributeset domain (init))
(sidcontext kernel (u r init ((s0) (s0))))
(allow domain domain (file (read)))
""",
        "mapping/202604.cil": b"(typeattribute init_202604)\n(typeattributeset init_202604 (init))\n",
        "mapping/202604.compat.cil": b"(typeattribute compat)\n",
        "plat_sepolicy_genfs_202604.cil": b'(genfscon proc "/x" (u object_r init ((s0) (s0))))\n',
        policy_hash("plat"): b"1" * 64 + b"\n",
    },
    "system_ext": {
        "system_ext_sepolicy.cil": b"(type extra)\n(roletype r extra)\n(typeattributeset domain (extra))\n",
        policy_hash("system_ext"): b"2" * 64 + b"\n",
    },
    "product": {
        "product_sepolicy.cil": b"",
        "mapping/202604.cil": b"(allow extra init_202604 (file (write)))\n",
        policy_hash("product"): b"3" * 64 + b"\n",
    },
}
VENDOR_POLICY = {
    "plat_sepolicy_vers.txt": b"202604\n",
    "genfs_labels_version.txt": b"202604\n",
    "plat_pub_versioned.cil": b"(type init)\n(typeattribute init_202604)\n",
    "vendor_sepolicy.cil": b"(type vend)\n(roletype r vend)\n(allow vend init_202604 (file (read)))\n",
}
ODM_POLICY = {
    SELINUX + "odm_sepolicy.cil": b"(allow vend self (file (write)))\n",
    PRECOMPILED: b"",
    **{f"{PRECOMPILED}.{policy_hash(part)}": b"" for part in ("plat", "system_ext", "product")},
}


def policies(output: Path, work: Path) -> None:
    """Firmware with a policy, whole and with something about it that init minds."""
    system_ext_hash = {"system_ext": {policy_hash("system_ext"): None}}
    variants = {
        "policy": (37, {}),
        "policy-old": (36, {}),
        "policy-broken": (
            37,
            {"product": {"product_sepolicy.cil": b"(allow nobody init (file (read)))"}},
        ),
        "policy-damaged": (37, {"system": {"plat_sepolicy.cil": b"((((" * 100_000}}),
        "policy-no-hash": (37, system_ext_hash),
        "policy-no-mapping": (37, {"system": {"mapping/202604.cil": None}}),
    }
    for variant, (sdk, changes) in variants.items():
        images = {}
        for part, files in POLICY.items():
            inside = "system/" if part == "system" else ""
            files = {**files, **changes.get(part, {})}
            tree = {
                inside + SELINUX + name: data for name, data in files.items() if data is not None
            }
            tree[inside + ("build.prop" if inside else "etc/build.prop")] = build_prop(
                props(sdk, str(sdk - 20)) if inside else {"a": "b"}
            )
            folder = write(work / variant / part, tree)
            image = work / f"{variant}-{part}.img"
            images[f"{part}.img"] = (
                ext4(image, folder, 8192, "-b", "4096")
                if part == "product"
                else erofs(image, folder)
            )
        archive(output / f"{variant}.zip", images)


def support_pack(folder: Path, work: Path) -> None:
    folder.mkdir()
    empty = write(work / "empty", {".keep": b""})
    images = {
        # Not a multiple of the alignment on purpose.
        "init_boot": RANDOM.randbytes(100_000),
        "recovery": RANDOM.randbytes(65536),
        "vendor": erofs(
            work / "vendor.img",
            write(
                work / "vendor",
                {**filler(5), **{SELINUX + name: data for name, data in VENDOR_POLICY.items()}},
            ),
        ),
        "odm": erofs(
            work / "odm.img",
            write(work / "odm", {"etc/build.prop": ODM_PROP, **filler(2), **ODM_POLICY}),
        ),
        # Not a multiple of the alignment on purpose, and larger than odm.
        "odm_screen_reader": erofs(
            work / "odm_reader.img",
            write(
                work / "odm_reader",
                {"etc/build.prop": ODM_PROP, "app/a": bytes(300_000), **ODM_POLICY},
            ),
        )
        + RANDOM.randbytes(1000),
        "empty": erofs(work / "empty.img", empty),
    }
    partitions = []
    for name, data in images.items():
        (folder / f"{name}.img").write_bytes(data)
        partitions.append(
            {
                "name": name,
                "file": f"{name}.img",
                "size": len(data),
                "sha256": hashlib.sha256(data).hexdigest(),
            }
        )
    (folder / "support.json").write_text(
        json.dumps(
            {
                "schema": 1,
                "source_release_id": "test",
                "sdk": 37,
                "vendor_api": 202604,
                "partitions": partitions,
                "optional_partitions": [
                    *("mi_ext", "mi_product", "my_product", "prism", "optics"),
                    "mipatch",
                    "apex_unpacked",
                ],
            }
        )
    )
    (folder / "kernel-command-line.txt").write_text("init=/init console=ttyS0\n")


def file_systems(folder: Path, tree: Path) -> None:
    """One tree in every form the readers know."""
    folder.mkdir()
    variants = {
        "erofs-plain": [],
        "erofs-1k": ["-b1024"],
        "erofs-chunks": ["--chunksize=4096"],
        "erofs-lz4": ["-zlz4"],
        "erofs-lz4hc-big": ["-zlz4hc,9", "-C65536"],
        "erofs-lz4-legacy": ["-zlz4", "-Elegacy-compress"],
        "erofs-tail": ["-zlz4hc", "-C16384", "-Eztailpacking"],
        "erofs-tail-legacy": ["-zlz4hc", "-Eztailpacking,legacy-compress"],
        "erofs-fragments": ["-zlz4hc", "-C16384", "-Efragments"],
        "erofs-fragments-legacy": ["-zlz4hc", "-Efragments,legacy-compress"],
        "erofs-all-fragments": ["-zlzma", "-C16384", "-Eall-fragments,dedupe"],
        "erofs-dedupe": ["-zlz4hc", "-C32768", "-Ededupe,ztailpacking,fragments"],
        "erofs-lzma": ["-zlzma", "-C65536"],
        "erofs-deflate": ["-zdeflate", "-C32768", "-Eztailpacking"],
        "erofs-long-inodes": ["-Eforce-inode-extended", "-zlz4"],
    }
    for name, options in variants.items():
        erofs(folder / f"{name}.img", tree, *options)
    ext4(folder / "ext4.img", tree, 24576, "-b", "4096")
    ext4(folder / "ext4-1k.img", tree, 24576, "-b", "1024")
    ext4(folder / "ext4-blocks.img", tree, 24576, "-b", "1024", "-O", "^extent,^64bit")


def phone_properties(folder: Path, tree: Path) -> None:
    """Systems with the properties of a phone, in each form of a file system and
    with the other partitions as folders."""
    override = b"ro.bpf.kver_override=5.10.239\n"
    properties = props(37, "17", ro__bpf__kver_override="5.10.239")
    del properties["sys.use_memfd"]
    del properties["ro.config.low_ram"]
    small = write(
        tree,
        {
            **{f"system/{name}": data for name, data in filler(12).items()},
            "system/build.prop": build_prop(properties)
            + b" \tro.bpf.kver_override = 4.19\r\n#ro.bpf.kver_override=1\nro.bpf.kver_overrides=1\n"
            + b"# "
            + text(5000),
            # Of a size that ext4 keeps in the inode, and in it and an attribute.
            "system/product/etc/build.prop": override,
            "system/system_ext/etc/build.prop": b"a=b\n" * 14 + override + b"c=d\n",
            "system/etc/other.prop": override,
        },
    )
    file_systems(folder, small)
    ext4(folder / "ext4-inline.img", small, 24576, "-b", "4096", "-O", "inline_data,metadata_csum")
    # Two files with the same block, as Android's tools make them.
    shared = folder / "ext4-shared.img"
    twin = "system/etc/twin.prop"
    write(small, {twin: (small / "system/build.prop").read_bytes()})
    ext4(shared, small, 24576, "-b", "4096", "-O", "^metadata_csum")
    (small / twin).unlink()
    found = subprocess.run(
        ["debugfs", "-R", "blocks system/build.prop", shared], capture_output=True, check=True
    )
    first = found.stdout.split()[0].decode()
    run("debugfs", "-w", "-R", f"set_inode_field {twin} block[5] {first}", shared)
    data = bytearray(shared.read_bytes())
    data[1024 + 101] |= 0x40
    shared.write_bytes(data)


KEY = hashlib.shake_256(b"a public key").digest(520)


def hash_tree(data: bytes, salt: bytes) -> tuple[bytes, bytes]:
    """The root of dm-verity's hash tree of whole blocks, and the tree."""
    tree = b""
    while len(data) > BLOCK:
        level = b"".join(
            hashlib.sha256(salt + data[at : at + BLOCK]).digest()
            for at in range(0, len(data), BLOCK)
        )
        data = level + bytes(-len(level) % BLOCK)
        tree = data + tree
    return hashlib.sha256(salt + data).digest(), tree


def zipped(files: dict[str, bytes], stored: tuple[str, ...] = ()) -> bytes:
    output = io.BytesIO()
    archive(output, files, stored)
    return output.getvalue()


def module_manifest(name: str, version: int, digest: str | None = None) -> bytes:
    data = field(1, name.encode()) + field(2, version) + field(8, b"libc.so")
    return data + (field(12, field(1, digest.encode())) if digest is not None else b"")


def module(name: str, blocks: int, *, version: int = 370000000) -> tuple[bytes, str]:
    """A module as Android's tools make it, but for the signatures, and the root
    digest of its payload."""
    content = b"".join(
        RANDOM.randbytes(BLOCK) if number % 3 else text(BLOCK).ljust(BLOCK)
        for number in range(blocks)
    )
    salt = RANDOM.randbytes(32)
    root, tree = hash_tree(content, salt)
    sizes = (1, len(content), len(content), len(tree), BLOCK, BLOCK, 0, 0, 0)
    body = struct.pack(">IQQQIIIQQ32s4I60x", *sizes, b"sha256", 12, 32, 32, 0)
    body += b"apex_payload" + salt + root
    body += bytes(-len(body) % 8)
    other = struct.pack(">QQ", 2, 8) + b"property"
    descriptors = other + struct.pack(">QQ", 1, len(body)) + body
    more = descriptors + KEY
    more += bytes(-len(more) % 64)
    block = struct.pack(">4sIIQQI", b"AVB0", 1, 0, 64, len(more), 0)
    block += struct.pack(">10Q", 0, 0, 0, 0, len(descriptors), len(KEY), 0, 0, 0, len(descriptors))
    block = block.ljust(256, b"\0") + bytes(64) + more
    payload = content + tree
    footer = struct.pack(">4sIIQQQ28x", b"AVBf", 1, 0, len(content), len(payload), len(block))
    payload += block.ljust(BLOCK, b"\0") + bytes(BLOCK - 64) + footer
    files = {
        "apex_manifest.pb": module_manifest(name, version),
        "AndroidManifest.xml": text(300),
        "apex_pubkey": KEY,
        "apex_payload.img": payload,
    }
    return zipped(files, ("apex_payload.img",)), root.hex()


def compressed(name: str, original: bytes, digest: str, **other) -> bytes:
    """The same module as it is delivered to save space."""
    files = {
        "apex_manifest.pb": module_manifest(name, other.get("version", 370000000), digest),
        "apex_pubkey": other.get("key", KEY),
        "original_apex": original,
    }
    return zipped(files)


def modules(folder: Path, work: Path) -> None:
    """Systems with compressed modules, and the folders they unpack to."""
    folder.mkdir()

    def add(tree: str, place: str, file: str, name: str, blocks: int) -> None:
        original, digest = module(name, blocks)
        write(work / tree, {f"{place}/{file}": compressed(name, original, digest)})
        write(
            folder / tree, {f"{file.removesuffix('.capex').removesuffix('.apex')}.apex": original}
        )

    tree = system_tree(work / "system", props(37, "17"))
    # One block has no tree, 128 have one block of it, and 129 have two levels.
    add("system", "system/apex", "com.android.one.capex", "com.android.one", 1)
    add("system", "system/apex", "com.android.full.capex", "com.android.full", 128)
    add("system", "system/apex", "com.google.wifi_compressed.apex", "com.android.wifi", 129)
    plain = {
        "com.android.runtime.apex": module("com.android.runtime", 5)[0],
        "empty": b"",
        # Enough names for a second block of them.
        **{f"a-file-with-a-long-name-beside-the-modules.{index}": text(50) for index in range(90)},
    }
    write(tree / "system/apex", plain)
    write(folder / "system", plain)
    add("nested", "apex", "com.android.nested.capex", "com.android.nested", 300)
    write(tree / "system/system_ext/etc", {"build.prop": b"a=b\n"})
    shutil.copytree(work / "nested/apex", tree / "system/system_ext/apex")
    add("product", "apex", "com.android.product.capex", "com.android.product", 40)
    images = {
        "system.img": erofs(work / "system.img", tree, "-zlz4hc", "-C65536"),
        "product.img": ext4(work / "product.img", work / "product", 8192, "-b", "4096"),
    }
    archive(folder / "good.zip", images)

    # What is not as it should be, beside one module that is.
    doubtful = system_tree(work / "doubtful", props(37, "17"))
    original, digest = module("com.android.other", 30)
    good = compressed("com.android.other", original, digest)
    damaged = bytearray(good)
    damaged[good.index(b"original_apex") + 5000] ^= 1
    swapped = module("com.android.other", 30)[0]
    changed = bytearray(original)
    changed[original.index(b"apex_payload.img") + 9000] ^= 1
    kept = {
        "bad-digest.capex": compressed("com.android.other", original, "00" * 32),
        "changed.capex": compressed("com.android.other", bytes(changed), digest),
        "clash.apex": original,
        "clash.capex": good,
        "damaged.capex": bytes(damaged),
        "no-digest_compressed.apex": zipped(
            {
                "apex_manifest.pb": module_manifest("com.android.other", 370000000),
                "apex_pubkey": KEY,
                "original_apex": original,
            }
        ),
        "not-a-module.capex": RANDOM.randbytes(9000),
        "other-key.capex": compressed("com.android.other", original, digest, key=bytes(520)),
        "other-name.capex": compressed("com.android.another", original, digest),
        "other-version.capex": compressed("com.android.other", original, digest, version=1),
        "swapped.capex": compressed("com.android.other", swapped, digest),
        "twice.capex": compressed("com.android.other", good, digest),
    }
    write(doubtful / "system/apex", {**kept, "good.capex": good})
    write(folder / "doubtful", {**kept, "good.apex": original})
    # A folder with a link in it is left alone, and so is one without a good module.
    (write(doubtful / "system/system_ext/apex", {"good.capex": good}) / "link.apex").symlink_to("x")
    write(doubtful / "system/product/apex", {"bad.capex": kept["bad-digest.capex"]})
    erofs(folder / "doubtful.img", doubtful)
    hopeless = system_tree(work / "hopeless", props(37, "17"))
    write(hopeless / "system/apex", {"bad.capex": kept["bad-digest.capex"]})
    erofs(folder / "hopeless.img", hopeless)
    # A file of a size no module has, which is a hole.
    hole = system_tree(work / "hole", props(37, "17"))
    write(hole / "system/apex", {"good.capex": good, "hole.apex": b""})
    os.truncate(hole / "system/apex/hole.apex", 17 << 30)
    ext4(folder / "hole.img", hole, 24576, "-b", "4096")

    # Owners, modes, times and labels, as mkfs.erofs and mke2fs do not make them here.
    label = "u:object_r:some_file:s0"
    labelled = write(work / "labelled", {"system/apex/a.apex": text(9000)})
    image = folder / "labelled-ext4.img"
    ext4(image, labelled, 4096, "-b", "4096")
    ext4(folder / "labelled-ext4-small.img", labelled, 4096, "-b", "4096", "-I", "128")
    for path in (image, folder / "labelled-ext4-small.img"):
        for command in (
            f"ea_set system/apex/a.apex security.selinux {label}",
            "ea_set system/apex/a.apex user.other x",
            "set_inode_field system/apex/a.apex mode 0100640",
            "set_inode_field system/apex/a.apex uid 1000",
            "set_inode_field system/apex/a.apex gid 2000",
            "set_inode_field system/apex/a.apex mtime @1230768000",
        ):
            run("debugfs", "-w", "-R", command, path)
    attributes = {"security.capability": b"x" * 20, "security.selinux": label.encode()}
    nodes = {
        path: small_erofs.Node(stat.S_IFDIR | 0o755, 0, 0, 5, attributes)
        for path in ("", "system", "system/apex")
    }
    nodes["system/apex/a.apex"] = small_erofs.Node(
        stat.S_IFREG | 0o640, 1000, 2000, 1230768000, attributes, text(9000)
    )
    (folder / "labelled-erofs.img").write_bytes(small_erofs.write(nodes))


def main() -> None:
    output = Path(sys.argv[1])
    for tool in ("mkfs.erofs", "mke2fs", "debugfs"):
        if shutil.which(tool) is None:
            raise SystemExit(f"make-fixtures: {tool} is missing")
    work = output / "work"
    work.mkdir(parents=True)
    support_pack(output / "support", work)

    # A phone: system, system_ext and product apart, a brand's own partition.
    phone = system_tree(work / "phone", props(37, "17"))
    system = erofs(work / "system.img", phone, "-zlz4hc", "-C65536")
    system_ext = erofs(
        work / "system_ext.img",
        write(work / "system_ext", {"etc/build.prop": build_prop({"a": "b"}), **filler(8)}),
        "-zlz4hc",
    )
    product_files = {
        "etc/build.prop": build_prop({"ro.product.product.brand": "Xiaomi"}),
        "app/TalkBack/TalkBack.apk": RANDOM.randbytes(9000),
        **filler(12),
    }
    product = ext4(work / "product.img", write(work / "product", product_files), 8192, "-b", "4096")
    mi_ext = erofs(
        work / "mi_ext.img",
        write(work / "mi_ext", {"etc/build.prop": build_prop({"ro.mi.os.version.name": "OS4.0"})}),
    )
    vendor = erofs(work / "their-vendor.img", write(work / "their-vendor", filler(3)))
    parts = {"system": system, "system_ext": system_ext, "product": product, "mi_ext": mi_ext}
    everything = {**parts, "vendor": vendor, "odm": vendor, "boot": RANDOM.randbytes(BLOCK * 4)}
    (output / "expected").mkdir()
    for name, data in parts.items():
        (output / "expected" / f"{name}.img").write_bytes(data)
    # A signature's footer is the partition's last 64 bytes.
    patch = erofs(work / "mipatch.img", write(work / "mipatch", {"metadata.json": b"{}"}))
    patch += bytes(BLOCK - 64) + b"AVBf".ljust(64, b"\0")
    (output / "expected" / "mipatch.img").write_bytes(patch)
    (output / "tree").symlink_to(phone)
    file_systems(output / "file-systems", phone)

    phone_properties(output / "properties", work / "properties")
    policies(output, work)
    (output / "properties-tree").symlink_to(work / "properties")

    metadata = b"ota-type=AB\npost-build=test/x/x:17/ID/1:user/release-keys\npost-sdk-level=37\n"
    ota = {"META-INF/com/android/metadata": metadata, "payload.bin": payload(everything)}
    archive(output / "payload.zip", ota, stored=("payload.bin",))
    archive(output / "payload-deflated.zip", ota, zip64=True)
    (output / "payload.bin").write_bytes(ota["payload.bin"])
    (output / "payload-delta.bin").write_bytes(payload(parts, minor=8, delta=True))
    (output / "payload-partial.bin").write_bytes(payload(parts, delta=True))
    (output / "payload-wrong.bin").write_bytes(payload(parts, wrong_hash=True))
    damaged = bytearray(ota["payload.bin"])
    damaged[len(damaged) * 3 // 4] ^= 0x40
    (output / "payload-damaged.bin").write_bytes(damaged)
    (output / "payload-no-system.bin").write_bytes(payload({"product": product, "vendor": vendor}))

    whole = super_image([everything], split=True)
    (output / "super.img").write_bytes(whole)
    # The second slot is there but empty, as after a factory installation, and
    # the other way round.
    absent = {name: b"" for name in parts}
    (output / "super-a.img").write_bytes(sparse(super_image([everything, absent])))
    (output / "super-b.img").write_bytes(
        sparse(super_image([{**absent, "system": bytes(BLOCK * 8)}, everything]))
    )
    (output / "super-stale.img").write_bytes(super_image([absent, everything], stale=True))
    # Every partition claims every extent.
    greedy = [("system", [(8, 1, 0)] * 2000)] + [(f"p{index}", []) for index in range(100)]
    table = bytearray(lp_table(greedy, 1 << 21))
    for index in range(1, 101):
        struct.pack_into("<II", table, 256 + index * 52 + 40, 0, 2000)
    table[48:80] = hashlib.sha256(table[256:]).digest()
    table[12:44] = bytes(32)
    table[12:44] = hashlib.sha256(table[:256]).digest()
    greedy_super = bytearray(super_image([{"system": bytes(BLOCK)}]))
    greedy_super[12288 : 12288 + 131072] = bytes(table).ljust(65536, b"\0") * 2
    (output / "super-greedy.img").write_bytes(greedy_super)
    pieces = output / "pieces"
    pieces.mkdir()
    blocks = len(whole) // BLOCK
    for index in range(12):
        first, last = blocks * index // 12, blocks * (index + 1) // 12
        (pieces / f"super.img_sparsechunk.{index}").write_bytes(sparse(whole, first, last))
    fastboot = {
        "phone_images_V1/images/super.img": sparse(whole),
        "phone_images_V1/images/boot.img": everything["boot"],
        "phone_images_V1/flash_all.sh": b"#!/bin/sh\n",
    }
    (output / "fastboot.tgz").write_bytes(gzip.compress(tar(fastboot), 1))

    samsung = tar(
        {"boot.img.lz4": lz4(everything["boot"]), "super.img.lz4": lz4(sparse(whole))},
        tarfile.USTAR_FORMAT,
    )
    line = f"{hashlib.md5(samsung).hexdigest()}  AP_TEST.tar\n".encode()
    (output / "AP_TEST.tar.md5").write_bytes(samsung + line)
    wrong = bytearray(samsung)
    # In the first member, which nothing else would look at.
    wrong[700] ^= 1
    (output / "AP_WRONG.tar.md5").write_bytes(bytes(wrong) + line)
    prism = ext4(work / "prism.img", write(work / "prism", filler(3)), 4096, "-b", "4096")
    (output / "expected" / "prism.img").write_bytes(prism)
    carrier = tar(
        {"prism.img.lz4": lz4(sparse(prism), linked=True), "cache.img.lz4": lz4(bytes(BLOCK))}
    )
    carrier += f"{hashlib.md5(carrier).hexdigest()}  CSC_TEST.tar\n".encode()
    home = tar({"prism.img.lz4": lz4(sparse(bytes(BLOCK * 4)))})
    archive(
        output / "samsung.zip",
        {
            "AP_TEST.tar.md5": samsung + line,
            "BL_TEST.tar.md5": b"not a tar",
            "HOME_CSC_TEST.tar.md5": home,
            "CSC_TEST.tar.md5": carrier,
        },
    )

    updates = {"META-INF/com/android/metadata": metadata, "boot.img": everything["boot"]}
    for name in ("system", "product", "system_ext"):
        updates[f"{name}.transfer.list"], new = transfer(parts[name])
        updates[f"{name}.new.dat.br"] = brotli(new)
        updates[f"{name}.patch.dat"] = b""
    archive(output / "blocks.zip", updates, stored=("system.new.dat.br",))
    archive(
        output / "blocks-delta.zip",
        {
            "system.transfer.list": b"4\n10\n0\n0\nmove 00 2,0,1 1 2,1,2\n",
            "system.new.dat.br": brotli(bytes(BLOCK)),
        },
    )

    inner = io.BytesIO()
    with zipfile.ZipFile(inner, "w", zipfile.ZIP_DEFLATED) as images:
        images.writestr("system.img", sparse(system))
        images.writestr("system_ext.img", system_ext)
        images.writestr("product_a.img", sparse(product))
        images.writestr("vendor.img", sparse(vendor))
        images.writestr("vbmeta.img", b"AVB0" + bytes(100))
    outer = {"phone/image-phone.zip": inner.getvalue(), "phone/flash-all.sh": b"#\n"}
    archive(output / "factory.zip", outer)

    slots = {
        "product_b.img": prism,
        "system_b.img": b"",
        "system_a.img": system,
        "system_ext_a.img": system_ext,
        "product_a.img": product,
    }
    archive(output / "slots.zip", slots)
    # The first slot is there without a system.
    archive(
        output / "slots-second.zip",
        {
            "system_a.img": bytes(BLOCK * 8),
            "product_a.img": prism,
            "system_b.img": system,
            "system_ext_b.img": system_ext,
            "product_b.img": product,
        },
    )
    unpacked = output / "unpacked"
    write(unpacked, slots)
    archive(output / "vendor.zip", {"vendor.img": vendor, "boot.img": everything["boot"]})

    generic = system_tree(
        work / "generic",
        props(37, "17", ro__lineage__build__version="24.0"),
        extra={
            "system/product/etc/build.prop": build_prop({"ro.product.product.brand": "Lineage"}),
            "system/product/app/Browser/Browser.apk": b"x",
            "system/system_ext/etc/build.prop": build_prop({"c": "d"}),
        },
    )
    gsi = ext4(work / "gsi.img", generic, 24576, "-b", "4096")
    (output / "expected" / "gsi.img").write_bytes(gsi)
    (output / "gsi.img").write_bytes(gsi)
    (output / "lineage-24-gsi.img.gz").write_bytes(gzip.compress(gsi, 1) + gzip.compress(b"", 1))
    (output / "lineage-24-gsi.img.xz").write_bytes(lzma.compress(gsi, preset=1))
    run(
        "xz",
        "-1",
        "-T2",
        "--block-size=1MiB",
        "-k",
        "-f",
        "--suffix=.blocks.xz",
        output / "gsi.img",
    )
    (output / "gsi.img.zst").write_bytes(zstd(gsi[: 5 << 20]) + zstd(gsi[5 << 20 :]))
    archive(
        output / "gsi.zip", {"system.img": gsi, "vbmeta.img": bytes(4096), "build.prop": b"a=b\n"}
    )
    truncated = gzip.compress(gsi, 1)
    (output / "truncated.img.gz").write_bytes(truncated[: len(truncated) // 2])

    # Blocks larger than the guest's pages.
    large_blocks = bytearray(system)
    large_blocks[1024 + 12] = 14
    (output / "large-blocks.img").write_bytes(large_blocks)
    # The mapping alone is not enough for init.
    partial = system_tree(
        work / "partial",
        props(37, "17"),
        mapping=False,
        extra={"system/etc/selinux/mapping/202604.cil": text(20000)},
    )
    (output / "no-genfs.img").write_bytes(erofs(work / "no-genfs.img", partial))
    old = system_tree(
        work / "old", props(33, "13", ro__build__version__oneui="50100"), mapping=False
    )
    (output / "old.img").write_bytes(erofs(work / "old.img", old, "-zlzma"))
    foreign = system_tree(work / "foreign", {**props(37, "17"), "ro.product.cpu.abilist": "x86_64"})
    (output / "x86.img").write_bytes(erofs(work / "x86.img", foreign))
    # A system for 64-bit programs alone, one that kept only a part of the other
    # half, one with both halves but a script for the 64-bit zygote alone, and one
    # with all of both.
    for name, linker, zygote in (
        ("only64", False, False),
        ("only64-linker", True, False),
        ("only64-zygote", False, True),
        ("only64-script", True, True),
        ("both", True, True),
    ):
        properties = props(37, "17")
        if name != "only64":
            properties["ro.product.cpu.abilist"] = "arm64-v8a,armeabi-v7a,armeabi"
        reader = {"system/product/app/TalkBack/TalkBack.apk": b"x"} if name == "both" else {}
        tree = programs(
            system_tree(work / name, properties, extra=reader), linker=linker, zygote=zygote
        )
        kinds = ("64",) if name in ("only64", "only64-script") else ("64", "64_32")
        write(tree / "system/etc/init/hw", {f"init.zygote{kind}.rc": b"#" for kind in kinds})
        image = output / f"{name}.img"
        if name == "only64-zygote":
            ext4(image, tree, 24576, "-b", "4096")
        else:
            erofs(image, tree, "-zlz4hc")
    unknown = system_tree(work / "unknown", {"nothing": "here", "sys.use_memfd": "true", "ro.config.low_ram": "true"})
    (output / "unknown.img").write_bytes(erofs(work / "unknown.img", unknown))

    encrypted_zip(output / "encrypted.zip")
    (output / "phone.ozip").write_bytes(b"OPPOENCRYPT!" + bytes(1000))
    (output / "photo.jpg").write_bytes(RANDOM.randbytes(50_000))
    archive(output / "documents.zip", {"letter.txt": text(5000)})
    wrong_crc = bytearray((output / "gsi.zip").read_bytes())
    wrong_crc[wrong_crc.index(b"PK\x01\x02") + 16] ^= 1
    (output / "gsi-wrong.zip").write_bytes(wrong_crc)
    # Streams for the decompressors' own tests.
    sample = text(3_000_000) + RANDOM.randbytes(200_000) + bytes(500_000)
    streams = output / "streams"
    streams.mkdir()
    (streams / "sample").write_bytes(sample)
    compressor = zlib.compressobj(6, zlib.DEFLATED, -15)
    (streams / "sample.deflate").write_bytes(compressor.compress(sample) + compressor.flush())
    (streams / "sample.gz").write_bytes(gzip.compress(sample))
    (streams / "sample.xz").write_bytes(lzma.compress(sample))
    (streams / "sample.zst").write_bytes(zstd(sample))
    (streams / "sample.br").write_bytes(brotli(sample))
    (streams / "sample.lz4").write_bytes(lz4(sample))
    (streams / "sample-linked.lz4").write_bytes(lz4(sample, linked=True, block=4))
    shutil.rmtree(work / "their-vendor")
    modules(output / "modules", work / "modules")


if __name__ == "__main__":
    main()
