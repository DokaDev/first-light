#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Generate vectors/ from the field tables. --check compares without writing."""
import json
import pathlib
import struct
import sys

OUT = pathlib.Path(__file__).resolve().parent.parent / "vectors"
CODE = {2: "H", 4: "I", 8: "Q"}
MAGIC = 0xEEA6E7B41E726FD4

BOOT_INFO = [
    ("magic", 8), ("major", 2), ("minor", 2), ("total_size", 4), ("flags", 8),
    ("hhdm_offset", 8), ("memmap_addr", 8), ("memmap_count", 8), ("memmap_stride", 8),
    ("fb_addr", 8), ("fb_size", 8), ("fb_width", 4), ("fb_height", 4), ("fb_pitch", 4),
    ("fb_bpp", 2), ("reserved0", 2), ("fb_red_mask", 4), ("fb_green_mask", 4),
    ("fb_blue_mask", 4), ("reserved1", 4), ("rsdp_addr", 8), ("kernel_phys_base", 8),
    ("kernel_virt_base", 8), ("kernel_size", 8), ("efi_system_table", 8),
    ("efi_memmap_addr", 8), ("efi_memmap_size", 8), ("efi_desc_size", 4),
    ("efi_desc_version", 4),
]
FIXED = {"magic": MAGIC, "major": 0, "minor": 1, "total_size": 168, "flags": 1,
         "reserved0": 0, "reserved1": 0}
REGION = [("base", 8), ("length", 8), ("kind", 4), ("reserved", 4)]


def encode(fields, fixed, start):
    """Fields not in `fixed` get bytes equal to their own position: every value is unique."""
    raw, values, offset = b"", {}, 0
    for name, size in fields:
        assert offset % size == 0, name
        pattern = bytes((start + offset + i) & 0xFF for i in range(size))
        value = fixed.get(name, int.from_bytes(pattern, "little"))
        raw += struct.pack("<" + CODE[size], value)
        values[name] = {"offset": offset, "size": size, "value": hex(value)}
        offset += size
    return raw, values


info, info_values = encode(BOOT_INFO, FIXED, 0)
assert len(info) == 168
regions, region_values = b"", []
for index, kind in enumerate((1, 7)):
    raw, values = encode(REGION, {"kind": kind, "reserved": 0}, 0x40 * (index + 1))
    assert len(raw) == 24
    regions += raw + b"\xee" * 8  # stride 32: readers must honour the stride
    region_values.append(values)

files = {
    "boot_info.bin": info,
    "memory_regions.bin": regions,
    "expected.json": (json.dumps(
        {"boot_info": info_values,
         "memory_regions": {"count": 2, "stride": 32, "entries": region_values}},
        indent=2) + "\n").encode(),
}
if "--check" in sys.argv:
    stale = [n for n, d in files.items()
             if not (OUT / n).exists() or (OUT / n).read_bytes() != d]
    sys.exit("stale vectors: " + ", ".join(stale) if stale else 0)
OUT.mkdir(exist_ok=True)
for name, data in files.items():
    (OUT / name).write_bytes(data)
