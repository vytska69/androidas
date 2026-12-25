# Andarium

Andarium is the iOS application that runs one Android (LineageOS 24, Android
17) guest at a time on the Darwin runtime. No Android ships inside the app: the
user imports a phone's firmware, or an Andarium release, into each virtual
machine, keeps one or more of them, and creates, sizes and erases the guest
of each ([Systems](#systems)). [Kernarium](../Kernarium/README.md) stays
the developer application for Linux guests and Android bundles. Andarium also
runs on Apple silicon Macs in Designed for iPad mode (macOS 27.0 minimum via
`LSMinimumSystemVersion`) and builds for the iOS Simulator, where the guest
renders on the CPU for UI tests
([`graphics.md`](../docs/graphics.md#ios-simulator-software-renderer)).

## Ownership

`Andarium/Shared/` holds screens and models shared by both app targets;
`Andarium/Preview/` provides Simulator mock screens and launch arguments;
`Andarium/Live/` owns device runtime, storage and session wiring;
`AndariumCore/` is the UIKit-free Swift package for model, storage and ADB
logic (re-exporting `GuestHostCore`); `FirmwareImport/` is the package that
reads a firmware and writes the system folder; `AndariumTests/`, `AndariumUITests/`,
`AndariumPreviewUITests/`, `Config/`, `scripts/`, and `Andarium.xcodeproj/`
hold tests, entitlements/manifests/xcconfigs, tooling, and the Xcode project.
Shared hosting code (runtime loader, display/touch view, shader caches) lives
in [`../GuestHost/Sources`](../GuestHost/README.md), and the runtime-free
views both targets build in `../GuestHost/UI`.

`Andarium.xcodeproj/project.xcproj` uses Xcode 27's JSON format; run
`xcrun xcprojformatter --update Andarium/Andarium.xcodeproj` after any hand
edit. All configurations inherit from `Config/Andarium.xcconfig` (Release from
`Config/Release.xcconfig`, which AltStore includes), which
includes `../GuestHost/Config/Signing.xcconfig`; the signing team stays in the
ignored `Signing.local.xcconfig`
([`GuestHost/README.md`](../GuestHost/README.md#signing)).

## Targets

- `Andarium`: the device application (iPhone, iPad, and Apple silicon Mac in
  Designed for iPad mode), embedding the Android runtime frameworks and the
  [support pack](#support-pack), but no Android system: a person imports one.
  Runs one scene and one guest per process (`AndariumProcess`),
  pauses when backgrounded except during active background media or Picture in
  Picture ([Runtime](#runtime)), and requires the Increased Memory Limit
  entitlement (Extended Virtual Addressing is optional;
  `Config/Andarium.entitlements`).
- `AndariumUITests`: UI tests of `Andarium`, never shipped in the app.
- `AndariumPreview` and `AndariumPreviewUITests`: Simulator-only mock target
  (`Shared` + `Preview` + `GuestHost/UI`, no runtime) driven by launch
  arguments in `Preview/AppEntry.swift` and `scripts/capture-screens.py`. A
  hook in `Shared` that only the mock target uses sits behind
  `ANDARIUM_PREVIEW`, which only this target defines:

```sh
xcodebuild -project Andarium/Andarium.xcodeproj -scheme AndariumPreview \
    -destination 'platform=iOS Simulator,name=iPad Pro 11-inch (M5)' build
```

## Devices

Andarium requires Metal 4 (A14 or later), verified at launch by
`HostDevice.runsGuestGraphics` (`UIRequiredDeviceCapabilities` lists `metal`;
Simulator software rendering always passes). Every configuration sets
`SUPPORTS_MAC_DESIGNED_FOR_IPHONE_IPAD=YES`, and `ITSAppUsesNonExemptEncryption`
is `NO` in `Config/Info.plist`.

- **iPhone:** portrait-only UI where Android owns display rotation (fed via
  `DeviceOrientationObserver` when the release carries the `orientation` host
  feature, [Kernarium](../Kernarium/README.md#automation-runs)) and sensor axes
  stay fixed.
- **iPad:** full-screen or windowed, host drives rotation (Android stays at
  rotation 0, display follows the scene, sensor axes follow interface
  orientation via `MotionMount` / `SessionOrientationPolicy`). Home draws one
  column, or two where its space is wider than tall (`HomeArrangement`); a
  sheet, an alert or the keyboard over it never changes that.
- **Folding iPhone:** cover display behaves as an iPhone (with a camera-strip
  side-key column unless Whole screen is active); inner display behaves as an
  iPad, splitting Home/sheets around the hinge when bent and using a laptop
  deck pose when bent sideways (`FoldLayout.swift`, `FoldSceneReader`).

### The screen area

"Screen area" in Home's Display sheet, beside the resolution (shown on devices
with a sensor housing, home indicator strip, or rounded corners; absent on Mac,
Vision Pro, and home-button iPhones), selects how the guest fills the display on
the next start (`ScreenAreaPreference`, default `whole`):

- **Safe area:** keeps Android clear of housing, corners and indicator strip.
- **Extend to bottom:** extends into the bottom indicator strip (deferring the
  bottom edge gesture so first swipes reach Android) while staying below any
  top housing.
- **Whole screen:** fills all edges and reports obstructed regions (housing,
  strip, corner radii/padding) in rotation-0 guest pixels via the release's
  `android.display_edges` helper
  ([Android README](../android/lineage-24/README.md)); requires the helper on
  displays with a housing and falls back to Safe area (or Extend to bottom on
  housingless displays) with a per-boot notice on failure.

Geometry readings use public APIs plus a per-model `HousingTable` (checked by
opt-in `HousingTableDriftTests`). Releases listing the `edges` boot option
receive `androidboot.kernarium.edges=` at normal boot (skipped once after an
incomplete boot and never used in Recovery), verified and updated per boot via
`EdgesLink` / `EdgesAreaRule`. Everything behind the guest display stays black
in both light and dark appearance (`AndariumHostingController`); Android is not
told crease geometry.

## Build

Packaging the Android runtime and making the support pack of the installed
accepted release require no Linux runtime build:

```sh
cmake --preset kernarium-ios-device-android
cmake --build --preset kernarium-ios-device-android
Kernarium/scripts/package-ios-frameworks.sh --runtimes android
Andarium/scripts/make-support-pack.py
xcodebuild -project Andarium/Andarium.xcodeproj -scheme Andarium \
    -destination 'generic/platform=iOS' build
```

Frameworks write to `.build/kernarium-xcframeworks` (shared with Kernarium).
`UmlArm64Aot.xcframework` is packaged for Simulator runtimes from the accepted
AOT artifact and for device runtimes when `accepted-aot.env` accepts it for
archives (or via `-DUML_AOT_ARTIFACT=DIR` for measurement builds).
The AOT component runs only with the release it was made from, so it speeds up
that release once imported and stays unused with any other system.
`stage-system-image.py` verifies the accepted release manifest, layout and any
Magisk `root/` files (`verify-magisk-boot.py`) into `.build/andarium-system`,
the four-file form a virtual machine's `system` folder has. It may stage an
unsigned proof image too (`--release DIR --unsigned-proof`, optionally
`--aot-artifact DIR`), for a fresh or isolated guest instance
(`ANDARIUM_GUEST_INSTANCE`). An application that carries either is refused by
Release archives.

### Support pack

`make-support-pack.py` writes `.build/andarium-support`, which the application
carries as `andarium-support`: the accepted release's vendor side, from which a
system disk is made for imported firmware (Android 17 or later).
`support.json` names the images, their sizes and SHA-256.

- `vendor.img`, `recovery.img` and `kernel-command-line.txt` are the release's.
- `init_boot.img` has another first-stage `fstab.uml`: `system`, `system_ext`
  and `product` mount as EROFS or ext4, and the partitions phone makers add
  (`optional_partitions` in `support.json`) mount where the imported system has
  a directory for them. First-stage init waits for every partition its fstab
  names and stops without one, whatever its flags, so the disk must hold all of
  them; `empty.img` stands for each one the firmware lacks. `mipatch` is not in
  the fstab: HyperOS's own init waits five seconds for it and mounts it itself.
  The last of them, `apex_unpacked`, holds the modules (APEX) that a system has
  compressed, unpacked by the import. The fstab binds its folders over the system's,
  so Android starts as with modules that came unpacked: `apexd` need not unpack
  them into the data partition at the first start, nor read them from there through
  dm-verity at each one. It checks their signatures as before. This happens before
  the first `apexd` because init and `apexd` remember between two starts whether a
  system has compressed modules; `odm.img` also sets `apexd.config.use_fiemap=false`,
  as the release does, so that a data disk used with an unpacked system still starts
  one with compressed modules.
- `odm.img` has empty files in place of the SELinux policy precompiled for the
  release's own system. The import
  [fills them](FirmwareImport/README.md#contracts) with the imported system's,
  and init compiles it at every start where they stay empty. The image adds the
  files of
  [`support-pack/`](support-pack): the host's adb key for a stock adbd, the wake
  lock of a connected host, Xiaomi's overlays of `mi_ext` and `mi_product`, and
  [`imported_hardware.xml`](support-pack/imported_hardware.xml), which takes a
  phone's telephony features away: there is no radio, and a phone process that
  looks for one never rests. Android does not check or compile applications
  before its first screen: [`init.compile.rc`](support-pack/init.compile.rc)
  leaves that to [`compile.sh`](support-pack/compile.sh), which does it once for
  each version of the system, slowly, from half a minute after the screen reader's
  first words on, for which it waits up to ten minutes, or five minutes after a
  start without a reader. TalkBack and the voice come first, then HyperOS's
  interface, Play services and what else every start runs, then the rest without
  the overlays, which have no code. TalkBack is compiled to machine code: first
  the parts that ART saw in use, later the whole. The next start goes on where
  one ended. logcat has it under
  `andarium_compile`. Its properties keep Android from restarting because a
  maker's application crashes for want of the maker's HAL; HyperOS overrides
  them, so `init.imported.rc` switches its rescue off, and with it the rescue
  from a system server that does not stay up. The same script hides the packages
  that drive a Pixel's own modem, display and camera, and Qualcomm's telephony,
  satellites and location, which ran and crashed without them. It stops the
  services of HyperOS that ask for hardware of the phone, has SurfaceFlinger
  prepare only the shaders of the first screens, and lets heaps grow as Android
  does on a phone with 4 GB where the system has the smallest steps. The overlay of
  [`boot-overlay/`](support-pack/boot-overlay) lets Android finish its start
  before the system's interface has drawn the wallpaper and without the five
  seconds that it waits in vain for the lock screen, so the screen reader starts
  then; until the interface answers, Android itself keeps the lock screen
  shown and secure. Its `build.prop` ends
  with the properties of a 64-bit vendor side behind the mark `#only-64-bit`,
  which the import takes away for a system without 32-bit support.

  The release's vendor side turns every boot animation off, for drawing a fast
  one slows the start. [`boot-animation.sh`](support-pack/boot-animation.sh)
  reads the frame rate of the imported system's own and lets it run up to 12
  frames a second: HyperOS 4 has 5, LineageOS 60, so the former is shown and the
  latter is not.

  [`light/`](support-pack/light) is a lights HAL for a machine without lights. The
  release does without, but the system server of HyperOS 4 takes the notification
  light at its start without asking whether there is one, and ended there again and
  again. The program beside its source is made by `build.sh` with the Android NDK.
  For the same reason HyperOS, and no other system, is told of Bluetooth
  ([`hyperos_hardware.xml`](support-pack/hyperos_hardware.xml)): without the feature
  its audio service ends the system server. It is told of a phone without a SIM card
  too, for its phone process ends again and again on a tablet. The adapter it then finds is off, and
  where the host lends no Bluetooth it cannot be turned on. HyperOS's `iorapd`,
  which needs a driver of Xiaomi's kernel, is stopped for good.

  Android's own log reaches the console, which is what the application keeps and
  shares, where Android does not start: [`boot-log.sh`](support-pack/boot-log.sh)
  writes the end of logcat's crashes, errors and waits there after about 3, 8,
  18, 38 and 78 minutes, and when the zygote ended, less and less often. Its lines
  begin with `andarium-log: `, a dump is below 80 KB, and once Android is up there
  is none. It writes to `/dev/kmsg` and not to the terminal, whose bytes the
  kernel's lines could split, and has an SELinux domain of its own for that
  (`odm_sepolicy.cil`). In its lines the words that the application looks for in
  the kernel's and init's lines are changed, such as `init - ` for `init: `.

  The first time an imported system starts with VoiceOver on
  (`androidboot.kernarium.screen_reader=1`),
  [`screen-reader.sh`](support-pack/screen-reader.sh) turns its TalkBack on for
  the foreground user, without adb: the added one, Google's or Samsung's. It
  starts with the zygote and writes the setting after Android's settings are
  there and before its accessibility service, which then finds TalkBack as at a
  later start and binds it while the rest of Android still starts. Where no
  voice is chosen, it chooses eSpeak NG at this first start, for Google's took
  up to two minutes after the start to say a word; the person chooses another
  in Android's text-to-speech settings. At a later start it writes down the voice
  that Android takes without a choice, because TalkBack compares its voice with
  that setting when the start ends, and connects anew where it is empty. It also
  starts the chosen voice, for Android gives one 30 seconds to connect and
  TalkBack loses its first words with that; it
  asks until the voice has a process. It runs as
  root, because HyperOS refuses the shell user, and so the application's own
  switch over adb, the permission to write settings until the person allows it
  in the developer options. A setting written while the accessibility service
  knows no installed readers would be dropped, so the script then makes Android
  read them, by a change, taken back at once, of a package that has no process,
  and writes afterwards, or a second after Android has dropped an earlier one.
  It repeats that until TalkBack has run for a minute
  after the start and the user is unlocked, and gives up after about 15 minutes
  until the next start; its steps are in logcat under `andarium_reader`.
  Afterwards the person's own choice stands, and a later start only makes sure
  that a TalkBack that was left on runs. It changes no package there before
  Android has had its own turn to read the readers, for that would skip it.
  The release's eSpeak NG is in `/odm/app`, its files as the release stores and
  signs them with the results of ART's check of their code (`.vdex`), and their
  licences. Applications keep Google's voice, whose priority is higher, until
  the setting names another.
- `odm_screen_reader.img` is that image with the release's TalkBack beside eSpeak
  NG. The import puts it in the place of `odm.img` for a firmware that has no
  screen reader.

`boot-overlay/AndariumBootOverlay.apk` is committed, for the pack is made without
Android's tools. After a change of its sources make it again, against the
`android.jar` of API 28, and sign it with a key made for this and thrown away, so
that nobody can sign an update of it; its version is then a new one:

```sh
aapt2 compile --dir res -o res.zip
aapt2 link -I android.jar --manifest AndroidManifest.xml -o unsigned.apk res.zip
apksigner sign --ks throwaway.jks --min-sdk-version 28 --v1-signing-enabled false \
  --out AndariumBootOverlay.apk unsigned.apk
```

An imported system must have `system/etc/selinux/mapping/202604.cil` and
`system/etc/selinux/plat_sepolicy_genfs_202604.cil` (the vendor's API level);
init stops without them.

An accepted release imported whole keeps its own disk and does not use the pack.

Run hosted tests in the Simulator (after packaging Simulator slices with
`package-ios-frameworks.sh --sdk simulator --runtimes android`; test action
uses null audio output). Tests that read or boot the system take it from
`Library/Guest/system` of the test host (`HostedSystem`), where an installed
release has to be put first:

```sh
xcodebuild test -project Andarium/Andarium.xcodeproj -scheme Andarium \
    -destination 'platform=iOS Simulator,name=iPad Pro 11-inch (M5)' \
    -only-testing:AndariumTests
```

See [`docs/testing.md`](../docs/testing.md#apple-builds-and-kernarium) for
Simulator destinations and Mac Designed-for-iPad derived-data rules.

### Configurations

Debug, Release and AltStore support launch automation variables, harness console
reports, and copy-mode document picking (`Shared/CopyDocumentPicker.swift`,
enforced by the "Check document pickers" build phase running
[`scripts/check-document-pickers.py`](scripts/check-document-pickers.py),
staging copies under `tmp/PickedFiles/` and sweeping stale temporary folders on
startup; the firmware's picker alone opens the original,
`Shared/FirmwarePicker.swift`). JIT policy and UI live in the app target (`Shared/Jit.swift`,
`Live/JitDebugger.swift`), not `AndariumCore`.

Release is used by Archive (`xcodebuild -project Andarium/Andarium.xcodeproj
-scheme Andarium archive`, app icon `DuskJade`).

AltStore, for the AltStore PAL marketplace, is archived by the
`AndariumAltStore` scheme. `Config/AltStore.xcconfig` includes Release and
differs in these ways only: the bundle identifier is Release's with `.pal`
appended, the app icon is `DuskEmber`, the `ALTSTORE` and `NO_JIT` conditions
leave out `JitDebugger`, the StikDebug link, every JIT surface of the app
(Home's row and card, the boot question, the Stats tag) and the `stikdebug`
scheme of `Info.plist`, the files that hold the JIT's words (`JIT.xcstrings`,
`WhatsNewJIT.xcstrings`, `WhatsNewJIT.json`) are not in the bundle, there is
no update notice (so no `altstore` or `sidestore` scheme), What's New lists
no entry about a feature the build lacks, and every feedback report names the
configuration and the install source `AltStore PAL` without the picker. The
runtime frameworks are Release's: the JIT engine inside them, GuestHostCore's
`Jit/` sources and the loader's JIT entry points remain, and nothing in the
application turns JIT on.

On Release and AltStore install/archive actions, two gates run:

- [`scripts/check-embedded-artifacts.py`](../scripts/check-embedded-artifacts.py)
  verifies the support pack against the accepted Android release
  (`--android-support`; no Android system in the application), kernel (neutral
  `kernarium@kernarium` banner), AOT framework (`--aot`), and Acknowledgements
  digest (`--acknowledgements`) match the archived commit and staged/packaged
  outputs; unsigned proofs and dirty inputs fail, and pending input changes
  require an explicit `PENDING_INPUTS_DECISION`. The same phase fails an
  archive that carries FEXCore or the x86-64 gadget engine in any binary
  (`scripts/check-no-fexcore.py`, `scripts/check-no-x86-engine.py`).
- [`scripts/check-release-archive.py`](scripts/check-release-archive.py)
  rejects invalid or placeholder X handles, feedback receivers (including RFC
  2606/6761 domains), or update hosts; private host paths or debug maps in
  binaries/frameworks; linked test frameworks or test-support modules
  (`AndariumCoreTestSupport`, `GuestHostCoreTestSupport`);
  Simulator-only `KERNARIUM_AUDIO_OUTPUT`; and enforces `CoreBluetooth` /
  `NSBluetoothAlwaysUsageDescription` presence while forbidding peripheral
  usage, Bluetooth background modes, or Bluetooth required-device capabilities.

Bluetooth code compiles into both configurations under `ANDARIUM_BLUETOOTH`
(central role only, no background mode, hidden behind `ANDARIUM_BLUETOOTH_LE=on`).
Privacy manifests (`Config/PrivacyInfo.xcprivacy`, `Kernarium/PrivacyManifests`)
are checked during framework packaging by `scripts/check-privacy-manifests.py`.
The application also reads `ProcessInfo.systemUptime` for its thermal report,
which `PrivacyInfo.xcprivacy` does not currently declare.

### Send feedback

Compiled in under `FEEDBACK_MAIL` (every configuration) only when ignored
`Config/Feedback.local.xcconfig` (copied from `.example`) sets
`FEEDBACK_RECEIVER` into `Info.plist` (tests/captures pass
`FEEDBACK_ADDRESS=feedback@example.com` on the `xcodebuild` command line;
`AndariumPreview` never reads the local file). Logic lives in
`Shared/Feedback/Logic/` (also tested via `AndariumCore`) and strings in the
`Feedback` table; the mail subject prefix and diagnostic info block stay
English.

Requires both subject and details, attaches bug reports (inspectable in a
read-only unextracted archive viewer), screenshots, media, and Files via the
copy-mode picker while rejecting Android package files
(`.apk`/`.apks`/`.xapk`/`.apkm`). Nothing about picked files is logged or
retained after the sheet closes.

### Follow developer on X

Compiled in under `FOLLOW_X` in Release and AltStore builds only when ignored
`Config/Developer.local.xcconfig` sets `DEVELOPER_X_HANDLE` (handle only, never
a URL) and ignored `Config/Local/x-logo.svg` is present (neither is tracked;
build and archive gates verify both). Debug tests/captures enable it with
`FOLLOW_X_HANDLE=example_handle` (drawing the stand-in cross of
`XLogoGlyph.xcassets`, or the maker's logo with `FOLLOW_X_LOGO_SOURCE=local`).
Passive `openURL` row in Info with no tracking, badge or stored state
(`Shared/FollowX/`, `FollowX` string table).

### Update notice

Uses [GuestHost's Update notice](../GuestHost/README.md#update-notice) with
Andarium's AltStore source at `sideload/source.json` (served from `main`,
updated after each release is published, validated by `guest-host-core`).
Compiled in under `UPDATE_NOTICE` in Release builds only (AltStore has none) when ignored
`GuestHost/Config/Update.local.xcconfig` names a host (Debug tests pass
`UPDATE_SOURCE_HOST` / `UPDATE_SOURCE_PATH`; `AndariumPreview` uses a mock
file). Adds `altstore` and `sidestore` to `LSApplicationQueriesSchemes` (every
build declares `stikdebug` but AltStore), checks at most once daily on Home when idle and
never during runs, tests, or Low Data Mode (`Live/AppUpdateLaunch.swift`).

### Home toolbar menu

When Send feedback is compiled in, Home and Welcome replace the Info button
with a toolbar menu keeping Info's glyph and accessibility label (`Info`,
separator, `Send feedback`; `Shared/HomeMenu.swift`). Without it, Info remains
a plain button and no menu code is compiled.

## Model and storage

[`FirmwareImport`](FirmwareImport/README.md) turns a firmware file into the
system folder of a virtual machine.

`AndariumCore` owns all platform-independent state and rules, tested on the
host (`andarium-core`, [`testing.md`](../docs/testing.md#andarium)); UI
controls are gated on runtime `Capabilities`.

- **Memory.** Bounds and defaults come from the loaded runtime (`MemoryPolicy`),
  with a 1.5 GiB Andarium floor (`Limits.minimumMemoryMiB`). Home and System
  warn above conservative RAM (`MemoryWarning`) and VRAM thresholds
  (`GraphicsMemoryWarning`); launches missing Increased Memory Limit (or with
  insufficient address space for a VM) display a persistent `EntitlementNotice`
  card linking to sideloading setup. A start the host refuses for memory on
  such an installation ends on the failure screen under the same notice: its
  title and How to fix button, a text that points at the button to install
  again (`EntitlementNotice.explaining`), and a report line that names the
  capability. The failure screen's column scrolls where the text size makes
  it taller than the screen.
- **Virtual machines.** A process runs one virtual machine. The ordinary one
  keeps `Library/Guest/` and the install's earlier keys and records; each
  other one (`VirtualMachines.swift`, a name of up to 24 characters in any
  language) is a folder `Library/Guests/<identifier>/` with its own guest,
  snapshots, app catalogue, ADB key and remembered text-message sender.
  People call them profiles. Home has one Profiles row, which names the one in
  use and the one chosen and opens the Profiles sheet (`ProfilesSheet`,
  `ProfilesModel`): each profile is a tree, its root and its snapshots. A root's
  dialog chooses it (`VirtualMachineSwitcher`) or deletes it, and a root with
  neither is no button: the one chosen says in a line that another comes first,
  and the one in use says why as its hint; the plus button
  opens the name sheet (`ProfileNameSheet`), and a successful create chooses the
  new one. A choice is stored for the next start and asks to close and reopen
  Andarium; the application never ends itself. The first-launch screen's
  capsule (`ProfileLaunchCapsule`) opens the sheet, and the card after an icon
  of another profile's app (`ProfileIconCard`) chooses that profile. Only a
  person's own launch reads the choice (`AppEntry.readsSavedChoice`): one that
  states no launch setting, the JIT, engine, debugger and haptics settings and
  `ANDARIUM_GUEST_INSTANCE` included, and is no test or probe. Every other
  launch, and an erase at launch, acts on the ordinary virtual machine. The one
  in use and the one chosen cannot be deleted; a delete renames the folder
  first, and a start finishes one a kill left. What a run leaves for the next
  launch (the pause and edges markers, the session and start records) belongs
  to the virtual machine that ran, the ordinary one's staying in
  `Application Support`; MetricKit reports, the camera's colour data and the
  install's preferences are shared. A Home Screen icon, Shortcuts
  action or Spotlight entry belongs to the virtual machine it was made in (an
  entry made before there were several belongs to the ordinary one): it opens
  there only, and elsewhere says which virtual machine it is in and shows the
  fallback picture, never this one's artwork; Spotlight and the Shortcuts list
  offer the apps of the one in use. A harness's isolated instance offers and
  opens none. A failed create or delete shows its title and, where the reason
  is Andarium's own (a name taken or too long, the list unreadable), that
  reason, never the system's sentence, which names a folder. Erase deletes the
  guest's files and keeps the virtual machine, its name and the records of its
  icons.
- **Storage and updates.** Guest data lives in the virtual machine's folder,
  `Library/Guest/` for the ordinary one (kept free of spaces for UBD kernel
  arguments, `DiskPath`). The runtime creates and only grows `data.img`;
  pending resizes apply at the next start (`Lifecycle.start`).
  `InstanceRules.decide` enforces the
  [guest instance contract](../android/lineage-24/README.md#guest-instance-storage),
  cloning `data.img` across updates until the updated Android boots. Erasing a
  virtual machine deletes all guest data, snapshots, ADB key, installation
  identity, and SMS state. Guests are excluded from iCloud/computer backups
  unless "Include in backups" is enabled; snapshots are never backed up.
  Set Up removes nothing that holds guest data: it goes on only when a folder
  listing that throws shows none of `InstanceFiles.setUpGuardedNames` (data and
  first-release disks, `instance.json`, the key store's files, snapshots), and
  otherwise leaves the folder as it was. Home then offers Repair (writes the
  settings only), Erase, or Try Again for an unreadable folder; only a
  confirmed Erase removes a first-release disk.
- **Snapshots.** APFS clones of `data.img` plus `instance.json` under
  `Snapshots/` in that folder (`SnapshotStore`, `SnapshotDriver`,
  `SnapshotWords`), retaining installation identity on restore. Create, Restore
  and Delete run only while stopped (Create also requires clean shutdown, no
  pending update, and APFS cloning); each has a single atomic rename commit
  point with startup recovery (`TwoDiskStorage.recoverSnapshots`). Restoring an
  older Android triggers an update on next start; newer Androids or older
  layouts are refused. Rename works at any time. The Profiles sheet lists the
  snapshots of every other virtual machine from its own folder
  (`SnapshotFolder`, `ProfileSnapshots`) and deletes one there, unless that
  folder records an unfinished restore; taking and restoring belong to the one
  in use.
- **Key store records.** `GuestKeyStore` keeps a locked disk's master key
  sealed to the device's chip keys (the `ChipKeys` seam; the application's
  Secure Enclave implementation is not wired yet). `keystore.json` indexes the
  generations; the sealed, code and recovery files name their store and
  generation in both name and header; `instance.json` schema 3 records the
  lock. Lock, re-seal and Erase each write `keystore-journal.json` first
  (objects owned, referenced and retired), and launch recovery rolls an
  unfinished one forward or back by name and header, never deleting a file
  that names another store or generation. The recovery code (15 random
  bytes, typed as 24 Crockford symbols and a check symbol of the same 32; the
  entry folds width forms) is shown only after a fresh owner
  check opens the `code` key and the code opens the recovery file; a start
  never uses that key. An index whose chip keys belong to another app is not
  damaged: the code re-seals it under this app's keys and none of the other's
  is used or deleted. The macOS Android launcher and
  `tools/boot_android.py` refuse such a folder
  ([block devices](../darwin/device/block/README.md#folders-locked-with-andariums-key-store)).
- **Release notes.** Stored in `Shared/WhatsNew.json` and
  `Localization/WhatsNew.xcstrings` (`WhatsNewRules`, `WhatsNewStore`). Home
  shows a launch-limited ribbon for eligible device/feature entries up to the
  current build, suppressed in harness/test launches. An entry names the
  feature it is about in its `requirement`; Info's history and the ribbon leave
  out an entry about a feature the build lacks (`WhatsNewFeature.decidedByBuild`:
  the JIT, the update notice, and text to speech, which the Android release
  carries as `SystemInfo.supportsHostSpeech`). The notes about the JIT are an
  addition file, `Shared/WhatsNewJIT.json` (`WhatsNewAddition`), with its own
  table, which the AltStore configuration leaves out; its entries join a
  release or take the place of one of its entries.

## Systems

The Android system is the virtual machine's own: the folder `system` beside its
data (`MachineSystem`), laid out as an installed release. Without one, Home
offers only Choose firmware (`NoSystemView`, `AppModel.systemMissing`), and
nothing can be set up or started. The folder is never backed up, stays when
the data is erased, and goes with the virtual machine.

- **Import.** `FirmwareModel` and `FirmwareSheet` choose the files, show what
  `FirmwareImport` says of them, and import off the main thread with progress
  and Cancel; the screen stays on. The originals are read in place under one
  security-scoped access; a copy is offered where iOS refuses that. The importer
  writes `<folder>.partial` and renames it last. A system that replaces another
  arrives as `system.new` and is swapped in after the data is settled; where both
  do not fit, the old one goes first, and the summary says so
  (`SystemImportPlan`). A launch removes what an interrupted import left, and
  Home says it was interrupted. VoiceOver hears the end, and on the return from
  the background how it goes on (`ImportVoice`); iOS gives a short time there
  (`PauseTaskAssertion`), and the import waits after that. The console log's
  heading says how long it took and how large the system is (`SystemInfo.importLine`).
- **A newer Andarium.** An imported system holds the support pack of the Andarium
  that imported it. Where this one's is another (`FirmwareModel.isOutdated`), Home
  says so, and the next start first lets `FirmwareImporter.refresh` write
  `system.update` beside the system and swaps it in, with progress and Cancel.
  The data, the `release_id` and the firmware's part stay, and the file is not
  asked for. Where that fails or is cancelled, the old system starts, and the
  next launch offers it again. An imported system may therefore change its disk
  under one `release_id` (`InstanceRules`).
- **Data.** A phone's firmware never starts on data another system wrote
  (`InstanceRules`, `SystemImportPlan.mayShareData`): replacing it erases the
  virtual machine's data after a confirmation. Data stays only between
  Andarium's own releases.
- **Identity.** `SystemInfo` reads `product_family` `imported-android` and names
  the system by the manifest's `import` record. Translated libraries match by
  release, so only an Andarium release uses them.
- **A start that fails.** `BootDiagnosis` reads the console for the last stage
  (kernel, init, bpfloader, zygote, system_server) and a known reason, such as
  the service init restarted Android for, also when Android restarted until the
  runtime gave up. The slow start notice and the end screen say it, share the console log, and the run
  report has the same line in English.

## Runtime

Andarium drives the Android runtime via `GuestHost`'s loader. A clean Android
power-off releases guest RAM and returns to Home for another start in the same
process; unclean exits, host stops, or `KERNARIUM_RUNTIME_RESULT_MEMORY_REFUSED`
show the end screen and require reopening the app.

- **Background.** Backgrounded guests pause (`PauseController`) unless set to
  **Keep media playing** (requires `android.media_bridge`; keeps Android
  running screen-off with GPU held via `hold_gpu_when_idle`, background waiters
  frozen via `HeldGPUFreezeSession`, minute write-back, Now Playing + remote
  commands via `MediaBridgeClient` over hostile-guest-bounded ADB stream, and
  `MediaCushionPlan`; disables Android background audio hardening per boot) or
  **Picture in Picture** (`GuestPictureInPicture`, non-mixing audio session,
  dynamic vCPU QoS following audio activity). Both modes close the microphone,
  pause on phone calls (`LiveCallProbe`), and can be disabled for testing with
  `ANDARIUM_BACKGROUND_MODES=off`. Limits: `SILENT` detection (~60 s) is
  guest-wide and counts periods discarded while output is unavailable. Opt-in
  guest coverage: `MediaBackgroundGuestTests`.
- **No Google apps, on purpose.** First-boot screen and every Send feedback
  sheet state that Android ships without Google apps; these are the sole
  strings permitted to name Google (`scripts/localization.py`).
- **Boot screen.** A bar at the top over the guest's display, with nothing
  dimming or covering what Android draws below it: the state, the step, the
  elapsed time, the stage `BootDiagnosis` reads (`BootStanding`) and, from the
  console's first line, **Share console log**. **Show details** opens the steps,
  the slow start notice with Stop, and the notes in part of the height
  (`BootBarLayout`); the choice is kept (`BootDetailsPreference`). The JIT
  question and the card of an app that waits for Android show with the details
  closed too. The guest takes no touch before the run
  (`Phase.guestTakesTouches`). Recovery keeps an opaque screen. VoiceOver hears
  each new stage once and, after two minutes without news, that the start goes
  on (`BootAnnouncer`).
- **The log of a start, afterwards.** While Android starts, its console is
  written beside the session records (`StartLogKeeper`, `start-logs/`, not in
  backups): at each stage or fault, every 15 seconds, when Andarium leaves the
  foreground or memory runs short, and at the end, with the application's
  folders left out as in the shared log. It outlives a guest kernel
  panic, which ends the app. **Share the last start's log** on Home and on the
  end screen shares it with the start before; erasing the virtual machine, or an
  import that erases it, deletes both.
- **Slow start.** After a patience threshold on the pause-aware `GuestRunClock`
  (`SlowStart`), the boot screen offers synced Stop (`RunStop`/`StopSettle`)
  and Send feedback with a masked start log attached. The log includes stage
  times and session-record diagnostics for the current boot, and can quote
  the app's console tail when the record has no output (`BootRecordBinding`).
- **Recovery and time zone.** Seeing `init: starting service 'recovery'` on the
  console switches the session into recovery mode (`ConsoleScanner`). Every
  start passes the host time zone (`GuestTimeZone`,
  [Android README](../android/lineage-24/README.md#time-zone)).
- **Haptics.** On Taptic Engine devices, plays guest vibrator effects over
  vsock 5557 (`HapticsProtocol`) while foregrounded; controlled by the
  per-guest Haptics switch or `ANDARIUM_HAPTICS=0` (neither governs game
  controller rumble).
- **Clipboard.** Sends text copied on the device to Android over vsock 5562
  (`ClipboardProtocol`, state machine `ClipboardHost`, run glue
  `ClipboardSync`), in every run of a release that offers the clipboard.
  Automatic sync is not offered (`ClipboardFeature`): Home has no Clipboard
  switch, and the text Android reports is dropped on arrival, never written to
  the device. Where sync is offered, the per-guest switch decides at start
  whether Android's copies are written while the app is in front, a sensitive
  one with iOS's local-only and two-minute expiry options (the app requests
  that handling, and what another device of the same account receives is iOS's
  to decide). The device's pasteboard is read only where the person pastes:
  the system Paste control on a card over the session, which offers each new
  copy made on the device (found from the pasteboard's change count and
  whether it holds text, never by reading it; a copy made before the run is
  not offered). The card goes after 8 seconds (not while VoiceOver or Switch
  Control runs), on a tap or a close, when the next copy brings its own, or
  when the app leaves the front. iOS pastes without a prompt only from an
  opaque, uncovered control, so nothing over or around the card fades, covers
  or scales it, and an offer closes open side keys. A card for whose control
  iOS reports no size goes, as iOS draws that control blank. A paste that cannot be made and a tap of the control that went
  through each show a short notice. Command-V is not claimed: keys go to
  Android as typed.
  The link's deadlines and its retry run only while the guest can be asked, in
  front or kept running behind the screen for media
  (`PauseController.guestCanBeAsked`, followed by `ClipboardSync`). Each
  resume gives a deadline its whole time again and retries a waiting
  connection at once, so a pause does not end a stream that survives it.
  Android's own autosuspend raises no signal and is not covered.
- **Speech.** An Android release that offers speech protocol version 1 can
  render speech with installed host voices over vsock 5564. The app sends the
  synthesized samples back to Android for playback. Speech has no app
  controls, and speech text is kept in memory for its chunk and absent from
  logs and records.
- **Heat and 120 Hz.** Reports only iOS `critical` thermal state over vsock
  5559 (`ThermalProtocol`, hysteresis in `ThermalPolicy`) to cap guest frame
  rate unless Settings' "When hot" is set to Full frame rate
  (`HeatLimitPreference`, `ANDARIUM_HEAT_LIMIT`). The Display sheet offers
  "120 Hz" (`HighRefreshPreference`, `ANDARIUM_HIGH_REFRESH`) on `>= 100 Hz`
  screens, at the resolution ticked, where the boot size fits EDID
  ([Display refresh rate](../Kernarium/README.md#display-refresh-rate)),
  throttling to 60 Hz (`MODERATE`) in Low Power Mode or on `< 100 Hz` displays.
- **Game controllers.** Foreground-only HID relay over vsock 5558
  (`GamepadProtocol`) exposing connected controllers (DualSense, DualShock 4,
  Xbox, generic HID) with rumble/light/player LEDs; button presses wake a
  self-suspended guest. [GuestHost](../GuestHost/README.md#rules) owns the
  host controller and rumble implementation.
- **Key store wire.** The guest's key services reach the host over vsock 700
  (KeyMint), 702 (Weaver), 703 (fingerprint) and 704 (bootstrap) in KNKS
  frames (`GuestKeyStoreProtocol`, with its bounds in `GuestKeyStoreRules`
  and the Weaver record in `KeyStoreWeaverRecord`, at most 4096 bytes). The
  golden file `tests/unit/andarium/fixtures/keystore-golden.txt` is the
  contract; the Swift tests and `keystore_protocol_tests.cpp` both read it.
- **Bluetooth controller and LE switch.** `AndariumCore` implements a bounded,
  hostile-guest-safe LE controller and ATT bridge over vsock 5561
  (`HciController`, `BluetoothBridge`, `BluetoothWire`, salted static random
  peer addresses, no pairing) backed by central-only `CoreBluetoothRadio` (no
  background mode, no auto-reconnect, installation Bluetooth identity via
  `ControllerIdentity`, masked logs, `andarium/bluetooth.txt`). Currently
  gated behind `ANDARIUM_BLUETOOTH_LE=on` (`BluetoothLEAvailability`); hidden
  and inactive without it.
- **Location.** Per-guest switch (off by default, when-in-use permission only,
  never background/Always) feeds the
  [GNSS device](../darwin/device/gnss/README.md) only while foregrounded and
  guest-powered, using a fresh `CLLocationManager` per reading
  (`HostLocation`, `LocationSession`) and showing an in-session prompt once per
  run if the guest requests location while off. `andarium/location.txt` never
  records coordinates, accuracies, timestamps or app names.
- **Camera.** Per-guest switch (off by default, read at boot for
  `android_camera_mode`, live vs blocked). Composes camera layout without
  permission, deducts live camera memory from the VRAM pool
  (`plan_camera_reserve`, [camera device](../darwin/device/camera/README.md)),
  forwards host body rotation
  ([orientation](../darwin/device/camera/README.md#orientation)), stores lens
  calibration in backup-excluded Application Support, and uses
  `KERNARIUM_CAMERA_SOURCE` on Simulator (opt-in `CameraGuestTests`).
- **Root.** Shown only when the bundled release carries `root/`
  (`RootRelease`). Boots `root/init_boot-magisk.img`
  ([boot selection](../darwin/device/block/README.md#boot-selection)), installs
  and launches the release's Magisk APK (`RootAppStep`), falls back to
  non-rooted boots after an incomplete rooted start using the previous
  `SessionRecord`, and offers one-shot `safe_mode` recovery starts when the
  release supports it (`andarium/root.txt`).
- **Input, VoiceOver, keyboard/mouse and resolution.** Touch and cancellation
  use [GuestHost](../GuestHost/README.md); idle side keys fade to Settings'
  opacity unless accessibility settings keep them solid (`SideKeysFade`).
  VoiceOver switches the display to a direct-touch element while Android's
  screen reader is active. While VoiceOver runs, Settings over a session has the
  full height only, so that the display behind takes none of its touches.
  Hardware keyboards (HID usages, `CapsLockReconciler`, `HardwareInputPolicy`)
  and iPad pointer/mouse (optional "Use the pointer as touch", pointer capture
  via Game Controller) plug dynamically once booted. Resolution offers 1.0, 0.5
  steps, and Native (`ResolutionChoices`, `DisplayOptions`); native host
  allocations share the iOS process memory limit.
- **JIT and AOT.** On iPhone/iPad (never Simulator, Mac, or Vision Pro), Home's
  JIT status (absent from the AltStore configuration) prepares executable memory
  when StikDebug attaches (or via
  `stikdebug://enable-jit`, `Jit.swift`, `JitDebugger.swift`; Debug builds
  require `ANDARIUM_JIT_DEBUGGER=1` and Release builds honor `=0` for Xcode;
  a build whose launch counts no attached debugger offers no "Turn on JIT"),
  falling back to gadgets when unprepared; JIT cold code runs slower on
  startup/app launches than gadgets
  ([cold code](../darwin/cpu/arm64/jit/README.md#cold-code)). A start by a
  person who turned JIT on that cannot use it asks on the boot screen
  whether to start without JIT (`JitQuestionPanel.swift`); the saved root
  choices stay as the start's action found them until the start goes on, so a
  Stop, or a process that ends there, leaves the card that action answered.
  Start is greyed on Home while Home's call to StikDebug waits. A process whose
  executable is outside its main bundle runs inside a host application
  (`HostedRun`): the "Turn on JIT" call is offered without the `canOpenURL`
  check and names the host's bundle identifier. AOT
  (`UmlArm64Aot.framework`) is always active when embedded (`ANDARIUM_AOT=0`
  disables for harnesses), with per-start choices and whether the process is
  hosted recorded in `start.txt` for bug reports.
- **Motion.** Foreground on-demand accelerometer and gyroscope (plus
  magnetometer with the `compass` host feature; none on Mac/Simulator) over
  vsock 5556 using one process-lifetime `CMMotionManager` (never released
  because Core Motion crashes on deallocation), requiring the
  [motion sub-HAL](../android/lineage-24/README.md#motion-sensors).
  `ANDARIUM_COMPASS_READOUT=1` prints Core Motion diagnostics.
- **Text messages.** Settings > Developer > Send text message injects incoming
  SMS over vsock 5560 (`GuestSmsChannel`, `GuestSms`), requiring the
  [SMS service](../android/lineage-24/README.md#text-messages).
- **Free space, statistics, graphics memory, network, notices and records.**
  Low-space resident pause uses shared [GuestHostCore](../GuestHost/README.md)
  thresholds (`HostStorage`, `RunSpace`). Statistics follow
  [`Kernarium/README.md`](../Kernarium/README.md#statistics) on demand
  (`StatsPreference`, `ANDARIUM_STATS`). Foreground graphics-refusal banners
  and background `GraphicsReclaim` stand down when guest LMK reclaims.
  `NetworkAccessWatcher` (`NWPathMonitor`) surfaces iOS cellular/Wi-Fi denials
  and informs the runtime; system memory-pressure levels show no app notice.
  In-session notices use opaque high-contrast cards (`Shared/NoticeBacking.swift`).
  `PreviousSession`, `ExitReports` (MetricKit), `StallRecord`,
  `GraphicsWaitRecord` and `GuestProcFiles` attach bounded, identifier-masked
  records to bug reports.

## Android operations

Andarium connects to `adbd` over private vsock port 5555 (`AndariumCore/Adb`)
using a device-only, non-synchronized RSA-2048 Keychain key (`AdbKeyStore`)
authorized via `android_adb_public_key`.

- **Android's screen reader.** A screen reader is on while TalkBack is, or
  another accessibility service is bound that has asked to explore by touch
  (`ScreenReaderState.isOn`, read in the guest once Android has booted); the
  display's direct touch, the card, the Settings switch and the side keys
  follow that one answer. The guest's record (`ScreenReaderChoices`, erased with
  the guest) holds the reader last in use and the services seen to be no
  reader, so the switch turns off the reader in use and turns on that one again
  or TalkBack, and leaves a reader it cannot tell from other services to
  Android's own settings; a reader whose package is gone is never written, and
  one that does not bind is replaced by TalkBack for the rest of the session
  without being forgotten. Under VoiceOver with no reader on, a card offers to
  turn one on; declining holds for this run or for this guest. During Android's
  setup the display's hint says setup needs the built-in reader
  ([Android README](../android/lineage-24/README.md#accessibility)). TalkBack is
  the open-source build, Google's or Samsung's (`ScreenReader.services`).
- **Create bug report and Install APK.** Bug reports append container-scrubbed
  session and MetricKit records under `andarium/` (`BugReportAttachments`).
  Single APKs stream with host/guest space and 4 GiB checks, prompting once for
  `--bypass-low-target-sdk-block` only on `INSTALL_FAILED_DEPRECATED_SDK_VERSION`.
  An install that the package manager has answered, and a batch of imports
  once its last file has its name (once for the batch, not for each file), ask
  the guest to write its storage back (`GuestWriteBack`).
  The action waits for the guest's reply and the host's flush together for five
  seconds at most; a run has one request outstanding, and one made for an
  earlier run is dropped. A request that is not confirmed is logged and never
  fails the action. A batch asks through the operations it began with, so one
  that a restart or the run's end cut short asks nothing of the guest that
  follows (the person's own cancel still asks once). The boot's Magisk app
  install asks without waiting, so that the 45 second limit of its step counts
  the install alone.
- **Split app containers.** Installs `.apks`, `.xapk` and `.apkm` (never `.zip`
  or `.aab`) in place via bounded `ZipArchive` (`ApkContainer`, `BundleTable`):
  matches bundletool `toc.pb` variants and install-time asset packs strictly to
  the guest, streams splits into one PM session (abandoning on cancel/error),
  and copies verified OBBs only to `Android/obb/<package>/` (other data paths
  ignored; partial OBB failure reports a warning).
- **Old app compatibility.** Settings > Apps toggles legacy pre-Android 4.0
  compatibility per app via the image's `kernarium_oldapp` command
  (`OldAppCompatibility`).
- **Add to Home Screen.** Exposes launchable Android apps via `@available(iOS
  27.0, *)` App Intents (`OpenAndroidAppIntent`, `AndroidAppStore`) backed by
  `kernarium_apps`, caching flattened host-rendered icons and supporting
  optional Spotlight indexing (`andarium-open-intent-availability`). On Mac,
  Vision Pro, and iOS 26, no Home Screen tiles/entities are exposed.
- **File browser.** Browses, imports and exports `/storage/emulated/0/` once
  mounted (`LiveGuestFiles`, `AdbSync`, serialized with APK install and bug
  reports). Imports write to hidden `.andarium-*.part` files, atomically rename
  and trigger MediaStore indexing, with `PartialFileSweep` cleaning interrupted
  partials on later boots; transfers stop on backgrounding.
- **ADB over network.** Off on every launch, never persisted, requires guest
  USB debugging; it neither requests nor checks the iOS Local Network
  permission (its listener is a plain socket). `AdbNetworkBridge` relays up
  to 8 raw IPv4 TCP 5555 connections (including `127.0.0.1`, not `::1`) to
  fresh vsock streams while foregrounded; guest `adbd` handles authentication.
- **Port forwarding.** Settings > Developer > Port forwarding keeps up to 16
  forwards from a TCP, UDP or TCP and UDP port on this device to a port in
  Android, each optionally open to other devices. The guest record's
  `portForwards` and `portForwardingOn` (the switch for all) hold them, and
  `AppModel+PortForwarding` saves only what the runtime reports applied. A
  runtime carries the feature by supplying `RuntimeDriver.portForwarding`
  (`PortForwardingSource`); without it Settings has no entry. `LiveRuntime`
  supplies `LivePortForwarding` over runtime API 63, which keeps the runtime's
  list the guest's forwards. The Simulator preview and Debug tests play
  `ScriptedPortForwarding` instead. Forwards, TCP and UDP, need no Local
  Network permission.
- **Privacy.** Required-reason APIs added by these operations are DiskSpace
  (`E174.1`) and FileTimestamp (`3B52.1` on import, `C617.1` on export).

### Reporting a problem

Public reports go to GitHub issues with version/build, install route and Apple
ID kind, device/OS, JIT status, changed settings and reproduction steps. Never
attach a bug report to a public issue: Android's report carries accounts,
installed apps, notifications, logs, location, serial number, ADB key, time
zone and `eth0` MAC (never Bluetooth values;
[installation identity](../darwin/device/block/README.md#installation-identity)).
Send bug reports privately via Send feedback and reference the GitHub issue
number; builds without a feedback address report in the issue alone.

## Acknowledgements

The [shared acknowledgements model and views](../GuestHost/README.md#home-and-start)
use Andarium's resource and catalog.
Info covers linked libraries, including LLVM on the Simulator. The
`scripts/acknowledgements.py --verify` check compares the bundled notices
with pinned sources and accepted artifact records. The tooling test checks
the rendered digests and framework and prefix coverage. Magisk and BusyBox
appear only when the virtual machine's release carries root (`requires_root`). AOT translated
library notices come from the AOT artifact's `licences.json` ("Translated
system libraries" under AOSP, shown only when `UmlArm64Aot.framework` is
embedded) and their digest is verified at archive time.

## Languages

Supported in English, Simplified Chinese, Traditional Chinese (Taiwan),
Japanese and Spanish (Spain) via String Catalogs (`Localization/`,
`AndariumCore`, and conditional `JIT`, `Feedback`, `FollowX` tables excluded
when their feature is absent). The language set belongs to the application:
`scripts/localization.py` holds Andarium's catalogs and project to these five
(a sixth language, or a catalog the script does not list, fails the check), and
another application's catalogs keep their own; the shared GuestHostCore catalog
follows Andarium's five.
Lithuanian (`PARTIAL_LANGUAGES`) is there in part: the firmware import, the start
diagnosis, the permission texts, and every text whose English is not its key.
The other texts show in English under it.
Terminology rules: "virtual machine" = 虚拟机 / 虛擬機器 / 仮想マシン /
máquina virtual; "profile" = 环境 / 環境 / プロファイル / perfil (not 配置文件,
設定檔 or 个人资料, which read as a settings file or as personal data);
Simplified Chinese uses 存储空间 for guest storage (keeping
Apple's 储存空间 for iOS Settings), uses 你, omits spaces around Latin text, and
keeps spaces before numeric units; Spanish uses the informal tú and says ordenador
and instantánea (snapshot); Apple's capability names (Increased Memory Limit,
Extended Virtual Addressing), the unit "dpi" and the label "Root" stay English
in every language (`required` in `Localization/english-only.json`; the check
fails a value that translates them, or holds one only inside a longer word);
logs, bug reports and technical identifiers stay English.
Cards/alerts and the failure screen's headline and text pass
`String.keepingTogether` (`LineBreaksTests`).

Validation gate: `scripts/localization.py check` and, after building `Andarium`
and `AndariumPreview` with `SWIFT_EMIT_LOC_STRINGS=YES
FEEDBACK_ADDRESS=feedback@example.com FOLLOW_X_HANDLE=example_handle`,
`scripts/localization.py sync --check --stringsdata <DerivedData>`; the
`andarium-core-localization-sync` tooling test checks `AndariumCore`'s table.
Verify new screens under Xcode's Accented Pseudolanguage.

## Automation

Harness launches (`xcrun devicectl device process launch` with `DEVICECTL_CHILD_`
variables) drive state without UI interaction. The harness controls are in
[LaunchEnvironment.swift](Andarium/Live/LaunchEnvironment.swift), and
[ConsoleReport.swift](Andarium/Shared/ConsoleReport.swift) owns console report
lines. See [Kernarium's automation runs](../Kernarium/README.md#automation-runs)
for runtime overrides specific to the Android automation build.

`ANDARIUM_IMPORT` gives a virtual machine without a system one before the launch
goes on: absolute paths of firmware files, or of an installed release's archive,
separated by colons.

UI probes can open a guestless session. Harness instances isolate guest data
under `Library/TestGuests/` and support low-space pause testing; the device
runner and the JIT debugger refuse an Andarium launch that names none
(`ANDARIUM_GUEST_INSTANCE`), and so does the UI automation script's `launch`
unless it says `--ordinary-vm`. The device
[Android runner](../tests/perf/run_ios_device_android.py) pairs with the
[JIT debugger](../tests/integration/support/ios_jit_debugger.py). With
`--authorized-adb` the runner also supports release runtimes when the named
test guest already trusts the shared adb server's key.

On Apple silicon Macs, launch via `xcodebuild test -scheme Andarium -destination
'platform=macOS,variant=Designed for iPad'
-only-testing:AndariumTests/AutomationHoldTests` with `TEST_RUNNER_`-prefixed
variables and `TEST_RUNNER_ANDARIUM_HOLD_SECONDS`
([`docs/testing.md`](../docs/testing.md#andarium)).

Container `Documents` belongs to the harness (Andarium never deletes foreign
files); `Library/Guest/` and the virtual machines in `Library/Guests/` belong
to Andarium. Local network permission prompts require user interaction
(`run_ios_device_android.py --wait-active`).
