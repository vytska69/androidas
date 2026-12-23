#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Andarium/scripts/make-support-pack.py makes the vendor side of a virtual
machine from an accepted release.

The release here is synthetic: small partitions with the shapes the script
reads (a kernel-less boot image v4 with an uncompressed ramdisk, an EROFS odm)
packed as its layout says, with the first-stage fstab the real one is built from.
"""

from __future__ import annotations

__import__("sys").dont_write_bytecode = True

import hashlib
import importlib.util
import json
import re
import shutil
import stat
import struct
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPOSITORY = Path(__file__).resolve().parents[3]
SCRIPT = REPOSITORY / "Andarium/scripts/make-support-pack.py"
SOURCES = REPOSITORY / "Andarium/support-pack"
RELEASE_FSTAB = REPOSITORY / "android/lineage-24/overlay/config/fstab.uml"
sys.path.insert(0, str(REPOSITORY / "Andarium/scripts"))
sys.path.insert(0, str(REPOSITORY / "android/lineage-24/tools"))
import android_image  # noqa: E402
import small_erofs  # noqa: E402

_specification = importlib.util.spec_from_file_location("make_support_pack", SCRIPT)
packer = importlib.util.module_from_spec(_specification)
_specification.loader.exec_module(packer)

RELEASE_ID = "20261031-los24-r4"
COMMAND_LINE = "init=/init androidboot.hardware=uml\n"
LABEL = "security.selinux"
CONFIGS = b"u:object_r:vendor_configs_file:s0"
POLICY = b"u:object_r:sepolicy_file:s0"
DIRECTORY = stat.S_IFDIR | 0o755
FILE = stat.S_IFREG | 0o644


def newc(entries: list[tuple[str, int, bytes]]) -> bytes:
    archive = b""
    for number, (name, mode, data) in enumerate([*entries, ("TRAILER!!!", 0, b"")], 300000):
        encoded = name.encode() + b"\0"
        fields = (number, mode, 0, 0, 1, 0, len(data), 0, 0, 0, 0, len(encoded), 0)
        archive += b"070701" + b"".join(b"%08x" % field for field in fields) + encoded
        archive += bytes(-len(archive) % 4) + data
        archive += bytes(-len(archive) % 4)
    return archive + bytes(-len(archive) % 256)


def boot_image(ramdisk: bytes) -> bytes:
    head = bytearray(4096)
    head[:8] = b"ANDROID!"
    struct.pack_into("<4I", head, 8, 0, len(ramdisk), 0x24000000, 1584)
    struct.pack_into("<I", head, 40, 4)
    return bytes(head) + ramdisk + bytes(-len(ramdisk) % 4096)


def init_boot(fstab: bytes | None = None) -> bytes:
    return boot_image(
        newc(
            [
                ("first_stage_ramdisk", DIRECTORY, b""),
                ("init", stat.S_IFREG | 0o755, b"first-stage init" * 40),
                (packer.FSTAB, FILE, RELEASE_FSTAB.read_bytes() if fstab is None else fstab),
                ("system/etc/ramdisk/build.prop", FILE, b"ro.bootimage.build.id=X\n"),
            ]
        )
    )


def odm_nodes() -> dict[str, small_erofs.Node]:
    def node(mode: int, label: bytes = CONFIGS, data: bytes | None = None) -> small_erofs.Node:
        return small_erofs.Node(mode, 0, 0, 1230768000, {LABEL: label}, data)

    return {
        "": node(DIRECTORY, b"u:object_r:vendor_file:s0"),
        "etc": node(DIRECTORY),
        "etc/build.prop": node(stat.S_IFREG | 0o600, data=b"ro.product.odm.brand=x\n"),
        "etc/fs_config_files": small_erofs.Node(
            stat.S_IFREG | 0o444, 7, 100000, 5, {LABEL: CONFIGS}, b""
        ),
        "etc/selinux": node(DIRECTORY),
        "etc/selinux/odm_sepolicy.cil": node(FILE, POLICY, b"\n"),
        "etc/selinux/precompiled_sepolicy": node(FILE, POLICY, b"policy" * 2000),
        "etc/selinux/precompiled_sepolicy.plat_sepolicy_and_mapping.sha256": node(
            FILE, data=b"0" * 64 + b"\n"
        ),
    }


def make_release(
    directory: Path, partitions: dict[str, bytes] | None = None, manifest: dict | None = None
) -> Path:
    """A release directory; `partitions` replaces images and `manifest` adds fields."""
    images = {
        "init_boot": init_boot(),
        "recovery": boot_image(b"recovery" * 1000),
        "system": b"system" * 1000,
        "vendor": b"vendor" * 5000,
        "odm": small_erofs.write(odm_nodes()),
        **(partitions or {}),
    }
    kind = "0fc63daf-8483-4772-8e79-3d69d8477de4"
    disk, entries = bytearray(20480), []
    for index, (name, image) in enumerate(images.items()):
        start = len(disk)
        disk += image + bytes(-len(image) % 4096)
        entries.append(
            {
                "name": name,
                "start_bytes": start,
                "size_bytes": len(disk) - start,
                "image_bytes": len(image),
                "sha256": hashlib.sha256(image).hexdigest(),
                "type_guid": kind,
                "unique_guid": f"00000000-0000-4000-8000-00000000000{index}",
            }
        )
    disk += bytes(20480)
    shutil.rmtree(directory, ignore_errors=True)
    (directory / "guest").mkdir(parents=True)
    (directory / "boot").mkdir()
    (directory / "guest/system.img").write_bytes(disk)
    layout = {
        "schema_version": 2,
        "sector_size": 512,
        "system_disk": {
            "size_bytes": len(disk),
            "sha256": hashlib.sha256(disk).hexdigest(),
            "alignment_bytes": 4096,
            "partition_entry_count": 128,
            "disk_guid": "00000000-0000-4000-8000-0000000000ff",
            "partitions": entries,
        },
    }
    (directory / "guest/partition-layout.json").write_text(json.dumps(layout))
    (directory / "boot/kernel-command-line.txt").write_text(COMMAND_LINE)
    text = {
        "acceptance": "accepted",
        "release_id": RELEASE_ID,
        "android": {"sdk": 37, "vendor_api_level": 202604},
        **(manifest or {}),
    }
    (directory / "release-manifest.json").write_text(json.dumps(text))
    return directory


def run_script(*arguments: object) -> subprocess.CompletedProcess:
    return subprocess.run(
        [sys.executable, "-B", str(SCRIPT), *map(str, arguments)],
        check=False,
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        timeout=60,
    )


def mounts(fstab: str) -> list[list[str]]:
    return [line.split() for line in fstab.splitlines() if line and not line.startswith("#")]


class PackTests(unittest.TestCase):
    def setUp(self) -> None:
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.release = make_release(self.root / "release")
        self.pack = self.root / "out/andarium-support"

    def make(self) -> dict:
        result = run_script("--release", self.release, "--out", self.pack)
        self.assertEqual(result.returncode, 0, result.stderr)
        return json.loads((self.pack / "support.json").read_text())

    def refuses(self, *needles: str) -> None:
        result = run_script("--release", self.release, "--out", self.pack)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        for needle in needles:
            self.assertIn(needle, result.stderr)
        self.assertFalse(self.pack.exists())
        self.assertEqual(list(self.pack.parent.iterdir()), [])

    def test_the_description_names_every_image(self) -> None:
        description = self.make()
        self.assertEqual(description["schema"], 1)
        self.assertEqual(description["source_release_id"], RELEASE_ID)
        self.assertEqual((description["sdk"], description["vendor_api"]), (37, 202604))
        self.assertEqual(
            [entry["name"] for entry in description["partitions"]],
            ["init_boot", "recovery", "vendor", "odm", "empty"],
        )
        for entry in description["partitions"]:
            data = (self.pack / entry["file"]).read_bytes()
            self.assertEqual(entry["size"], len(data))
            self.assertEqual(entry["sha256"], hashlib.sha256(data).hexdigest())
        self.assertEqual(
            {path.name for path in self.pack.iterdir()},
            {entry["file"] for entry in description["partitions"]}
            | {"support.json", "kernel-command-line.txt"},
        )

    def test_recovery_vendor_and_the_command_line_are_the_releases(self) -> None:
        self.make()
        self.assertEqual((self.pack / "vendor.img").read_bytes(), b"vendor" * 5000)
        self.assertEqual((self.pack / "recovery.img").read_bytes(), boot_image(b"recovery" * 1000))
        self.assertEqual((self.pack / "kernel-command-line.txt").read_text(), COMMAND_LINE)

    def ramdisk(self, image: bytes) -> bytes:
        size = struct.unpack_from("<I", image, 12)[0]
        self.assertEqual(len(image) % 4096, 0)
        self.assertEqual(size % 256, 0)
        self.assertFalse(any(image[4096 + size :]))
        return image[4096 : 4096 + size]

    def entries(self, archive: bytes) -> list[tuple[str, bytes, bytes]]:
        """Name, header without the size, and data of every entry."""
        result, offset = [], 0
        while True:
            head = archive[offset : offset + 110]
            size, name_size = int(head[54:62], 16), int(head[94:102], 16)
            name = archive[offset + 110 : offset + 109 + name_size].decode()
            start = offset + android_image.align4(110 + name_size)
            result.append((name, head[:54] + head[62:], archive[start : start + size]))
            if name == "TRAILER!!!":
                return result
            offset = start + android_image.align4(size)

    def test_init_boot_differs_in_its_fstab_alone(self) -> None:
        self.make()
        image = (self.pack / "init_boot.img").read_bytes()
        original = init_boot()
        self.assertEqual(image[:12], original[:12])
        self.assertEqual(image[16:4096], original[16:4096])
        before = self.entries(self.ramdisk(original))
        after = self.entries(self.ramdisk(image))
        self.assertEqual([entry[:2] for entry in after], [entry[:2] for entry in before])
        changed = [new[0] for old, new in zip(before, after, strict=True) if old != new]
        self.assertEqual(changed, [packer.FSTAB])

    def fstab(self) -> str:
        self.make()
        archive = self.ramdisk((self.pack / "init_boot.img").read_bytes())
        return next(
            data for name, _, data in self.entries(archive) if name == packer.FSTAB
        ).decode()

    def test_system_partitions_mount_as_erofs_or_ext4(self) -> None:
        lines = mounts(self.fstab())
        for name, flags in (
            ("system", "wait,first_stage_mount"),
            ("system_ext", "wait,first_stage_mount,nofail"),
            ("product", "wait,first_stage_mount,nofail"),
        ):
            # First-stage init takes the alternatives of a mount point from
            # consecutive lines only.
            first = next(i for i, line in enumerate(lines) if line[1] == f"/{name}")
            self.assertEqual(
                lines[first : first + 2],
                [
                    [f"/dev/block/by-name/{name}", f"/{name}", kind, "ro", flags]
                    for kind in ("erofs", "ext4")
                ],
            )
            self.assertEqual(sum(line[1] == f"/{name}" for line in lines), 2)

    def test_every_other_line_of_the_release_stays(self) -> None:
        names = {"/system", "/system_ext", "/product"}
        kept = [line for line in mounts(RELEASE_FSTAB.read_text()) if line[1] not in names]
        added = {point for points in packer.OPTIONAL.values() for point in points}
        ours = [line for line in mounts(self.fstab()) if line[1] not in names | added]
        self.assertEqual(ours, kept)

    def test_optional_partitions_may_fail_and_are_all_listed(self) -> None:
        lines = mounts(self.fstab())
        listed = json.loads((self.pack / "support.json").read_text())["optional_partitions"]
        release = {line[0] for line in mounts(RELEASE_FSTAB.read_text())}
        added = [line for line in lines if line[0] not in release]
        self.assertEqual(
            list(dict.fromkeys(line[0].removeprefix("/dev/block/by-name/") for line in added)),
            listed,
        )
        for erofs, ext4 in zip(added[::2], added[1::2], strict=True):
            self.assertEqual((erofs[2], ext4[2]), ("erofs", "ext4"))
            self.assertEqual(erofs[:2], ext4[:2])
            for line in (erofs, ext4):
                self.assertEqual(line[3:], ["ro", "wait,first_stage_mount,nofail"])
        self.assertIn("/mnt/vendor/mi_ext", {line[1] for line in added})

    def test_odm_gets_the_packs_files_and_keeps_the_rest(self) -> None:
        self.make()
        nodes = small_erofs.read((self.pack / "odm.img").read_bytes())
        before = odm_nodes()
        self.assertFalse([path for path in nodes if "precompiled" in path])
        changed = {"etc/build.prop", "etc/selinux/odm_sepolicy.cil"}
        for path, node in before.items():
            if "precompiled" in path or path in changed:
                continue
            self.assertEqual(nodes[path], node, path)
        for path in changed:
            self.assertEqual(nodes[path].mode, before[path].mode)
            self.assertEqual(nodes[path].xattrs, before[path].xattrs)
        script = nodes["etc/init/init.imported.rc"]
        self.assertEqual(script.data, (SOURCES / "init.imported.rc").read_bytes())
        self.assertEqual((script.mode, script.uid, script.gid), (FILE, 0, 0))
        self.assertEqual(script.xattrs, {LABEL: CONFIGS})
        self.assertEqual(nodes["etc/init"].xattrs, {LABEL: CONFIGS})
        self.assertIn(
            (SOURCES / "odm_sepolicy.cil").read_bytes(), nodes["etc/selinux/odm_sepolicy.cil"].data
        )
        properties = nodes["etc/build.prop"].data.decode()
        self.assertTrue(properties.startswith("ro.product.odm.brand=x\n"))
        for name, value in packer.ODM_PROPERTIES.items():
            self.assertIn(f"\n{name}={value}\n", properties)

    def test_the_empty_image_is_a_labelled_root_alone(self) -> None:
        self.make()
        image = (self.pack / "empty.img").read_bytes()
        self.assertEqual(len(image), 4096)
        nodes = small_erofs.read(image)
        self.assertEqual(list(nodes), [""])
        self.assertEqual(nodes[""].mode, DIRECTORY)
        self.assertEqual(nodes[""].xattrs, {LABEL: b"u:object_r:system_file:s0"})

    @unittest.skipUnless(shutil.which("fsck.erofs"), "no erofs-utils here")
    def test_erofs_utils_accept_the_images(self) -> None:
        self.make()
        for name in ("odm", "empty"):
            result = subprocess.run(
                ["fsck.erofs", str(self.pack / f"{name}.img")],
                check=False,
                capture_output=True,
                text=True,
            )
            self.assertEqual(result.returncode, 0, result.stderr)

    def test_the_same_release_gives_the_same_pack_and_verify_compares(self) -> None:
        self.make()
        first = packer.pack_files(self.pack)
        self.make()
        self.assertEqual(packer.pack_files(self.pack), first)
        verify = ("--release", self.release, "--out", self.pack, "--verify")
        self.assertEqual(run_script(*verify).returncode, 0)
        (self.pack / "vendor.img").write_bytes(b"another")
        (self.pack / "more").write_bytes(b"")
        result = run_script(*verify)
        self.assertEqual(result.returncode, 1)
        self.assertIn("more, vendor.img", result.stderr)

    def test_a_release_that_is_not_accepted_is_refused(self) -> None:
        make_release(self.release, manifest={"acceptance": "unsigned-proof"})
        self.refuses("not accepted")

    def test_a_partition_that_is_not_the_layouts_is_refused(self) -> None:
        disk = self.release / "guest/system.img"
        data = bytearray(disk.read_bytes())
        data[data.index(b"vendorvendor")] ^= 1
        disk.write_bytes(data)
        self.refuses("vendor does not match the digest")

    def test_an_fstab_of_another_shape_is_refused(self) -> None:
        fstab = RELEASE_FSTAB.read_text()
        for text, reason in (
            (re.sub(r"(?m)^.*by-name/product .*\n", "", fstab), "each system partition once"),
            (fstab.replace("/system erofs", "/system f2fs"), "in an unknown way"),
        ):
            self.assertNotEqual(text, fstab)
            make_release(self.release, {"init_boot": init_boot(text.encode())})
            self.refuses(reason)

    def test_an_init_boot_with_a_kernel_or_another_archive_is_refused(self) -> None:
        kernel = bytearray(init_boot())
        struct.pack_into("<I", kernel, 8, 4096)
        for image, reason in (
            (bytes(kernel), "without a kernel"),
            (boot_image(b"\x02\x21\x4c\x18" * 64), "not an uncompressed newc archive"),
        ):
            make_release(self.release, {"init_boot": image})
            self.refuses(reason)

    def test_the_scripts_mounts_have_directories_of_their_own(self) -> None:
        # lowerdir names the added directory first and the covered one second.
        script = (SOURCES / "init.imported.rc").read_text()
        lines = [line.split() for line in script.splitlines() if "mount overlay" in line]
        self.assertTrue(lines)
        for _, kind, source, target, mode, options in lines:
            self.assertEqual((kind, source, mode), ("overlay", "overlay", "ro"))
            above, _, below = (
                options.removeprefix("lowerdir=").removesuffix(",userxattr").partition(":")
            )
            self.assertEqual(below, target)
            self.assertIn(above.removesuffix(target), ("/mnt/vendor/mi_ext", "/product/pangu"))


class SmallErofsTests(unittest.TestCase):
    def test_a_tree_survives_with_owners_modes_times_and_attributes(self) -> None:
        label = {LABEL: b"u:object_r:system_file:s0\0", "user.note": b""}
        nodes = {"": small_erofs.Node(DIRECTORY, 0, 2000, 9, label)}
        # Enough names for several directory blocks, and sizes around a block's.
        for index in range(300):
            nodes[f"a-name-of-some-length-{index}"] = small_erofs.Node(
                FILE, index, 100000 + index, index, label, bytes([index % 256]) * (index * 41)
            )
        for size in (4095, 4096, 4097, 8192):
            nodes[f"{size}"] = small_erofs.Node(FILE, data=b"x" * size)
        nodes["dir"] = small_erofs.Node(DIRECTORY, 1, 1, 1, {})
        nodes["dir/link"] = small_erofs.Node(stat.S_IFLNK | 0o777, data=b"../4096")
        image = small_erofs.write(nodes)
        self.assertEqual(small_erofs.read(image), nodes)
        self.assertEqual(small_erofs.write(small_erofs.read(image)), image)

    def test_a_compressed_file_is_known_and_not_written(self) -> None:
        image = bytearray(
            small_erofs.write(
                {"": small_erofs.Node(DIRECTORY), "f": small_erofs.Node(FILE, data=b"x" * 4096)}
            )
        )
        inode = image.index(struct.pack("<HHH", 1, 0, FILE))
        struct.pack_into("<H", image, inode, 1 | 3 << 1)
        nodes = small_erofs.read(bytes(image))
        self.assertIsNone(nodes["f"].data)
        with self.assertRaisesRegex(small_erofs.ErofsError, "compressed"):
            small_erofs.write(nodes)

    def test_damage_is_an_error_of_the_module(self) -> None:
        image = small_erofs.write({"": small_erofs.Node(DIRECTORY)})
        for broken in (b"", bytes(4096), image[:1160]):
            with self.assertRaises(small_erofs.ErofsError):
                small_erofs.read(broken)


if __name__ == "__main__":
    unittest.main()
