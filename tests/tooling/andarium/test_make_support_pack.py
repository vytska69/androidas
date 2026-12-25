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

import dataclasses
import hashlib
import importlib.util
import json
import os
import re
import shutil
import stat
import struct
import subprocess
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path
from xml.etree import ElementTree

REPOSITORY = Path(__file__).resolve().parents[3]
SCRIPT = REPOSITORY / "Andarium/scripts/make-support-pack.py"
SOURCES = REPOSITORY / "Andarium/support-pack"
RELEASE_FSTAB = REPOSITORY / "android/lineage-24/overlay/config/fstab.uml"
RELEASE_FEATURES = REPOSITORY / "android/lineage-24/overlay/config/kernarium_core_hardware.xml"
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
        **{
            f"etc/selinux/precompiled_sepolicy.{part}_sepolicy_and_mapping.sha256": node(
                FILE, data=b"0" * 64 + b"\n"
            )
            for part in ("plat", "system_ext", "product")
        },
    }


def product_nodes() -> dict[str, small_erofs.Node]:
    """The release's screen reader, as its product partition has it."""
    label = {LABEL: b"u:object_r:system_file:s0"}
    files = {
        "app/TalkBack/TalkBack.apk": b"PK talkback" * 900,
        "app/TalkBack/oat/arm64/TalkBack.odex": b"for this system alone",
        "app/TalkBack/oat/arm64/TalkBack.vdex": b"vdex027 talkback",
        "app/eSpeakNG/eSpeakNG.apk": b"PK espeak",
        "app/eSpeakNG/oat/arm64/eSpeakNG.vdex": b"vdex027 espeak",
        "etc/NOTICE.xml.gz": b"the licences",
        "lib64/libttsespeak.so": b"\x7fELF" * 2000,
    }
    nodes = {path: small_erofs.Node(FILE, 0, 0, 9, label, data) for path, data in files.items()}
    nodes["app/eSpeakNG/lib/arm64/libttsespeak.so"] = small_erofs.Node(
        stat.S_IFLNK | 0o777, 0, 0, 9, label, b"/product/lib64/libttsespeak.so"
    )
    for path in list(nodes):
        for parent in map(str, Path(path).parents):
            nodes["" if parent == "." else parent] = small_erofs.Node(DIRECTORY, 0, 0, 9, label)
    return nodes


