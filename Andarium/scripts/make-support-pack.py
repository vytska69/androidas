#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Make the support pack Andarium carries: the vendor side of a virtual machine.

The application bundles no Android system. A person imports firmware, and the
application writes a system disk from it and from this pack, which comes from the
accepted release:

  init_boot.img  first-stage init, with an fstab that also takes ext4 and the
                 extra partitions of phone makers;
  recovery.img   the release's, unchanged;
  vendor.img     the release's, unchanged;
  odm.img        the release's with the files of Andarium/support-pack/ added and
                 the precompiled SELinux policy of the release's system emptied,
                 for the import to fill with the one of the system it takes, and
                 with the release's eSpeak NG in /odm/app, the voice of the first
                 start;
  odm_screen_reader.img  the same with the release's TalkBack too, for a firmware
                 that has no screen reader; it takes the place of odm;
  empty.img      an EROFS image without a file, for a partition the firmware
                 does not have;
  kernel-command-line.txt  the release's, unchanged;
  support.json   the contents and what a system disk must hold.

First-stage init waits for every partition its fstab names and gives up without
one of them, `nofail` or not: `nofail` covers a mount that fails, not a partition
that is missing (AOSP init/block_dev_initializer.cpp, InitDevices). So the disk
must have every name that support.json lists in `partitions` or
`optional_partitions` and system, system_ext and product; the writer uses
empty.img for each one the firmware lacks.

