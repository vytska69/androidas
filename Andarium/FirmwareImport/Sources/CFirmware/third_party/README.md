<!-- SPDX-License-Identifier: GPL-2.0-or-later -->

# Carried libraries

The decoders of three compression formats and the compiler of SELinux policies,
unchanged except for an SPDX line added on top of each Brotli, Zstandard and
libsepol file.

| Directory | Project | Version | Licence used |
| --- | --- | --- | --- |
| `xz/` | [XZ Embedded](https://tukaani.org/xz/embedded.html) | master, December 2026 | 0BSD |
| `brotli/` | [Brotli](https://github.com/google/brotli), `c/common`, `c/dec` | 1.2.1 | MIT |
| `zstd/` | [Zstandard](https://github.com/facebook/zstd), `lib/common`, `lib/decompress` | 1.5.7 | BSD-3-Clause |
| `libsepol/` | [libsepol](https://android.googlesource.com/platform/external/selinux/), what its CIL compiler needs | `android-17.0.0_r1` | LGPL-2.1-or-later; `cil/` BSD-2-Clause |

The policy must be what the guest's own `secilc` makes, so libsepol is Android's
and not the upstream project's. `cil/src/cil_lexer.c` is what flex 2.6.4 makes
of its `cil_lexer.l`, without the `#line` directives, and `src/private.h` has its
own `reallocarray` under another name, because a C library may declare one.
