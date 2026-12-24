#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
# Makes the lights HAL again from light.cpp: build.sh NDK, the folder of an Android
# NDK for this computer. The program beside this file is of the NDK r27c.
set -eu
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
set -- "$1"/toolchains/llvm/prebuilt/*/bin/clang
# The platform's part of libbinder_ndk (LLNDK) is not in the NDK's copy of the
# library: its symbols stay open, and the device's linker finds them.
"$1" --target=aarch64-linux-android35 -std=c++20 -Os -Wall -Wextra -Werror -s \
    -fno-exceptions -fno-rtti -fvisibility=hidden \
    -Wl,-z,max-page-size=16384 -Wl,--build-id=none \
    -Wl,--unresolved-symbols=ignore-all \
    -o "$here/android.hardware.light-service.andarium" "$here/light.cpp" -lbinder_ndk