The same release gives the same pack, byte for byte. `--verify` makes it again
and compares.
"""

from __future__ import annotations

__import__("sys").dont_write_bytecode = True

import argparse
import contextlib
import hashlib
import json
import mmap
import re
import shutil
import stat
import struct
import sys
import tempfile
from dataclasses import replace
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
for _tools in (
    ROOT / "android/lineage-24/tools",
    ROOT / "kernel/common/artifacts",
    HERE,
):
    sys.path.insert(0, str(_tools))
import android_image  # noqa: E402
import contract_checks  # noqa: E402
import small_erofs  # noqa: E402

SOURCES = ROOT / "Andarium/support-pack"
DEFAULT_ACCEPTANCE = ROOT / "android/lineage-24/metadata/accepted-release.env"
DEFAULT_RELEASES = ROOT / ".build/android/releases"
DEFAULT_OUTPUT = ROOT / ".build/andarium-support"
SCHEMA = 1
DESCRIPTION = "support.json"
COMMAND_LINE = "kernel-command-line.txt"
COPIED = ("recovery", "vendor")
SYSTEM_LABEL = b"u:object_r:system_file:s0"
FSTAB = "first_stage_ramdisk/system/etc/fstab.uml"
BY_NAME = "/dev/block/by-name/"
FILESYSTEMS = ("erofs", "ext4")
REQUIRED_SYSTEM = "system"
REPLACEABLE = ("system_ext", "product")
# Partitions of phone makers and where their systems expect them. /mnt/vendor is
# a directory first-stage init makes; every other mount point has to exist in the
# imported system's root, which is read-only, and is skipped where it does not.
OPTIONAL = {
    "mi_ext": ("/mnt/vendor/mi_ext", "/mi_ext"),
    "mi_product": ("/mnt/vendor/mi_product",),
    "my_product": ("/my_product",),
    "my_engineering": ("/my_engineering",),
    "my_company": ("/my_company",),
    "my_carrier": ("/my_carrier",),
    "my_region": ("/my_region",),
    "my_heytap": ("/my_heytap",),
    "my_stock": ("/my_stock",),
    "my_preload": ("/my_preload",),
    "my_bigball": ("/my_bigball",),
    "my_manifest": ("/my_manifest",),
    "prism": ("/prism",),
    "optics": ("/optics",),
}
# A partition the fstab does not name. HyperOS's init waits five seconds for it at
# every start (fs_mgr/xiaomi/mipatch_mount_helper.cpp) and mounts it itself. In the
# empty image it finds no metadata.json, which ends as it does without the
# partition. Not in the fstab: a mount from there would pass over init's own check
# of a patch's signature.
PATCHES = "mipatch"
# The modules (APEX) that the imported system holds compressed, which the import
# unpacks (UnpackedModules.swift). Each folder of the partition is a whole one and
# is bound over the system's folder of the same modules, the second place being that
# of a system that holds the partition in itself. This is done here, before the
# first apexd: apexd and init remember between two starts whether a system has
# compressed modules, so every apexd of every start has to see the same ones. An
# overlay is no way to do it: first-stage init refuses one there on a user build.
#
# A bind of a folder that is not there fails, which nofail lets pass: that is so
# with the empty image, and for a partition without compressed modules. So does one
# whose mount point has a link in its path.
MODULES = "apex_unpacked"
MODULES_MOUNT = "/mnt/vendor/apex_unpacked"
MODULES_FOLDERS = {
    "system": ("/system/apex",),
    "system_ext": ("/system_ext/apex", "/system/system_ext/apex"),
    "product": ("/product/apex", "/system/product/apex"),
}
# Properties the release sets in product or system_ext, which an imported system
# replaces, and whose lack the virtual hardware does not survive: a call into the
# audio HAL takes longer than the default watchdog allows, and the HAL has no MMAP.
#
# The last one is about the applications of a phone's maker that always run and
# need the maker's own HALs. Each crashes at its start, for ever, and Android
# restarts the whole system for five crashes in a minute of such an application
# (CrashRecovery: RescueParty.java, PackageWatchdog.java), except on a userdebug
# build. Below 50, the impact of a restart, it does what helps without one; its
# rescue from a system server that does not stay up is another path and remains.
# HyperOS overwrites this value; init.imported.rc has what it heeds.
#
# apexd.config.use_fiemap is a setting of the release's product partition too: apexd
# cannot pin a module on this data partition (lineage_andarium.mk), and with it off
# init always keeps two mount namespaces. Without it a start whose modules were all
# unpacked makes the next one activate every module before the data partition is
# there (apexd.cpp and init/apex_init_util.cpp, mount_before_data), which another
# system with compressed ones on the same data disk does not survive.
#
# ro.hw_timeout_multiplier is the launcher's 3 or 5 (android_boot.hpp) otherwise,
# which fits the release and its translated code. The first start of another system
# keeps the system server's main thread for longer than the 5 minutes the 5 allows,
# and Watchdog.java then kills it, so that Android starts all over. This file is
# read before the vendor's init copies the launcher's value, and a ro. property
# keeps its first one.
#
# A property here must have a label that the vendor's init may set, by the
# platform's policy or by odm_sepolicy.cil.
ODM_PROPERTIES = {
    "aaudio.mmap_exclusive_policy": "1",
    "aaudio.mmap_policy": "1",
    "apexd.config.use_fiemap": "false",
    "audio.timecheck.second_chance_duration_ms": "200000",
    "audio.timecheck.timeout_duration_ms": "300000",
    # The system interface is on the screen at every moment and HyperOS ships no
    # machine code for it that this machine accepts, so without this it is drawn by
    # the interpreter. Dexopter.adjustCompilerFilter reads this filter for SystemUI
    # alone; "speed" compiles all of its code to native. init.compile.rc holds it at
    # "verify" across the start so the start is not spent compiling, and restores
    # "speed" at sys.boot_completed, when compile.sh and ART's service do the work in
    # the background. Read before the zygote from odm's build.prop, not set later.
    "dalvik.vm.systemuicompilerfilter": "speed",
    "persist.device_config.configuration.major_user_impact_level_threshold": "50",
    "ro.hw_timeout_multiplier": "10",
}
# What a vendor side for a system without 32-bit support has instead (AOSP
# core_64_bit_only.mk and sysprop.mk). The lines are comments here: the import
# puts spaces in place of the mark for such a system (Only64Bit.swift). The odm
# file is read after the vendor's, by the same rules for what it may set, and the
# last line of a name counts.
#
# ro.mediaserver.64b.enable picks the init script of the media server on systems
# with Qualcomm's mediaserver_dynamic_QCOM.rc (HyperOS); without it they start
# /system/bin/mediaserver32, which a system without 32-bit support does not have.
# AOSP does not read it, and the systems that do let vendor_init set it; on
# another one init logs that it may not, and goes on.
ODM_64_BIT_MARK = "#only-64-bit "
ODM_64_BIT_PROPERTIES = {
    "ro.mediaserver.64b.enable": "true",
    "ro.odm.product.cpu.abilist": "arm64-v8a",
    "ro.odm.product.cpu.abilist32": "",
    "ro.vendor.product.cpu.abilist": "arm64-v8a",
    "ro.vendor.product.cpu.abilist32": "",
    "ro.zygote": "zygote64",
}
# The release's speech engine with its library, which the package manager expects
# beside the application, and its screen reader, by their place in the odm image.
# The engine is in both images, for a firmware's own voice said its first word two
# minutes after the start. Its priority is below that of Google's, so applications
# keep Google's where no voice is chosen (TtsEngines.java); screen-reader.sh chooses.
#
# /odm/app is one of the directories the package manager scans in every system (AOSP
# PackagePartitions.java), and the label is the one of the platform's own
# file_contexts for it, which applications and the package manager may read.
#
# Of the files precompiled for the release's own system the .vdex holds what the
# check of the code found, and ART takes it by itself in another system with the
# same applications: it compares the code's checksums, and what the check assumed
# of other classes when it loads one (oat_file_assistant.cc, OatFileInfoBackedByVdex;
# vdex_file.cc, ComputeClassStatus). So the reader need not wait for the check at
# its first start. The .odex names the release's paths and is left out.
READER = "odm_screen_reader"
READER_SOURCE = "product"
VOICE_FILES = {
    "app/eSpeakNG/eSpeakNG.apk": "app/eSpeakNG/eSpeakNG.apk",
    "app/eSpeakNG/lib/arm64/libttsespeak.so": "lib64/libttsespeak.so",
    "app/eSpeakNG/oat/arm64/eSpeakNG.vdex": "app/eSpeakNG/oat/arm64/eSpeakNG.vdex",
}
READER_FILES = {
    "app/TalkBack/TalkBack.apk": "app/TalkBack/TalkBack.apk",
    "app/TalkBack/oat/arm64/TalkBack.vdex": "app/TalkBack/oat/arm64/TalkBack.vdex",
}
READER_LABEL = b"u:object_r:vendor_app_file:s0"
# The licences of the release's product partition, the applications' among them.
READER_NOTICE = ("etc/NOTICE-screen-reader.xml.gz", "etc/NOTICE.xml.gz")
# The lights HAL, without which the system server of HyperOS ends at every start
# (light.cpp), in both odm images. The labels are the platform's for /odm/bin and the
# vendor policy's for a lights HAL, which init starts in that HAL's own domain.
LIGHT = "android.hardware.light-service.andarium"
LIGHT_PROGRAM = f"bin/hw/{LIGHT}"
LIGHT_LABEL = b"u:object_r:hal_light_default_exec:s0"
PROGRAMS_LABEL = b"u:object_r:vendor_file:s0"
# What both odm images gain, by its place there. What turns the screen reader on
# serves a firmware's own as well as the added one.
IMPORTED = {
    "etc/boot-animation.sh": "boot-animation.sh",
    "etc/boot-log.sh": "boot-log.sh",
    "etc/compile.sh": "compile.sh",
    "etc/hyperos/sysconfig/hyperos_hardware.xml": "hyperos_hardware.xml",
    f"etc/init/{LIGHT}.rc": f"light/{LIGHT}.rc",
    "etc/init/init.boot-log.rc": "init.boot-log.rc",
    "etc/init/init.compile.rc": "init.compile.rc",
    "etc/init/init.imported.rc": "init.imported.rc",
    "etc/init/init.screen-reader.rc": "init.screen-reader.rc",
    "etc/screen-reader.sh": "screen-reader.sh",
    "etc/sysconfig/imported_hardware.xml": "imported_hardware.xml",
    f"etc/vintf/manifest/{LIGHT}.xml": f"light/{LIGHT}.xml",
}
# An empty directory, which init.imported.rc mounts over what an imported system
# must not find. Every domain may read one with the label of odm's etc.
ABSENT = "etc/absent"
# The overlay that takes the wait for the wallpaper out of the start, by its place
# in both odm images. Its sources and the way it is made are beside it. The label
# is the platform's for /odm/overlay, which the zygote and the system server read.
OVERLAY = "overlay/AndariumBootOverlay.apk"
OVERLAY_SOURCE = "boot-overlay/AndariumBootOverlay.apk"
OVERLAY_LABEL = b"u:object_r:vendor_overlay_file:s0"
PRECOMPILED = "etc/selinux/precompiled_sepolicy"
PRECOMPILED_FILES = (
    PRECOMPILED,
    *(
        f"{PRECOMPILED}.{part}_sepolicy_and_mapping.sha256"
        for part in ("plat", "system_ext", "product")
    ),
)


class PackError(Exception):
    pass


def load_json(path: Path) -> dict:
    return contract_checks.load_json_object(path, PackError)


def patched_fstab(original: bytes) -> bytes:
    """The release's first-stage fstab with the lines of the imported partitions.

    First-stage init tries consecutive lines of one mount point in order until one
    mounts, so the EROFS line and the ext4 line of a partition stay together. A
    system that holds product or system_ext in itself has a link in their place or
    a skip_mount.cfg; the link fails the mount, which nofail lets pass.
    """
    lines = []
    replaced = []
    for line in original.decode("utf-8").splitlines():
        fields = line.split()
        name = fields[0].removeprefix(BY_NAME) if fields else ""
        if name not in (REQUIRED_SYSTEM, *REPLACEABLE):
            lines.append(line)
            continue
        if fields[1:] != [f"/{name}", "erofs", "ro", "wait,first_stage_mount"]:
            raise PackError(f"the release's fstab mounts {name} in an unknown way: {line}")
        flags = fields[4] + ("" if name == REQUIRED_SYSTEM else ",nofail")
        lines += [f"{fields[0]} {fields[1]} {kind} ro {flags}" for kind in FILESYSTEMS]
        replaced.append(name)
    if sorted(replaced) != sorted((REQUIRED_SYSTEM, *REPLACEABLE)):
        raise PackError(
            f"the release's fstab does not mount each system partition once: {replaced}"
        )
    lines.append(
        "# Partitions of phone makers; an empty image stands for each one a firmware lacks."
    )
    for name, mount_points in OPTIONAL.items():
        for mount_point in mount_points:
            lines += [
                f"{BY_NAME}{name} {mount_point} {kind} ro wait,first_stage_mount,nofail"
                for kind in FILESYSTEMS
            ]
    lines += [
        "# The modules the import unpacked, over the system's folders of them.",
        f"{BY_NAME}{MODULES} {MODULES_MOUNT} erofs ro wait,first_stage_mount,nofail",
    ]
    for folder, mount_points in MODULES_FOLDERS.items():
        lines += [
            f"{MODULES_MOUNT}/{folder} {mount_point} none bind first_stage_mount,nofail"
            for mount_point in mount_points
        ]
    return ("\n".join(lines) + "\n").encode("utf-8")


def replace_in_newc(archive: bytes, name: str, change) -> bytes:
    """An uncompressed newc archive with one file's bytes changed and every other
    byte before the trailer kept."""
    header = android_image.NEWC_HEADER_SIZE
    offset = 0
    found = None
    while True:
        head = archive[offset : offset + header]
        if len(head) != header or head[:6] != b"070701":
            raise PackError("the ramdisk is not an uncompressed newc archive")
        size, name_size = int(head[54:62], 16), int(head[94:102], 16)
        entry = archive[offset + header : offset + header + name_size - 1].decode("utf-8")
        start = offset + android_image.align4(header + name_size)
        end = start + android_image.align4(size)
        if entry == "TRAILER!!!":
            break
        if entry == name:
            if found is not None:
                raise PackError(f"the ramdisk holds {name} twice")
            found = (offset, start, size, end)
        offset = end
    if any(archive[end:]):
        raise PackError("the ramdisk has data after its trailer")
    if found is None:
        raise PackError(f"the ramdisk has no {name}")
    offset, start, size, after = found
    data = change(archive[start : start + size])
    new = (
        archive[: offset + 54]
        + f"{len(data):08x}".encode("ascii")
        + archive[offset + 62 : start]
        + data
        + bytes(-len(data) % 4)
        + archive[after:end]
    )
    return new + bytes(-len(new) % 256)


def patched_init_boot(image: bytes) -> bytes:
    """The kernel-less boot image v4 with the fstab of its ramdisk replaced."""
    page = android_image.BOOT_PAGE_SIZE
    if image[:8] != b"ANDROID!" or len(image) <= page:
        raise PackError("init_boot is not an Android boot image")
    kernel, ramdisk, _, header = struct.unpack_from("<4I", image, 8)
    version = struct.unpack_from("<I", image, 40)[0]
    signature = struct.unpack_from("<I", image, 1580)[0]
    if (kernel, header, version, signature) != (0, 1584, 4, 0):
        raise PackError("init_boot is not an unsigned version 4 image without a kernel")
    if any(image[page + ramdisk :]):
        raise PackError("init_boot has data after its ramdisk")
    archive = replace_in_newc(image[page : page + ramdisk], FSTAB, patched_fstab)
    head = bytearray(image[:page])
    struct.pack_into("<I", head, 12, len(archive))
    return bytes(head) + archive + bytes(-len(archive) % page)


class Window:
    """The bytes of one partition in the mapped system disk."""

    def __init__(self, disk: mmap.mmap, start: int, size: int) -> None:
        self.disk, self.start, self.size = disk, start, size

    def __getitem__(self, part: slice) -> bytes:
        first, last = max(part.start or 0, 0), min(part.stop, self.size)
        return self.disk[self.start + first : self.start + last] if first < last else b""


def application_files(product: Window, wanted: dict[str, str]) -> dict[str, small_erofs.Node]:
    """What an odm image gets of the release's applications: the files are copied
    as the product partition stores them, without unpacking them."""
    files = {}
    for path, source in wanted.items():
        node = small_erofs.take(product, source)
        if node.kind != stat.S_IFREG or node.data is None and node.stored is None:
            raise PackError(f"the release's {READER_SOURCE} has no usable {source}")
        files[path] = replace(node, xattrs={"security.selinux": READER_LABEL})
        for parent in map(str, Path(path).parents[:-1]):
            files[parent] = small_erofs.Node(
                stat.S_IFDIR | 0o755,
                mtime=node.mtime,
                xattrs={"security.selinux": READER_LABEL},
            )
    path, source = READER_NOTICE
    files[path] = small_erofs.take(product, source)
    return files


def patched_odm(image: bytes, added: dict[str, small_erofs.Node]) -> bytes:
    """The odm image with the pack's script, policy and properties, and with the
    given applications."""
    nodes = small_erofs.read(image)
    # The policy compiled for the release's own system matches no other, and init
    # would load it, without the rules added here, for a system with the same hashes.
    # Empty hashes match no system, so init compiles the policy unless the import has
    # filled the files (PrecompiledPolicy.swift).
    if missing := sorted(set(PRECOMPILED_FILES) - nodes.keys()):
        raise PackError(f"the release's odm has no {missing[0]}")
    policy, properties = "etc/selinux/odm_sepolicy.cil", "etc/build.prop"
    for path in ("etc", policy, properties):
        if path not in nodes:
            raise PackError(f"the release's odm has no {path}")
    if nodes[policy].data is None or nodes[properties].data is None:
        raise PackError("a file of the release's odm that the pack changes is compressed")

    def file_like(path: str, mode: int, data: bytes | None) -> small_erofs.Node:
        near = nodes[path]
        return small_erofs.Node(mode, 0, 0, near.mtime, dict(near.xattrs), data)

    def grown(path: str, more: bytes) -> small_erofs.Node:
        node = nodes[path]
        return file_like(path, node.mode, (node.data or b"").rstrip(b"\n") + b"\n" + more)

    for path in PRECOMPILED_FILES:
        node = nodes[path]
        nodes[path] = small_erofs.Node(
            node.mode, node.uid, node.gid, node.mtime, dict(node.xattrs), b""
        )
    values = "".join(f"{name}={value}\n" for name, value in sorted(ODM_PROPERTIES.items()))
    values += "".join(
        f"{ODM_64_BIT_MARK}{name}={value}\n" for name, value in ODM_64_BIT_PROPERTIES.items()
    )
    for name in ODM_PROPERTIES:
        if re.search(rf"^{re.escape(name)}=".encode(), nodes[properties].data, re.MULTILINE):
            raise PackError(f"the release's odm sets {name} itself")
    if taken := sorted(nodes.keys() & {*IMPORTED, ABSENT, OVERLAY, LIGHT_PROGRAM}):
        raise PackError(f"the release's odm has a {taken[0]}")
    nodes[policy] = grown(policy, (SOURCES / "odm_sepolicy.cil").read_bytes())
    nodes[properties] = grown(
        properties, f"# from Andarium/scripts/make-support-pack.py\n{values}".encode()
    )
    for path, source in IMPORTED.items():
        for parent in map(str, Path(path).parents[:-1]):
            nodes.setdefault(parent, file_like("etc", stat.S_IFDIR | 0o755, None))
        nodes[path] = file_like("etc", stat.S_IFREG | 0o644, (SOURCES / source).read_bytes())
    nodes[ABSENT] = file_like("etc", stat.S_IFDIR | 0o755, None)
    for path, mode, label, source in (
        (str(Path(OVERLAY).parent), stat.S_IFDIR | 0o755, OVERLAY_LABEL, None),
        (OVERLAY, stat.S_IFREG | 0o644, OVERLAY_LABEL, OVERLAY_SOURCE),
        ("bin", stat.S_IFDIR | 0o755, PROGRAMS_LABEL, None),
        ("bin/hw", stat.S_IFDIR | 0o755, PROGRAMS_LABEL, None),
        (LIGHT_PROGRAM, stat.S_IFREG | 0o755, LIGHT_LABEL, f"light/{LIGHT}"),
    ):
        data = None if source is None else (SOURCES / source).read_bytes()
        node = replace(file_like("etc", mode, data), xattrs={"security.selinux": label})
        nodes.setdefault(path, node)
    if taken := sorted(nodes.keys() & added.keys()):
        raise PackError(f"the release's odm has a {taken[0]}")
    nodes |= added
    path = READER_NOTICE[0]
    nodes[path] = replace(nodes[path], xattrs=dict(nodes["etc"].xattrs))
    return small_erofs.write(nodes)


def empty_image() -> bytes:
    root = small_erofs.Node(stat.S_IFDIR | 0o755, xattrs={"security.selinux": SYSTEM_LABEL})
    return small_erofs.write({"": root})


def partition(partitions: dict[str, dict], name: str) -> dict:
    if name not in partitions:
        raise PackError(f"the release has no partition {name}")
    return partitions[name]


def extract(release: Path, entry: dict, output: Path | None) -> None:
    """Copies a partition out of the system disk, against the layout's digest;
    without an output it is only checked."""
    name = entry["name"]
    digest = hashlib.sha256()
    with (release / "guest/system.img").open("rb") as disk:
        disk.seek(entry["start_bytes"])
        left = entry["image_bytes"]
        with contextlib.nullcontext() if output is None else output.open("wb") as copy:
            while left:
                block = disk.read(min(left, 1 << 22))
                if not block:
                    raise PackError(f"the system disk ends inside {name}")
                digest.update(block)
                if copy is not None:
                    copy.write(block)
                left -= len(block)
    if digest.hexdigest() != entry["sha256"]:
        raise PackError(f"{name} does not match the digest in the release's layout")


def applications(release: Path, entry: dict) -> tuple[dict, dict]:
    """The voice alone, and the voice with the screen reader."""
    extract(release, entry, None)
    with (
        (release / "guest/system.img").open("rb") as disk,
        mmap.mmap(disk.fileno(), 0, access=mmap.ACCESS_READ) as mapped,
    ):
        product = Window(mapped, entry["start_bytes"], entry["image_bytes"])
        return (
            application_files(product, VOICE_FILES),
            application_files(product, VOICE_FILES | READER_FILES),
        )


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for block in iter(lambda: handle.read(1 << 22), b""):
            digest.update(block)
    return digest.hexdigest()


def make(release: Path, output: Path) -> dict:
    """Writes the pack into the empty directory `output`; returns its description."""
    manifest = load_json(release / "release-manifest.json")
    if manifest.get("acceptance") != "accepted":
        raise PackError("the release is not accepted")
    android = manifest.get("android")
    if not isinstance(android, dict):
        raise PackError("the release's manifest has no android section")
    layout = load_json(release / "guest/partition-layout.json")
    try:
        partitions = {entry["name"]: entry for entry in layout["system_disk"]["partitions"]}
        for name in COPIED:
            extract(release, partition(partitions, name), output / f"{name}.img")
        voice, reader = applications(release, partition(partitions, READER_SOURCE))
        for name in ("init_boot", "odm"):
            path = output / f"{name}.img"
            extract(release, partition(partitions, name), path)
            original = path.read_bytes()
            if name == "odm":
                path.write_bytes(patched_odm(original, voice))
                (output / f"{READER}.img").write_bytes(patched_odm(original, reader))
            else:
                path.write_bytes(patched_init_boot(original))
    except (KeyError, TypeError) as error:
        raise PackError(f"the release's partition layout lacks {error}") from error
    except small_erofs.ErofsError as error:
        raise PackError(f"the release's images: {error}") from error
    (output / "empty.img").write_bytes(empty_image())
    shutil.copyfile(release / "boot" / COMMAND_LINE, output / COMMAND_LINE)
    names = ("init_boot", "recovery", "vendor", "odm", READER, "empty")
    description = {
        "schema": SCHEMA,
        "source_release_id": manifest.get("release_id"),
        "sdk": android.get("sdk"),
        "vendor_api": android.get("vendor_api_level"),
        "partitions": [
            {
                "name": name,
                "file": f"{name}.img",
                "size": (output / f"{name}.img").stat().st_size,
                "sha256": sha256_file(output / f"{name}.img"),
            }
            for name in names
        ],
        "optional_partitions": [*OPTIONAL, PATCHES, MODULES],
    }
    for key in ("source_release_id", "sdk", "vendor_api"):
        if not description[key]:
            raise PackError(f"the release's manifest does not state {key}")
    (output / DESCRIPTION).write_text(json.dumps(description, indent=2) + "\n", encoding="utf-8")
    return description


def pack_files(pack: Path) -> dict[str, tuple[int, str]]:
    """Name, size and digest of everything in a pack, which holds plain files only."""
    if pack.is_symlink() or not pack.is_dir():
        raise PackError(f"{pack} is not a directory")
    result = {}
    for path in sorted(pack.iterdir()):
        if path.is_symlink() or not path.is_file():
            raise PackError(f"{path} is not a plain file")
        result[path.name] = (path.stat().st_size, sha256_file(path))
    return result


def differences(ours: dict, theirs: dict) -> list[str]:
    return sorted(
        name for name in ours.keys() | theirs.keys() if ours.get(name) != theirs.get(name)
    )


def verify(release: Path, pack: Path) -> None:
    """The pack is what the release and this checkout make."""
    with tempfile.TemporaryDirectory(prefix="andarium-support.") as scratch:
        make(release, Path(scratch))
        differing = differences(pack_files(Path(scratch)), pack_files(pack))
    if differing:
        raise PackError(f"{pack} is not the pack of this release: {', '.join(differing)}")


def accepted_release(acceptance: Path, releases: Path) -> Path:
    values = contract_checks.parse_assignments(acceptance, PackError)
    return releases / values["LINEAGE24_ACCEPTED_DIRECTORY_NAME"]


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument(
        "--release", type=Path, help="the installed release (default: the accepted one)"
    )
    parser.add_argument("--out", type=Path, default=DEFAULT_OUTPUT, help="the pack's directory")
    parser.add_argument("--verify", action="store_true", help="check the pack at --out instead")
    options = parser.parse_args(argv)
    try:
        release = options.release or accepted_release(DEFAULT_ACCEPTANCE, DEFAULT_RELEASES)
        if options.verify:
            verify(release, options.out)
            print(f"{options.out} is the pack of {release.name}")
            return 0
        options.out.parent.mkdir(parents=True, exist_ok=True)
        scratch = Path(tempfile.mkdtemp(prefix=f".{options.out.name}.", dir=options.out.parent))
        try:
            description = make(release, scratch)
            scratch.chmod(0o755)
            if options.out.is_symlink() or options.out.is_file():
                raise PackError(f"{options.out} is not a directory")
            if options.out.exists():
                shutil.rmtree(options.out)
            scratch.rename(options.out)
        finally:
            shutil.rmtree(scratch, ignore_errors=True)
    except (OSError, KeyError, ValueError, PackError) as error:
        print(f"make-support-pack.py: {error}", file=sys.stderr)
        return 1
    total = sum(entry["size"] for entry in description["partitions"])
    print(f"{options.out}: support pack of {description['source_release_id']}, {total} bytes")
    return 0


if __name__ == "__main__":
    sys.exit(main())
