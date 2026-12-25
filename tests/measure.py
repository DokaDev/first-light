#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Measure how long each stage from power-on to the first screen takes, one boot at a time.

Times are wall-clock times at which a line reaches the test, so they include the serial
port and the virtual machine. Prints a Markdown table: median (minimum to maximum).
"""
import argparse
import pathlib
import statistics
import sys

from machine import ACCEL, ROOT, Failure, Machine

STAGES = [("firmware: start of QEMU to LOADER_START", "LOADER_START"),
          ("loader: to KERNEL_START", "KERNEL_START"),
          ("probe: checks and drawing, to SCREEN_READY", "SCREEN_READY")]


def measure(accel, image):
    with Machine(image, ROOT / "build" / "measure" / accel, accel) as machine:
        times = [0.0]
        for _, word in STAGES:
            machine.line(word)
            times.append(machine.elapsed())
        status = machine.finish()
        if status != 33:
            raise Failure(f"{accel}: exit status {status}, a failed boot is not measured")
    return [(b - a) * 1000 for a, b in zip(times, times[1:])] + [times[-1] * 1000]


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("accel", nargs="+", choices=ACCEL)
    parser.add_argument("--runs", type=int, default=10)
    parser.add_argument("--image", type=pathlib.Path, default=ROOT / "build" / "disk.img")
    options = parser.parse_args()
    columns = [list(zip(*(measure(a, options.image) for _ in range(options.runs))))
               for a in options.accel]
    print(f"| stage ({options.runs} runs) | " + " | ".join(f"{a} (ms)" for a in options.accel) + " |")
    print("|---|" + "---:|" * len(options.accel))
    for row, name in enumerate([name for name, _ in STAGES] + ["total"]):
        cells = [f"{statistics.median(c[row]):.0f} ({min(c[row]):.0f} to {max(c[row]):.0f})"
                 for c in columns]
        print(f"| {name} | " + " | ".join(cells) + " |")


if __name__ == "__main__":
    sys.exit(main())
