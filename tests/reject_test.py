#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Boot broken kernel files. The loader must name the problem and never jump into them."""
import argparse
import concurrent.futures
import pathlib
import struct
import subprocess
import sys

from machine import ACCEL, ROOT, Failure, Machine

PF_X, PF_W, PF_R = 1, 2, 4
PT_LOAD = 1


class Elf:
    """Just enough of an ELF64 editor to break a file in one place."""

    def __init__(self, data):
        self.data = bytearray(data)
        phoff, = struct.unpack_from("<Q", data, 32)
        size, count = struct.unpack_from("<HH", data, 54)
        self.loads = [phoff + i * size for i in range(count)
                      if struct.unpack_from("<I", data, phoff + i * size)[0] == PT_LOAD]

    def put(self, offset, form, value):
        struct.pack_into("<" + form, self.data, offset, value)
        return bytes(self.data)

    def get(self, offset, form):
        return struct.unpack_from("<" + form, self.data, offset)[0]

    def segment(self, flags):
        return next(p for p in self.loads if self.get(p + 4, "I") == flags)


def broken_kernels(good):
    """(name, file content) pairs; None means that the file is missing."""
    def edit(change):
        return change(Elf(good))

    code, data = PF_R | PF_X, PF_R | PF_W
    return [
        ("missing file", None),
        ("empty file", b""),
        ("text file", b"this is not a kernel\n" * 100),
        ("cut off in the header", good[:40]),
        ("cut off in a segment", good[:len(good) // 4]),
        ("32-bit class", edit(lambda e: e.put(4, "B", 1))),
        ("big endian", edit(lambda e: e.put(5, "B", 2))),
        ("position independent", edit(lambda e: e.put(16, "H", 3))),
        ("aarch64", edit(lambda e: e.put(18, "H", 183))),
        ("entry outside any segment", edit(lambda e: e.put(24, "Q", 0xFFFFFFFFC0000000))),
        ("entry in data", edit(lambda e: e.put(24, "Q", e.get(e.segment(data) + 16, "Q")))),
        ("program headers past the end", edit(lambda e: e.put(32, "Q", len(good) - 8))),
        ("program header offset wraps", edit(lambda e: e.put(32, "Q", 0xFFFFFFFFFFFFFFF0))),
        ("no program headers", edit(lambda e: e.put(56, "H", 0))),
        ("writable code", edit(lambda e: e.put(e.segment(code) + 4, "I", PF_R | PF_W | PF_X))),
        ("low address", edit(lambda e: e.put(e.segment(data) + 16, "Q", 0x200000))),
        ("unaligned address", edit(lambda e: e.put(e.segment(data) + 16, "Q",
                                                   e.get(e.segment(data) + 16, "Q") + 8))),
        ("overlapping segments", edit(lambda e: e.put(e.segment(data) + 16, "Q",
                                                      e.get(e.segment(code) + 16, "Q")))),
        ("segment past the end", edit(lambda e: e.put(e.segment(data) + 8, "Q", len(good)))),
        ("smaller in memory than in the file", edit(lambda e: e.put(e.segment(data) + 40, "Q", 1))),
        ("huge in memory", edit(lambda e: e.put(e.segment(data) + 40, "Q", 1 << 40))),
        ("memory size wraps", edit(lambda e: e.put(e.segment(data) + 40, "Q", (1 << 64) - 1))),
    ]


def check(case, loader, accel):
    name, content = case
    work = ROOT / "build" / "reject" / name.replace(" ", "-")
    work.mkdir(parents=True, exist_ok=True)
    kernel = "none"
    if content is not None:
        kernel = work / "kernel.elf"
        kernel.write_bytes(content)
    image = work / "disk.img"
    subprocess.run([ROOT / "tools/mkimage.sh", image, loader, kernel], check=True)
    try:
        with Machine(image, work / "run", accel) as machine:
            machine.line("LOADER_START")
            line = machine.line("LOADER_ERROR", "KERNEL_START")
    except Failure as error:
        return False, f"FAIL {name}: {error}"
    finally:
        image.unlink()
    reason = line.removeprefix("LOADER_ERROR").strip()
    if line.startswith("KERNEL_START") or not reason:
        return False, f"FAIL {name}: {line!r}"
    return True, f"PASS {name}: {reason}"


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--accel", choices=ACCEL, default="kvm")
    parser.add_argument("--loader", type=pathlib.Path, default=ROOT / "zig-out/bin/BOOTX64.efi")
    parser.add_argument("--kernel", type=pathlib.Path, default=ROOT / "zig-out/bin/probe.elf")
    options = parser.parse_args()
    cases = broken_kernels(options.kernel.read_bytes())
    with concurrent.futures.ThreadPoolExecutor(4) as pool:
        results = list(pool.map(lambda case: check(case, options.loader, options.accel), cases))
    print("\n".join(text for _, text in results))
    return 0 if all(passed for passed, _ in results) else 1


if __name__ == "__main__":
    sys.exit(main())
