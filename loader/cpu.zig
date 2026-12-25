// SPDX-License-Identifier: GPL-2.0-or-later
const boot = @import("boot_info");

pub const Error = error{ NoExecuteUnsupported, FiveLevelPagingActive };

/// The two things the handoff needs and cannot switch on or off by itself: leaving 5-level
/// paging would mean leaving long mode.
pub fn check() Error!void {
    const highest_extended_leaf = cpuid(0x80000000).eax;
    if (highest_extended_leaf < 0x80000001 or cpuid(0x80000001).edx & 1 << 20 == 0)
        return error.NoExecuteUnsupported;
    if (readCr4() & 1 << 12 != 0) return error.FiveLevelPagingActive;
}

const Cpuid = struct { eax: u32, edx: u32 };

fn cpuid(leaf: u32) Cpuid {
    var eax: u32 = undefined;
    var edx: u32 = undefined;
    asm volatile ("cpuid"
        : [eax] "={eax}" (eax),
          [edx] "={edx}" (edx),
        : [leaf] "{eax}" (leaf),
          [subleaf] "{ecx}" (0),
        : .{ .rbx = true, .rcx = true });
    return .{ .eax = eax, .edx = edx };
}

fn readCr4() u64 {
    return asm volatile ("mov %%cr4, %[value]"
        : [value] "=r" (-> u64),
    );
}

pub fn disableInterrupts() void {
    asm volatile ("cli" ::: .{ .memory = true });
}

pub fn halt() noreturn {
    while (true) asm volatile ("cli; hlt");
}

/// Null, 64-bit code at 0x08, data at 0x10. Base and limit are ignored in 64-bit mode. The
/// accessed bits are set beforehand, so the CPU never has to write to the table.
pub const gdt = [3]u64{ 0, 0x00af9b000000ffff, 0x00cf93000000ffff };

comptime {
    if (boot.code_selector != 1 * 8 or boot.data_selector != 2 * 8) @compileError("GDT order");
}

/// Operand of LGDT.
pub const TablePointer = extern struct {
    limit: u16,
    base: u64 align(2),
};

/// enter.S. An ELF kernel reads its first argument from RDI, but `.c` means the Microsoft
/// convention on this target (first argument in RCX), so the convention is spelled out.
/// Everything but `cr3` and `entry` is an address in the direct map.
pub extern fn enter_kernel(
    cr3: u64,
    stack_top: u64,
    gdt_pointer: u64,
    entry: u64,
    boot_info: u64,
) callconv(.{ .x86_64_sysv = .{} }) noreturn;

extern const enter_kernel_end: u8;

/// The code that is running while CR3 changes. It must be mapped at the same address
/// before and after.
pub fn switchCode() struct { base: u64, length: u64 } {
    const start = @intFromPtr(&enter_kernel);
    const base = start - start % boot.page_size;
    const end = @intFromPtr(&enter_kernel_end);
    return .{ .base = base, .length = (end - base + boot.page_size - 1) / boot.page_size * boot.page_size };
}
