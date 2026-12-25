// SPDX-License-Identifier: GPL-2.0-or-later
//! Random kernel files, memory maps and video modes. The seeds are fixed, so a failure
//! repeats. The checks of the results are written without help from the code under test.
const std = @import("std");
const boot = @import("boot_info");
const elf = @import("elf.zig");
const fb = @import("framebuffer.zig");
const memory_map = @import("memory_map.zig");
const paging = @import("paging.zig");
const testing = std.testing;
const Random = std.Random;

/// Values around which size and address arithmetic goes wrong.
const edges = [_]u64{
    0,                1,           8,                    56,                    64,
    0xfff,            0x1000,      0x200000,             256 << 20,             0x7fffffff,
    0x80000000,       0xffffffff,  1 << 32,              1 << 47,               1 << 52,
    1 << 63,          kernel_base, kernel_base - 0x1000, 0 -% @as(u64, 0x1000), 0 -% @as(u64, 0x10),
    0 -% @as(u64, 1),
};
const kernel_base = boot.min_kernel_address;

fn number(random: Random) u64 {
    const edge = edges[random.uintLessThan(usize, edges.len)];
    return switch (random.uintLessThan(u8, 4)) {
        0 => edge,
        1 => edge +% random.uintLessThan(u64, 9) -% 4,
        2 => random.int(u64),
        else => kernel_base + random.uintLessThan(u64, 64) * 0x1000,
    };
}

test "no kernel file makes the loader leave its memory" {
    const header_size = 64;
    const program_header_size = 56;
    var good: [0x3000]u8 = @splat(0x5a);
    @memset(good[0 .. header_size + 2 * program_header_size], 0);
    @memcpy(good[0..7], "\x7fELF\x02\x01\x01");
    for ([_]struct { usize, u64 }{ .{ 24, kernel_base }, .{ 32, header_size } }) |field|
        std.mem.writeInt(u64, good[field[0]..][0..8], field[1], .little);
    for ([_]struct { usize, u16 }{
        .{ 16, 2 }, .{ 18, 62 }, .{ 20, 1 }, .{ 52, header_size }, .{ 54, program_header_size }, .{ 56, 2 },
    }) |field| std.mem.writeInt(u16, good[field[0]..][0..2], field[1], .little);
    // Code of one page, then data that is larger in memory than in the file.
    for ([_][7]u64{
        .{ 1 | 5 << 32, 0x1000, kernel_base, 0, 0x1000, 0x1000, 0x1000 },
        .{ 1 | 6 << 32, 0x2000, kernel_base + 0x1000, 0, 0x800, 0x3000, 0x1000 },
    }, 0..) |header, i| {
        for (header, 0..) |field, j| {
            const at = header_size + i * program_header_size + j * 8;
            std.mem.writeInt(u64, good[at..][0..8], field, .little);
        }
    }
    _ = try elf.parse(&good);

    var prng: Random.DefaultPrng = .init(1);
    const random = prng.random();
    // Bytes behind the image that `load` must leave alone.
    var memory: [0x10000 + 64]u8 = undefined;
    var accepted: usize = 0;
    for (0..200_000) |_| {
        var file = good;
        for (0..1 + random.uintLessThan(usize, 3)) |_| {
            const at = random.uintLessThan(usize, (header_size + 2 * program_header_size) / 8) * 8;
            switch (random.uintLessThan(u8, 3)) {
                0 => file[at + random.uintLessThan(usize, 8)] = random.int(u8),
                1 => std.mem.writeInt(u64, file[at..][0..8], number(random), .little),
                else => std.mem.writeInt(u32, file[at + 4 ..][0..4], @truncate(number(random)), .little),
            }
        }
        const length = if (random.uintLessThan(u8, 8) == 0) random.uintLessThan(usize, file.len) else file.len;
        const image = elf.parse(file[0..length]) catch continue;
        accepted += 1;
        try testing.expect(image.base >= kernel_base and image.base % 0x1000 == 0);
        try testing.expect(image.size > 0 and image.size % 0x1000 == 0);
        var entry_is_code = false;
        for (image.segments()) |segment| {
            try testing.expect(segment.virt >= image.base);
            try testing.expect(segment.virt - image.base + segment.memory_size <= image.size);
            try testing.expect(!segment.write or !segment.execute);
            if (segment.execute and image.entry >= segment.virt and
                image.entry - segment.virt < segment.memory_size) entry_is_code = true;
        }
        try testing.expect(entry_is_code);
        if (image.size > memory.len - 64) continue;
        const size: usize = @intCast(image.size);
        @memset(&memory, 0xaa);
        image.load(file[0..length], memory[0..size]);
        try testing.expect(std.mem.allEqual(u8, memory[size..][0..64], 0xaa));
    }
    // Most random files must be bad, but a test that accepts none would test nothing.
    try testing.expect(accepted > 1000);
}

