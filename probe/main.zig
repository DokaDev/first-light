// SPDX-License-Identifier: GPL-2.0-or-later
//! A kernel that does nothing but look at what it was handed: it reports the state on the
//! serial port, draws the first screen, and stops.
const std = @import("std");
const boot = @import("boot_info");
const build_options = @import("build_options");
const checks = @import("checks.zig");
const cpu = @import("cpu.zig");
const fail = @import("fail.zig");
const first_screen = @import("first_screen.zig");
const serial = @import("serial.zig");
const Regions = @import("regions.zig").Regions;
const Screen = @import("screen.zig").Screen;
const Walker = @import("page_walk.zig").Walker;

comptime {
    _ = @import("exceptions.zig"); // called from entry.S only
}

pub const panic = std.debug.FullPanic(struct {
    fn panic(message: []const u8, return_address: ?usize) noreturn {
        fail.stop("{s} at={x}", .{ message, return_address orelse @returnAddress() });
    }
}.panic);

extern const entry_state: cpu.EntryState;

// Symbols of linker.ld. Only their addresses mean something.
extern const image_start: u8;
extern const rodata_start: u8;
extern const data_start: u8;
extern const bss_end: u8;

/// entry.S comes here with the CPU state saved, interrupts off and the probe's own stack.
export fn probe_main() callconv(.c) noreturn {
    serial.init();
    // The firmware may have left the cursor in the middle of a line.
    serial.print("\nKERNEL_START v1 nonce={s}\n", .{build_options.nonce});

    const handoff = accept();
    const usable = handoff.regions.total(boot.Kind.usable);
    serial.print("MEMMAP entries={d} usable_kib={d}\n", .{ handoff.regions.count(), usable / 1024 });

    var failed: [checks.all.len][]const u8 = undefined;
    var failures: usize = 0;
    for (checks.all) |check| {
        var detail: checks.Detail = .{};
        if (check.run(&handoff, &detail)) |_| {
            serial.print("CHECK {s} ok\n", .{check.name});
        } else |_| {
            serial.print("CHECK {s} FAIL {s}\n", .{ check.name, detail.text() });
            failed[failures] = check.name;
            failures += 1;
        }
    }

    draw(handoff, .{
        .width = handoff.info.fb_width,
        .height = handoff.info.fb_height,
        .bpp = handoff.info.fb_bpp,
        .usable_bytes = usable,
        .regions = handoff.regions.count(),
        .kernel = handoff.info.kernel_virt_base,
        .checks = checks.all.len,
        .failed = failed[0..failures],
    });

    waitForQuit();
    cpu.exit(if (failures == 0) .success else .failure);
}

var boot_info: boot.BootInfo = undefined;

/// Reads as much of the handoff as the checks need. Stops where docs/boot-info.md says
/// that a kernel must, and where going on would mean following a wild pointer.
fn accept() checks.Handoff {
    // A copy, because the original may be misaligned, which is for a check to report.
    const original: *align(1) const boot.BootInfo = @ptrFromInt(entry_state.rdi);
    boot_info = original.*;
    const info = &boot_info;
    if (info.magic != boot.magic) fail.stop("boot info at {x}: magic is {x}", .{ entry_state.rdi, info.magic });
    if (info.major != boot.major) fail.stop("boot info: major is {d}", .{info.major});
    if (info.total_size < @sizeOf(boot.BootInfo)) fail.stop("boot info: total_size is {d}", .{info.total_size});

    const walker: Walker = .{
        .cr3 = entry_state.cr3,
        .window = info.hhdm_offset,
        .address_bits = cpu.physicalAddressBits(),
        .gib_pages = cpu.hasGibPages(),
    };
    const stride = info.memmap_stride;
    if (stride < @sizeOf(boot.MemoryRegion) or stride % 8 != 0) fail.stop("memory map: stride is {d}", .{stride});
    const size = std.math.mul(u64, info.memmap_count, stride) catch
        fail.stop("memory map: {d} entries of {d} bytes", .{ info.memmap_count, stride });
    const address = info.hhdm_offset +% info.memmap_addr;
    if (!walker.isMapped(address, size)) fail.stop("memory map: {x} is not mapped", .{address});

    return .{
        .state = &entry_state,
        .info = info,
        .regions = .{ .bytes = @as([*]const u8, @ptrFromInt(address))[0..size], .stride = stride },
        .walker = walker,
        .gdt = cpu.globalDescriptorTable(),
        .image = .{
            .code = @intFromPtr(&image_start),
            .constant = @intFromPtr(&rodata_start),
            .variable = @intFromPtr(&data_start),
            .end = @intFromPtr(&bss_end),
        },
    };
}

fn draw(handoff: checks.Handoff, facts: first_screen.Facts) void {
    const screen = usableScreen(handoff) orelse {
        serial.print("SCREEN_NONE\n", .{});
        return;
    };
    screen.fill(first_screen.background);
    var storage: first_screen.Storage = undefined;
    for (first_screen.compose(facts, &storage)) |text| {
        if (!screen.fits(text)) continue;
        screen.draw(text, first_screen.background);
        serial.print("TEXT {d} {d} {d} {X:0>6} {s}\n", .{ text.x, text.y, text.scale, text.colour, text.string });
    }
    serial.print("SCREEN_READY w={d} h={d} background={X:0>6}\n", .{
        screen.width, screen.height, first_screen.background,
    });
}

/// Null also if drawing would fault, or hit the probe itself or its page tables. The checks
/// have reported that by now.
fn usableScreen(handoff: checks.Handoff) ?Screen {
    const info = handoff.info;
    const address = info.hhdm_offset +% info.fb_addr;
    const vital = [_]u32{ boot.Kind.kernel, boot.Kind.bootloader_reclaimable };
    if (!handoff.walker.isWritable(address, info.fb_size) or
        handoff.regions.overlapping(info.fb_addr, info.fb_size, &vital) != null) return null;
    return Screen.init(info, address);
}

/// Without a serial port nobody can ask, and the screen simply stays.
fn waitForQuit() void {
    if (!serial.isPresent()) cpu.halt();
    while (serial.receive() != 'Q') cpu.pause();
}
