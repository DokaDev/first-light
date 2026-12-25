// SPDX-License-Identifier: GPL-2.0-or-later
//! Turns the raw UEFI memory map into the MemoryRegion array of docs/boot-info.md.
const std = @import("std");
const boot = @import("boot_info");
const Kind = boot.Kind;
const Region = boot.MemoryRegion;

/// Bytes of a descriptor this loader reads. Firmware may use a larger stride.
pub const descriptor_size = 40;

pub const Range = struct { base: u64, length: u64 };

pub const Error = error{
    BadDescriptorSize,
    MemoryMapNotWholeDescriptors,
    MemoryRegionNotPageAligned,
    MemoryRegionWraps,
    MemoryRegionsOverlap,
    TooManyMemoryRegions,
    KernelNotInLoaderMemory,
};

/// `regions` must have room for every descriptor and two more, because the kernel splits
/// the region it lies in. Merging happens afterwards.
pub fn convert(raw: []const u8, stride: usize, kernel: Range, regions: []Region) Error![]Region {
    if (stride < descriptor_size) return error.BadDescriptorSize;
    if (raw.len % stride != 0) return error.MemoryMapNotWholeDescriptors;

    var list: List = .{ .storage = regions };
    var kernel_bytes: u64 = 0;
    const kernel_end = kernel.base + kernel.length;
    var offset: usize = 0;
    while (offset < raw.len) : (offset += stride) {
        const descriptor = raw[offset..][0..descriptor_size];
        const kind = std.mem.readInt(u32, descriptor[0..4], .little);
        const base = std.mem.readInt(u64, descriptor[8..16], .little);
        const pages = std.mem.readInt(u64, descriptor[24..32], .little);
        if (base % boot.page_size != 0) return error.MemoryRegionNotPageAligned;
        const length = std.math.mul(u64, pages, boot.page_size) catch return error.MemoryRegionWraps;
        const end = std.math.add(u64, base, length) catch return error.MemoryRegionWraps;

        if (!isLoaderMemory(kind)) {
            try list.append(base, end, kindOf(kind));
            continue;
        }
        const inside_start = std.math.clamp(kernel.base, base, end);
        const inside_end = std.math.clamp(kernel_end, base, end);
        try list.append(base, inside_start, Kind.bootloader_reclaimable);
        try list.append(inside_start, inside_end, Kind.kernel);
        try list.append(inside_end, end, Kind.bootloader_reclaimable);
        kernel_bytes += inside_end - inside_start;
    }
    if (kernel_bytes != kernel.length) return error.KernelNotInLoaderMemory;

    const found = regions[0..list.count];
    std.mem.sortUnstable(Region, found, {}, lowerBase);
    return mergeSorted(found);
}

const List = struct {
    storage: []Region,
    count: usize = 0,

    fn append(self: *List, base: u64, end: u64, kind: u32) Error!void {
        if (base == end) return;
        if (self.count == self.storage.len) return error.TooManyMemoryRegions;
        self.storage[self.count] = .{ .base = base, .length = end - base, .kind = kind };
        self.count += 1;
    }
};

fn mergeSorted(regions: []Region) Error![]Region {
    var count: usize = 0;
    for (regions) |region| {
        if (count > 0) {
            const last = &regions[count - 1];
            const last_end = last.base + last.length;
            if (region.base < last_end) return error.MemoryRegionsOverlap;
            if (region.base == last_end and region.kind == last.kind) {
                last.length += region.length;
                continue;
            }
        }
        regions[count] = region;
        count += 1;
    }
    return regions[0..count];
}

fn lowerBase(_: void, a: Region, b: Region) bool {
    return a.base < b.base;
}

fn isLoaderMemory(uefi_type: u32) bool {
    return uefi_type == 1 or uefi_type == 2;
}

/// UEFI types that are not listed stay Reserved: MMIO, persistent and unaccepted memory,
/// and everything a newer specification or an OEM may add.
fn kindOf(uefi_type: u32) u32 {
    return switch (uefi_type) {
        3, 4, 7 => Kind.usable, // boot services code and data, conventional memory
        5, 6 => Kind.efi_runtime,
        8 => Kind.unusable,
        9 => Kind.acpi_reclaimable,
        10 => Kind.acpi_nvs,
        else => Kind.reserved,
    };
}

const testing = std.testing;
const no_kernel: Range = .{ .base = 0, .length = 0 };

const TestDescriptor = struct { u32, u64, u64 };

/// Descriptors at any stride, with junk wherever a reader must not look.
fn rawMap(comptime stride: usize, comptime descriptors: []const TestDescriptor) [stride * descriptors.len]u8 {
    var raw: [stride * descriptors.len]u8 = @splat(0xee);
    for (descriptors, 0..) |descriptor, i| {
        const at = raw[i * stride ..];
        std.mem.writeInt(u32, at[0..4], descriptor[0], .little);
        std.mem.writeInt(u64, at[8..16], descriptor[1], .little);
        std.mem.writeInt(u64, at[24..32], descriptor[2], .little);
    }
    return raw;
}

fn expectRegions(expected: []const struct { u64, u64, u32 }, actual: []const Region) !void {
    try testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |want, got| {
        try testing.expectEqual(Region{ .base = want[0], .length = want[1], .kind = want[2] }, got);
    }
}

