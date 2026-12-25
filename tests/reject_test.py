#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Boot broken kernel files. The loader must name the right problem, return to the firmware,
and never jump into the kernel."""
import argparse
import concurrent.futures
import pathlib
import re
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
    """(name, expected error, file content); None as content means that the file is missing."""
    def edit(change):
        return change(Elf(good))

    def cut_in_last_segment(e):
        e.put(40, "Q", 0)
        e.put(60, "I", 0)  # e_shnum and e_shstrndx: do not trip over the section headers
        return bytes(e.data[:max(e.get(p + 8, "Q") + e.get(p + 32, "Q") for p in e.loads) - 1])

    code, data = PF_R | PF_X, PF_R | PF_W
    return [
        ("missing file", "NotFound",
         None),
        ("empty file", "TruncatedHeader",
         b""),
        ("text file", "NotElf",
         b"this is not a kernel\n" * 100),
        ("cut off in the header", "TruncatedHeader",
         good[:40]),
        ("cut off in a segment", "SegmentOutsideFile",
         edit(cut_in_last_segment)),
        ("cut off in the section headers", "SectionHeadersOutsideFile",
         good[:-8]),
        ("32-bit class", "Not64Bit",
         edit(lambda e: e.put(4, "B", 1))),
        ("big endian", "NotLittleEndian",
         edit(lambda e: e.put(5, "B", 2))),
        ("position independent", "NotFixedAddressExecutable",
         edit(lambda e: e.put(16, "H", 3))),
        ("aarch64", "WrongMachine",
         edit(lambda e: e.put(18, "H", 183))),
        ("entry outside any segment", "EntryNotInExecutableSegment",
         edit(lambda e: e.put(24, "Q", 0xFFFFFFFFC0000000))),
        ("entry in data", "EntryNotInExecutableSegment",
         edit(lambda e: e.put(24, "Q", e.get(e.segment(data) + 16, "Q")))),
        ("program headers past the end", "ProgramHeadersOutsideFile",
         edit(lambda e: e.put(32, "Q", len(good) - 8))),
        ("program header offset wraps", "ProgramHeadersOutsideFile",
         edit(lambda e: e.put(32, "Q", 0xFFFFFFFFFFFFFFF0))),
        ("no program headers", "NoProgramHeaders",
         edit(lambda e: e.put(56, "H", 0))),
        ("writable code", "SegmentWritableAndExecutable",
         edit(lambda e: e.put(e.segment(code) + 4, "I", PF_R | PF_W | PF_X))),
        ("low address", "SegmentBelowKernelAddresses",
         edit(lambda e: e.put(e.segment(data) + 16, "Q", 0x200000))),
        ("unaligned address", "SegmentNotPageAligned",
         edit(lambda e: e.put(e.segment(data) + 16, "Q",
                             e.get(e.segment(data) + 16, "Q") + 8))),
        ("overlapping segments", "SegmentsShareAPage",
         edit(lambda e: e.put(e.segment(data) + 16, "Q",
                             e.get(e.segment(code) + 16, "Q")))),
        ("segment past the end", "SegmentOutsideFile",
         edit(lambda e: e.put(e.segment(data) + 8, "Q", len(good)))),
        ("smaller in memory than in the file", "SegmentLargerInFileThanInMemory",
         edit(lambda e: e.put(e.segment(data) + 40, "Q", 1))),
        ("300 MiB in memory", "ImageTooLarge",
         edit(lambda e: e.put(e.segment(data) + 40, "Q", 300 << 20))),
        ("huge in memory", "SegmentAddressWraps",
         edit(lambda e: e.put(e.segment(data) + 40, "Q", 1 << 40))),
        ("unreadable segment", "SegmentNotReadable",
         edit(lambda e: e.put(e.segment(data) + 4, "I", PF_W))),
        ("memory size wraps", "SegmentAddressWraps",
         edit(lambda e: e.put(e.segment(data) + 40, "Q", (1 << 64) - 1))),
    ]


def reason(line):
    """The error in `LOADER_ERROR <stage>: <error>`; None for anything else, a panic included."""
    found = re.fullmatch(r"LOADER_ERROR [^:]+: (\w+)", line)
    return found and found[1]


def check(case, loader, accel):
    name, expected, content = case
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
            if line.startswith("LOADER_ERROR"):
                machine.line("BdsDxe: failed to start")
    except Failure as error:
        return False, f"FAIL {name}: {error}"
    finally:
        image.unlink()
    if reason(line) != expected:
        return False, f"FAIL {name}: expected {expected}, got {line!r}"
    return True, f"PASS {name}: {expected}"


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
