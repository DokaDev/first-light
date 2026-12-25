#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Boot the disk image and check everything docs/test-signals.md promises.

    boot_test.py kvm tcg:5120 kvm:256:none kvm:256:std:dirty

A machine is ACCEL[:MIB[:VGA[:RAM]]]. RAM is "zeroed", as QEMU hands it out, or "dirty",
filled with 0xAA like memory after a warm restart.

Runs inside the toolchain container, all machines at the same time. Each one leaves
serial.log, qemu.log and screen.png under build/run/.
"""
import argparse
import concurrent.futures
import pathlib
import re
import sys

import bdf
from machine import ACCEL, ROOT, Failure, Machine

CHECKS = ["boot_info", "segments", "flags", "stack", "control", "page_tables", "memory_map",
          "ownership", "bss", "kernel_pages", "direct_map", "framebuffer", "acpi", "efi_tables",
          "memory_kinds"]
BACKGROUND, TITLE_COLOUR, BODY_COLOUR = "102040", "FFFFFF", "C8D4E8"
EXIT_SUCCESS = 33


def parse_text(line):
    match = re.fullmatch(r"TEXT (\d+) (\d+) ([1-9]) ([0-9A-F]{6}) ([ -~]+)", line)
    if not match:
        raise Failure(f"malformed line {line!r}")
    x, y, scale, colour, text = match.groups()
    return int(x), int(y), int(scale), colour, text


def expected_texts(width, height, entries, usable_kib):
    """What the document says must be on the screen, lines that do not fit left out."""
    body = [f"screen    {width}x{height}, 32 bpp", f"memory    {usable_kib // 1024} MiB usable",
            f"map       {entries} regions", "kernel    ffffffff80000000",
            f"checks    {len(CHECKS)} of {len(CHECKS)} passed"]
    texts = [(48, 48, 4, TITLE_COLOUR, "FIRST LIGHT")]
    texts += [(48, 144 + 40 * i, 2, BODY_COLOUR, text) for i, text in enumerate(body)]
    return [t for t in texts
            if t[0] + len(t[4]) * 8 * t[2] <= width and t[1] + 16 * t[2] <= height]


def compare(width, height, got, want):
    if got == want:
        return
    at = next(i for i in range(0, len(want), 3) if got[i:i + 3] != want[i:i + 3])
    wrong = sum(got[i:i + 3] != want[i:i + 3] for i in range(0, len(want), 3))
    y, x = divmod(at // 3, width)
    raise Failure(f"{wrong} wrong pixels on the {width}x{height} screen, the first at ({x}, {y}): "
                  f"#{got[at:at+3].hex()} instead of #{want[at:at+3].hex()}")


def check_memory(line, ram_mib):
    match = re.fullmatch(r"MEMMAP entries=(\d+) usable_kib=(\d+)", line)
    if not match:
        raise Failure(f"malformed line {line!r}")
    entries, usable = int(match[1]), int(match[2])
    if entries == 0 or not ram_mib * 1024 // 2 < usable <= ram_mib * 1024:
        raise Failure(f"implausible for {ram_mib} MiB of RAM: {line!r}")
    return entries, usable


def boot(config, image, nonce, glyphs):
    accel, memory, vga, ram = config
    out = ROOT / "build" / "run" / f"{accel}-{memory}-{vga}-{ram}"
    label = f"{accel}, {memory} MiB, vga {vga}, {ram} RAM"
    try:
        with Machine(image, out, accel, memory, vga, ram) as machine:
            loader = machine.line("LOADER_START")
            if loader != "LOADER_START v1":
                raise Failure(f"unknown loader: {loader!r}")
            start = machine.line("KERNEL_START")
            if start != f"KERNEL_START v1 nonce={nonce}":
                raise Failure(f"not this build: {start!r}, expected nonce {nonce}")
            entries, usable = check_memory(machine.line("MEMMAP"), memory)
            results = [machine.line("CHECK") for _ in CHECKS]
            wrong = [r for r, name in zip(results, CHECKS) if r != f"CHECK {name} ok"]
            if wrong:
                raise Failure("; ".join(wrong))

            texts = []
            while (line := machine.line("TEXT", "SCREEN_READY", "SCREEN_NONE")).startswith("TEXT"):
                texts.append(parse_text(line))
            if vga == "none":
                if line != "SCREEN_NONE" or texts:
                    raise Failure(f"no display attached, but the probe says {line!r}")
                screen = "no screen"
            else:
                width, height, pixels = machine.capture()
                if line != f"SCREEN_READY w={width} h={height} background={BACKGROUND}":
                    raise Failure(f"the screen is {width}x{height}, but the probe says {line!r}")
                want = expected_texts(width, height, entries, usable)
                if texts != want:
                    raise Failure(f"texts {texts} instead of {want}")
                drawn = [(x, y, s, bytes.fromhex(c), t) for x, y, s, c, t in texts]
                compare(width, height, pixels,
                        bdf.render(width, height, bytes.fromhex(BACKGROUND), drawn, glyphs))
                screen = f"{width}x{height} screen matches"
            seconds = machine.elapsed()
            status = machine.finish()
            if status != EXIT_SUCCESS:
                raise Failure(f"exit status {status} instead of {EXIT_SUCCESS}")
    except (Failure, OSError, ValueError) as error:
        return False, f"FAIL {label}: {error}\n     logs in {out.relative_to(ROOT)}/"
    return True, f"PASS {label}: {len(CHECKS)} checks, {screen}, {seconds:.1f} s"


def parse_config(text):
    given = text.split(":")
    fields = given + ["kvm", "256", "std", "zeroed"][len(given):]
    if (len(fields) != 4 or fields[0] not in ACCEL or not fields[1].isdigit()
            or fields[2] not in ("std", "none") or fields[3] not in ("zeroed", "dirty")):
        raise argparse.ArgumentTypeError(f"bad machine {text!r}")
    return fields[0], int(fields[1]), fields[2], fields[3]


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("machines", nargs="+", type=parse_config, metavar="ACCEL[:MIB[:VGA[:RAM]]]")
    parser.add_argument("--image", type=pathlib.Path, default=ROOT / "build" / "disk.img")
    parser.add_argument("--nonce", help="default: the content of build/nonce")
    options = parser.parse_args()
    nonce = options.nonce or (ROOT / "build" / "nonce").read_text().strip()
    glyphs = bdf.load()
    with concurrent.futures.ThreadPoolExecutor() as pool:
        results = list(pool.map(lambda m: boot(m, options.image, nonce, glyphs), options.machines))
    print("\n".join(text for _, text in results))
    return 0 if all(passed for passed, _ in results) else 1


if __name__ == "__main__":
    sys.exit(main())
