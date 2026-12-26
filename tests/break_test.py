#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Break the sources in one place at a time and pin what the probe makes of it.

    break_test.py                     every break
    break_test.py bss "stale key"     only those with one of these texts in the name
    break_test.py --markdown          and a table for the README

A check that never fails proves nothing. Every break is an edit to a copy of the sources in
build/break/<name>/, which is built and booted. The test passes if the machine reports exactly
what is written here: the failed checks and nothing else, and the exit status. The names of the
failed checks must be on the screen, too. Breaks that go unnoticed are listed as well, with the
reason. An edit that no longer fits the sources is a failure.

Runs inside the toolchain container. Each directory keeps the broken sources and serial.log.
"""
import argparse
import concurrent.futures
import dataclasses
import re
import shutil
import subprocess
import sys
import tempfile
import time

import bdf
from boot_test import BACKGROUND, CHECKS, TEXT_COLOUR, compare, parse_text
from machine import ACCEL, ROOT, Failure, Machine

PROGRAMS = {"loader": "BOOTX64.efi", "probe": "probe.elf"}
SOURCES = ["build.zig", "build.zig.zon", "common", "loader", "probe", "assets", "vectors"]
WORDS = ["LOADER_START", "KERNEL_START", "MEMMAP", "CHECK", "TEXT", "SCREEN_READY", "SCREEN_NONE",
         "PANIC", "LOADER_ERROR"]
GLYPHS = bdf.load()
QUIET = 5  # Seconds without a line that count as silence. A good run needs 0.1 for all of them.

# How a run can end. Numbers are exit statuses of QEMU.
PASSED, FAILED, RESET = 33, 35, 0
REFUSED, SILENT = "none, back in the firmware", "none, the machine hangs"

ELF, MAP, PAGING = "loader/elf.zig", "loader/memory_map.zig", "loader/paging.zig"
MAIN, FIRMWARE, CPU = "loader/main.zig", "loader/firmware.zig", "loader/cpu.zig"
ENTER, PROBE = "loader/enter.S", "probe/main.zig"

# Edits that several breaks share.
RESULT = "    return regions[0..count];"
LAST_REAL_REGION = """    var last = count - 1;
    while (regions[last].kind == Kind.reserved) last -= 1;
"""
# Moves the start of the ACPI NVS entry one page down, into the usable memory before it.
OVERLAP = (MAIN, "        const regions = try self.convert(map);\n", """\
        for (0..map.raw.len / map.descriptor_size) |i| {
            const entry: *uefi.tables.MemoryDescriptor =
                @ptrCast(@alignCast(self.raw_map[i * map.descriptor_size ..].ptr));
            if (entry.type != .acpi_memory_nvs) continue;
            entry.physical_start -= 4096;
            entry.number_of_pages += 1;
            break;
        }
        const regions = try self.convert(map);