def make_release(
    directory: Path, partitions: dict[str, bytes] | None = None, manifest: dict | None = None
) -> Path:
    """A release directory; `partitions` replaces images and `manifest` adds fields."""
    images = {
        "init_boot": init_boot(),
        "recovery": boot_image(b"recovery" * 1000),
        "system": b"system" * 1000,
        "product": small_erofs.write(product_nodes()),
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
            ["init_boot", "recovery", "vendor", "odm", "odm_screen_reader", "empty"],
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
        added = {
            packer.MODULES_MOUNT,
            *(point for points in packer.OPTIONAL.values() for point in points),
            *(point for points in packer.MODULES_FOLDERS.values() for point in points),
        }
        ours = [line for line in mounts(self.fstab()) if line[1] not in names | added]
        self.assertEqual(ours, kept)

    def test_optional_partitions_may_fail_and_are_all_listed(self) -> None:
        lines = mounts(self.fstab())
        listed = json.loads((self.pack / "support.json").read_text())["optional_partitions"]
        release = {line[0] for line in mounts(RELEASE_FSTAB.read_text())}
        added = [
            line
            for line in lines
            if line[0] not in release and not line[0].startswith(packer.MODULES_MOUNT)
        ]
        self.assertEqual(
            list(dict.fromkeys(line[0].removeprefix("/dev/block/by-name/") for line in added)),
            [name for name in listed if name != packer.PATCHES],
        )
        # Its system waits for it and mounts it; the fstab must leave it alone.
        self.assertIn("mipatch", listed)
        self.assertNotIn(packer.PATCHES, self.fstab())
        # The modules' is the last one, and the import writes no other kind.
        self.assertEqual(
            added.pop(),
            [
                "/dev/block/by-name/apex_unpacked",
                "/mnt/vendor/apex_unpacked",
                *("erofs", "ro", "wait,first_stage_mount,nofail"),
            ],
        )
        for erofs, ext4 in zip(added[::2], added[1::2], strict=True):
            self.assertEqual((erofs[2], ext4[2]), ("erofs", "ext4"))
            self.assertEqual(erofs[:2], ext4[:2])
            for line in (erofs, ext4):
                self.assertEqual(line[3:], ["ro", "wait,first_stage_mount,nofail"])
        self.assertLessEqual(
            {"/mnt/vendor/mi_ext", "/mnt/vendor/mi_product"}, {line[1] for line in added}
        )

    def test_unpacked_modules_cover_the_systems_folders(self) -> None:
        lines = mounts(self.fstab())
        first = next(i for i, line in enumerate(lines) if line[1] == packer.MODULES_MOUNT)
        # The partition and what is covered are mounted by then, nothing comes after,
        # and init waits for no device of these lines.
        self.assertEqual(
            lines[first + 1 :],
            [
                [f"/mnt/vendor/apex_unpacked/{folder}", target, "none", "bind", flags]
                for folder, target in (
                    ("system", "/system/apex"),
                    ("system_ext", "/system_ext/apex"),
                    ("system_ext", "/system/system_ext/apex"),
                    ("product", "/product/apex"),
                    ("product", "/system/product/apex"),
                )
                for flags in ["first_stage_mount,nofail"]
            ],
        )
        swift = (
            REPOSITORY / "Andarium/FirmwareImport/Sources/FirmwareImport/UnpackedModules.swift"
        ).read_text()
        self.assertIn(f'static let partition = "{packer.MODULES}"', swift)

    def test_apexd_never_changes_how_it_starts(self) -> None:
        # The release says the same of its own data partition, which imports share.
        release = (REPOSITORY / "android/lineage-24/overlay/lineage_andarium.mk").read_text()
        name = "apexd.config.use_fiemap"
        self.assertIn(f"    {name}={packer.ODM_PROPERTIES[name]}\n", release)

    def test_odm_gets_the_packs_files_and_keeps_the_rest(self) -> None:
        self.make()
        nodes = small_erofs.read((self.pack / "odm.img").read_bytes())
        before = odm_nodes()
        # The policy of the release's system is gone; the import fills the files.
        precompiled = [path for path in before if "precompiled" in path]
        self.assertEqual(precompiled, list(packer.PRECOMPILED_FILES))
        for path in precompiled:
            self.assertEqual(nodes[path], dataclasses.replace(before[path], data=b""), path)
        changed = {"etc/build.prop", "etc/selinux/odm_sepolicy.cil"}
        for path, node in before.items():
            if path in precompiled or path in changed:
                continue
            self.assertEqual(nodes[path], node, path)
        for path in changed:
            self.assertEqual(nodes[path].mode, before[path].mode)
            self.assertEqual(nodes[path].xattrs, before[path].xattrs)
        for path, source in {
            "etc/boot-animation.sh": "boot-animation.sh",
            "etc/boot-log.sh": "boot-log.sh",
            "etc/init/init.boot-log.rc": "init.boot-log.rc",
            "etc/init/init.imported.rc": "init.imported.rc",
            "etc/sysconfig/imported_hardware.xml": "imported_hardware.xml",
        }.items():
            added = nodes[path]
            self.assertEqual(added.data, (SOURCES / source).read_bytes())
            self.assertEqual((added.mode, added.uid, added.gid), (FILE, 0, 0))
            self.assertEqual(added.xattrs, {LABEL: CONFIGS})
            self.assertEqual(nodes[str(Path(path).parent)].xattrs, {LABEL: CONFIGS})
        self.assertIn(
            (SOURCES / "odm_sepolicy.cil").read_bytes(), nodes["etc/selinux/odm_sepolicy.cil"].data
        )
        properties = nodes["etc/build.prop"].data.decode()
        self.assertTrue(properties.startswith("ro.product.odm.brand=x\n"))
        for name, value in packer.ODM_PROPERTIES.items():
            self.assertIn(f"\n{name}={value}\n", properties)

    def test_a_release_without_a_precompiled_policy_is_refused(self) -> None:
        nodes = odm_nodes()
        del nodes[packer.PRECOMPILED_FILES[-1]]
        with self.assertRaisesRegex(packer.PackError, "product_sepolicy_and_mapping"):
            packer.patched_odm(small_erofs.write(nodes), {})

    def test_no_feature_of_telephony_is_left_to_an_imported_system(self) -> None:
        root = ElementTree.parse(SOURCES / "imported_hardware.xml").getroot()
        # SystemConfig reads no other root, and "unavailable-feature" from odm.
        self.assertEqual(root.tag, "permissions")
        self.assertEqual({element.tag for element in root}, {"unavailable-feature"})
        names = {element.get("name") for element in root}
        # The feature itself starts the phone process, the other three its phones.
        for part in ("", ".calling", ".messaging", ".data"):
            self.assertIn(f"android.hardware.telephony{part}", names)
        vendor = ElementTree.parse(RELEASE_FEATURES).getroot()
        declared = {element.get("name") for element in vendor.iter("feature")}
        declared = {name for name in declared if name.startswith("android.hardware.telephony")}
        self.assertTrue(declared)
        self.assertLessEqual(declared, names)
        self.assertLessEqual(
            {name.rpartition("telephony")[0] for name in names}, {"android.hardware."}
        )

    @unittest.skipUnless(shutil.which("secilc"), "no secilc here")
    def test_the_policy_compiles_with_and_without_the_optional_type(self) -> None:
        rules = (SOURCES / "odm_sepolicy.cil").read_text()
        types = sorted(set(re.findall(r"\w+_202604", rules)))
        self.assertIn("kmsg_device_202604", types)
        platform = """
            (handleunknown allow) (mls true) (policycap open_perms)
            (sensitivity s0) (sensitivityorder (s0)) (category c0) (categoryorder (c0))
            (sensitivitycategory s0 (c0)) (user u) (role r) (role object_r) (userrole u r)
            (userrole u object_r) (level low (s0)) (levelrange range (low low))
            (userlevel u low) (userrange u range) (type kernel) (roletype r kernel)
            (sid kernel) (sidorder (kernel)) (sidcontext kernel (u r kernel range))
            (class dir (search getattr write add_name mounton))
            (class file (create open read write getattr setattr map execute execute_no_trans
                entrypoint mounton))
            (class chr_file (open write getattr)) (class sock_file (write))
            (class unix_stream_socket (connectto)) (class property_service (set))
            (class process (transition siginh rlimitinh noatsecure))
            (classorder (dir file chr_file sock_file unix_stream_socket property_service process))
            (typeattribute domain) (typeattribute coredomain)
        """
        platform += "".join(f"(type {name})(roletype object_r {name})\n" for name in types)
        own, label = "device_config_configuration_prop", "proc_security"
        # The property types the no-blur and stop-monitor optionals name; declaring
        # them lets secilc check those rules compile, as it does for own and label.
        props = ("system_prop", "default_prop", "init_service_status_private_prop")
        both = "".join(
            f"(type {name})(roletype object_r {name})\n" for name in (own, label, *props)
        )
        for declaration in ("", both):
            with tempfile.TemporaryDirectory() as folder:
                source, output = Path(folder, "all.cil"), Path(folder, "policy")
                source.write_text(platform + declaration + rules)
                command = ["secilc", "-m", "-M", "true", "-N", "-c", "30", "-o", str(output)]
                result = subprocess.run(
                    [*command, "-f", "/dev/null", str(source)],
                    check=False,
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                for name in (own, "/sys/vm/legacy_va_layout"):
                    self.assertEqual(name.encode() in output.read_bytes(), bool(declaration))
                self.assertIn(b"andarium_boot_log", output.read_bytes())
                # Without one of its types the domain goes, and the rest compiles.
                lost = "(type logcat_exec_202604)(roletype object_r logcat_exec_202604)\n"
                self.assertIn(lost, platform)
                source.write_text(platform.replace(lost, "") + declaration + rules)
                result = subprocess.run(
                    [*command, "-f", "/dev/null", str(source)],
                    check=False,
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertNotIn(b"andarium_boot_log", output.read_bytes())

    def test_both_odms_hold_a_64_bit_vendor_side_as_comments(self) -> None:
        self.make()
        mark = packer.ODM_64_BIT_MARK
        # Init skips a line that begins with "#", and spaces before a name.
        self.assertTrue(mark.startswith("#"))
        for name in ("odm", "odm_screen_reader"):
            nodes = small_erofs.read((self.pack / f"{name}.img").read_bytes())
            lines = nodes["etc/build.prop"].data.decode().splitlines()
            marked = [line.removeprefix(mark) for line in lines if line.startswith(mark)]
            # Behind every other line, for the last one of a name counts.
            self.assertEqual(lines[-len(marked) :], [mark + line for line in marked])
            self.assertEqual(
                dict(line.split("=") for line in marked),
                {
                    "ro.mediaserver.64b.enable": "true",
                    "ro.odm.product.cpu.abilist": "arm64-v8a",
                    "ro.odm.product.cpu.abilist32": "",
                    "ro.vendor.product.cpu.abilist": "arm64-v8a",
                    "ro.vendor.product.cpu.abilist32": "",
                    "ro.zygote": "zygote64",
                },
            )
            plain = [line.partition("=")[0] for line in lines if not line.startswith("#")]
            self.assertNotIn("ro.zygote", plain)

    def test_both_odms_have_the_voice_and_the_other_one_talkback(self) -> None:
        self.make()
        plain = small_erofs.read((self.pack / "odm.img").read_bytes())
        nodes = small_erofs.read((self.pack / "odm_screen_reader.img").read_bytes())
        self.assertEqual({path: nodes[path] for path in plain}, plain)
        product = product_nodes()
        files = {
            "app/TalkBack/TalkBack.apk": "app/TalkBack/TalkBack.apk",
            "app/eSpeakNG/eSpeakNG.apk": "app/eSpeakNG/eSpeakNG.apk",
            # Not the link, which names a partition the firmware has its own of.
            "app/eSpeakNG/lib/arm64/libttsespeak.so": "lib64/libttsespeak.so",
            # What the check of the code found, without the .odex beside it.
            "app/TalkBack/oat/arm64/TalkBack.vdex": "app/TalkBack/oat/arm64/TalkBack.vdex",
            "app/eSpeakNG/oat/arm64/eSpeakNG.vdex": "app/eSpeakNG/oat/arm64/eSpeakNG.vdex",
        }
        added = {path: node for path, node in nodes.items() if path.split("/")[0] == "app"}
        for path, source in files.items():
            node = added.pop(path)
            self.assertEqual((node.mode, node.data), (FILE, product[source].data), path)
            self.assertEqual(node.xattrs, {LABEL: b"u:object_r:vendor_app_file:s0"})
        self.assertEqual(
            set(added),
            {
                "app",
                "app/TalkBack",
                "app/TalkBack/oat",
                "app/TalkBack/oat/arm64",
                "app/eSpeakNG",
                "app/eSpeakNG/lib",
                "app/eSpeakNG/lib/arm64",
                "app/eSpeakNG/oat",
                "app/eSpeakNG/oat/arm64",
            },
        )
        for node in added.values():
            self.assertEqual(node.mode, DIRECTORY)
            self.assertEqual(node.xattrs, {LABEL: b"u:object_r:vendor_app_file:s0"})
        # The odm of a firmware with a TalkBack of its own has all but the other one.
        difference = nodes.keys() - plain.keys()
        self.assertEqual(difference, {path for path in nodes if "TalkBack" in path})
        notice = plain["etc/NOTICE-screen-reader.xml.gz"]
        self.assertEqual((notice.data, notice.xattrs), (b"the licences", {LABEL: CONFIGS}))
        # What turns a screen reader on is in both, for a firmware's own.
        for path in ("etc/init/init.screen-reader.rc", "etc/screen-reader.sh"):
            node = plain[path]
            self.assertEqual(node.data, (SOURCES / Path(path).name).read_bytes())
            self.assertEqual((node.mode, node.xattrs), (FILE, {LABEL: CONFIGS}))

    def test_a_release_without_the_screen_reader_is_refused(self) -> None:
        nodes = product_nodes()
        del nodes["app/eSpeakNG/eSpeakNG.apk"]
        make_release(self.release, {"product": small_erofs.write(nodes)})
        self.refuses("has no app/eSpeakNG/eSpeakNG.apk")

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
        for name in ("odm", "odm_screen_reader", "empty"):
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

    def test_only_hyperos_loses_its_rescue(self) -> None:
        script = (SOURCES / "init.imported.rc").read_text()
        blocks = [block.splitlines() for block in script.split("\non ")]
        found = [block for block in blocks if any("rescue_party" in line for line in block)]
        self.assertEqual(len(found), 1)
        self.assertEqual(found[0][0], "post-fs-data && property:ro.miui.ui.version.code=*")
        name = "persist.device_config.configuration.disable_rescue_party"
        self.assertEqual(found[0][1].split(), ["setprop", name, "true"])
        # The rule of odm_sepolicy.cil that lets the vendor's init set the limit
        # is for the label of all properties with this prefix.
        prefix = "persist.device_config.configuration."
        self.assertTrue(any(limit.startswith(prefix) for limit in packer.ODM_PROPERTIES))

    def test_only_hyperos_maps_its_memory_low(self) -> None:
        script = (SOURCES / "init.imported.rc").read_text()
        blocks = [block.splitlines() for block in script.split("\non ")]
        found = [block for block in blocks if any("/proc/sys/" in line for line in block)]
        # Init raises the random bits right after early-init, and starts servicemanager
        # at init. The kernel's file is written before the other one covers it, and the
        # layout changes last, so that no program gets it with more random bits.
        bits, cover = "/proc/sys/vm/mmap_rnd_bits", "/dev/andarium_mmap_rnd_bits"
        self.assertEqual(
            [[line.strip() for line in block if not line.startswith("#")] for block in found],
            [
                [
                    "early-init && property:ro.miui.ui.version.code=*",
                    f"write {bits} 24",
                    f"write {cover} 24",
                    f"mount none {cover} {bits} bind",
                    "write /proc/sys/vm/legacy_va_layout 1",
                    "",
                ]
            ],
        )
        rules = (SOURCES / "odm_sepolicy.cil").read_text()
        for rule in (
            "(allow vendor_init_202604 device_202604 (file (create open write)))",
            "(allow vendor_init_202604 proc_security_202604 (file (open write)))",
            "(allow init_202604 proc_security_202604 (file (mounton)))",
        ):
            self.assertIn(rule, rules)
        # Not everything in /proc that has no label of its own.
        self.assertNotIn(" proc_202604 ", rules)

    def test_hidden_packages_get_an_empty_directory(self) -> None:
        self.make()
        for image in ("odm.img", "odm_screen_reader.img"):
            nodes = small_erofs.read((self.pack / image).read_bytes())
            self.assertEqual(nodes["etc/absent"].mode, DIRECTORY)
            self.assertEqual(nodes["etc/absent"].xattrs, {LABEL: CONFIGS})
            self.assertFalse([path for path in nodes if path.startswith("etc/absent/")])
        script = (SOURCES / "init.imported.rc").read_text()
        lines = [line.split() for line in script.splitlines() if line.startswith("    mount none")]
        # The folder that HyperOS must not find has a test of its own.
        lines = [line for line in lines if line[3] != "/odm/etc/sysconfig"]
        # So has the file over one of the kernel's.
        lines = [line for line in lines if not line[3].startswith("/proc/")]
        self.assertTrue(lines)
        targets = [line[3] for line in lines]
        self.assertEqual(targets, sorted(set(targets)))
        for line in lines:
            self.assertEqual((line[2], line[4:]), ("/odm/etc/absent", ["bind"]))
            # One package each, and none of what Android or a person needs.
            self.assertRegex(line[3], r"^/(product|system_ext)/(priv-)?app/[^/]+$")
            self.assertNotRegex(line[3], "(?i)systemui|settings|talkback|launcher|setup|tts")

    def test_the_overlay_only_shortens_the_end_of_the_start(self) -> None:
        self.make()
        source = SOURCES / "boot-overlay"
        apk = source / "AndariumBootOverlay.apk"
        for image in ("odm.img", "odm_screen_reader.img"):
            nodes = small_erofs.read((self.pack / image).read_bytes())
            label = {LABEL: b"u:object_r:vendor_overlay_file:s0"}
            self.assertEqual((nodes["overlay"].mode, nodes["overlay"].xattrs), (DIRECTORY, label))
            node = nodes["overlay/AndariumBootOverlay.apk"]
            self.assertEqual((node.mode, node.xattrs, node.data), (FILE, label, apk.read_bytes()))
        with zipfile.ZipFile(apk) as archive:
            self.assertEqual(archive.namelist(), ["AndroidManifest.xml", "resources.arsc"])
            resources = archive.read("resources.arsc")
            manifest = archive.read("AndroidManifest.xml")
        # Signed: the package manager takes no other, even from a system partition.
        self.assertIn(b"APK Sig Block 42", apk.read_bytes())
        namespace = "{http://schemas.android.com/apk/res/android}"
        root = ElementTree.parse(source / "AndroidManifest.xml").getroot()
        overlay = root.find("overlay")
        self.assertEqual(overlay.get(f"{namespace}targetPackage"), "android")
        # The resource is not declared overlayable, which counts from 29 on.
        self.assertEqual(root.find("uses-sdk").get(f"{namespace}targetSdkVersion"), "28")
        # The resources of the sources are in the package with their values, 0 of
        # type bool and 100 of type integer, and no other type is.
        values = ElementTree.parse(source / "res/values/config.xml").getroot()
        self.assertEqual(
            [(item.tag, item.get("name"), item.text) for item in values],
            [
                ("bool", "config_checkWallpaperAtBoot", "false"),
                ("integer", "config_keyguardDrawnTimeoutOnBoot", "100"),
            ],
        )
        for item in values:
            self.assertIn(item.get("name").encode(), resources)
        self.assertEqual(resources.count(struct.pack("<HBBI", 8, 0, 0x12, 0)), 1)
        # A resource table ends with the last entry's value.
        self.assertEqual(resources[-8:], struct.pack("<HBBI", 8, 0, 0x10, 100))
        text = root.get("package")
        self.assertTrue(
            text.encode() in manifest or text.encode("utf-16-le") in manifest, "another package"
        )

    def test_the_lights_hal_is_a_program_of_its_own_domain(self) -> None:
        self.make()
        source = SOURCES / "light"
        name = "android.hardware.light-service.andarium"
        program = (source / name).read_bytes()
        for image in ("odm.img", "odm_screen_reader.img"):
            nodes = small_erofs.read((self.pack / image).read_bytes())
            for path in ("bin", "bin/hw"):
                self.assertEqual(nodes[path].mode, DIRECTORY)
                self.assertEqual(nodes[path].xattrs, {LABEL: b"u:object_r:vendor_file:s0"})
            node = nodes[f"bin/hw/{name}"]
            self.assertEqual((node.mode, node.uid, node.gid), (stat.S_IFREG | 0o755, 0, 0))
            self.assertEqual(node.xattrs, {LABEL: b"u:object_r:hal_light_default_exec:s0"})
            self.assertEqual(node.data, program)
            for path, extension in (("etc/init", "rc"), ("etc/vintf/manifest", "xml")):
                added = nodes[f"{path}/{name}.{extension}"]
                self.assertEqual((added.mode, added.xattrs), (FILE, {LABEL: CONFIGS}))
                self.assertEqual(added.data, (source / f"{name}.{extension}").read_bytes())
                self.assertEqual(nodes[path].xattrs, {LABEL: CONFIGS})
        # An arm64 program that a kernel with pages of 16 KiB loads as well.
        self.assertEqual(program[:6], b"\x7fELF\x02\x01")
        self.assertEqual(struct.unpack_from("<H", program, 18), (183,))
        offset = struct.unpack_from("<Q", program, 32)[0]
        size, count = struct.unpack_from("<HH", program, 54)
        headers = [
            struct.unpack_from("<IIQQQQQQ", program, offset + size * i) for i in range(count)
        ]
        loaded = [header for header in headers if header[0] == 1]
        self.assertTrue(loaded)
        self.assertEqual({header[7] for header in loaded}, {16384})
        # What init starts, servicemanager lets register and the program registers.
        script = (source / f"{name}.rc").read_text()
        self.assertIn(f"\nservice vendor.light-default /odm/bin/hw/{name}\n", script)
        hal = ElementTree.parse(source / f"{name}.xml").getroot().find("hal")
        self.assertEqual(hal.get("format"), "aidl")
        instance = f"{hal.findtext('name')}.{hal.findtext('fqname')}"
        self.assertIn(f"    interface aidl {instance}\n", script)
        code = (source / "light.cpp").read_text()
        self.assertIn(f'"{instance}"', code)
        self.assertIn(instance.encode() + b"\0", program)
        self.assertIn(f"interface_version = {hal.findtext('version')};", code)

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
            self.assertIn(
                above.removesuffix(target),
                (
                    "/mnt/vendor/mi_ext",
                    "/mnt/vendor/mi_product",
                    "/product/pangu",
                    "/odm/etc/hyperos/sysconfig",
                ),
            )

    def test_only_hyperos_is_told_of_bluetooth_and_a_phone(self) -> None:
        self.make()
        source = (SOURCES / "hyperos_hardware.xml").read_bytes()
        for image in ("odm.img", "odm_screen_reader.img"):
            nodes = small_erofs.read((self.pack / image).read_bytes())
            # Not in a folder of odm's that Android reads by itself.
            path = "etc/hyperos/sysconfig/hyperos_hardware.xml"
            self.assertEqual(
                [name for name in nodes if name.endswith("hyperos_hardware.xml")], [path]
            )
            self.assertEqual((nodes[path].mode, nodes[path].data), (FILE, source))
            for name in (path, "etc/hyperos", "etc/hyperos/sysconfig"):
                self.assertEqual(nodes[name].xattrs, {LABEL: CONFIGS})
        root = ElementTree.fromstring(source)
        self.assertEqual(
            [(element.tag, element.get("name")) for element in root],
            [
                ("feature", "android.hardware.bluetooth"),
                ("feature", "android.hardware.bluetooth_le"),
                *(
                    ("feature", f"android.hardware.telephony{part}")
                    for part in (
                        "",
                        ".calling",
                        ".data",
                        ".gsm",
                        ".messaging",
                        ".radio.access",
                        ".subscription",
                    )
                ),
            ],
        )
        script = (SOURCES / "init.imported.rc").read_text()
        blocks = [block.splitlines() for block in script.split("\non ")]
        found = [block for block in blocks if any("/odm/etc/hyperos" in line for line in block)]
        self.assertEqual(
            [block[0] for block in found], ["fs && property:ro.miui.ui.version.code=*"]
        )
        # The kernel takes two overlays on one directory, and this one has no other.
        self.assertEqual(script.count("mount overlay overlay /system_ext/etc/sysconfig "), 1)

    def test_only_hyperos_stays_a_phone_and_loses_iorapd(self) -> None:
        self.make()
        for image in ("odm.img", "odm_screen_reader.img"):
            nodes = small_erofs.read((self.pack / image).read_bytes())
            # The whole folder is hidden, so nothing else may be in it.
            self.assertEqual(
                [name for name in nodes if name.startswith("etc/sysconfig/")],
                ["etc/sysconfig/imported_hardware.xml"],
            )
        script = (SOURCES / "init.imported.rc").read_text()
        blocks = [block.splitlines() for block in script.split("\non ")]
        for command, trigger in (
            (
                "    mount none /odm/etc/absent /odm/etc/sysconfig bind",
                "fs && property:ro.miui.ui.version.code=*",
            ),
            ("    stop iorapd", "nonencrypted && property:ro.miui.ui.version.code=*"),
            # A property starts it, and each start would undo an earlier stop.
            ("    stop bootlog", "nonencrypted && property:ro.miui.ui.version.code=*"),
            # Before the event boot, at which their classes start.
            *(
                (f"    stop {name}", "early-boot && property:ro.miui.ui.version.code=*")
                for name in (
                    "loc_sys_service",
                    "graphicsengine",
                    "hidl_memory",
                    "qccsyshal@1.2-service",
                )
            ),
        ):
            self.assertEqual([block[0] for block in blocks if command in block], [trigger])
        # millet_monitor ends for want of its kernel socket and init restarts it for ever;
        # the property that first starts it caught only that first start, not each crash's
        # restart, so it is stopped whenever it reaches running, which covers every restart.
        # misight and pipelineinfosuploader are Xiaomi telemetry stopped the same way.
        for name in ("millet_monitor", "misight", "pipelineinfosuploader"):
            self.assertEqual(
                [block[0] for block in blocks if f"    stop {name}" in block],
                [f"property:init.svc.{name}=running && property:ro.miui.ui.version.code=*"],
            )
        # No other system loses a service.
        for block in blocks:
            if any(line.startswith("    stop ") for line in block):
                self.assertIn("property:ro.miui.ui.version.code=*", block[0])
        rules = (SOURCES / "odm_sepolicy.cil").read_text()
        self.assertIn("(allow init_202604 vendor_configs_file_202604 (dir (mounton)))", rules)
        # The stops above trigger on init.svc service status, which vendor_init may not
        # read without this; without the read the triggers are unexported and never parse.
        self.assertIn(
            "(allow vendor_init_202604 init_service_status_private_prop (file (read)))", rules
        )

    def test_the_first_screens_keep_their_shaders(self) -> None:
        script = (SOURCES / "init.imported.rc").read_text()
        blocks = [block.splitlines() for block in script.split("\non ")]
        prefix = "    setprop debug.sf.prime_shader_cache."
        found = [block for block in blocks if any(line.startswith(prefix) for line in block)]
        # SurfaceFlinger starts at boot, after this event.
        self.assertEqual([block[0] for block in found], ["post-fs-data"])
        lines = [line.removeprefix(prefix).split() for line in found[0] if line.startswith(prefix)]
        self.assertEqual({value for _, value in lines}, {"false"})
        names = [name for name, _ in lines]
        self.assertEqual(len(names), len(set(names)))
        self.assertFalse({"solid_layers", "image_layers"} & set(names))

    def test_the_render_engine_takes_the_single_threaded_gles_path(self) -> None:
        script = (SOURCES / "init.imported.rc").read_text()
        blocks = [block.splitlines() for block in script.split("\non ")]
        found = [
            block for block in blocks
            if any(line.startswith("    setprop debug.renderengine.backend ") for line in block)
        ]
        # Set before the core class starts SurfaceFlinger, and for every imported
        # system, as all draw through the same virgl GPU.
        self.assertEqual([block[0] for block in found], ["post-fs-data"])
        lines = [line.split() for line in found[0] if line.startswith("    setprop ")]
        values = {parts[1]: parts[2] for parts in lines}
        # GLES, not a Vulkan backend this machine has no device for, and not threaded.
        self.assertEqual(values["debug.renderengine.backend"], "skiagl")
        self.assertNotIn("vk", values["debug.renderengine.backend"])
        # SurfaceFlinger does not block the screen on the slow GPU fence, and keeps no
        # extra composited textures this machine cannot spare.
        self.assertEqual(values["debug.sf.enable_gl_backpressure"], "0")
        self.assertEqual(values["debug.sf.enable_layer_caching"], "false")

    def test_the_applications_draw_through_gles_without_blur(self) -> None:
        script = (SOURCES / "init.imported.rc").read_text()
        blocks = [block.splitlines() for block in script.split("\non ")]
        found = [
            block for block in blocks
            if any(line.startswith("    setprop debug.hwui.renderer ") for line in block)
        ]
        # Read once per process at its RenderThread's making; set before the zygote forks,
        # so every application and the system server take it, like the compositor above.
        self.assertEqual([block[0] for block in found], ["post-fs-data"])
        lines = [line.split() for line in found[0] if line.startswith("    setprop ")]
        values = {parts[1]: parts[2] for parts in lines}
        # HWUI draws through GLES, not a Vulkan device this machine has none of; only the
        # value "skiavk" would choose Vulkan.
        self.assertEqual(values["debug.hwui.renderer"], "skiagl")
        self.assertNotIn("vk", values["debug.hwui.renderer"])
        # HyperOS's own frosted-glass blur and Android's window blur are both turned off.
        self.assertEqual(values["persist.sys.background_blur_supported"], "false")
        self.assertEqual(values["persist.sysui.disableBlur"], "1")
        # vendor_init, the domain of odm's init, may set neither a system nor a default
        # property without this; odm_sepolicy.cil grants exactly those two.
        rules = (SOURCES / "odm_sepolicy.cil").read_text()
        self.assertIn("(allow vendor_init_202604 system_prop (property_service (set)))", rules)
        self.assertIn("(allow vendor_init_202604 default_prop (property_service (set)))", rules)

    def test_only_the_smallest_heap_steps_grow(self) -> None:
        script = (SOURCES / "init.imported.rc").read_text()
        # Both values have to be the small ones, and none is set anywhere else.
        self.assertIn(
            "\non post-fs-data && property:dalvik.vm.heapminfree=512k"
            " && property:dalvik.vm.heapmaxfree=8m\n"
            "    setprop dalvik.vm.heapminfree 8m\n"
            "    setprop dalvik.vm.heapmaxfree 16m\n",
            script,
        )
        self.assertEqual(script.count("setprop dalvik."), 2)


VOICE = "tts_default_synth"
GOOGLE_VOICE = "com.google.android.tts"


class ScreenReaderStartTests(unittest.TestCase):
    """screen-reader.sh in a real shell, against stand-ins for Android's commands.

    `sleep` is the clock: at each round it runs $FAKE/tick, which plays Android's
    part or the person's. `dumpsys` prints the lines of a real Android 17."""

    TALKBACK = "com.android.talkback/com.google.android.marvin.talkback.TalkBackService"
    GOOGLE = "com.google.android.marvin.talkback/com.google.android.marvin.talkback.TalkBackService"
    ENGINE = "com.reecedunn.espeak"
    SERVICES = "enabled_accessibility_services"
    MARK = "andarium_screen_reader_offered"
    # What AccessibilityManagerService does with an empty list of installed readers.
    DROPS = f': >"$FAKE/store/{SERVICES}"\n'

    def setUp(self) -> None:
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.store = self.root / "store"
        self.store.mkdir()
        self.tool(
            "am",
            'case "$1" in\n'
            'get-current-user) cat "$FAKE/user" ;;\n'
            'get-started-user-state) cat "$FAKE/lock" ;;\n'
            'start-service) echo "$*" >>"$FAKE/services"\n'
            '    [ ! -e "$FAKE/refused" ] || exit 1\n'
            '    [ -e "$FAKE/held" ] || : >"$FAKE/runs-$7" ;;\n'
            "*) exit 9 ;;\nesac",
        )
        self.tool("getprop", 'cat "$FAKE/prop-$1" 2>/dev/null || echo')
        (self.root / "prop-sys.boot_completed").write_text("1\n")
        self.tool("cmd", 'echo "$*" >>"$FAKE/services"')
        self.tool("pidof", '[ -e "$FAKE/runs-$1" ] && echo 1234')
        self.tool(
            "service",
            '[ "$1 $#" = "check 2" ] || exit 9\n'
            '[ ! -e "$FAKE/no-$2" ] || no=1\n'
            'echo "Service $2: ${no:+not }found"',
        )
        (self.root / "user").write_text("10\n")
        (self.root / "lock").write_text("RUNNING_UNLOCKED\n")
        (self.root / "installed").write_text("1")
        (self.root / "tick").write_text("")
        self.packages("com.android.talkback", self.ENGINE)
        self.tool(
            "settings",
            '[ "$1 $2 $4" = "--user 10 secure" ] || exit 9\n'
            '[ -e "$FAKE/fail-$3-$5" ] && exit 1\n'
            'case "$3" in\n'
            'get) cat "$FAKE/store/$5" 2>/dev/null || echo null ;;\n'
            'put) printf "%s\\n" "$6" >"$FAKE/store/$5"; echo "$5" >>"$FAKE/puts" ;;\n'
            "esac\n",
        )
        self.tool(
            "log", '[ "$1 $2 $3 $4" = "-p i -t andarium_reader" ] && echo "$5" >>"$FAKE/said"'
        )
        self.tool(
            "pm",
            'case "$1 $2 $3" in\n'
            '"list packages --user") [ "$4 $#" = "10 4" ] || exit 9; cat "$FAKE/packages"; exit ;;\n'
            '"query-services --components --user")\n'
            '    [ "$4 $5 $6" = "10 -a android.intent.action.TTS_SERVICE" ] || exit 9\n'
            '    cat "$FAKE/engines" 2>/dev/null; exit ;;\n'
            '"list packages -d") [ -e "$FAKE/fail-list" ] && exit 1\n'
            '    cat "$FAKE/disabled" 2>/dev/null; exit 0 ;;\nesac\n'
            '[ "$2 $3" = "--user 10" ] || exit 9\n'
            'echo "$1 $4" >>"$FAKE/changes"\n'
            '[ -e "$FAKE/list-loads" ] && echo 1 >"$FAKE/installed"\nexit 0',
        )
        self.tool(
            "sleep",
            'echo $1 >>"$FAKE/slept"\n'
            'n=$(($(cat "$FAKE/round" 2>/dev/null || echo 0) + 1)); echo $n >"$FAKE/round"\n'
            '. "$FAKE/tick"',
        )
        self.tool(
            "dumpsys",
            '[ -e "$FAKE/no-dump" ] && exit 1\n'
            f'on=$(cat "$FAKE/store/{self.SERVICES}" 2>/dev/null)\n'
            'count=$(cat "$FAKE/installed"); bound= enabled= binding= crashed=\n'
            'case "$count:$on" in 0:*) ;; *talkback*)\n'
            '    enabled="{$on}"\n'
            '    if [ -e "$FAKE/starting" ]; then binding=$enabled\n'
            '    elif [ -e "$FAKE/crashed" ]; then crashed=$enabled\n'
            '    else bound="Service[label=TalkBack, requestA11yBtn=true]"; fi ;;\nesac\n'
            "echo 'ACCESSIBILITY MANAGER (dumpsys accessibility)'\n"
            "for user in 0 10; do\n"
            '[ $user = 10 ] || echo "User state["\n'
            'echo "     attributes:{id=$user, touchExplorationEnabled=false,'
            ' installedServiceCount=$count, magnificationModes={0=1}}"\n'
            'if [ $user = 0 ]; then echo "     Bound services:{}"; echo "     Enabled services:{}"\n'
            'echo "     Binding services:{}"; echo "     Crashed services:{}"; continue; fi\n'
            'echo "     Bound services:{$bound}"; echo "     Enabled services:{$enabled}"\n'
            'echo "     Binding services:{$binding}"; echo "     Crashed services:{$crashed}"\n'
            'echo "     Client list info:{"; echo "[com.android.talkback/com.x]"\ndone',
        )

    def tool(self, name: str, text: str) -> None:
        path = self.root / name
        path.write_text(f"#!/bin/sh\n{text}\n")
        path.chmod(0o755)

    def packages(self, *names: str) -> None:
        text = "".join(f"package:{name}\n" for name in ("android", *names, "com.android.shell"))
        (self.root / "packages").write_text(text)

    def run_start(self) -> int:
        for name in ("round", "said", "changes", "puts", "services", "slept"):
            (self.root / name).unlink(missing_ok=True)
        for path in self.root.glob("runs-*"):
            path.unlink()
        return subprocess.run(
            ["/bin/sh", str(SOURCES / "screen-reader.sh")],
            check=False,
            env={"PATH": f"{self.root}:/usr/bin:/bin", "FAKE": str(self.root)},
            capture_output=True,
            timeout=90,
        ).returncode

    def lines(self, name: str) -> list[str]:
        path = self.root / name
        return path.read_text().splitlines() if path.exists() else []

    def settings(self) -> dict[str, str]:
        return {path.name: path.read_text().strip() for path in self.store.iterdir()}

    def test_the_first_start_turns_talkback_and_its_voice_on(self) -> None:
        self.assertEqual(self.run_start(), 0)
        self.assertEqual(
            self.settings(),
            {"tts_default_synth": self.ENGINE, self.SERVICES: self.TALKBACK, self.MARK: "1"},
        )
        # Each is written once, the mark last and after a minute, and no package changes.
        self.assertEqual(self.lines("puts"), ["tts_default_synth", self.SERVICES, self.MARK])
        self.assertGreaterEqual(int(self.lines("round")[0]), 12)
        self.assertEqual(self.lines("changes"), [])
        self.assertIn("done: TalkBack stays on", self.lines("said"))

    def test_a_firmware_s_own_talkback_is_turned_on(self) -> None:
        # As Xiaomi's and Google's have it, in an odm image without the added voice.
        self.packages(
            "com.google.android.marvin.talkback.other",
            "com.google.android.tts",
            "com.google.android.marvin.talkback",
        )
        self.assertEqual(self.run_start(), 0)
        found = {VOICE: GOOGLE_VOICE, self.SERVICES: self.GOOGLE, self.MARK: "1"}
        self.assertEqual(self.settings(), found)
        # Its voice is the package that is changed where Android drops TalkBack.
        for path in self.store.iterdir():
            path.unlink()
        (self.root / "installed").write_text("0")
        (self.root / "list-loads").touch()
        self.assertEqual(self.run_start(), 0)
        self.assertEqual(self.lines("services"), self.asked("com.google.android.tts"))
        self.assertEqual(self.lines("changes"), self.changed("com.google.android.tts"))
        self.assertEqual(self.settings(), found)

    def test_android_s_short_form_of_a_service_is_the_same_service(self) -> None:
        # What AccessibilityManagerService writes, and what HyperOS adds beside it.
        self.packages("com.google.android.marvin.talkback", "com.google.android.tts")
        short = "com.google.android.marvin.talkback/.TalkBackService"
        listed = f"com.miui.accessibility/com.miui.accessibility.enhance.Service:{short}"
        (self.root / "tick").write_text(
            f"[ $n = 2 ] && printf {listed} >$FAKE/store/{self.SERVICES}"
        )
        self.assertEqual(self.run_start(), 0)
        self.assertEqual(
            self.settings(), {VOICE: GOOGLE_VOICE, self.SERVICES: listed, self.MARK: "1"}
        )
        self.assertEqual(self.lines("changes"), [])
        # The person left it on: the next start knows it, too.
        self.assertEqual(self.run_start(), 0)
        self.assertIn("done: TalkBack is running", self.lines("said"))
        self.assertEqual(self.settings()[self.SERVICES], listed)

    def test_a_firmware_without_a_known_voice_has_no_package_changed(self) -> None:
        self.packages("com.samsung.android.accessibility.talkback")
        (self.root / "installed").write_text("0")
        self.assertEqual(self.run_start(), 1)
        self.assertEqual(self.lines("changes"), [])
        self.assertEqual(
            self.settings(),
            {
                self.SERVICES: "com.samsung.android.accessibility.talkback/"
                "com.samsung.android.marvin.talkback.TalkBackService"
            },
        )

    def test_the_host_and_the_script_know_the_same_readers(self) -> None:
        swift = REPOSITORY / "Andarium/AndariumCore/Sources/AndariumCore/ScreenReader.swift"
        known = re.search(r"let services = \[(.*?)\n    \]", swift.read_text(), re.DOTALL)
        script = (SOURCES / "screen-reader.sh").read_text()
        readers = re.search(r'^readers="(.*?)"$', script, re.DOTALL | re.MULTILINE)
        self.assertEqual(re.findall('"(.*?)"', known[1]), readers[1].split())

    def test_a_system_without_a_talkback_is_left_alone(self) -> None:
        self.packages("com.google.android.marvin.talkback.other", self.ENGINE)
        self.assertEqual(self.run_start(), 0)
        self.assertEqual(self.settings(), {})
        self.assertEqual(self.lines("said"), ["this system has no TalkBack"])
        # No list is no answer.
        (self.root / "packages").unlink()
        self.assertEqual(self.run_start(), 1)
        self.assertEqual(self.settings(), {})

    @staticmethod
    def asked(voice: str) -> list[str]:
        """One request for the voice, from a clean entry in the list."""
        return [
            f"deviceidle tempwhitelist -r -u 10 {voice}",
            f"deviceidle tempwhitelist -u 10 -d 600000 {voice}",
            f"start-service --user 10 -a android.intent.action.TTS_SERVICE -p {voice}",
        ]

    @staticmethod
    def changed(package: str) -> list[str]:
        """One change that makes Android read the list, and back."""
        return [f"enable {package}", f"default-state {package}"]

    def early(self) -> None:
        """The start of Android with the zygote, before its services are there."""
        (self.root / "prop-sys.boot_completed").write_text("\n")
        (self.root / "no-accessibility").touch()
        (self.root / "lock").write_text("User is not started: 10\n")

    def test_with_the_zygote_the_setting_precedes_the_accessibility_service(self) -> None:
        self.early()
        packages = (self.root / "packages").rename(self.root / "listed")
        (self.root / f"fail-get-{self.MARK}").touch()
        (self.root / "installed").write_text("0")
        # The packages, the settings, the accessibility service, the user, the end.
        (self.root / "tick").write_text(
            f'[ $n = 2 ] && mv "{packages}" "$FAKE/packages"\n'
            f'[ $n = 4 ] && rm "$FAKE/fail-get-{self.MARK}"\n'
            f'[ $n = 5 ] && {{ rm "$FAKE/no-accessibility"; cp -r "$FAKE/store" "$FAKE/found"; }}\n'
            '[ $n = 8 ] && echo BOOTING >"$FAKE/lock"\n'
            '[ $n = 10 ] && echo 1 >"$FAKE/installed"\n'
            '[ $n = 40 ] && echo 1 >"$FAKE/prop-sys.boot_completed"\n'
            '[ $n = 45 ] && echo RUNNING_UNLOCKED >"$FAKE/lock"\n:\n'
        )
        self.assertEqual(self.run_start(), 0)
        self.assertEqual((self.root / "found" / self.SERVICES).read_text().strip(), self.TALKBACK)
        # One write of each, the mark a minute after the start and not sooner.
        self.assertEqual(self.lines("puts"), [self.SERVICES, "tts_default_synth", self.MARK])
        self.assertGreaterEqual(int(self.lines("round")[0]), 51)
        # Asks often for the settings alone, whose lead is short.
        self.assertEqual(self.lines("slept")[:6], ["4", "4", "1", "1", "10", "10"])
        # The voice runs before TalkBack asks for it, and once.
        self.assertEqual(self.lines("services"), self.asked(self.ENGINE))
        self.assertEqual(self.lines("changes"), self.changed(self.ENGINE))

    def test_who_comes_late_during_the_start_waits_for_the_list(self) -> None:
        self.early()
        (self.root / "no-accessibility").unlink()
        (self.root / "no-dump").touch()
        (self.root / "installed").write_text("0")
        (self.root / "tick").write_text(
            '[ $n = 3 ] && rm "$FAKE/no-dump"\n'
            '[ $n = 6 ] && { echo BOOTING >"$FAKE/lock"; : >"$FAKE/list-loads"; }\n'
            f'[ $n = 6 ] && [ -e "$FAKE/store/{self.SERVICES}" ] && : >"$FAKE/early"\n'
            '[ $n = 9 ] && { echo 1 >"$FAKE/prop-sys.boot_completed"\n'
            'echo RUNNING_UNLOCKED >"$FAKE/lock"; }\n:\n'
        )
        self.assertEqual(self.run_start(), 0)
        self.assertFalse((self.root / "early").exists())
        self.assertEqual(self.lines("changes"), self.changed(self.ENGINE))
        self.assertEqual(self.lines("puts").count(self.SERVICES), 1)
        self.assertEqual(self.settings()[self.MARK], "1")

    def test_a_later_start_repairs_what_android_drops_during_it(self) -> None:
        self.run_start()
        self.early()
        (self.root / "starting").touch()
        (self.root / "tick").write_text(
            '[ $n = 2 ] && { rm "$FAKE/no-accessibility"; echo BOOTING >"$FAKE/lock"; }\n'
            f"[ $n = 4 ] && {self.DROPS}"
            '[ $n = 7 ] && rm "$FAKE/starting"\n:\n'
        )
        self.assertEqual(self.run_start(), 0)
        self.assertEqual(self.lines("puts"), [self.SERVICES])
        self.assertEqual(self.lines("said")[-1], "done: TalkBack is running")
        # One that was off before stays off, without a round.
        self.early()
        (self.store / self.SERVICES).write_text("\n")
        self.assertEqual(self.run_start(), 0)
        self.assertEqual(self.lines("puts") + self.lines("round"), [])

    def test_a_later_start_leaves_switch_user_its_turn(self) -> None:
        # A package that changes before switchUser makes it bind no reader.
        self.run_start()
        self.early()
        (self.root / "installed").write_text("0")
        (self.root / "no-accessibility").unlink()
        (self.root / "lock").write_text("BOOTING\n")
        # Where switchUser binds nothing, the changes follow, two rounds apart.
        (self.root / "tick").write_text(
            '[ -e "$FAKE/changes" ] && grep -c . "$FAKE/changes" >>"$FAKE/counts"\n'
            '[ $n = 8 ] && { [ ! -e "$FAKE/changes" ] || : >"$FAKE/early"\n'
            'echo RUNNING_LOCKED >"$FAKE/lock"; }\n'
            '[ $n = 11 ] && echo 1 >"$FAKE/installed"\n:\n'
        )
        self.assertEqual(self.run_start(), 0)
        self.assertFalse((self.root / "early").exists())
        self.assertEqual(self.lines("changes"), self.changed(self.ENGINE) * 2)
        self.assertEqual(self.lines("counts"), ["2", "2", "4"])
        self.assertEqual(self.lines("puts"), [])
        self.assertEqual(self.lines("said")[-1], "done: TalkBack is running")
        # Where it binds TalkBack, no package changes at all.
        (self.root / "prop-sys.boot_completed").write_text("\n")
        (self.root / "lock").write_text("BOOTING\n")
        (self.root / "installed").write_text("0")
        (self.root / "tick").write_text('[ $n = 4 ] && echo 1 >"$FAKE/installed"\n:\n')
        self.assertEqual(self.run_start(), 0)
        self.assertEqual(self.lines("changes"), [])

    def test_a_chosen_voice_is_the_only_one_started(self) -> None:
        self.run_start()
        self.assertEqual(self.lines("services"), self.asked(self.ENGINE))
        (self.store / "tts_default_synth").write_text("com.z\n")
        self.run_start()
        self.assertEqual(self.lines("services"), [])

    def test_the_voice_is_asked_for_until_it_has_a_process(self) -> None:
        self.early()
        (self.root / "no-accessibility").unlink()
        (self.root / "no-safety_center").touch()
        (self.root / "refused").touch()
        (self.root / "lock").write_text("BOOTING\n")
        # Android is not far enough for the list; it refuses; it holds the request; it starts it.
        (self.root / "tick").write_text(
            '[ $n = 6 ] && { [ ! -e "$FAKE/services" ] || : >"$FAKE/early"\n'
            'rm "$FAKE/no-safety_center"; }\n'
            '[ $n = 10 ] && { rm "$FAKE/refused"; : >"$FAKE/held"; }\n'
            f'[ $n = 18 ] && : >"$FAKE/runs-{self.ENGINE}"\n'
            '[ $n = 16 ] && { echo 1 >"$FAKE/prop-sys.boot_completed"\n'
            'echo RUNNING_UNLOCKED >"$FAKE/lock"; }\n:\n'
        )
        self.assertEqual(self.run_start(), 0)
        self.assertFalse((self.root / "early").exists())
        # Four are refused; the one that Android holds is not repeated until the end
        # of the start, and then, without a process, twice.
        self.assertEqual(self.lines("services"), self.asked(self.ENGINE) * 7)
        self.assertIn("asked for the voice", self.lines("said"))
        self.assertIn("the voice runs", self.lines("said"))

    def test_a_voice_that_never_starts_is_asked_for_three_times(self) -> None:
        for obstacle in ("refused", "held"):
            with self.subTest(obstacle):
                (self.root / obstacle).touch()
                (self.store / self.MARK).unlink(missing_ok=True)
                self.assertEqual(self.run_start(), 0)
                self.assertEqual(self.lines("services"), self.asked(self.ENGINE) * 3)
                self.assertNotIn("the voice runs", self.lines("said"))
                (self.root / obstacle).unlink()

    def test_the_first_start_takes_the_added_voice_before_a_firmware_s(self) -> None:
        self.packages("com.google.android.marvin.talkback", GOOGLE_VOICE, self.ENGINE)
        (self.root / "engines").write_text(f"{GOOGLE_VOICE}/.A\n{self.ENGINE}/.TtsService\n")
        self.assertEqual(self.run_start(), 0)
        self.assertEqual(self.settings()[VOICE], self.ENGINE)
        self.assertEqual(self.lines("services"), self.asked(self.ENGINE))
        # The person takes Google's instead: every later start leaves it.
        (self.store / VOICE).write_text(f"{GOOGLE_VOICE}\n")
        self.assertEqual(self.run_start(), 0)
        self.assertEqual(self.settings()[VOICE], GOOGLE_VOICE)
        self.assertEqual(self.lines("puts"), [])
        self.assertEqual(self.lines("services"), self.asked(GOOGLE_VOICE))

    def test_a_later_start_writes_down_the_voice_that_the_person_knows(self) -> None:
        samsung = "com.samsung.SMT"
        self.packages(
            "com.google.android.marvin.talkback", self.ENGINE, GOOGLE_VOICE, samsung, "com.z"
        )
        # The first engine of Android's answer that is not the added one and that
        # the system has is the one the person knows, whatever its order in ours; an
        # answer that names only the added one gives it; without an answer our own
        # order decides and the added one is not taken.
        for order, voice in (
            (f"{samsung}/x.B\n{self.ENGINE}/.T\n{GOOGLE_VOICE}/.C\n", samsung),
            (f"{self.ENGINE}/.T\n", self.ENGINE),
            ("No services found\n", GOOGLE_VOICE),
            ("", GOOGLE_VOICE),
        ):
            with self.subTest(order):
                self.run_start()
                (self.store / VOICE).unlink()
                (self.root / "engines").write_text(order)
                self.assertEqual(self.run_start(), 0)
                self.assertEqual(self.lines("puts"), [VOICE])
                self.assertEqual(self.settings()[VOICE], voice)
        # An unknown name comes first: the setting is left empty and the added one
        # is not written in its place, for only a known name may be written.
        self.run_start()
        (self.store / VOICE).unlink()
        (self.root / "engines").write_text(
            f"com.z/.A\n{self.ENGINE}/.T\n{samsung}/x.B\n{GOOGLE_VOICE}/.C\n"
        )
        self.assertEqual(self.run_start(), 0)
        self.assertEqual(self.lines("puts"), [])
        self.assertNotIn(VOICE, self.settings())
        # None for a TalkBack that is off.
        (self.store / self.SERVICES).write_text("\n")
        self.assertEqual(self.run_start(), 0)
        self.assertEqual(self.lines("puts"), [])

    def test_a_drop_after_the_readers_were_read_is_seen_at_once(self) -> None:
        self.packages("com.android.talkback", self.ENGINE, "com.android.backupconfirm")
        self.early()
        (self.root / "no-accessibility").unlink()
        (self.root / "lock").write_text("BOOTING\n")
        (self.store / self.SERVICES).write_text(f"{self.TALKBACK}\n")
        (self.root / "installed").write_text("0")
        # The change makes Android read the readers, and it drops the setting; a
        # question to the accessibility service would take seconds then.
        (self.root / "tick").write_text(
            f'[ $n = 3 ] && {{ echo 1 >"$FAKE/installed"; : >"$FAKE/no-dump"; {self.DROPS} }}\n'
            '[ $n = 4 ] && rm "$FAKE/no-dump"\n'
            '[ $n = 8 ] && { echo 1 >"$FAKE/prop-sys.boot_completed"\n'
            'echo RUNNING_UNLOCKED >"$FAKE/lock"; }\n:\n'
        )
        self.assertEqual(self.run_start(), 0)
        self.assertEqual(self.lines("slept")[:5], ["1", "1", "1", "10", "10"])
        self.assertEqual(self.lines("puts").count(self.SERVICES), 1)
        self.assertEqual(self.lines("changes"), self.changed("com.android.backupconfirm"))
        self.assertEqual(self.settings()[self.MARK], "1")
        self.assertEqual(self.settings()[self.SERVICES], self.TALKBACK)

    def test_the_added_voice_is_not_asked_for_before_it_is_chosen(self) -> None:
        self.packages("com.android.talkback", self.ENGINE, "com.google.android.tts")
        (self.root / "fail-put-tts_default_synth").touch()
        self.assertEqual(self.run_start(), 0)
        self.assertEqual(self.lines("services"), [])

    def test_a_system_user_without_a_person_is_not_asked_early(self) -> None:
        self.early()
        (self.root / "prop-ro.fw.mu.headless_system_user").write_text("true\n")
        (self.root / "user").write_text("0\n")
        (self.root / "tick").write_text(
            '[ $n = 5 ] && { echo 10 >"$FAKE/user"; echo RUNNING_UNLOCKED >"$FAKE/lock"\n'
            'rm "$FAKE/no-accessibility"; echo 1 >"$FAKE/prop-sys.boot_completed"; }\n:\n'
        )
        self.assertEqual(self.run_start(), 0)
        self.assertEqual(self.settings()[self.SERVICES], self.TALKBACK)

    def test_a_package_without_a_process_is_changed_where_there_is_one(self) -> None:
        self.packages("com.android.talkback", self.ENGINE, "com.android.backupconfirm")
        (self.root / "installed").write_text("0")
        (self.root / "list-loads").touch()
        self.assertEqual(self.run_start(), 0)
        self.assertEqual(self.lines("changes"), self.changed("com.android.backupconfirm"))

    def test_what_android_would_drop_is_not_written(self) -> None:
        # As in the boot of an AOSP system: the list of readers is empty until a
        # package changes.
        (self.root / "installed").write_text("0")
        (self.root / "list-loads").touch()
        self.assertEqual(self.run_start(), 0)
        self.assertEqual(self.lines("puts").count(self.SERVICES), 1)
        self.assertEqual(self.lines("changes"), self.changed(self.ENGINE))
        self.assertEqual(self.settings()[self.SERVICES], self.TALKBACK)
        self.assertEqual(self.settings()[self.MARK], "1")

    def test_what_android_drops_is_written_again(self) -> None:
        (self.root / "tick").write_text(f"[ $n = 2 ] && {self.DROPS}")
        self.assertEqual(self.run_start(), 0)
        self.assertEqual(self.lines("puts").count(self.SERVICES), 2)
        self.assertEqual(self.lines("changes"), [])
        self.assertEqual(self.settings()[self.MARK], "1")

    def test_what_android_drops_for_ever_leaves_the_mark_out(self) -> None:
        (self.root / "installed").write_text("0")
        (self.root / "tick").write_text(self.DROPS)
        self.assertEqual(self.run_start(), 1)
        self.assertEqual(int(self.lines("round")[0]), 180)
        self.assertNotIn(self.MARK, self.settings())
        self.assertEqual(
            self.lines("changes")[:2], [f"enable {self.ENGINE}", f"default-state {self.ENGINE}"]
        )
        self.assertTrue(self.lines("said")[-1].startswith("gave up"))
        # The next start tries again.
        (self.root / "installed").write_text("1")
        (self.root / "tick").write_text("")
        self.assertEqual(self.run_start(), 0)
        self.assertEqual(self.settings()[self.MARK], "1")

    def test_talkback_that_never_runs_leaves_the_mark_out(self) -> None:
        for state in ("starting", "crashed"):
            with self.subTest(state):
                (self.root / state).touch()
                self.assertEqual(self.run_start(), 1)
                self.assertNotIn(self.MARK, self.settings())
                self.assertEqual(self.lines("changes"), [])
                (self.root / state).unlink()

    def test_the_mark_waits_for_the_unlocking(self) -> None:
        (self.root / "lock").write_text("RUNNING_LOCKED\n")
        (self.root / "tick").write_text(
            '[ $n = 40 ] && echo RUNNING_UNLOCKED >"$FAKE/lock"\n'
            f'[ $n = 39 ] && [ -e "$FAKE/store/{self.MARK}" ] && echo early >"$FAKE/early"\n:\n'
        )
        self.assertEqual(self.run_start(), 0)
        self.assertEqual(int(self.lines("round")[0]), 40)
        self.assertFalse((self.root / "early").exists())
        self.assertEqual(self.settings()[self.MARK], "1")

    def test_who_turns_it_off_before_the_unlocking_is_respected(self) -> None:
        (self.root / "lock").write_text("RUNNING_LOCKED\n")
        (self.root / "tick").write_text(f"[ $n = 20 ] && {self.DROPS}")
        self.assertEqual(self.run_start(), 0)
        self.assertEqual(self.settings()[self.SERVICES], "")
        self.assertEqual(self.settings()[self.MARK], "1")

    def test_who_turns_it_off_is_respected_where_the_mark_cannot_be_written(self) -> None:
        (self.root / f"fail-put-{self.MARK}").touch()
        (self.root / "tick").write_text(f"[ $n = 20 ] && {self.DROPS}")
        self.assertEqual(self.run_start(), 1)
        self.assertEqual(self.settings()[self.SERVICES], "")
        self.assertEqual(self.lines("puts").count(self.SERVICES), 1)

    def test_a_later_start_asks_a_busy_system_again(self) -> None:
        self.run_start()
        (self.root / "no-dump").touch()
        (self.root / "installed").write_text("0")
        (self.root / "list-loads").touch()
        (self.root / "tick").write_text('[ $n = 2 ] && rm "$FAKE/no-dump"\n:\n')
        self.assertEqual(self.run_start(), 0)
        self.assertEqual(self.lines("changes"), self.changed(self.ENGINE))
        self.assertEqual(self.lines("said")[-1], "done: TalkBack is running")

    def test_an_answer_of_another_form_is_no_obstacle(self) -> None:
        (self.root / "no-dump").touch()
        self.assertEqual(self.run_start(), 0)
        self.assertEqual(self.settings()[self.MARK], "1")
        self.assertEqual(self.lines("changes"), [])

    def test_a_person_who_turned_it_off_finds_it_off(self) -> None:
        self.run_start()
        (self.store / self.SERVICES).write_text("\n")
        before = self.settings()
        self.assertEqual(self.run_start(), 0)
        self.assertEqual(self.settings(), before)
        self.assertEqual(self.lines("puts"), [])

    def test_a_later_start_makes_sure_that_talkback_runs(self) -> None:
        self.run_start()
        self.assertEqual(self.run_start(), 0)
        self.assertEqual(self.lines("round"), [])
        (self.root / "installed").write_text("0")
        (self.root / "list-loads").touch()
        self.assertEqual(self.run_start(), 0)
        self.assertEqual(self.lines("changes"), self.changed(self.ENGINE))
        self.assertEqual(self.lines("puts"), [])
        # A voice that the person disabled, or may have, is not enabled for it.
        (self.root / "installed").write_text("0")
        (self.root / "fail-list").touch()
        self.assertEqual(self.run_start(), 1)
        self.assertEqual(self.lines("changes"), [])
        (self.root / "fail-list").unlink()
        (self.root / "installed").write_text("0")
        (self.root / "disabled").write_text(f"package:{self.ENGINE}\n")
        self.assertEqual(self.run_start(), 1)
        self.assertEqual(self.lines("changes"), [])

    def test_other_services_and_a_chosen_voice_stay(self) -> None:
        (self.store / self.SERVICES).write_text("com.x/.A:com.y/.B\n")
        (self.store / "tts_default_synth").write_text("com.z\n")
        self.assertEqual(self.run_start(), 0)
        settings = self.settings()
        self.assertEqual(settings[self.SERVICES], f"com.x/.A:com.y/.B:{self.TALKBACK}")
        self.assertEqual(settings["tts_default_synth"], "com.z")

    def test_what_fails_is_tried_again(self) -> None:
        for failure in (f"get-{self.SERVICES}", f"put-{self.SERVICES}", f"put-{self.MARK}"):
            with self.subTest(failure):
                marker = self.root / f"fail-{failure}"
                marker.touch()
                self.assertNotEqual(self.run_start(), 0)
                self.assertNotIn(self.MARK, self.settings())
                marker.unlink()
        (self.root / "user").write_text("Error: no user\n")
        self.assertNotEqual(self.run_start(), 0)
        # In the same start, too.
        for path in self.store.iterdir():
            path.unlink()
        for failure in ("get-tts_default_synth", f"put-{self.SERVICES}"):
            (self.root / f"fail-{failure}").touch()
        (self.root / "tick").write_text(
            '[ $n = 3 ] && echo 10 >"$FAKE/user"\n[ $n = 6 ] && rm "$FAKE"/fail-*\n:\n'
        )
        self.assertEqual(self.run_start(), 0)
        self.assertEqual(
            self.settings(),
            {"tts_default_synth": self.ENGINE, self.SERVICES: self.TALKBACK, self.MARK: "1"},
        )

    def test_init_starts_the_script_where_the_host_asks_alone(self) -> None:
        text = (SOURCES / "init.screen-reader.rc").read_text()
        lines = [line.strip() for line in text.splitlines()]
        service = next(line.split() for line in lines if line.startswith("service "))
        self.assertEqual(service[2:], ["/system/bin/sh", "/odm/etc/screen-reader.sh"])
        self.assertIn(service[3].removeprefix("/odm/"), packer.IMPORTED)
        self.assertIn("disabled", lines)
        # The shell user may not write settings in every maker's system.
        self.assertIn("user root", lines)
        # Without it the voice's process is not to be seen.
        self.assertIn("group shell readproc", lines)
        self.assertIn("seclabel u:r:shell:s0", lines)
        triggers = [line for line in lines if line.startswith("on ")]
        self.assertEqual(
            triggers,
            [
                f"on property:{when} && property:ro.boot.kernarium.screen_reader=1"
                for when in ("init.svc.zygote=running", "sys.boot_completed=1")
            ],
        )


class CompileTests(unittest.TestCase):
    """compile.sh in a real shell, against stand-ins for Android's commands.

    `sleep` moves the clock that `date` shows, and runs $FAKE/tick."""

    PACKAGES = ("com.android.systemui", "com.a", "com.b", "com.c")

    def setUp(self) -> None:
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        for name, text in {
            "modules": "package:com.android.art versionCode:37\n",
            "clock": "1000\n",
            "reader": "",
            "events": "",
            "available": "MemAvailable:    1500000 kB\n",
            "space": "9000000",
            "filter": "speed\n",
            "parts": "",
            "tick": "",
            "compile": "echo Success\n",
        }.items():
            (self.root / name).write_text(text)
        self.packages(*self.PACKAGES)
        self.tool(
            "logcat",
            '[ "$*" = "-b events -d -s tts_speak_success" ] || exit 9\n'
            'echo "--------- beginning of events"; cat "$FAKE/events"',
        )
        self.tool(
            "log", '[ "$1 $2 $3 $4" = "-p i -t andarium_compile" ] && echo "$5" >>"$FAKE/said"'
        )
        self.tool("date", '[ "$*" = +%s ] && cat "$FAKE/clock"')
        self.tool(
            "sleep",
            'echo "$1" >>"$FAKE/slept"\n'
            'echo $(($(cat "$FAKE/clock") + $1)) >"$FAKE/clock"\n. "$FAKE/tick"',
        )
        self.tool(
            "getprop",
            'case "$1" in\n'
            'init.svc.andarium_screen_reader) cat "$FAKE/reader" ;;\n'
            "ro.build.fingerprint) echo maker/phone:17 ;;\n"
            "ro.odm.build.fingerprint) echo Andarium/odm:17 ;;\n"
            'dalvik.vm.systemuicompilerfilter) cat "$FAKE/filter" ;;\n'
            "*) exit 9 ;;\nesac",
        )
        self.tool(
            "df",
            '[ "$*" = "-k /data" ] || exit 9\n'
            'echo "Filesystem 1K-blocks    Used Available Use% Mounted on"\n'
            'echo "/dev/block/ubdb3  16121748 9 $(cat "$FAKE/space")  1% /data"',
        )
        self.tool("grep", '[ "$*" = "MemAvailable: /proc/meminfo" ] && cat "$FAKE/available"')
        self.tool(
            "pm",
            '[ -e "$FAKE/gone" ] && exit 20\nspeed=\n'
            'case "$*" in\n'
            '"compile -m speed -r "* | "compile -m verify -r "*) speed="$3 "; shift 3 ;;\n'
            '"compile --force-merge-profile -r "*) speed="part "; shift 2 ;;\nesac\n'
            '[ -z "$speed" ] || set -- compile "$@"\n'
            'case "$*" in\n'
            '"list packages --apex-only --show-versioncode") cat "$FAKE/modules" ;;\n'
            '"list packages -f") cat "$FAKE/packages" ;;\n'
            # The packages of whose use ART has a record are in `parts`.
            '"art dump "*) while read -r name; do\n'
            '[ "$name" != "$3" ] || echo "    arm64: [status=speed-profile] [reason=cmdline]"\n'
            'done <"$FAKE/parts" ;;\n'
            '"compile -r bg-dexopt "*) echo "$speed$4" >>"$FAKE/compiled"; . "$FAKE/compile" ;;\n'
            "*) exit 9 ;;\nesac",
        )

    def tool(self, name: str, text: str) -> None:
        path = self.root / name
        path.write_text(f"#!/bin/sh\n{text}\n")
        path.chmod(0o755)

    def packages(self, *names: str) -> None:
        text = "".join(f"package:/system/app/{name}/{name}.apk={name}\n" for name in names)
        (self.root / "packages").write_text(text)

    def run_start(self) -> int:
        for name in ("said", "slept", "compiled"):
            (self.root / name).unlink(missing_ok=True)
        return subprocess.run(
            ["/bin/sh", str(SOURCES / "compile.sh")],
            check=False,
            env={
                "PATH": f"{self.root}:/usr/bin:/bin",
                "FAKE": str(self.root),
                "ANDARIUM_COMPILED": str(self.root / "mark"),
            },
            capture_output=True,
            timeout=90,
        ).returncode

    def lines(self, name: str) -> list[str]:
        path = self.root / name
        return path.read_text().splitlines() if path.is_file() else []

    def test_every_package_once_and_the_interface_last(self) -> None:
        self.assertEqual(self.run_start(), 0)
        self.assertEqual(
            self.lines("compiled"), ["com.a", "com.b", "com.c", "com.android.systemui"]
        )
        # Nothing before Android has had its time.
        self.assertEqual(self.lines("slept"), ["300", "1", "1", "1", "1"])
        self.assertTrue(self.lines("said")[-1].startswith("done"))
        self.assertEqual(self.run_start(), 0)
        self.assertEqual(self.lines("compiled") + self.lines("slept"), [])

    def test_the_screen_reader_and_its_voice_come_first(self) -> None:
        reader, voice = "com.google.android.marvin.talkback", "com.reecedunn.espeak"
        self.packages(*self.PACKAGES, voice, reader)
        self.assertEqual(self.run_start(), 0)
        self.assertEqual(
            self.lines("compiled"),
            [f"part {reader}", f"speed {reader}", f"speed {voice}"]
            + ["com.a", "com.b", "com.c", "com.android.systemui"],
        )
        # They are the ones that the other script knows.
        script = (SOURCES / "screen-reader.sh").read_text()
        readers = re.search(r'(?ms)^readers="(.*?)"$', script)[1].split()
        ordered = (SOURCES / "compile.sh").read_text()
        self.assertEqual(
            re.search(r'(?ms)^readers="(.*?)"$', ordered)[1].split(),
            [reader.split("/")[0] for reader in readers],
        )
        engine = re.search(r"(?m)^engine=(.*)$", script)[1]
        self.assertEqual(re.search(r"(?m)^voice=(.*)$", ordered)[1], engine)
        self.assertEqual(
            re.search(r'(?m)^voices="(.*?)"$', ordered)[1].split(),
            re.search(r'(?m)^voices="\$engine (.*?)"$', script)[1].split(),
        )

    def test_a_short_first_session_of_a_maker(self) -> None:
        """The short steps first; the reader's whole code waits where ART knows a part."""
        reader, voice = "com.google.android.marvin.talkback", "com.google.android.tts"
        gms, phone = "com.google.android.gms", "com.android.phone"
        interface = "com.android.systemui"
        (self.root / "filter").write_text("\n")
        (self.root / "parts").write_text(f"{reader}\n{voice}\n")
        self.packages(*self.PACKAGES, phone, gms, voice, reader)
        steps = [f"part {reader}", f"part {voice}", interface, f"speed {phone}", f"verify {gms}"]
        steps += [f"speed {reader}", "com.a", "com.b", "com.c", voice, gms]
        self.assertEqual(self.run_start(), 0)
        self.assertEqual(self.lines("compiled"), steps)
        self.assertEqual(
            self.lines("said")[1:3],
            [
                "the reader and the voice are ready for the next start",
                "what every start runs is done",
            ],
        )
        # A session that ends in the middle of the interface costs no finished step.
        (self.root / "mark").unlink()
        (self.root / "compile").write_text(f'[ "$4" != {interface} ] || kill -9 $PPID\n')
        self.assertNotEqual(self.run_start(), 0)
        self.assertEqual(self.lines("mark.list")[1:], [f"part/{reader}", f"part/{voice}"])
        (self.root / "compile").write_text("echo Success\n")
        self.assertEqual(self.run_start(), 0)
        self.assertEqual(self.lines("compiled"), steps[2:])

    def test_a_reader_that_is_compiled_whole_needs_no_part(self) -> None:
        reader = "com.android.talkback"
        self.packages("com.a", reader)
        (self.root / "compile").write_text('[ "$4" != com.a ] || kill -9 $PPID\n')
        self.assertNotEqual(self.run_start(), 0)
        # ART had no record, so the part is not in the list.
        self.assertEqual(self.lines("mark.list")[1:], [f"speed/{reader}"])
        (self.root / "compile").write_text("echo Success\n")
        self.assertEqual(self.run_start(), 0)
        self.assertEqual(self.lines("compiled"), ["com.a"])

    def test_it_keeps_room_on_the_data_disk(self) -> None:
        (self.root / "space").write_text("1000000")
        self.assertEqual(self.run_start(), 1)
        self.assertEqual(self.lines("compiled"), [])
        self.assertIn("too little space", self.lines("said")[-1])
        # A disk that does not say.
        (self.root / "space").write_text("-")
        self.assertEqual(self.run_start(), 0)

    def test_what_every_start_runs_comes_next(self) -> None:
        self.packages(*self.PACKAGES, "com.android.phone", "com.android.settings", "com.android.se")
        self.assertEqual(self.run_start(), 0)
        self.assertEqual(
            self.lines("compiled"),
            ["speed com.android.settings", "speed com.android.phone"]
            + ["com.a", "com.android.se", "com.b", "com.c", "com.android.systemui"],
        )
        self.assertIn("what every start runs is done", self.lines("said"))

    def test_the_most_touched_apps_are_compiled_whole(self) -> None:
        # The keyboard, the home screen and the settings are drawn by the interpreter
        # in HyperOS until this; compiled whole (speed) they wait for nothing.
        keyboard, home, settings = (
            "com.google.android.inputmethod.latin",
            "com.miui.home",
            "com.android.settings",
        )
        self.packages(*self.PACKAGES, keyboard, home, settings)
        self.assertEqual(self.run_start(), 0)
        compiled = self.lines("compiled")
        for package in (keyboard, home, settings):
            self.assertIn(f"speed {package}", compiled)
            self.assertNotIn(f"verify {package}", compiled)
            self.assertNotIn(package, compiled)  # never left at ART's background filter

    def test_overlays_are_left_out_and_paths_may_be_odd(self) -> None:
        (self.root / "packages").write_text(
            "package:/data/app/~~x1==/com.a-y2==/base.apk=com.a\n"
            "package:/product/overlay/A.apk=com.a.overlay\n"
            "package:/vendor/overlay/B/B.apk=com.b.overlay\n"
            "package:/system/framework/framework-res.apk=android\n"
            "package:/product/app/My App/My App.apk=com.my\n"
        )
        self.assertEqual(self.run_start(), 0)
        self.assertEqual(self.lines("compiled"), ["com.a", "com.my", "android"])

    def test_another_version_of_a_module_starts_it_again(self) -> None:
        self.run_start()
        (self.root / "modules").write_text("package:com.android.art versionCode:38\n")
        self.assertEqual(self.run_start(), 0)
        self.assertEqual(len(self.lines("compiled")), 4)

    def test_it_rests_as_long_as_it_worked(self) -> None:
        (self.root / "compile").write_text(
            'case "$4" in com.a) took=12 ;; com.b) took=400 ;; *) took=0 ;; esac\n'
            'echo $(($(cat "$FAKE/clock") + took)) >"$FAKE/clock"\n'
        )
        self.assertEqual(self.run_start(), 0)
        self.assertEqual(self.lines("slept"), ["300", "12", "30", "1", "1"])

    def speaks(self) -> None:
        (self.root / "events").write_text(
            "12-24 09:01:13.955  2502  2808 I tts_speak_success: [com.reecedunn.espeak,1]\n"
        )

    def test_it_waits_for_the_first_words_of_a_screen_reader(self) -> None:
        # The other script may still run then.
        (self.root / "reader").write_text("running\n")
        self.speaks()
        (self.root / "events").rename(self.root / "words")
        (self.root / "events").write_text("")
        (self.root / "tick").write_text(
            '[ $(cat "$FAKE/clock") -lt 1330 ] || cp "$FAKE/words" "$FAKE/events"\n'
        )
        self.assertEqual(self.run_start(), 0)
        self.assertEqual(self.lines("slept")[:35], [*["10"] * 33, "30", "1"])
        # They are there already.
        (self.root / "mark").unlink()
        self.assertEqual(self.run_start(), 0)
        self.assertEqual(self.lines("slept")[:2], ["30", "1"])
        # A reader that never speaks is waited for ten minutes.
        (self.root / "mark").unlink()
        (self.root / "events").write_text("")
        (self.root / "tick").write_text("")
        self.assertEqual(self.run_start(), 0)
        self.assertEqual(self.lines("slept")[:61], [*["10"] * 60, "1"])

    def test_an_interrupted_run_leaves_the_mark_out(self) -> None:
        (self.root / "compile").write_text('[ "$4" != com.b ] || kill -9 $PPID\n')
        self.assertNotEqual(self.run_start(), 0)
        self.assertEqual(self.lines("compiled"), ["com.a", "com.b"])
        self.assertEqual(self.lines("mark"), [])
        self.assertEqual(self.lines("mark.list")[1:], ["com.a"])
        (self.root / "compile").write_text("echo Success\n")
        # The next start goes on where this one ended, and leaves the mark alone.
        self.assertEqual(self.run_start(), 0)
        self.assertEqual(self.lines("compiled"), ["com.b", "com.c", "com.android.systemui"])
        self.assertEqual(len(self.lines("mark")), 1)
        self.assertFalse((self.root / "mark.list").exists())

    def test_the_list_of_another_version_counts_for_nothing(self) -> None:
        (self.root / "compile").write_text('[ "$4" != com.b ] || kill -9 $PPID\n')
        self.run_start()
        (self.root / "compile").write_text("echo Success\n")
        (self.root / "modules").write_text("package:com.android.art versionCode:38\n")
        self.assertEqual(self.run_start(), 0)
        self.assertEqual(len(self.lines("compiled")), 4)

    def test_a_package_that_fails_or_is_gone_is_not_tried_for_ever(self) -> None:
        (self.root / "compile").write_text(
            'case "$4" in com.a) echo Failure ;;\n'
            'com.b) echo "Error: Package not found: com.b"; exit 1 ;; esac\n'
        )
        self.assertEqual(self.run_start(), 0)
        self.assertEqual(len(self.lines("mark")), 1)
        self.assertIn("com.a failed", self.lines("said"))
        self.assertTrue(self.lines("said")[-1].endswith("1 failed"))

    def test_a_reader_that_cannot_be_compiled_whole_is_checked(self) -> None:
        reader = "com.android.talkback"
        self.packages("com.a", reader)
        (self.root / "compile").write_text('[ -z "$speed" ] || echo Failure\n')
        self.assertEqual(self.run_start(), 0)
        self.assertEqual(
            self.lines("compiled"), [f"part {reader}", f"speed {reader}", reader, "com.a"]
        )
        self.assertIn(f"{reader} failed", self.lines("said"))

    def test_an_android_that_does_not_answer(self) -> None:
        # For one package: the others are done, and the next start looks again.
        (self.root / "compile").write_text('[ "$4" != com.b ] || exit 20\n')
        self.assertEqual(self.run_start(), 1)
        self.assertEqual(len(self.lines("compiled")), 4)
        self.assertEqual(self.lines("mark"), [])
        self.assertNotIn("com.b", self.lines("mark.list"))
        (self.root / "compile").write_text("echo Success\n")
        self.assertEqual(self.run_start(), 0)
        self.assertEqual(self.lines("compiled"), ["com.b"])
        (self.root / "mark").unlink()
        # From the middle on.
        self.packages(*(f"com.x{number:02}" for number in range(20)))
        (self.root / "compile").write_text('[ "$4" != com.x03 ] || : >"$FAKE/gone"\n')
        self.assertEqual(self.run_start(), 1)
        self.assertEqual(len(self.lines("compiled")), 4)
        self.assertTrue(self.lines("said")[-1].startswith("gave up"))
        # From the beginning.
        self.assertEqual(self.run_start(), 1)
        self.assertEqual(self.lines("compiled"), [])
        self.assertEqual(self.lines("mark"), [])

    def test_it_waits_for_memory_and_gives_up_without_it(self) -> None:
        (self.root / "available").write_text("MemAvailable:     200000 kB\n")
        (self.root / "tick").write_text(
            '[ $(cat "$FAKE/clock") -lt 1320 ] || echo "MemAvailable: 300000 kB" >"$FAKE/available"\n'
        )
        self.assertEqual(self.run_start(), 0)
        self.assertEqual(self.lines("slept")[:4], ["300", "10", "10", "1"])
        (self.root / "mark").unlink()
        (self.root / "available").write_text("MemAvailable:     200000 kB\n")
        (self.root / "tick").write_text("")
        self.assertEqual(self.run_start(), 1)
        self.assertEqual(self.lines("compiled"), [])
        self.assertIn("too little memory", self.lines("said")[-1])
        # A kernel that does not say.
        (self.root / "available").write_text("")
        self.assertEqual(self.run_start(), 0)

    def test_a_mark_that_cannot_be_written_is_said(self) -> None:
        (self.root / "mark").mkdir()
        self.assertEqual(self.run_start(), 1)
        self.assertIn("could not write", self.lines("said")[-1])

    def test_init_takes_from_the_start_what_the_script_does(self) -> None:
        text = (SOURCES / "init.compile.rc").read_text()
        actions: dict[str, list[str]] = {}
        for line in text.splitlines():
            if line.startswith(("on ", "service ")):
                actions[line] = current = []
            elif line.strip() and not line.strip().startswith("#"):
                current.append(line.strip())
        skipped = [
            f"setprop pm.dexopt.{reason} skip"
            for reason in ("first-boot", "boot-after-ota", "boot-after-mainline-update")
        ]
        self.assertEqual(actions["on post-fs-data"][:3], skipped)
        # The interface's filter is lowered for the start alone, and one that the
        # firmware has at verify stays there.
        name = "dalvik.vm.systemuicompilerfilter"
        self.assertEqual(
            actions[f"on post-fs-data && property:{name}=speed"],
            ["setprop vendor.andarium.systemui_filter speed", f"setprop {name} verify"],
        )
        self.assertEqual(
            actions[
                "on property:sys.boot_completed=1 && property:vendor.andarium.systemui_filter=speed"
            ],
            [f"setprop {name} speed"],
        )
        # ART's service answers nothing during the start, unless the interface has a
        # filter; whatever happens there, it works again before the script asks it,
        # which then finds the threads that HyperOS changes in between.
        switch = "setprop dalvik.vm.disable-art-service-dexopt"
        threads = "setprop dalvik.vm.background-dex2oat-threads 2"
        self.assertEqual(
            actions["on post-fs-data"][3:],
            [f"{switch} true", threads, "write /dev/cpuctl/dex2oat/cpu.shares 128"],
        )
        either = f"on post-fs-data && property:{name}=*"
        self.assertEqual(actions[either], [f"{switch} false"])
        self.assertLess(text.index("\non post-fs-data\n"), text.index(either))
        self.assertEqual(
            actions["on property:sys.boot_completed=1"],
            [f"{switch} false", threads, "start andarium_compile"],
        )
        service = next(line.split() for line in actions if line.startswith("service "))
        self.assertEqual(service[1:], ["andarium_compile", "/system/bin/sh", "/odm/etc/compile.sh"])
        self.assertIn("etc/compile.sh", packer.IMPORTED)
        self.assertIn("disabled", actions[" ".join(service)])
        # Without the group the script reads no record of the first words.
        self.assertIn("group shell log", actions[" ".join(service)])
        # What the script waits for is the other script's service.
        reader = (SOURCES / "init.screen-reader.rc").read_text()
        script = (SOURCES / "compile.sh").read_text()
        waited = re.search(r"(?m)^reader=init\.svc\.(\S+)$", script)[1]
        self.assertIn(f"\nservice {waited} ", reader)


class BootAnimationTests(unittest.TestCase):
    """boot-animation.sh in a real shell, with archives as firmware has them."""

    NAME = "debug.sf.nobootanimation"

    def setUp(self) -> None:
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.tools = self.root / "tools"
        self.tools.mkdir()
        self.tool("setprop", 'echo "$*" >>"$FAKE/set"')
        # Android's own unzip prints one entry like this.
        self.tool(
            "unzip",
            '[ "$1 $3" = "-p desc.txt" ] || exit 9\n'
            f'exec "{sys.executable}" -c "import sys, zipfile; sys.stdout.buffer.write('
            'zipfile.ZipFile(sys.argv[1]).read(\'desc.txt\'))" "$2"',
        )

    def tool(self, name: str, text: str) -> None:
        path = self.tools / name
        path.write_text(f"#!/bin/sh\n{text}\n")
        path.chmod(0o755)

    def animation(self, folder: str, description: str | None) -> None:
        path = self.root / folder / "bootanimation.zip"
        path.parent.mkdir(parents=True, exist_ok=True)
        with zipfile.ZipFile(path, "w") as archive:
            archive.writestr("part0/0.png", b"x")
            if description is not None:
                archive.writestr("desc.txt", description)

    def shown(self) -> bool:
        (self.root / "set").unlink(missing_ok=True)
        result = subprocess.run(
            ["/bin/sh", str(SOURCES / "boot-animation.sh")],
            check=False,
            env={
                "PATH": f"{self.tools}:/usr/bin:/bin",
                "FAKE": str(self.root),
                "ANDARIUM_ROOT": str(self.root),
            },
            capture_output=True,
            timeout=60,
        )
        self.assertEqual((result.returncode, result.stderr), (0, b""))
        if not (self.root / "set").exists():
            return False
        self.assertEqual((self.root / "set").read_text(), f"{self.NAME} 0\n")
        return True

    def test_a_slow_animation_is_shown_and_a_fast_one_is_not(self) -> None:
        for description, shown in {
            "720 1600 5\np 0 5 part0\n": True,  # HyperOS 4
            "1080 360 60\nc 1 0 part0\nc 0 0 part1\nc 1 0 part2\n": False,  # LineageOS 24
            "1080 2400 12 1\r\np 0 0 part0\r\n": True,
            "1080 2400 13\r\np 0 0 part0\r\n": False,
            "1080 2400 0\n": False,
            "1080 2400\np 0 0 part0\n": False,
            "* * *\n": False,
            "": False,
        }.items():
            with self.subTest(description=description):
                self.animation("product/media", description)
                self.assertEqual(self.shown(), shown)

    def test_what_cannot_be_read_stays_off(self) -> None:
        self.animation("product/media", None)
        self.assertFalse(self.shown())
        (self.root / "product/media/bootanimation.zip").write_bytes(b"no archive")
        self.assertFalse(self.shown())

    def test_android_s_own_animation_is_slow(self) -> None:
        self.assertTrue(self.shown())

    def test_the_first_file_is_the_one_android_takes(self) -> None:
        self.animation("system/media", "720 1600 5\n")
        self.assertTrue(self.shown())
        self.animation("product/media", "720 1600 60\n")
        self.assertFalse(self.shown())

    def test_a_file_of_another_name_alone_stays_off(self) -> None:
        self.animation("product/media", "720 1600 60\n")
        folder = self.root / "product/media"
        (folder / "bootanimation.zip").rename(folder / "bootanimation-dark.zip")
        self.assertFalse(self.shown())

    def test_init_starts_the_script_before_surfaceflinger_and_goes_on(self) -> None:
        script = (SOURCES / "init.imported.rc").read_text()
        line = (
            "exec_background u:r:shell:s0 shell shell -- /system/bin/sh /odm/etc/boot-animation.sh"
        )
        self.assertIn(f"\non post-fs-data\n    {line}\n", script)
        self.assertIn("etc/boot-animation.sh", packer.IMPORTED)
        # What it undoes is still what the vendor's init does.
        vendor = (REPOSITORY / "android/lineage-24/overlay/config/init.vendor.rc").read_text()
        self.assertIn(f"setprop {self.NAME} 1", vendor)


class BootLogTests(unittest.TestCase):
    """boot-log.sh in a real shell, against stand-ins for Android's commands.

    `sleep` writes what it was asked for, and runs $FAKE/tick."""

    PREFIX = "<5>andarium-log: "

    def setUp(self) -> None:
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        for name in ("booted", "slept", "asked", "crash", "main", "tick", "kmsg"):
            (self.root / name).write_text("")
        (self.root / "uptime").write_text("90.55 300.10\n")
        self.tool(
            "getprop",
            'case "$1" in\nsys.boot_completed) cat "$FAKE/booted" ;;\n'
            "init.svc.zygote) echo restarting ;;\ninit.svc.*) echo running ;;\n*) exit 9 ;;\nesac",
        )
        self.tool("sleep", 'echo "$1" >>"$FAKE/slept"\n. "$FAKE/tick"')
        self.tool(
            "logcat",
            'echo "$*" >>"$FAKE/asked"\n[ "$1 $2 $3 $4" = "-d -v time -b" ] || exit 9\n'
            'case "$5" in crash) cat "$FAKE/crash" ;; main,system) cat "$FAKE/main" ;; esac',
        )

    def tool(self, name: str, text: str) -> None:
        path = self.root / name
        path.write_text(f"#!/bin/sh\n{text}\n")
        path.chmod(0o755)

    def run_log(self, kind: str) -> list[str]:
        result = subprocess.run(
            ["/bin/sh", str(SOURCES / "boot-log.sh"), kind],
            check=False,
            env={
                "PATH": f"{self.root}:/usr/bin:/bin",
                "FAKE": str(self.root),
                "ANDARIUM_KMSG": str(self.root / "kmsg"),
                "ANDARIUM_UPTIME": str(self.root / "uptime"),
            },
            capture_output=True,
            timeout=90,
        )
        self.assertEqual((result.returncode, result.stderr), (0, b""))
        lines = (self.root / "kmsg").read_text().splitlines()
        for line in lines:
            self.assertTrue(line.startswith(self.PREFIX), line)
        return [line.removeprefix(self.PREFIX) for line in lines]

    def slept(self) -> list[int]:
        return [int(line) for line in (self.root / "slept").read_text().split()]

    def test_a_start_that_hangs_is_written_at_growing_intervals(self) -> None:
        (self.root / "crash").write_text("12-24 10:00:00.000 E/AndroidRuntime(  700): FATAL\n")
        lines = self.run_log("slow")
        begins = [line for line in lines if line.startswith("begin: ")]
        self.assertEqual(len(begins), 5)
        self.assertIn("look 1 of 5; vold=running", begins[0])
        self.assertIn("zygote=restarting", begins[0])
        self.assertEqual(lines.count("end"), 5)
        self.assertEqual(sum("FATAL" in line for line in lines), 5)
        slept = self.slept()
        # The machine had run for 90 seconds.
        self.assertEqual(slept, [60, 300, 600, 1200, 2400])
        # Before the application says that the start is slow: SlowStart.swift.
        self.assertLess(90 + slept[0], 180)
        self.assertLess(90 + slept[0] + slept[1], 480)

    def test_the_first_look_is_by_the_machine_s_clock(self) -> None:
        for uptime, wait in {"24.90 1": 126, "15.10 1": 135, "216.90 1": 60}.items():
            (self.root / "uptime").write_text(uptime + "\n")
            (self.root / "slept").write_text("")
            self.run_log("slow")
            self.assertEqual(self.slept()[0], wait)

    def test_a_console_that_cannot_be_written_is_no_failed_service(self) -> None:
        (self.root / "kmsg").unlink()
        (self.root / "kmsg").mkdir()
        result = subprocess.run(
            ["/bin/sh", str(SOURCES / "boot-log.sh"), "crash"],
            check=False,
            env={
                "PATH": f"{self.root}:/usr/bin:/bin",
                "FAKE": str(self.root),
                "ANDARIUM_KMSG": str(self.root / "kmsg"),
                "ANDARIUM_UPTIME": str(self.root / "uptime"),
            },
            capture_output=True,
            timeout=90,
        )
        self.assertEqual(result.returncode, 0)
        self.assertEqual(self.slept(), [])

    def test_nothing_is_written_once_android_is_up(self) -> None:
        (self.root / "booted").write_text("1\n")
        for kind in ("slow", "crash"):
            self.assertEqual(self.run_log(kind), [])
        self.assertEqual(self.slept(), [])
        # Nor by one that slept while Android came up.
        (self.root / "booted").write_text("")
        (self.root / "tick").write_text('echo 1 >"$FAKE/booted"\n')
        self.assertEqual(self.run_log("slow"), [])
        self.assertEqual(self.slept(), [60])
        self.assertEqual((self.root / "asked").read_text(), "")

    def test_a_crash_is_written_once_and_rests_longer_each_time(self) -> None:
        for uptime, rest in {"90.55 1": 60, "1000.10 1": 500, "7200.00 1": 3600}.items():
            (self.root / "uptime").write_text(uptime + "\n")
            (self.root / "slept").write_text("")
            lines = self.run_log("crash")
            self.assertEqual(sum(line.startswith("begin: ") for line in lines), 1)
            self.assertIn("the zygote ended", lines[0])
            self.assertEqual(self.slept(), [3, rest])

    def test_errors_and_what_waits_are_asked_for(self) -> None:
        self.run_log("crash")
        crash, errors, steps = (self.root / "asked").read_text().splitlines()
        self.assertEqual(crash, "-d -v time -b crash")
        self.assertTrue(errors.startswith("-d -v time -b main,system *:E Watchdog:W "), errors)
        self.assertIn(" libbinder.ServiceManagerCppClient:I ", errors)
        self.assertEqual(
            steps,
            "-d -v time -b main,system -s SystemServer SystemServerTiming SystemServiceManager Zygote",
        )

    def test_a_dump_has_a_limit_and_keeps_the_end(self) -> None:
        for width in (0, 40, 4000):
            text = "".join(
                f"12-24 10:00:00.000 E/T( 1): {number} {'x' * width}\n" for number in range(5000)
            )
            for name in ("crash", "main"):
                (self.root / name).write_text(text)
            lines = self.run_log("crash")
            # The kernel puts the time and the writer's number before a line.
            size = sum(len(f"[ 1234.567890][ T12345] andarium-log: {line}\n") for line in lines)
            self.assertLess(size, 80_000)
            self.assertLessEqual(max(map(len, lines)), 300)
            self.assertEqual(sum("E/T( 1): 4999 " in line for line in lines), 3)

    def test_no_line_is_taken_for_the_kernel_s_or_init_s(self) -> None:
        core = REPOSITORY / "Andarium/AndariumCore/Sources/AndariumCore"
        signal = (REPOSITORY / "darwin/runtime/console_boot_signal.hpp").read_text()
        # What the readers of the console look for anywhere in a line.
        marks = {
            mark
            for name in ("Boot.swift", "BootDiagnosis.swift")
            for mark in re.findall(
                r'(?:contains\(|of: |after: |Line = |Record = )"([^"]+)"', (core / name).read_text()
            )
        }
        marks |= set(re.findall(r'std::string_view \w+_marker\{\s*"([^"]+)"\}', signal))
        for known in ("system_server", "init: starting service 'zygote'...", "] Linux version "):
            self.assertIn(known, marks)
        self.assertIn("processing action (sys.boot_completed=1)", marks)
        # These say nothing but in a line that has init's own name, too, or in one
        # that begins with the runtime's.
        parts = {mark for mark in marks if mark.startswith((" ", ", ", "init: Service "))}
        parts |= {"process with updatable components", "process with updatable components "}
        parts |= {"Failed to mount required partitions", "the guest restarted ", "init: "}
        # Single characters that the readers cut a line at.
        parts |= {mark for mark in marks if len(mark) == 1}
        whole = marks - parts
        self.assertGreater(len(whole), 12)
        text = "".join(f"12-24 10:00:00.000 E/T( 1): {mark} \\n x\r\n" for mark in sorted(marks))
        (self.root / "main").write_text(text)
        lines = self.run_log("crash")
        self.assertGreaterEqual(sum("E/T( 1): " in line for line in lines), len(marks))
        for line in lines:
            self.assertNotIn("init: ", line)
            self.assertNotIn("\\", line)
            for mark in whole:
                self.assertNotIn(mark, line)

    def test_init_runs_the_script_in_its_own_domain(self) -> None:
        text = (SOURCES / "init.boot-log.rc").read_text()
        blocks = [
            [line.strip() for line in block.splitlines() if not line.startswith("#")]
            for block in re.split(r"\n(?=on |service )", text)[1:]
        ]
        services = {
            block[0].split()[1]: block for block in blocks if block[0].startswith("service ")
        }
        self.assertEqual(sorted(services), ["andarium_crash_log", "andarium_slow_log"])
        for name, block in services.items():
            kind = name.split("_")[1]
            self.assertEqual(block[0].split()[2:], ["/system/bin/sh", "/odm/etc/boot-log.sh", kind])
            for option in ("seclabel u:r:andarium_boot_log:s0", "group log", "disabled", "oneshot"):
                self.assertIn(option, block)
        actions = {block[0]: [line for line in block[1:] if line] for block in blocks}
        self.assertEqual(actions["on post-fs"], ["start andarium_slow_log"])
        self.assertEqual(
            actions["on property:init.svc.zygote=restarting"], ["start andarium_crash_log"]
        )
        self.assertEqual(
            actions["on property:sys.boot_completed=1"],
            ["stop andarium_slow_log", "stop andarium_crash_log"],
        )
        rules = (SOURCES / "odm_sepolicy.cil").read_text()
        self.assertIn("(type andarium_boot_log)", rules)
        # The script opens the kernel's log for writing, not for appending.
        self.assertIn("kmsg_device_202604 (chr_file (write open getattr))", rules)
        self.assertNotRegex((SOURCES / "boot-log.sh").read_text(), r'>>\s*"?\$kmsg')
        # The shell's domain, which adb's shell is in, gains nothing.
        self.assertNotRegex(rules, r"\(allow shell_")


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

    @unittest.skipUnless(shutil.which("mkfs.erofs"), "no erofs-utils here")
    def test_compressed_files_move_to_another_image_as_they_are(self) -> None:
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        tree = root / "tree"
        (tree / "deep").mkdir(parents=True)
        files = {}
        # Runs that compress and others that do not, of sizes that give an
        # index with and without packs of 16, up to several extents a pack.
        for number, size in enumerate((9000, 41000, 135000, 262144, 700001)):
            digest = hashlib.sha256(bytes([number])).digest()
            data = b"".join(
                hashlib.sha256(digest + bytes([part & 255, part >> 8])).digest() * (1 + part % 9)
                for part in range(size // 64)
            )[:size]
            files[f"file-{number}"] = data
            (tree / f"deep/file-{number}").write_bytes(data)
        for options, labelled in (
            (["-zlz4"], False),
            (["-zlz4hc", "-C65536"], False),
            # An attribute moves the index, which gives it another shape. The
            # files share it as those of a release share their label.
            (["-zlz4"], True),
            (["-zlz4hc", "-C65536"], True),
        ):
            with self.subTest(options, labelled=labelled):
                if labelled:
                    try:
                        for name in files:
                            os.setxattr(tree / f"deep/{name}", "user.note", b"a release's label")
                    except (AttributeError, OSError):
                        self.skipTest("no extended attributes here")
                source = root / "source.img"
                source.unlink(missing_ok=True)
                command = ["mkfs.erofs", "--quiet", "-T0", *options, str(source), str(tree)]
                subprocess.run(command, check=True, capture_output=True)
                image = source.read_bytes()
                taken = {name: small_erofs.take(image, f"deep/{name}") for name in files}
                self.assertTrue(any(node.stored for node in taken.values()))
                nodes = {
                    "": small_erofs.Node(DIRECTORY),
                    "plain": small_erofs.Node(FILE, data=b"x"),
                }
                label = {LABEL: b"u:object_r:vendor_app_file:s0"} if labelled else {}
                for name, node in taken.items():
                    self.assertEqual(bool(node.xattrs), labelled)
                    nodes[name] = dataclasses.replace(node, xattrs=label)
                written = small_erofs.write(nodes)
                self.assertEqual(small_erofs.take(written, "file-0").xattrs, label)
                (root / "moved.img").write_bytes(written)
                out = root / "out"
                shutil.rmtree(out, ignore_errors=True)
                result = subprocess.run(
                    ["fsck.erofs", f"--extract={out}", str(root / "moved.img")],
                    check=False,
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                for name, data in files.items():
                    self.assertEqual((out / name).read_bytes(), data, name)

    def test_a_missing_file_is_named(self) -> None:
        image = small_erofs.write(product_nodes())
        self.assertEqual(small_erofs.take(image, "etc/NOTICE.xml.gz").data, b"the licences")
        for path in ("etc/none", "none/x", "etc/NOTICE.xml.gz/x"):
            with self.assertRaisesRegex(small_erofs.ErofsError, f"has no {path}"):
                small_erofs.take(image, path)


if __name__ == "__main__":
    unittest.main()
