# SPDX-License-Identifier: GPL-2.0-or-later
"""A QEMU virtual machine with OVMF firmware, a serial port and screen capture."""
import json
import pathlib
import re
import select
import shutil
import socket
import subprocess
import tempfile
import time

ROOT = pathlib.Path(__file__).resolve().parent.parent
OVMF = pathlib.Path("/usr/share/OVMF")
ACCEL = {  # name: (QEMU arguments, time limit in seconds)
    "kvm": (["-accel", "kvm", "-cpu", "host"], 30),
    "tcg": (["-accel", "tcg", "-cpu", "max"], 120),
}

ESCAPES = re.compile(r"\x1b\[[0-9;?=]*[A-Za-z]")  # cursor movement and colours


class Failure(Exception):
    pass


def read_ppm(path):
    data = path.read_bytes()
    header = re.match(rb"P6\s+(\d+)\s+(\d+)\s+255\s", data)
    if not header:
        raise Failure("the screen capture is not an 8-bit P6 image")
    width, height = int(header[1]), int(header[2])
    pixels = data[header.end():]
    if len(pixels) != width * height * 3:
        raise Failure("the screen capture is truncated")
    return width, height, pixels


class Machine:
    """Use as a context manager. QEMU never outlives the block."""

    def __init__(self, image, out, accel="kvm", memory=256, vga="std", ram="zeroed"):
        self.image, self.out = image, pathlib.Path(out)
        self.accel, self.memory, self.vga, self.ram = accel, memory, vga, ram
        self.process, self.buffer = None, b""
        self.files = []  # to be closed at the end

    def __enter__(self):
        shutil.rmtree(self.out, ignore_errors=True)
        self.out.mkdir(parents=True)
        self.tmp = tempfile.TemporaryDirectory()
        try:
            tmp = pathlib.Path(self.tmp.name)
            shutil.copy(OVMF / "OVMF_VARS_4M.fd", tmp / "vars.fd")  # no state survives a run
            flags, limit = ACCEL[self.accel]
            machine = "q35"
            if self.ram == "dirty":
                with open(self.out / "ram", "wb") as ram:
                    for _ in range(self.memory):
                        ram.write(b"\xaa" * (1 << 20))
                machine += ",memory-backend=ram"
                flags = flags + ["-object", f"memory-backend-file,id=ram,size={self.memory}M,"
                                            f"mem-path={self.out}/ram,share=off"]
            self.serial_log = self._keep(open(self.out / "serial.log", "wb"))
            serial, qmp = self._listen(tmp / "serial"), self._listen(tmp / "qmp")
            self.started = time.monotonic()
            self.deadline = self.started + limit
            with open(self.out / "qemu.log", "wb") as log:
                self.process = subprocess.Popen([
                    "qemu-system-x86_64", "-machine", machine, *flags, "-m", str(self.memory),
                    "-smp", "2", "-nodefaults", "-vga", self.vga, "-display", "none", "-no-reboot",
                    "-drive", f"if=pflash,format=raw,unit=0,readonly=on,file={OVMF}/OVMF_CODE_4M.fd",
                    "-drive", f"if=pflash,format=raw,unit=1,file={tmp}/vars.fd",
                    "-drive", f"format=raw,snapshot=on,file={self.image}",
                    "-chardev", f"socket,id=com1,path={tmp}/serial", "-serial", "chardev:com1",
                    "-qmp", f"unix:{tmp}/qmp",
                    "-device", "isa-debug-exit,iobase=0xf4,iosize=0x04",
                ], stdin=subprocess.DEVNULL, stdout=log, stderr=log)
            self.serial = self._accept(serial)
            connection = self._accept(qmp)
            connection.settimeout(limit)
            self.qmp = self._keep(connection.makefile("rw"))
            json.loads(self.qmp.readline())  # greeting
            self.command("qmp_capabilities")
        except BaseException:
            self.__exit__(None, None, None)
            raise
        return self

    def __exit__(self, *_):
        if self.process and self.process.poll() is None:
            self.process.kill()
            self.process.wait()
        for file in reversed(self.files):
            try:
                file.close()
            except OSError:  # text for a QEMU that is gone
                pass
        (self.out / "ram").unlink(missing_ok=True)
        self.tmp.cleanup()

    def _keep(self, file):
        self.files.append(file)
        return file

    def _listen(self, path):
        server = self._keep(socket.socket(socket.AF_UNIX))
        server.bind(str(path))
        server.listen(1)
        return server

    def _accept(self, server):
        while time.monotonic() < self.deadline:
            if select.select([server], [], [], 0.1)[0]:
                return self._keep(server.accept()[0])
            if self.process.poll() is not None:
                raise Failure(f"QEMU exited at startup with status {self.process.returncode}, "
                              f"see {self.out}/qemu.log")
        raise Failure("QEMU did not start in time")

    def command(self, name, **arguments):
        self.qmp.write(json.dumps({"execute": name, "arguments": arguments}) + "\n")
        self.qmp.flush()
        while True:
            line = self.qmp.readline()
            if not line:
                raise Failure(f"QEMU went away during {name}")
            reply = json.loads(line)
            if "error" in reply:
                raise Failure(f"QMP {name}: {reply['error']['desc']}")
            if "return" in reply:
                return

    def line(self, *words):
        """Next serial line containing one of the words, from that word on; others are skipped.

        The firmware leaves text and escape sequences in front of our first line.
        """
        fatal = tuple(w for w in ("PANIC", "LOADER_ERROR") if w not in words)
        pattern = re.compile(r"(?<![A-Za-z_])(" + "|".join(words + fatal) + r")(?= |$)")
        while True:
            while b"\n" in self.buffer:
                raw, self.buffer = self.buffer.split(b"\n", 1)
                found = pattern.search(ESCAPES.sub("", raw.decode("ascii", "replace")).strip())
                if found:
                    text = found.string[found.start():]
                    if found[1] in fatal:
                        raise Failure(text)
                    return text
            left = self.deadline - time.monotonic()
            if left <= 0 or not select.select([self.serial], [], [], left)[0]:
                raise Failure(f"timed out waiting for {' or '.join(words)}")
            data = self.serial.recv(4096)
            if not data:
                raise Failure(f"the machine stopped before {' or '.join(words)} "
                              f"(status {self._status()})")
            self.serial_log.write(data)
            self.serial_log.flush()
            self.buffer += data

    def _status(self):
        try:
            return self.process.wait(5)
        except subprocess.TimeoutExpired:
            return "unknown, QEMU is still running"

    def elapsed(self):
        return time.monotonic() - self.started

    def capture(self):
        """Save out/screen.png and return (width, height, RGB bytes)."""
        ppm = pathlib.Path(self.tmp.name) / "screen.ppm"
        self.command("screendump", filename=str(ppm))
        self.command("screendump", filename=str(self.out / "screen.png"), format="png")
        return read_ppm(ppm)

    def finish(self):
        """Tell the probe to stop and return QEMU's exit status."""
        self.serial.sendall(b"Q")
        try:
            return self.process.wait(10)
        except subprocess.TimeoutExpired:
            raise Failure("the probe did not stop after Q") from None
