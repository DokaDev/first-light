#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
# Boot the image with a VNC screen; the serial port is the terminal.
set -eu
vars=$(mktemp)
trap 'rm -f "$vars"' EXIT
cp /usr/share/OVMF/OVMF_VARS_4M.fd "$vars"
accel="-accel tcg -cpu max"
[ ! -w /dev/kvm ] || accel="-accel kvm -cpu host"
# shellcheck disable=SC2086
qemu-system-x86_64 -machine q35 $accel -m 256 -smp 2 -nodefaults -vga std \
    -drive if=pflash,format=raw,unit=0,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
    -drive if=pflash,format=raw,unit=1,file="$vars" \
    -drive format=raw,snapshot=on,file=build/disk.img \
    -vnc 0.0.0.0:1 -serial stdio -no-reboot