""")
EXIT_CALL = "services.exitBootServices(uefi.handle, map.info.key)"
STALE_KEY = "@fromBackingInt(@backingInt(map.info.key) + 1)"
OUT_OF_BOUNDS = "_ = handoff.raw_map[handoff.raw_map.len + kernel.image.segment_count];"
FIRST_CHECK = "    var failures: usize = 0;\n"
# In `map`, only the identity mapping of the switch code has virt == phys.
LARGE_ENTRY, SMALL_ENTRY = "entry.* = p | flags | large_page;", "            page.* = p | flags;"
USER_PAGE = (PAGING, "const flags = present |", "const flags = present | 1 << 2 |")
USER_TABLE = (PAGING, "self.newTable() | present", "self.newTable() | 1 << 2 | present")


@dataclasses.dataclass(frozen=True)
class Break:
    name: str
    edits: list  # (file, text that occurs once, replacement)
    end: object  # exit status, REFUSED or SILENT
    reports: list = ()  # the lines that are not a passed check; <hex> and <n> are any number
    unnoticed: str = ""  # why no check fails
    ram: str = "zeroed"
    screen: str = "right"  # "wrong": drawn in another place. "none": nothing to draw on


INTACT = Break("nothing broken", [], PASSED)
BREAKS = [
    # Page tables
    Break("read-only data mapped writable",
          [(PAGING, ".write = segment.write,", ".write = segment.write or !segment.execute,")],
          FAILED, ["CHECK kernel_pages FAIL <hex> is writable"]),
    Break("code mapped writable",
          [(PAGING, ".write = segment.write,", ".write = segment.write or segment.execute,")],
          FAILED, ["CHECK kernel_pages FAIL <hex> is writable"]),
    Break("data mapped executable",
          [(PAGING, ".execute = segment.execute }",
            ".execute = segment.execute or segment.write }")],
          FAILED, ["CHECK kernel_pages FAIL <hex> is executable"]),
    Break("direct map executable",
          [(PAGING, ".execute = false }, .large_pages", ".execute = true }, .large_pages")],
          FAILED, ["CHECK direct_map FAIL <hex> is executable"]),
    Break("everything open to user mode", [USER_PAGE, USER_TABLE],
          FAILED, ["CHECK page_tables FAIL <hex> is open to user mode"]),
    Break("identity mapping open to user mode",
          [(PAGING, "const flags = present |",
            "const flags = present | (if (virt == phys) @as(u64, 1 << 2) else 0) |"), USER_TABLE],
          FAILED, ["CHECK page_tables FAIL <hex> is open to user mode"]),
    Break("user bit in the last level only", [USER_PAGE],
          PASSED, unnoticed="it takes the bit on every level, so no page is open"),
    Break("direct map not cached",
          [(PAGING, LARGE_ENTRY, "entry.* = p | flags | large_page | 1 << 4;")],
          FAILED, ["CHECK page_tables FAIL pd entry for <hex> has cache bits 10"]),
    Break("identity mapping not cached",
          [(PAGING, "const flags = present |",
            "const flags = present | (if (virt == phys) @as(u64, 1 << 4) else 0) |")],
          FAILED, ["CHECK page_tables FAIL pt entry for <hex> has cache bits 10"]),
    # Nothing uses these two addresses before the checks, or the CPU would fault first.
    Break("reserved bit in the 2 MiB entry for 64 MiB",
          [(PAGING, LARGE_ENTRY,
            LARGE_ENTRY + "\n                if (p == 64 << 20) entry.* |= 1 << 13;")],
          FAILED, ["CHECK page_tables FAIL pd entry for ffff800004000000 has reserved bits 2000",
                   "CHECK direct_map FAIL 4000000 is not mapped"]),
    Break("address bit 51 in the 4 KiB entry for page 1",
          [(PAGING, SMALL_ENTRY,
            SMALL_ENTRY + "\n                if (p == 4096) page.* |= 1 << 51;")],
          FAILED, ["CHECK page_tables FAIL pt entry for ffff800000001000 has reserved bits "
                   "8000000000000",
                   "CHECK direct_map FAIL 1000 is not mapped"]),
    Break("direct map leads to a table where there is no memory",
          [(PAGING, "            try self.mapDirectRange(pages.base, pages.length);\n        }\n",
            "            try self.mapDirectRange(pages.base, pages.length);\n        }\n"
            "        const directory = try self.child(&self.pool[0], 256);\n"
            "        directory[1] = 1 << 39 | present | writable;\n")],
          FAILED, ["CHECK page_tables FAIL pdpt entry for ffff800040000000 leads to a table at "
                   "8000000000, outside the direct map",
                   "CHECK ownership FAIL page table at 8000000000 is not BootloaderReclaimable"]),
    Break("reserved memory in the direct map",
          [(PAGING, "        Kind.usable,\n        Kind.bootloader_reclaimable,",
            "        Kind.reserved,\n        Kind.usable,\n        Kind.bootloader_reclaimable,")],
          FAILED, ["CHECK direct_map FAIL <hex> is mapped, but should not be"]),
    Break("ACPI NVS not in the direct map", [(PAGING, "        Kind.acpi_nvs,\n", "")],
          FAILED, ["CHECK direct_map FAIL <hex> is not mapped"]),
    Break("framebuffer not in the direct map",
          [(MAIN, "space.mapDirect(regions, self.found.framebufferRange())",
            "space.mapDirect(regions, null)")],
          FAILED, ["CHECK direct_map FAIL <hex> is not mapped"], screen="none"),
    Break("last page of .bss not mapped",
          [(PAGING, "            segment.mappedSize(),\n",
            "            segment.mappedSize() - @as(u64, if (segment.write) 4096 else 0),\n")],
          FAILED, ["PANIC exception 14 error=0 rip=<hex> cr2=<hex>"]),
    Break("writable and executable page beside the kernel",
          [(MAIN, "        return space;\n",
            "        try space.map(0xffffffff90000000, code.base, 4096, "
            ".{ .write = true, .execute = true }, .small_pages);\n        return space;\n")],
          FAILED, ["CHECK page_tables FAIL ffffffff90000000 is mapped, but belongs to neither the "
                   "direct map nor the kernel"]),
    Break("switch code not mapped in the new tables",
          [(MAIN, "        try space.map(code.base, code.base, code.length, "
                  ".{ .write = false, .execute = true }, .small_pages);\n", "        _ = code;\n")],
          RESET, ["nothing after LOADER_START"]),

    # Kernel image
    Break(".bss not cleared", [(ELF, "        @memset(memory, 0);\n", "")],
          PASSED, unnoticed="QEMU hands out RAM that is already zero"),
    Break(".bss not cleared, RAM full of 0xAA", [(ELF, "        @memset(memory, 0);\n", "")],
          FAILED, ["CHECK bss FAIL not zero at <hex>"], ram="dirty"),
    Break("kernel_phys_base one page off",
          [(MAIN, "info.kernel_phys_base = kernel.physical().base;",
            "info.kernel_phys_base = kernel.physical().base + 4096;")],
          FAILED, ["CHECK ownership FAIL kernel at <hex>+<hex> is not all Kernel",
                   "CHECK kernel_pages FAIL <hex> is at <hex>, not <hex>",
                   "CHECK memory_kinds FAIL <hex> is Kernel, but UEFI type 2 must be "
                   "BootloaderReclaimable"]),

    # Memory map
    Break("kernel reported as Usable",
          [(MAP, "            kind = Kind.kernel;", "            kind = Kind.usable;")],
          FAILED, ["CHECK ownership FAIL kernel at <hex>+<hex> is not all Kernel",
                   "CHECK memory_kinds FAIL <hex> is Usable, but UEFI type 2 must be Kernel"]),
    Break("ACPI NVS reported as Usable", [(MAP, "10 => Kind.acpi_nvs,", "10 => Kind.usable,")],
          FAILED, ["CHECK memory_kinds FAIL <hex> is Usable, but UEFI type 10 must be AcpiNvs"]),
    Break("reserved memory reported as Usable",
          [(MAP, "        8 => Kind.unusable,",
            "        0 => Kind.usable,\n        8 => Kind.unusable,")],
          FAILED, ["CHECK memory_kinds FAIL <hex> is Usable, but UEFI type 0 must be Reserved"]),
    Break("last region left out",
          [(MAP, RESULT, LAST_REAL_REGION + "    return regions[0..last];")],
          FAILED, ["CHECK memory_kinds FAIL <hex> is not listed, but UEFI type 10 must be "
                   "AcpiNvs"]),
    Break("last reserved region left out",
          [(MAP, RESULT, "    return regions[0 .. count - 1];")],
          PASSED, unnoticed="the format allows it: what is not listed is Reserved"),
    Break("last region one page too long",
          [(MAP, RESULT, LAST_REAL_REGION + "    regions[last].length += 4096;\n" + RESULT)],
          FAILED, ["CHECK memory_kinds FAIL <hex> is AcpiNvs, but not in the UEFI map"]),
    Break("memory map not sorted",
          [(MAP, RESULT, "    std.mem.reverse(Region, regions[0..count]);\n" + RESULT)],
          FAILED, ["CHECK memory_map FAIL entry 1 at <hex> starts before <hex>"]),
    Break("memory map 4 bytes off",
          [(MAIN, "        info.memmap_addr = @intFromPtr(regions.ptr);\n", """\
        const old: [*]u8 = @ptrFromInt(@intFromPtr(regions.ptr));
        const size = regions.len * @sizeOf(boot.MemoryRegion);
        std.mem.copyBackwards(u8, old[4..][0..size], old[0..size]);
        info.memmap_addr = @intFromPtr(old) + 4;