test "overlapping entries give what a page by page model gives" {
    const Kind = boot.Kind;
    const Owner = enum { nobody, loader, others, both };
    const pages = 48;
    const stride = 40;
    const most = 8;
    var prng: Random.DefaultPrng = .init(4);
    const random = prng.random();
    var accepted: usize = 0;
    var overlapping: usize = 0;
    for (0..100_000) |_| {
        var raw: [most * stride]u8 = @splat(0xee);
        var kinds: [pages]?u32 = @splat(null);
        var owners: [pages]Owner = @splat(.nobody);
        const count = random.uintAtMost(usize, most);
        const with_loader = random.boolean();
        // Few pages and long entries, so that many overlap. Loader memory is mostly kept in
        // the upper half and the rest in the lower one, or hardly any map would be accepted.
        for (0..count) |i| {
            const uefi_type = random.uintLessThan(u32, 16);
            const is_loader = uefi_type == 1 or uefi_type == 2;
            var first = random.uintLessThan(usize, pages / 2);
            if (is_loader and random.uintLessThan(u8, 8) != 0) first += pages / 2;
            const length = random.uintAtMost(usize, pages / 2 - 1);
            const dropped = (is_loader and !with_loader) or random.uintLessThan(u8, 8) == 0;
            const limit: usize = if (first < pages / 2 and !is_loader) pages / 2 else pages;
            const end = @min(first + length, limit);

            const descriptor = raw[i * stride ..][0..stride];
            std.mem.writeInt(u32, descriptor[0..4], uefi_type, .little);
            std.mem.writeInt(u64, descriptor[8..16], first * 0x1000, .little);
            std.mem.writeInt(u64, descriptor[24..32], if (dropped)
                (1 << 52) - first + random.uintLessThan(u64, 1 << 40)
            else
                end - first, .little);
            if (dropped) continue;
            for (first..end) |page| {
                const owner: Owner = if (is_loader) .loader else .others;
                if (kinds[page] != null) overlapping += 1;
                owners[page] = if (owners[page] == .nobody or owners[page] == owner) owner else .both;
                const kind = switch (uefi_type) {
                    1, 2 => Kind.bootloader_reclaimable,
                    3, 4, 7 => Kind.usable,
                    5, 6 => Kind.efi_runtime,
                    8 => Kind.unusable,
                    9 => Kind.acpi_reclaimable,
                    10 => Kind.acpi_nvs,
                    else => Kind.reserved,
                };
                // A higher number is stricter, except for 0, Reserved, which is the strictest.
                const known = kinds[page] orelse kind;
                kinds[page] = if (known == 0 or kind == 0) 0 else @max(known, kind);
            }
        }

        var kernel: memory_map.Range = .{ .base = 0, .length = 0 };
        var kernel_fits = true;
        if (random.boolean()) {
            const first = random.uintLessThan(usize, pages);
            const length = 1 + random.uintLessThan(usize, @min(pages - first, 6));
            kernel = .{ .base = first * 0x1000, .length = length * 0x1000 };
            for (first..first + length) |page| {
                if (owners[page] == .loader) kinds[page] = Kind.kernel else kernel_fits = false;
            }
        }
        const claimed_twice = std.mem.findScalar(Owner, &owners, .both) != null;

        var storage: [memory_map.maxRegions(most)]boot.MemoryRegion = undefined;
        const regions = memory_map.convert(
            raw[0 .. count * stride],
            stride,
            kernel,
            storage[0..memory_map.maxRegions(count)],
        ) catch |err| {
            try testing.expect(switch (err) {
                error.MemoryRegionsOverlap => claimed_twice,
                error.KernelNotInLoaderMemory => !kernel_fits,
                else => false,
            });
            continue;
        };
        try testing.expect(!claimed_twice and kernel_fits);
        accepted += 1;

        var next: usize = 0;
        var page: usize = 0;
        while (page < pages) {
            const first = page;
            while (page < pages and kinds[page] == kinds[first]) page += 1;
            const kind = kinds[first] orelse continue;
            try testing.expect(next < regions.len);
            try testing.expectEqual(boot.MemoryRegion{
                .base = first * 0x1000,
                .length = (page - first) * 0x1000,
                .kind = kind,
            }, regions[next]);
            next += 1;
        }
        try testing.expectEqual(next, regions.len);
    }
    try testing.expect(accepted > 10_000 and overlapping > 100_000);
}

