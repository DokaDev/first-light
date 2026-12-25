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
    MemoryRegionsOverlap,
    TooManyMemoryRegions,
    KernelNotInLoaderMemory,
};

/// The descriptors and the kernel have two ends each, and every region lies between two
/// neighbouring ends.
pub fn maxRegions(descriptors: usize) usize {
    return 2 * descriptors + 1;
}

/// Goes from one end of a descriptor to the next, because nothing changes in between. That
/// also gives sorted regions without overlaps. Quadratic, but a map has about a hundred
/// descriptors.
pub fn convert(raw: []const u8, stride: usize, kernel: Range, regions: []Region) Error![]Region {
    if (stride < descriptor_size) return error.BadDescriptorSize;
    if (raw.len % stride != 0) return error.MemoryMapNotWholeDescriptors;

    var count: usize = 0;
    var base: u64 = 0;
    while (base != no_more) {
        const found = try piece(raw, stride, base);
        var kind = found.kind;
        var end = found.end;
        if (base < kernel.base) {
            end = @min(end, kernel.base);
        } else if (base - kernel.base < kernel.length) {
            end = @min(end, kernel.base + kernel.length);
            if (kind != Kind.bootloader_reclaimable) return error.KernelNotInLoaderMemory;
            kind = Kind.kernel;
        }
        defer base = end;

        const region: Region = .{ .base = base, .length = end - base, .kind = kind orelse continue };
        if (count > 0) {
            const last = &regions[count - 1];
            if (last.base + last.length == base and last.kind == region.kind) {
                last.length += region.length;
                continue;
            }
        }
        if (count == regions.len) return error.TooManyMemoryRegions;
        regions[count] = region;
        count += 1;
    }
    return regions[0..count];
}

const no_more = std.math.maxInt(u64);

/// What the firmware says about `address`: null if nothing. The answer holds up to `end`.
fn piece(raw: []const u8, stride: usize, address: u64) Error!struct { kind: ?u32, end: u64 } {
    var kind: ?u32 = null;
    var end: u64 = no_more;
    var offset: usize = 0;
    while (offset < raw.len) : (offset += stride) {
        const descriptor = raw[offset..][0..descriptor_size];
        const base = std.mem.readInt(u64, descriptor[8..16], .little);
        const pages = std.mem.readInt(u64, descriptor[24..32], .little);
        // No memory ends beyond 64 bits. Without the entry its pages count as Reserved.
        const length = std.math.mul(u64, pages, boot.page_size) catch continue;
        const entry_end = std.math.add(u64, base, length) catch continue;
        if (base % boot.page_size != 0) return error.MemoryRegionNotPageAligned;

        if (address < base) {
            if (length > 0) end = @min(end, base);
            continue;
        }
        if (address >= entry_end) continue;
        end = @min(end, entry_end);
        const other = kindOf(std.mem.readInt(u32, descriptor[0..4], .little));
        kind = if (kind) |known| try stricter(known, other) else other;
    }
    return .{ .kind = kind, .end = end };
}

/// For a page that two entries claim. Our own stack and page tables lie in loader memory, so
/// nobody else may claim that.
fn stricter(a: u32, b: u32) Error!u32 {
    if (a == b) return a;
    const weakest_first = [_]u32{
        Kind.usable,
        Kind.acpi_reclaimable,
        Kind.acpi_nvs,
        Kind.efi_runtime,
        Kind.unusable,
        Kind.reserved,
    };
    const rank_a = std.mem.findScalar(u32, &weakest_first, a) orelse return error.MemoryRegionsOverlap;
    const rank_b = std.mem.findScalar(u32, &weakest_first, b) orelse return error.MemoryRegionsOverlap;
    return if (rank_a > rank_b) a else b;
}