""")],
          FAILED, ["CHECK memory_map FAIL address <hex>4 is not 8-byte aligned"]),
    Break("firmware reports overlapping entries", [OVERLAP],
          PASSED, unnoticed="the loader gives the page the stricter kind, as it should"),
    Break("overlap resolved to the weaker kind",
          [OVERLAP, (MAP, "if (rank_a > rank_b)", "if (rank_a < rank_b)")],
          FAILED, ["CHECK memory_kinds FAIL <hex> is Usable, but UEFI type 10 must be AcpiNvs"]),
    Break("page tables in memory reported as Usable",
          [(MAIN, "try firmware.allocate(services, tables * @sizeOf(paging.Table))",
            "std.mem.sliceAsBytes(try services.allocatePages(.any, .boot_services_data, tables))")],
          FAILED, ["CHECK ownership FAIL page table at <hex> is not BootloaderReclaimable"]),
    Break("UEFI map read at sizeof instead of DescriptorSize",
          [(MAIN, "memory_map.convert(map.raw, map.descriptor_size,",
            "memory_map.convert(map.raw, @sizeOf(uefi.tables.MemoryDescriptor),")],
          REFUSED, ["LOADER_ERROR preparing the handoff: MemoryMapNotWholeDescriptors"]),
    # Five entries of 48 bytes are as long as six of 40. Without the last one they are not.
    Break("sizeof handed over instead of DescriptorSize",
          [(MAIN, "@intCast(map.descriptor_size)", "@sizeOf(uefi.tables.MemoryDescriptor)"),
           (MAIN, "info.efi_memmap_size = map.raw.len;",
            "info.efi_memmap_size = map.raw.len;\n        "
            "if (map.raw.len % 40 == 0) info.efi_memmap_size -= map.descriptor_size;")],
          FAILED, ["CHECK efi_tables FAIL map size <n> is not a multiple of 40",
                   "CHECK memory_kinds FAIL UEFI map of <n> bytes cannot have entries of 40"]),

    # Boot info
    Break("wrong magic", [(MAIN, "info.magic = boot.magic;", "info.magic = boot.magic + 1;")],
          FAILED, ["PANIC boot info at <hex>: magic is <hex>"]),
    Break("BootInfo 4 bytes off",
          [(MAIN, "            direct(&page.info),\n",
            "            direct(moved.ptr),\n"),
           (MAIN, "        cpu.enter_kernel(\n", """\
        const moved = self.page[2052..][0..@sizeOf(boot.BootInfo)];
        @memcpy(moved, std.mem.asBytes(&page.info));
        cpu.enter_kernel(
""")],
          FAILED, ["CHECK boot_info FAIL address <hex>4 is not 8-byte aligned"]),
    Break("reserved field not 0",
          [(MAIN, "info.major = boot.major;",
            "info.major = boot.major;\n        info.reserved1 = 1;")],
          FAILED, ["CHECK boot_info FAIL reserved1 is 1"]),
    Break("pitch in pixels instead of bytes",
          [(MAIN, "info.fb_pitch = framebuffer.pitch;", "info.fb_pitch = framebuffer.pitch / 4;")],
          FAILED, ["CHECK framebuffer FAIL pitch <n> is too small for width <n>"], screen="none"),
    Break("framebuffer without its flag",
          [(MAIN, "            info.flags |= boot.flag_framebuffer;\n", "")],
          FAILED, ["CHECK direct_map FAIL <hex> is mapped, but should not be",
                   "CHECK framebuffer FAIL fb_addr is <hex> without a framebuffer"],
          screen="none"),
    Break("framebuffer address in usable memory",
          [(MAIN, "info.fb_addr = framebuffer.addr;", "info.fb_addr = 16 << 20;")],
          FAILED, ["CHECK direct_map FAIL <hex> is mapped, but should not be",
                   "CHECK framebuffer FAIL overlaps Usable memory at <hex>"], screen="wrong"),
    Break("framebuffer address inside the kernel",
          [(MAIN, "info.fb_addr = framebuffer.addr;",
            "info.fb_addr = kernel.physical().base;")],
          FAILED, ["CHECK direct_map FAIL <hex> is mapped, but should not be",
                   "CHECK framebuffer FAIL overlaps Kernel memory at <hex>"],
          screen="none"),
    Break("framebuffer beyond the end of the address space",
          [(MAIN, "info.fb_addr = framebuffer.addr;", "info.fb_addr = 0xfffffffffffff000;"),
           (MAIN, "info.fb_size = framebuffer.size;", "info.fb_size = 0x2000;")],
          FAILED, ["CHECK direct_map FAIL <hex> is mapped, but should not be",
                   "CHECK framebuffer FAIL fffffffffffff000+2000 is not physical memory"],
          screen="none"),
    Break("RSDP address 16 bytes off",
          [(MAIN, "info.rsdp_addr = self.found.rsdp;", "info.rsdp_addr = self.found.rsdp + 16;")],
          FAILED, ["CHECK acpi FAIL rsdp_addr is <hex>, but UEFI has the ACPI 2.0 table at "
                   "<hex>"]),
    Break("RSDP address is virtual",
          [(MAIN, "info.rsdp_addr = self.found.rsdp;",
            "info.rsdp_addr = paging.hhdm_offset + self.found.rsdp;")],
          FAILED, ["CHECK acpi FAIL rsdp_addr is ffff<hex>, but UEFI has the ACPI 2.0 table at "
                   "<hex>"]),
    Break("ACPI 1.0 table although there is a newer one",
          [(FIRMWARE, "{ ConfigurationTable.acpi_20_table_guid, "
                      "ConfigurationTable.acpi_10_table_guid }",
            "{ ConfigurationTable.acpi_10_table_guid, ConfigurationTable.acpi_20_table_guid }")],
          FAILED, ["CHECK acpi FAIL rsdp_addr is <hex>, but UEFI has the ACPI 2.0 table at "
                   "<hex>"]),
    Break("no RSDP", [(MAIN, "        info.rsdp_addr = self.found.rsdp;\n", "")],
          FAILED, ["CHECK acpi FAIL no RSDP"]),

    # State of the CPU
    Break("stack pointer 8 bytes off",
          [(ENTER, "    push rax\n    mov rdi, r8", "    mov rdi, r8")],
          FAILED, ["CHECK stack FAIL rsp=<hex>, rsp%16 is 0"]),
    Break("return address not 0",
          [(ENTER, "    push rax\n    mov rdi, r8", "    push r10\n    mov rdi, r8")],
          FAILED, ["CHECK stack FAIL return address is <hex>"]),
    # One page above them, so that what the loader pushes does not change a table.
    Break("stack on top of the page tables",
          [(MAIN, "direct(self.stack.ptr) + self.stack.len,",
            "direct(self.tables.ptr) + (space.used + 1) * boot.page_size,")],
          FAILED, ["CHECK ownership FAIL page table at <hex>+1000 overlaps the stack at "
                   "<hex>+10008"]),
    Break("stack of 32 KiB",
          [(MAIN, "const stack_size = boot.min_stack_size + boot.page_size;",
            "const stack_size = 8 * boot.page_size;")],
          FAILED, ["CHECK stack FAIL 64 KiB below rsp=<hex> are not all BootloaderReclaimable"]),
    Break("interrupts not turned off",
          [(ENTER, "    cli\n", ""), (MAIN, "    cpu.disableInterrupts();\n", "")],
          PASSED, unnoticed="OVMF already leaves them off"),
    Break("interrupts turned on", [(ENTER, "    jmp r10\n", "    sti\n    jmp r10\n")],
          FAILED, ["CHECK flags FAIL IF is 1, rflags=<hex>"]),
    Break("direction flag set", [(ENTER, "    cld\n", "    std\n")],
          FAILED, ["CHECK flags FAIL DF is 1, rflags=<hex>"]),
    Break("segment registers of the firmware kept",
          [(ENTER, "    push 0x08 ", "    jmp skip_segments\n    push 0x08 "),
           (ENTER, "    // As after a call",
            "skip_segments:\n    xor eax, eax\n    // As after a call")],
          FAILED, ["CHECK segments FAIL cs is 38"]),
    Break("CR0.WP not set", [(ENTER, "    or rax, 1 << 16", "    or rax, 0")],
          PASSED, unnoticed="OVMF has already set it"),
    Break("CR0.WP cleared", [(ENTER, "    or rax, 1 << 16", "    and rax, ~(1 << 16)")],
          FAILED, ["CHECK control FAIL CR0.WP is 0"]),
    Break("CR4 of the firmware kept", [(ENTER, "    mov cr4, rax\n", "")],
          FAILED, ["CHECK control FAIL CR4 is <hex>, but only PAE and MCE may be set"]),
    Break("EFER.NXE not set", [(ENTER, "    wrmsr\n", "")],
          PASSED, unnoticed="OVMF has already set it"),
    Break("EFER.NXE cleared", [(ENTER, "    or eax, 1 << 11", "    and eax, ~(1 << 11)")],
          RESET, ["nothing after LOADER_START"]),
    Break("kernel entered with the UEFI calling convention",
          [(CPU, "callconv(.{ .x86_64_sysv = .{} }) noreturn", "callconv(.c) noreturn")],
          SILENT, ["nothing after LOADER_START"]),

    # Leaving the firmware
    Break("three times a stale key for ExitBootServices",
          [(FIRMWARE, "for (0..max_exit_attempts) |_| {", "for (0..max_exit_attempts) |attempt| {"),
           (FIRMWARE, EXIT_CALL,
            EXIT_CALL.replace("map.info.key", f"if (attempt < 3) {STALE_KEY} else map.info.key"))],
          PASSED, unnoticed="the loader reads the map again and retries, as it should"),
    Break("always a stale key for ExitBootServices",
          [(FIRMWARE, EXIT_CALL, EXIT_CALL.replace("map.info.key", STALE_KEY))],
          SILENT, ["nothing after LOADER_START"]),
    Break("5-level paging reported by the CPU",
          [(CPU, "readCr4() & 1 << 12 != 0", "readCr4() & 1 << 12 == 0")],
          REFUSED, ["LOADER_ERROR checking the CPU: FiveLevelPagingActive"]),
    Break("loader reads out of bounds before leaving",
          [(MAIN, '    stage = "leaving the firmware";\n',
            f'    stage = "leaving the firmware";\n    {OUT_OF_BOUNDS}\n')],
          REFUSED, ["LOADER_ERROR leaving the firmware: panic: index out of bounds: "
                    "index <n>, len <n>"]),
    Break("loader reads out of bounds after leaving",
          [(MAIN, "    cpu.disableInterrupts();\n",
            f"    cpu.disableInterrupts();\n    {OUT_OF_BOUNDS}\n")],
          SILENT, ["nothing after LOADER_START"]),

    # The probe itself
    Break("probe runs an undefined instruction",
          [(PROBE, FIRST_CHECK, '    asm volatile ("ud2");\n' + FIRST_CHECK)],
          FAILED, ["PANIC exception 6 error=0 rip=<hex> cr2=0"]),
    Break("probe loads a bad segment",
          [(PROBE, FIRST_CHECK, '    asm volatile ("mov %[s], %%ds" :: [s] "r" (@as(u16, 0x50)));\n'
            + FIRST_CHECK)],
          FAILED, ["PANIC exception 13 error=50 rip=<hex> cr2=0"]),
    Break("probe reads out of bounds",
          [(PROBE, FIRST_CHECK, "    const map = handoff.regions.bytes;\n"
            "    var failures: usize = map[map.len + handoff.info.major];\n    failures = 0;\n")],
          FAILED, ["PANIC index out of bounds: index <n>, len <n> at=<hex>"]),
]


def directory(case):
    return ROOT / "build" / "break" / re.sub(r"[^a-z0-9]+", "-", case.name.lower()).strip("-")


def prepare(case, work):
    """Copy the sources and break them."""
    shutil.rmtree(work, ignore_errors=True)
    work.mkdir(parents=True)
    for source in SOURCES:
        copy = shutil.copytree if (ROOT / source).is_dir() else shutil.copy
        copy(ROOT / source, work / source)
    for path, old, new in case.edits:
        text = (work / path).read_text()
        if text.count(old) != 1:
            raise Failure(f"the edit no longer fits: {path} has {text.count(old)} times {old!r}")
        (work / path).write_text(text.replace(old, new))


def build(case, work, cache):
    """Compile what was broken; the other program comes from the intact sources."""
    broken = {path.split("/")[0] for path, _, _ in case.edits} or set(PROGRAMS)
    result = subprocess.run(["zig", "build", "--cache-dir", cache, *broken], cwd=work,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    if result.returncode:
        raise Failure(f"does not compile, see {work}\n{result.stdout}")
    image = work / "disk.img"
    subprocess.run([ROOT / "tools/mkimage.sh", image,
                    *((work if name in broken else directory(INTACT)) / "zig-out" / "bin" / file
                      for name, file in PROGRAMS.items())], check=True)
    return image


def check_screen(machine, width, texts, failed, compared):
    """The text must name the failed checks, and the picture must be exactly the text."""
    names = ("failed    " + " ".join(failed))[:min(64, (width - 48) // 16)].rstrip()
    if texts[5:] != ([(48, 248, 2, TEXT_COLOUR, names)] if failed else []):
        raise Failure(f"wrong text on the screen: {texts}")
    if compared:
        width, height, pixels = machine.capture()
        compare(width, height, pixels, bdf.render(
            width, height, bytes.fromhex(BACKGROUND),
            [(x, y, scale, bytes.fromhex(colour), text) for x, y, scale, colour, text in texts],
            GLYPHS))


def boot(case, image, out, accel):
    """Return the lines that are not a passed check, and how the run ended."""
    reports, checks, failed, texts, last = [], [], [], [], None
    with Machine(image, out, accel, ram=case.ram) as machine:
        while True:
            try:
                line = machine.line(*WORDS)
            except Failure:
                if last is None:
                    raise
                status = machine.process.poll()
                return reports + [f"nothing after {last}"], SILENT if status is None else status
            last = line.split()[0]
            if last == "LOADER_ERROR":
                # The loader leaves the message on the screen for 3 seconds.
                machine.deadline = time.monotonic() + 3 + QUIET
                machine.line("BdsDxe: failed to start")
                return reports + [line], REFUSED
            if last == "PANIC":
                return reports + [line], machine.process.wait(10)
            if last == "CHECK":
                checks.append(line.split()[1])
                if line != f"CHECK {checks[-1]} ok":
                    failed.append(checks[-1])
                    reports.append(line)
            if last == "TEXT":
                texts.append(parse_text(line))
            if last.startswith("SCREEN"):
                if checks != CHECKS:
                    raise Failure(f"these checks ran: {' '.join(checks)}")
                if (last == "SCREEN_NONE") != (case.screen == "none"):
                    raise Failure(f"the probe says {line!r}")
                if last == "SCREEN_READY":
                    width = int(re.search(r" w=(\d+) ", line)[1])
                    check_screen(machine, width, texts, failed, case.screen == "right")
                return reports, machine.finish()
            machine.deadline = time.monotonic() + QUIET


def matches(report, expected):
    pattern = re.escape(expected).replace("<hex>", "[0-9a-f]+").replace("<n>", "[0-9]+")
    return re.fullmatch(pattern, report) is not None


def check(case, accel, cache):
    """Return whether the case went as expected, a line about it and a row for the table."""
    work = directory(case)
    try:
        prepare(case, work)
        image = build(case, work, cache)
        try:
            reports, end = boot(case, image, work / "run", accel)
        finally:
            image.unlink()
    except (Failure, OSError, subprocess.SubprocessError) as error:
        return False, f"FAIL {case.name}: {error}", None
    if end != case.end or len(reports) != len(case.reports) or \
            not all(map(matches, reports, case.reports)):
        return False, (f"FAIL {case.name}: {'; '.join(reports) or 'not noticed'} ({end}), expected "
                       f"{'; '.join(case.reports) or 'not noticed'} ({case.end})"), None
    seen, shown = "; ".join(reports), "<br>".join(f"`{report}`" for report in reports)
    if case is INTACT:
        seen = shown = "all checks pass"
    elif not reports:
        seen = shown = f"not detected: {case.unnoticed}"
    return True, f"PASS {case.name}: {seen} ({end})", f"| {case.name} | {shown} | {end} |"


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("names", nargs="*", help="run only breaks with one of these in the name")
    parser.add_argument("--accel", choices=ACCEL, default="kvm")
    parser.add_argument("--markdown", action="store_true", help="print a table as well")
    options = parser.parse_args()
    cases = [case for case in BREAKS
             if not options.names or any(name in case.name for name in options.names)]
    if not cases:
        parser.error("no break has such a name")

    # The copies share one compiler cache, which is too big to keep.
    with tempfile.TemporaryDirectory() as cache, concurrent.futures.ThreadPoolExecutor(4) as pool:
        passed, text, row = check(INTACT, options.accel, cache)
        print(text, flush=True)
        if not passed:
            return 1
        rows = [row]
        for good, text, row in pool.map(lambda case: check(case, options.accel, cache), cases):
            passed = passed and good
            rows.append(row)
            print(text, flush=True)
    if options.markdown and passed:
        print("\n| break | what the probe reported | exit status |\n|---|---|---|")
        print("\n".join(rows))
    return 0 if passed else 1


if __name__ == "__main__":
    sys.exit(main())
