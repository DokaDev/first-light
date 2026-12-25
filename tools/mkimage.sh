#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
# Build a bootable GPT disk image without root: mkimage.sh OUT LOADER.efi KERNEL.elf
# KERNEL.elf may be "none" to leave the kernel out.
# Runs inside the toolchain container. The same image can be written to a USB stick.
set -eu
out=$1 loader=$2 kernel=$3
first=2048 last=131038            # 64 MiB disk, ESP from 1 MiB to the last usable sector

rm -f "$out"
truncate -s 64M "$out"
sgdisk --clear --disk-guid=0B5D1C52-6B1E-4C0F-9E55-6F0E0D5C1A01 \
    --new=1:$first:$last --typecode=1:EF00 --change-name=1:ESP \
    --partition-guid=1:0B5D1C52-6B1E-4C0F-9E55-6F0E0D5C1A02 "$out" >/dev/null
esp="$out@@1M"
mformat -i "$esp" -F -c 1 -h 255 -s 63 -T $((last - first + 1)) -H $first -N 05D3C1A0 -v ESP ::
mmd -i "$esp" ::/EFI ::/EFI/BOOT ::/boot
mcopy -i "$esp" "$loader" ::/EFI/BOOT/BOOTX64.EFI
[ "$kernel" = none ] || mcopy -i "$esp" "$kernel" ::/boot/kernel.elf
