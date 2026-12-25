<!-- SPDX-License-Identifier: GPL-2.0-or-later -->

# FirmwareImport

A Swift package that turns a firmware file into the system folder a virtual
machine boots: the firmware's `system`, `system_ext`, `product` and the brand's
own partitions (`mi_ext`, `mi_product`, `my_*`, `prism`, `optics`), joined on
one read-only disk with the vendor side of the application's support pack. A complete release
of this project is taken over unchanged. It depends on Foundation, zlib, bzip2
and the libraries carried in
[`third_party`](Sources/CFirmware/third_party/README.md), and it builds on iOS,
macOS and Linux.

`FirmwareImporter` is the whole interface. `inspect` says what a file holds
without writing; `run` writes the folder and publishes it only when it is
complete, as `refresh` does with a system that is there. All block and are
cancelled through a closure.

## Contracts

- Input is untrusted. Sizes, offsets and counts are checked before use, and
  arithmetic on them cannot trap. Hashes and checksums the firmware carries are
  verified by `run`.
- The input is read in place through a stack of `ByteSource`s, the disk is
  written once and then read back, and memory stays below 150 MB.
- The disk and its layout are what
  [`ubd-disk.py`](../../android/lineage-24/tools/ubd-disk.py) makes from the
  tracked disk policy, with the brand's partitions behind the policy's own. A
  partition the firmware lacks is the support pack's `empty` image, also each of
  the pack's `optional_partitions`: first-stage init stops without one its fstab
  names.
- A firmware in which no application folder is a screen reader's gets the pack's
  `odm_screen_reader` image as `odm`. That is known only once the system is
  written, so `odm` is written last and always has the room of the larger image.
- A phone's properties that are wrong for the virtual machine's hardware or
  kernel (`PhoneProperties`, each with its reason) become comments in the
  `build.prop` files. ext4 is changed in place; EROFS gets a copy of the file
  behind the image, for which every partition of the firmware has 256 KiB. The
  images are still checked against the firmware's hashes. The manifest lists the
  files under `properties_disabled`, and one that could not be changed as the
  warning `propertiesKept`. In the same way `sys.use_memfd=true`, which only the
  system may say, takes the place of a comment in the system partition's file
  (`properties_said`): the kernel has no ashmem.
- A system without 32-bit support gets a vendor side without it: the import turns
  on the lines that the pack's odm images hold for that as comments
  (`Only64Bit`). The system's own programs and zygote scripts decide, not its
  properties, and a system that does not show it keeps the vendor side as it is.
- The modules (APEX) that the system holds compressed are unpacked
  (`UnpackedModules`) into an EROFS image that the import writes itself
  (`ErofsWriter`): the pack's partition `apex_unpacked`, which is the disk's last
  one because its size shows only then. Each folder in it is a complete copy of the
  system's, with the owners, times and labels of the files there. A module counts as
  unpacked only when what is on the disk has the name, version, key and root digest
  that `apexd` would ask for and its hash tree has that root; any other stays
  compressed. Too little space for the image leaves the pack's empty one, as does a
  system without compressed modules or a pack without the partition. The manifest
  says which under `modules`. `bytesNeeded` counts the image and `bytesOptional`
  says how much of that the import can do without.
- The SELinux policy of the imported system and the pack's vendor side is
  compiled at import (`PrecompiledPolicy`) with Android's own compiler, and goes
  into the empty files that the pack's odm images have for it. It is byte for byte
  what init's `secilc` makes of the same files, and init checks its hashes against
  the system's. The files stay empty, and every start compiles the policy, for
  an Android version other than the pack's, for a system that has `system_ext` or
  `product` as folders, and for a policy the compiler refuses. The manifest has
  the outcome under `policy_precompiled`. A change of the CIL files that init
  gives `secilc`, of its options or of `SEPOLICY_VERSION` must be made here too.
- `refresh` gives a system that was imported with another support pack this one,
  without the firmware's file. The manifest's `import.support` names what an
  import took from the application (`SupportPack.identity`); `isOutdated` compares
  it, and a system without it counts as older. The firmware's partitions and the
  unpacked modules stay in their places, checked against the old layout, and the
  rest is made as an import makes it: the result is what an import with the new
  pack writes, byte for byte while the pack's images fit their places. On APFS the
  disk is a clone, so only the pack's size is needed. The runtime wants every
  partition right behind the one before, so what a grown image leaves becomes a
  partition `spare_N` that nobody mounts. The `release_id` stays, and with it the
  data. A property that is no longer disabled stays a comment. A change of the
  importer that older imports are to have as well raises `SupportPack.revision`;
  the lists of `PhoneProperties` count by themselves.
- The manifest says under `import.seconds` how long the import took, whole and by
  its parts, and under `import.bytes` the disk's size.
- An incremental or encrypted package is refused. A system that may not boot is
  imported with a warning.
- The package has no words for people: the application words its errors and
  warnings.

## Trying a file

```sh
swift run firmware-import inspect --support DIR FILE...
swift run firmware-import run --support DIR --out DIR FILE...
swift run firmware-import refresh --support DIR --out NEW-DIR OLD-DIR
```

`swift test` needs `python3`, `mkfs.erofs`, `mke2fs`, `debugfs` and the shared libraries of
Brotli, LZ4 and Zstandard; without them the tests on synthetic firmware are
skipped. `FIRMWARE_FUZZ` sets how many damaged copies of each file are tried.
With `FIRMWARE_MOUNT` set, root on Linux also mounts every kind of changed file
system and reads it through the kernel.