/// UEFI types that are not listed stay Reserved: MMIO, persistent and unaccepted memory,
/// and everything a newer specification or an OEM may add.
fn kindOf(uefi_type: u32) u32 {
    return switch (uefi_type) {
        1, 2 => Kind.bootloader_reclaimable, // loader code and data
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
}

test "entries that end beyond 64 bits are dropped" {
    var storage: [9]Region = undefined;
    const raw = rawMap(48, &.{
        .{ 7, 0x1000, std.math.maxInt(u64) }, // the number of bytes does not fit
        .{ 7, 0xfffffffffffff000, 1 }, // ends at 2^64
        .{ 0, 0x8000000000000000, 1 << 51 },
        .{ 10, 0x3000, 2 },
    });
    try expectRegions(&.{.{ 0x3000, 0x2000, Kind.acpi_nvs }}, try convert(&raw, 48, no_kernel, &storage));
    // The last page that can be described.
    const highest = rawMap(48, &.{.{ 7, 0xffffffffffffe000, 1 }});
    try expectRegions(
        &.{.{ 0xffffffffffffe000, 0x1000, Kind.usable }},
        try convert(&highest, 48, no_kernel, &storage),
    );
    // Loader memory is no exception, and then the kernel lies nowhere.
    const loader = rawMap(48, &.{.{ 2, 0x10000, std.math.maxInt(u64) }});
    try testing.expectError(error.KernelNotInLoaderMemory, convert(&loader, 48, .{
        .base = 0x10000,
        .length = 0x1000,
    }, &storage));
}

test "a page with several entries gets the strictest kind" {
    var storage: [9]Region = undefined;
    // Weakest first. The order of the entries must not matter.
    const order = [_][2]u32{
        .{ 7, Kind.usable },      .{ 9, Kind.acpi_reclaimable }, .{ 10, Kind.acpi_nvs },
        .{ 5, Kind.efi_runtime }, .{ 8, Kind.unusable },         .{ 0, Kind.reserved },
    };
    inline for (order, 0..) |weak, i| {
        inline for (order[i..]) |strict| {
            inline for (.{ .{ weak, strict }, .{ strict, weak } }) |pair| {
                const same = rawMap(48, &.{ .{ pair[0][0], 0x5000, 2 }, .{ pair[1][0], 0x5000, 2 } });
                try expectRegions(&.{.{ 0x5000, 0x2000, strict[1] }}, try convert(&same, 48, no_kernel, &storage));
            }
        }
    }

    // Both ends of the usable entry are claimed by others.
    const ends = rawMap(48, &.{ .{ 7, 0x3000, 5 }, .{ 10, 0x1000, 3 }, .{ 6, 0x7000, 4 } });
    try expectRegions(&.{
        .{ 0x1000, 0x3000, Kind.acpi_nvs },
        .{ 0x4000, 0x3000, Kind.usable },
        .{ 0x7000, 0x4000, Kind.efi_runtime },
    }, try convert(&ends, 48, no_kernel, &storage));

    // A strict entry inside a weak one splits it, a weak one inside a strict one vanishes.
    const inside = rawMap(48, &.{ .{ 7, 0x1000, 8 }, .{ 0, 0x3000, 2 }, .{ 8, 0x10000, 8 }, .{ 9, 0x12000, 1 } });
    try expectRegions(&.{
        .{ 0x1000, 0x2000, Kind.usable },
        .{ 0x3000, 0x2000, Kind.reserved },
        .{ 0x5000, 0x4000, Kind.usable },
        .{ 0x10000, 0x8000, Kind.unusable },
    }, try convert(&inside, 48, no_kernel, &storage));

    // Three entries on the page at 0x3000.
    const three = rawMap(48, &.{ .{ 9, 0x2000, 2 }, .{ 7, 0x1000, 5 }, .{ 10, 0x3000, 2 } });
    try expectRegions(&.{
        .{ 0x1000, 0x1000, Kind.usable },
        .{ 0x2000, 0x1000, Kind.acpi_reclaimable },
        .{ 0x3000, 0x2000, Kind.acpi_nvs },
        .{ 0x5000, 0x1000, Kind.usable },
    }, try convert(&three, 48, no_kernel, &storage));
}

test "nobody else may claim loader memory" {
    var storage: [7]Region = undefined;
    inline for (.{ 0, 3, 4, 5, 7, 8, 9, 10, 11 }) |other| {
        inline for (.{ .{ 2, other }, .{ other, 2 } }) |types| {
            const raw = rawMap(48, &.{ .{ types[0], 0x1000, 2 }, .{ types[1], 0x2000, 2 } });
            try testing.expectError(error.MemoryRegionsOverlap, convert(&raw, 48, no_kernel, &storage));
        }
    }
    // Loader code and data are the same kind, even with the kernel in the shared page.
    const raw = rawMap(48, &.{ .{ 1, 0x1000, 2 }, .{ 2, 0x2000, 2 } });
    try expectRegions(&.{
        .{ 0x1000, 0x1000, Kind.bootloader_reclaimable },
        .{ 0x2000, 0x1000, Kind.kernel },
        .{ 0x3000, 0x1000, Kind.bootloader_reclaimable },
    }, try convert(&raw, 48, .{ .base = 0x2000, .length = 0x1000 }, &storage));
}

test "no map needs more regions than promised" {
    // The kernel alone splits one entry into three, and every strict entry inside a weak
    // one adds two.
    const one = rawMap(48, &.{.{ 2, 0x10000, 4 }});
    const kernel: Range = .{ .base = 0x11000, .length = 0x1000 };
    var storage: [maxRegions(4)]Region = undefined;
    try testing.expectEqual(maxRegions(1), (try convert(&one, 48, kernel, storage[0..maxRegions(1)])).len);
    const nested = rawMap(48, &.{
        .{ 7, 0x1000, 9 },  .{ 0, 0x2000, 1 },
        .{ 10, 0x4000, 1 }, .{ 2, 0x10000, 4 },
    });
    try testing.expectEqual(maxRegions(4) - 1, (try convert(&nested, 48, kernel, &storage)).len);
}