test "every random memory map is refused or mapped exactly" {
    var prng: Random.DefaultPrng = .init(2);
    const random = prng.random();
    const pool_phys = 0x7000000;
    const pool = try testing.allocator.alloc(paging.Table, 2048);
    defer testing.allocator.free(pool);
    var mapped: usize = 0;
    for (0..4000) |_| {
        const stride = 48;
        const most = 16;
        var raw: [most * stride]u8 = @splat(0xee);
        const count = 1 + random.uintLessThan(usize, most);
        var kernel: memory_map.Range = .{ .base = 0, .length = 0 };
        var next = random.uintLessThan(u64, 0x40000) * 0x1000;
        for (0..count) |i| {
            const pages: u64 = switch (random.uintLessThan(u8, 4)) {
                0 => random.uintLessThan(u64, 4),
                1 => 512 * (1 + random.uintLessThan(u64, 3)),
                2 => 511,
                else => random.uintLessThan(u64, 0x10000),
            };
            const uefi_type = if (random.boolean()) 7 else random.uintLessThan(u32, 18);
            const base = if (random.uintLessThan(u8, 100) == 0) number(random) else next;
            if (kernel.length == 0 and (uefi_type == 1 or uefi_type == 2) and pages > 0 and base == next) {
                const skipped = random.uintLessThan(u64, pages);
                kernel = .{
                    .base = base + skipped * 0x1000,
                    .length = (1 + random.uintLessThan(u64, pages - skipped)) * 0x1000,
                };
            }
            const descriptor = raw[i * stride ..][0..stride];
            std.mem.writeInt(u32, descriptor[0..4], uefi_type, .little);
            std.mem.writeInt(u64, descriptor[8..16], base, .little);
            std.mem.writeInt(u64, descriptor[24..32], pages, .little);
            next += pages * 0x1000;
            if (random.uintLessThan(u8, 3) == 0) next += random.uintLessThan(u64, 2000) * 0x1000;
            if (random.uintLessThan(u8, 40) == 0) next += (1 + random.uintLessThan(u64, 700)) << 30;
        }

        var storage: [memory_map.maxRegions(most)]boot.MemoryRegion = undefined;
        const regions = memory_map.convert(raw[0 .. count * stride], stride, kernel, &storage) catch |err| {
            // The room for it is what the caller promises, so this one is a mistake.
            try testing.expect(err != error.TooManyMemoryRegions);
            continue;
        };
        var end: u64 = 0;
        for (regions) |region| {
            try testing.expect(region.length > 0 and region.base >= end);
            end = region.base + region.length;
        }

        const framebuffer: ?memory_map.Range = if (random.boolean()) null else .{
            .base = 1 + random.uintLessThan(u64, 8 << 30),
            .length = 1 + random.uintLessThan(u64, 40 << 20),
        };
        // The estimate must always be enough.
        const needed = paging.tablesNeeded(regions, framebuffer, 0);
        if (needed > pool.len) continue;
        const tables = pool[0..needed];
        var space: paging.AddressSpace = try .init(tables, pool_phys);
        space.mapDirect(regions, framebuffer) catch |err| {
            try testing.expectEqual(error.PhysicalAddressTooHigh, err);
            continue;
        };
        mapped += 1;
        for (0..50) |_| {
            // A page inside a region or the framebuffer, the one before or the one after it.
            const choice = random.uintAtMost(usize, regions.len);
            const range: memory_map.Range = if (choice < regions.len)
                .{ .base = regions[choice].base, .length = regions[choice].length }
            else
                framebuffer orelse continue;
            const page = switch (random.uintLessThan(u8, 3)) {
                0 => range.base + random.uintLessThan(u64, range.length),
                1 => range.base -| 0x1000,
                else => range.base + range.length + 0xfff,
            } & ~@as(u64, 0xfff);
            var wanted = false;
            for (regions) |other| {
                if (page >= other.base and page - other.base < other.length)
                    wanted = other.kind >= 1 and other.kind <= 6;
            }
            if (framebuffer) |screen| {
                if (page + 0xfff >= screen.base and page < screen.base + screen.length) wanted = true;
            }
            try testing.expectEqual(if (wanted) page else null, walk(tables, pool_phys, page));
        }
    }
    try testing.expect(mapped > 1000);
}

