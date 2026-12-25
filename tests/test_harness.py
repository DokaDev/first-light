# SPDX-License-Identifier: GPL-2.0-or-later
"""The boot test must be able to fail: feed its checks wrong screens, lines and memory maps."""
import argparse
import pathlib
import socket
import tempfile
import time
import types
import unittest
import unittest.mock
import warnings

import bdf
import boot_test as bt
import reject_test
from machine import Failure, Machine

GLYPHS = bdf.load()
GOLDEN = pathlib.Path(__file__).parent / "golden" / "first_light.txt"
BACK, FORE = bytes.fromhex(bt.BACKGROUND), b"\xff\xff\xff"


class Font(unittest.TestCase):
    def test_title_matches_the_picture_reviewed_by_eye(self):
        self.assertEqual(bdf.ascii_art("FIRST LIGHT", GLYPHS), GOLDEN.read_text().split())

    def test_scale_and_position(self):
        screen = bdf.render(40, 60, BACK, [(3, 5, 2, FORE, "L")], GLYPHS)
        art = bdf.ascii_art("L", GLYPHS)
        for y in range(60):
            for x in range(40):
                inside = 3 <= x < 19 and 5 <= y < 37
                lit = inside and art[(y - 5) // 2][(x - 3) // 2] == "#"
                self.assertEqual(screen[(y * 40 + x) * 3:][:3], FORE if lit else BACK, (x, y))

    def test_text_that_does_not_fit_is_an_error(self):
        with self.assertRaises(ValueError):
            bdf.render(15, 60, BACK, [(0, 0, 2, FORE, "L")], GLYPHS)


class Screen(unittest.TestCase):
    def test_any_single_wrong_pixel_fails(self):
        want = bdf.render(100, 50, BACK, [(4, 4, 1, FORE, "OK")], GLYPHS)
        bt.compare(100, 50, want, want)
        for x, y in ((0, 0), (5, 8), (99, 49)):
            got = bytearray(want)
            got[(y * 100 + x) * 3 + 2] ^= 1
            with self.subTest(x=x, y=y), \
                    self.assertRaisesRegex(Failure, rf"^1 wrong .* \({x}, {y}\)"):
                bt.compare(100, 50, bytes(got), want)

    def test_expected_texts_drop_lines_that_do_not_fit(self):
        self.assertEqual(len(bt.expected_texts(1280, 800, 19, 235000)), 6)
        self.assertEqual(len(bt.expected_texts(1280, 200, 19, 235000)), 2)
        self.assertEqual(len(bt.expected_texts(300, 800, 19, 235000)), 0)


class Lines(unittest.TestCase):
    def test_memory(self):
        self.assertEqual(bt.check_memory("MEMMAP entries=9 usable_kib=230000", 256), (9, 230000))
        for line in ("MEMMAP entries=0 usable_kib=230000", "MEMMAP entries=9 usable_kib=0",
                     "MEMMAP entries=9 usable_kib=262145", "MEMMAP entries=9"):
            with self.subTest(line=line), self.assertRaises(Failure):
                bt.check_memory(line, 256)

    def test_text(self):
        self.assertEqual(bt.parse_text("TEXT 48 144 2 C8D4E8 map       19 regions"),
                         (48, 144, 2, "C8D4E8", "map       19 regions"))
        for line in ("TEXT 48 144 0 C8D4E8 a", "TEXT 48 144 2 c8d4e8 a", "TEXT 48 144 2 C8D4E8 "):
            with self.subTest(line=line), self.assertRaises(Failure):
                bt.parse_text(line)

    def test_machines(self):
        self.assertEqual(bt.parse_config("kvm"), ("kvm", 256, "std", "zeroed"))
        self.assertEqual(bt.parse_config("tcg:5120"), ("tcg", 5120, "std", "zeroed"))
        self.assertEqual(bt.parse_config("tcg:256:none:dirty"), ("tcg", 256, "none", "dirty"))
        for text in ("", "xen", "kvm:big", "kvm:256:qxl", "kvm:256:std:clean", "kvm:1:std:dirty:x"):
            with self.subTest(text=text), self.assertRaises(argparse.ArgumentTypeError):
                bt.parse_config(text)


class SerialLines(unittest.TestCase):
    def read(self, data, *words):
        machine = Machine("", "")
        ours, theirs = socket.socketpair()
        self.addCleanup(ours.close)
        theirs.sendall(data)
        theirs.close()
        machine.serial, machine.deadline = ours, time.monotonic() + 2
        machine.serial_log = types.SimpleNamespace(write=lambda _: None, flush=lambda: None)
        machine.process = types.SimpleNamespace(wait=lambda _: 0)
        return machine.line(*words)

    def test_firmware_noise_is_skipped(self):
        noise = b"BdsDxe: starting Boot0001\r\n\x1b[2J\x1b[01;01HLOADER_START v1\r\n"
        self.assertEqual(self.read(noise, "LOADER_START"), "LOADER_START v1")

    def test_panic_and_loader_errors_stop_the_test(self):
        for line in (b"PANIC exception 14\n", b"LOADER_ERROR no kernel\n"):
            with self.subTest(line=line), self.assertRaisesRegex(Failure, line.decode().strip()):
                self.read(line, "KERNEL_START")

    def test_silence_and_early_exit_fail(self):
        with self.assertRaisesRegex(Failure, "stopped before KERNEL_START"):
            self.read(b"MEMMAP entries=1 usable_kib=1\nMY_KERNEL_START x\n", "KERNEL_START")

    def test_only_a_reported_error_is_a_reason(self):
        self.assertEqual(reject_test.reason("LOADER_ERROR checking \\boot\\kernel.elf: NotElf"), "NotElf")
        for line in ("LOADER_ERROR checking \\boot\\kernel.elf: panic: NotElf",
                     "KERNEL_START v1 nonce=1: NotElf", "LOADER_ERROR NotElf"):
            with self.subTest(line=line):
                self.assertIsNone(reject_test.reason(line))


class Cleanup(unittest.TestCase):
    def test_nothing_is_left_when_qemu_cannot_start(self):
        with tempfile.TemporaryDirectory() as work, warnings.catch_warnings(record=True) as leaks:
            warnings.simplefilter("always", ResourceWarning)
            machine = Machine("disk.img", pathlib.Path(work) / "run", memory=1, ram="dirty")
            with unittest.mock.patch("machine.subprocess.Popen", side_effect=OSError("no QEMU")), \
                    self.assertRaisesRegex(OSError, "no QEMU"):
                machine.__enter__()
            left = sorted(p.name for p in machine.out.iterdir())
            self.assertEqual(left, ["qemu.log", "serial.log"])
            self.assertFalse(pathlib.Path(machine.tmp.name).exists())
            self.assertTrue(all(file.fileno() == -1 for file in machine.files[1:]))
            del machine
        self.assertEqual([str(leak.message) for leak in leaks], [])


if __name__ == "__main__":
    unittest.main()
