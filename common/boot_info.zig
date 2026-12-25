// SPDX-License-Identifier: GPL-2.0-or-later
//! The structures of docs/boot-info.md. Definitions only: the loader and the probe
//! share this file and nothing else, so neither can hide a mistake of the other.
const std = @import("std");

pub const magic: u64 = 0xeea6e7b41e726fd4;
pub const major: u16 = 0;
pub const minor: u16 = 1;

/// The only defined bit of `BootInfo.flags`.
pub const flag_framebuffer: u64 = 1 << 0;

pub const code_selector: u16 = 0x08;
pub const data_selector: u16 = 0x10;

pub const page_size = 4096;
pub const min_stack_size = 64 * 1024;
pub const hhdm_alignment = 1 << 30;
pub const min_kernel_address: u64 = 0xffffffff80000000;

pub const BootInfo = extern struct {
    magic: u64,
    major: u16,
    minor: u16,
    total_size: u32,
    flags: u64,
    hhdm_offset: u64,
    memmap_addr: u64,
    memmap_count: u64,
    memmap_stride: u64,
    fb_addr: u64,
    fb_size: u64,
    fb_width: u32,
    fb_height: u32,
    fb_pitch: u32,
    fb_bpp: u16,
    reserved0: u16,
    fb_red_mask: u32,
    fb_green_mask: u32,
    fb_blue_mask: u32,
    reserved1: u32,
    rsdp_addr: u64,
    kernel_phys_base: u64,
    kernel_virt_base: u64,
    kernel_size: u64,
    efi_system_table: u64,
    efi_memmap_addr: u64,
    efi_memmap_size: u64,
    efi_desc_size: u32,
    efi_desc_version: u32,
};

/// Values of `MemoryRegion.kind`. Integers, not an enum: a reader must survive values
/// it does not know.
pub const Kind = struct {
    pub const reserved: u32 = 0;
    pub const usable: u32 = 1;
    pub const bootloader_reclaimable: u32 = 2;
    pub const kernel: u32 = 3;
    pub const acpi_reclaimable: u32 = 4;
    pub const acpi_nvs: u32 = 5;
    pub const efi_runtime: u32 = 6;
    pub const unusable: u32 = 7;
};

pub const MemoryRegion = extern struct {
    base: u64,
    length: u64,
    kind: u32,
    reserved: u32 = 0,
};

const Field = struct { []const u8, usize, usize };

/// Offset and size of every field, copied from the tables of docs/boot-info.md.
const boot_info_table = [_]Field{
    .{ "magic", 0, 8 },              .{ "major", 8, 2 },
    .{ "minor", 10, 2 },             .{ "total_size", 12, 4 },
    .{ "flags", 16, 8 },             .{ "hhdm_offset", 24, 8 },
    .{ "memmap_addr", 32, 8 },       .{ "memmap_count", 40, 8 },
    .{ "memmap_stride", 48, 8 },     .{ "fb_addr", 56, 8 },
    .{ "fb_size", 64, 8 },           .{ "fb_width", 72, 4 },
    .{ "fb_height", 76, 4 },         .{ "fb_pitch", 80, 4 },
    .{ "fb_bpp", 84, 2 },            .{ "reserved0", 86, 2 },
    .{ "fb_red_mask", 88, 4 },       .{ "fb_green_mask", 92, 4 },
    .{ "fb_blue_mask", 96, 4 },      .{ "reserved1", 100, 4 },
    .{ "rsdp_addr", 104, 8 },        .{ "kernel_phys_base", 112, 8 },
    .{ "kernel_virt_base", 120, 8 }, .{ "kernel_size", 128, 8 },
    .{ "efi_system_table", 136, 8 }, .{ "efi_memmap_addr", 144, 8 },
    .{ "efi_memmap_size", 152, 8 },  .{ "efi_desc_size", 160, 4 },
    .{ "efi_desc_version", 164, 4 },
};
const region_table = [_]Field{
    .{ "base", 0, 8 }, .{ "length", 8, 8 }, .{ "kind", 16, 4 }, .{ "reserved", 20, 4 },
};

fn checkLayout(comptime T: type, comptime size: usize, comptime table: []const Field) void {
    if (@sizeOf(T) != size or @alignOf(T) != 8) @compileError("wrong size or alignment: " ++ @typeName(T));
    if (@typeInfo(T).@"struct".field_names.len != table.len) @compileError("wrong field count: " ++ @typeName(T));
    for (table) |field| {
        const name, const offset, const bytes = field;
        if (@offsetOf(T, name) != offset or @sizeOf(@FieldType(T, name)) != bytes)
            @compileError("wrong place or size: " ++ @typeName(T) ++ "." ++ name);
    }
}

comptime {
    checkLayout(BootInfo, 168, &boot_info_table);
    checkLayout(MemoryRegion, 24, &region_table);
}

// The layout check above cannot see two fields of equal size being swapped in both the
// struct and the table; decoding the golden bytes can.

const Expected = std.json.Value;

fn expectFields(comptime T: type, value: *const T, expected: Expected) !void {
    try std.testing.expectEqual(@typeInfo(T).@"struct".field_names.len, expected.object.count());
    inline for (@typeInfo(T).@"struct".field_names) |name| {
        const field = expected.object.get(name) orelse return error.FieldNotInVectors;
        const want = try std.fmt.parseInt(u64, field.object.get("value").?.string, 0);
        try std.testing.expectEqual(want, @field(value, name));
        try std.testing.expectEqual(@as(i64, @offsetOf(T, name)), field.object.get("offset").?.integer);
        try std.testing.expectEqual(@as(i64, @sizeOf(@FieldType(T, name))), field.object.get("size").?.integer);
    }
}

test "golden vectors decode to the expected fields" {
    const parsed = try std.json.parseFromSlice(Expected, std.testing.allocator, @embedFile("expected.json"), .{});
    defer parsed.deinit();
    const root = parsed.value.object;

    const info_bytes: [@sizeOf(BootInfo)]u8 align(8) = @embedFile("boot_info.bin").*;
    const info: *const BootInfo = @ptrCast(&info_bytes);
    try expectFields(BootInfo, info, root.get("boot_info").?);
    try std.testing.expectEqual(magic, info.magic);
    try std.testing.expectEqual(major, info.major);
    try std.testing.expectEqual(minor, info.minor);

    const regions = root.get("memory_regions").?.object;
    const stride: usize = @intCast(regions.get("stride").?.integer);
    const entries = regions.get("entries").?.array.items;
    const region_bytes: [@embedFile("memory_regions.bin").len]u8 align(8) = @embedFile("memory_regions.bin").*;
    try std.testing.expectEqual(region_bytes.len, stride * entries.len);
    for (entries, 0..) |entry, i| {
        const region: *const MemoryRegion = @ptrCast(@alignCast(region_bytes[i * stride ..]));
        try expectFields(MemoryRegion, region, entry);
    }
}