/// Where the direct map leads for a physical address.
fn walk(tables: []const paging.Table, pool_phys: u64, phys: u64) ?u64 {
    if (phys >= 1 << 47) return null;
    const virt = 0xffff800000000000 + phys;
    var table: usize = 0;
    inline for (.{ 39, 30, 21, 12 }) |shift| {
        const entry = tables[table][@intCast(virt >> shift & 511)];
        if (entry & 1 == 0) return null;
        const address = entry & 0x000ffffffffff000;
        if (shift == 12 or entry & 0x80 != 0) return address + virt % (1 << shift);
        table = @intCast((address - pool_phys) / 0x1000);
    }
    unreachable;
}

test "no video mode reaches beyond its framebuffer" {
    var prng: Random.DefaultPrng = .init(3);
    const random = prng.random();
    var accepted: usize = 0;
    for (0..200_000) |_| {
        const sane = random.boolean();
        const found = (fb.describe(.{
            .width = if (sane) random.uintLessThan(u32, 4096) else @truncate(number(random)),
            .height = if (sane) random.uintLessThan(u32, 4096) else @truncate(number(random)),
            .format = random.uintLessThan(u32, 5),
            .red_mask = if (sane) 0xff0000 else @truncate(number(random)),
            .green_mask = if (sane) 0x00ff00 else @truncate(number(random)),
            .blue_mask = if (sane) 0x0000ff else @truncate(number(random)),
            .reserved_mask = @truncate(number(random)),
            .pixels_per_line = if (sane) 4096 else @truncate(number(random)),
            .base = number(random),
            .size = if (sane) 64 << 20 else number(random),
        }) catch continue) orelse continue;
        accepted += 1;
        try testing.expect(found.bpp % 8 == 0 and found.bpp >= 8 and found.bpp <= 32);
        try testing.expect(@as(u64, found.width) * (found.bpp / 8) <= found.pitch);
        const bytes = @as(u128, found.pitch) * found.height;
        try testing.expect(bytes <= found.size and found.addr + bytes <= 1 << 64);
    }
    try testing.expect(accepted > 1000);
}
