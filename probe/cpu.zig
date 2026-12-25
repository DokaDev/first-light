// SPDX-License-Identifier: GPL-2.0-or-later
const std = @import("std");

/// The CPU as the loader left it, saved by entry.S.
pub const EntryState = extern struct {
    rsp: u64,
    rdi: u64,
    rflags: u64,
    cr0: u64,
    cr3: u64,
    cr4: u64,
    efer: u64,
    cs: u16,
    ss: u16,
    ds: u16,
    es: u16,
    /// First word of .bss that was not zero, or 0.
    dirty_bss: u64,
};

comptime {
    for (.{
        .{ "rsp", 0 },  .{ "rdi", 8 },  .{ "rflags", 16 }, .{ "cr0", 24 },
        .{ "cr3", 32 }, .{ "cr4", 40 }, .{ "efer", 48 },   .{ "cs", 56 },
        .{ "ss", 58 },  .{ "ds", 60 },  .{ "es", 62 },     .{ "dirty_bss", 64 },
    }) |field| {
        if (@offsetOf(EntryState, field[0]) != field[1])
            @compileError("entry.S has another offset for " ++ field[0]);
    }
    if (@sizeOf(EntryState) != 9 * 8) @compileError("entry.S reserves another size");
}

/// Memory operand of LGDT, LIDT, SGDT.
pub const TablePointer = extern struct {
    limit: u16,
    base: u64 align(2),
};

pub fn globalDescriptorTable() TablePointer {
    var pointer: TablePointer = undefined;
    asm volatile ("sgdt (%[pointer])"
        :
        : [pointer] "r" (&pointer),
        : .{ .memory = true });
    return pointer;
}

/// MAXPHYADDR: how many bits a physical address has.
pub fn physicalAddressBits() u6 {
    // 36 is what the Intel SDM gives for CPUs without this leaf.
    if (cpuid(0x80000000).eax < 0x80000008) return 36;
    return @intCast(@min(cpuid(0x80000008).eax & 0xff, 52));
}

/// Whether an entry of a PDPT can map a page. Every CPU with long mode has this leaf.
pub fn hasGibPages() bool {
    return cpuid(0x80000001).edx & 1 << 26 != 0;
}

fn cpuid(leaf: u32) struct { eax: u32, edx: u32 } {
    var eax: u32 = undefined;
    var edx: u32 = undefined;
    asm volatile ("cpuid"
        : [eax] "={eax}" (eax),
          [edx] "={edx}" (edx),
        : [leaf] "{eax}" (leaf),
        : .{ .rbx = true, .rcx = true });
    return .{ .eax = eax, .edx = edx };
}

pub fn in8(port: u16) u8 {
    return asm volatile ("inb %[port], %[value]"
        : [value] "={al}" (-> u8),
        : [port] "N{dx}" (port),
    );
}

pub fn out8(port: u16, value: u8) void {
    asm volatile ("outb %[value], %[port]"
        :
        : [value] "{al}" (value),
          [port] "N{dx}" (port),
    );
}

fn out32(port: u16, value: u32) void {
    asm volatile ("outl %[value], %[port]"
        :
        : [value] "{eax}" (value),
          [port] "N{dx}" (port),
    );
}

pub fn pause() void {
    asm volatile ("pause");
}

pub fn halt() noreturn {
    while (true) asm volatile ("cli; hlt");
}

/// Ends QEMU through isa-debug-exit. On a machine without that device the write has no
/// effect and the CPU halts.
pub fn exit(result: enum(u32) { success = 0x10, failure = 0x11 }) noreturn {
    out32(0xf4, @backingInt(result));
    halt();
}
