#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
# Build both programs and the disk image. Every build gets a fresh nonce, so the boot test
# can tell this probe from one built earlier.
set -eu
mkdir -p build
od -An -tx8 -N8 /dev/urandom | tr -d ' ' > build/nonce
zig build -Dnonce="$(cat build/nonce)"
tools/mkimage.sh build/disk.img zig-out/bin/BOOTX64.efi zig-out/bin/probe.elf