test "sorted, merged and carved at every stride" {
    // 41 and 47 are not even aligned: the bytes must be read without assuming alignment.
    inline for (.{ 40, 41, 47, 48, 56, 4096 }) |stride| {
        const raw = rawMap(stride, &.{
            .{ 7, 0x100000, 0x100 }, // touches the loader data that follows it
            .{ 2, 0x200000, 0x10 },
            .{ 1, 0x210000, 0x10 }, // merges with the loader data before it
            .{ 3, 0x1000, 0x9f }, // out of order
            .{ 4, 0xf0000, 0x10 }, // merges with the conventional memory at 1 MiB
            .{ 7, 0, 1 }, // merges with 0x1000
            .{ 7, 0x900000, 0 }, // empty
        });
        var storage: [9]Region = undefined;
        const kernel: Range = .{ .base = 0x203000, .length = 0x4000 };
        try expectRegions(&.{
            .{ 0, 0xa0000, Kind.usable },
            .{ 0xf0000, 0x110000, Kind.usable },
            .{ 0x200000, 0x3000, Kind.bootloader_reclaimable },
            .{ 0x203000, 0x4000, Kind.kernel },
            .{ 0x207000, 0x19000, Kind.bootloader_reclaimable },
        }, try convert(&raw, stride, kernel, &storage));
    }
}

test "every UEFI type" {
    const types = [_]struct { u32, u32 }{
        .{ 0, Kind.reserved },               .{ 1, Kind.bootloader_reclaimable },
        .{ 2, Kind.bootloader_reclaimable }, .{ 3, Kind.usable },
        .{ 4, Kind.usable },                 .{ 5, Kind.efi_runtime },
        .{ 6, Kind.efi_runtime },            .{ 7, Kind.usable },
        .{ 8, Kind.unusable },               .{ 9, Kind.acpi_reclaimable },
        .{ 10, Kind.acpi_nvs },              .{ 11, Kind.reserved },
        .{ 12, Kind.reserved },              .{ 13, Kind.reserved },
        .{ 14, Kind.reserved },              .{ 15, Kind.reserved },
        .{ 16, Kind.reserved },              .{ 0x70000000, Kind.reserved },
        .{ 0x80000000, Kind.reserved },      .{ 0xffffffff, Kind.reserved },
    };
    inline for (types) |pair| {
        const raw = rawMap(48, &.{.{ pair[0], 0x5000, 3 }});
        var storage: [3]Region = undefined;
        try expectRegions(&.{.{ 0x5000, 0x3000, pair[1] }}, try convert(&raw, 48, no_kernel, &storage));
    }
}

test "kernel at the edges, across descriptors, and outside loader memory" {
    const raw = rawMap(48, &.{ .{ 2, 0x10000, 4 }, .{ 2, 0x14000, 4 }, .{ 7, 0x18000, 8 } });
    var storage: [5]Region = undefined;
    try expectRegions(&.{
        .{ 0x10000, 0x8000, Kind.kernel }, .{ 0x18000, 0x8000, Kind.usable },
    }, try convert(&raw, 48, .{ .base = 0x10000, .length = 0x8000 }, &storage));
    try expectRegions(&.{
        .{ 0x10000, 0x3000, Kind.bootloader_reclaimable },
        .{ 0x13000, 0x2000, Kind.kernel },
        .{ 0x15000, 0x3000, Kind.bootloader_reclaimable },
        .{ 0x18000, 0x8000, Kind.usable },
    }, try convert(&raw, 48, .{ .base = 0x13000, .length = 0x2000 }, &storage));
    for ([_]u64{ 0x17000, 0x18000, 0x40000, 0xf000 }) |base| {
        const kernel: Range = .{ .base = base, .length = 0x2000 };
        try testing.expectError(error.KernelNotInLoaderMemory, convert(&raw, 48, kernel, &storage));
    }
}

test "a full output array is an error" {
    const raw = rawMap(48, &.{ .{ 2, 0x10000, 4 }, .{ 7, 0x20000, 4 } });
    const kernel: Range = .{ .base = 0x11000, .length = 0x1000 };
    var storage: [4]Region = undefined;
    for (0..4) |room|
        try testing.expectError(error.TooManyMemoryRegions, convert(&raw, 48, kernel, storage[0..room]));
    try testing.expectEqual(4, (try convert(&raw, 48, kernel, &storage)).len);
}

test "maps that cannot be trusted" {
    var storage: [8]Region = undefined;
    const whole = rawMap(48, &.{.{ 7, 0x1000, 1 }});
    try testing.expectError(error.BadDescriptorSize, convert(&whole, 0, no_kernel, &storage));
    try testing.expectError(error.BadDescriptorSize, convert(&whole, 39, no_kernel, &storage));
    try testing.expectError(error.MemoryMapNotWholeDescriptors, convert(whole[0..47], 48, no_kernel, &storage));

    const unaligned = rawMap(48, &.{.{ 7, 0x1008, 1 }});
    try testing.expectError(error.MemoryRegionNotPageAligned, convert(&unaligned, 48, no_kernel, &storage));
    const too_many_pages = rawMap(48, &.{.{ 7, 0x1000, std.math.maxInt(u64) }});
    try testing.expectError(error.MemoryRegionWraps, convert(&too_many_pages, 48, no_kernel, &storage));
    const past_the_end = rawMap(48, &.{.{ 7, 0xfffffffffffff000, 2 }});
    try testing.expectError(error.MemoryRegionWraps, convert(&past_the_end, 48, no_kernel, &storage));
    // Both orders, and the same kind: merging must not paper over an overlap.
    inline for (.{ .{ 0x1000, 0x2000 }, .{ 0x2000, 0x1000 } }) |bases| {
        const overlap = rawMap(48, &.{ .{ 7, bases[0], 2 }, .{ 7, bases[1], 2 } });
        try testing.expectError(error.MemoryRegionsOverlap, convert(&overlap, 48, no_kernel, &storage));
    }
}
