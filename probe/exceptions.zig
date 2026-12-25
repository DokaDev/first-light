// SPDX-License-Identifier: GPL-2.0-or-later
//! Without these handlers an exception finds no IDT and resets the machine without a word.
const cpu = @import("cpu.zig");
const fail = @import("fail.zig");

const Gate = extern struct {
    offset_low: u16,
    selector: u16,
    stack_table: u8 = 0,
    /// Present, ring 0, 64-bit interrupt gate.
    kind: u8 = 0x8e,
    offset_middle: u16,
    offset_high: u32,
    reserved: u32 = 0,
};

extern var exception_gates: [32]Gate;
extern const exception_stubs: [32][16]u8;

comptime {
    if (@sizeOf(Gate) != 16) @compileError("IDT gate layout");
}

/// Called by entry.S on a small stack, before .bss may be written to.
export fn install_exception_handlers() callconv(.c) void {
    // Whatever CS is: the check of the segments comes later and must be able to report it.
    const selector = asm volatile ("mov %%cs, %[selector]"
        : [selector] "=r" (-> u16),
    );
    for (&exception_gates, &exception_stubs) |*gate, *stub| {
        const address = @intFromPtr(stub);
        gate.* = .{
            .offset_low = @truncate(address),
            .selector = selector,
            .offset_middle = @truncate(address >> 16),
            .offset_high = @truncate(address >> 32),
        };
    }
    const pointer: cpu.TablePointer = .{
        .limit = @sizeOf(@TypeOf(exception_gates)) - 1,
        .base = @intFromPtr(&exception_gates),
    };
    asm volatile ("lidt (%[pointer])"
        :
        : [pointer] "r" (&pointer),
        : .{ .memory = true });
}

export fn exception_panic(vector: u64, error_code: u64, rip: u64, cr2: u64) callconv(.c) noreturn {
    fail.stop("exception {d} error={x} rip={x} cr2={x}", .{ vector, error_code, rip, cr2 });
}
