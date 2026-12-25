// SPDX-License-Identifier: GPL-2.0-or-later
//! Builds the 4-level page tables of docs/boot-info.md in a preallocated pool.
//! Pure code: it never touches the registers, and it learns the physical address of the
//! pool from its caller, so the tests can run it anywhere.
const std = @import("std");
const boot = @import("boot_info");
const Kind = boot.Kind;
const Range = @import("memory_map.zig").Range;
const Segment = @import("elf.zig").Segment;

pub const Table = [512]u64;

/// Start of the direct map, and the first physical address that would not fit in it: the
/// last 512 GiB of the address space belong to the kernel.
pub const hhdm_offset: u64 = 0xffff800000000000;
const direct_map_limit: u64 = 0xffffff8000000000 - hhdm_offset;

const present: u64 = 1 << 0;
const writable: u64 = 1 << 1;
const large_page: u64 = 1 << 7;
const no_execute: u64 = 1 << 63;
const address_mask: u64 = 0x000ffffffffff000;
const small_size: u64 = 4096;
const large_size: u64 = 2 * 1024 * 1024;

pub const Error = error{
    PageTablePoolExhausted,
    PageAlreadyMapped,
    PhysicalAddressTooHigh,
};

pub const Access = struct { write: bool, execute: bool };

pub const AddressSpace = struct {
    pool: []Table,
    pool_phys: u64,
    used: usize,

    pub fn init(pool: []Table, pool_phys: u64) Error!AddressSpace {
        var space: AddressSpace = .{ .pool = pool, .pool_phys = pool_phys, .used = 0 };
        _ = try space.newTable();
        return space;
    }

    /// Physical address of the top table, for CR3.
    pub fn root(self: *const AddressSpace) u64 {
        return self.pool_phys;
    }

    pub fn mapKernel(self: *AddressSpace, segments: []const Segment, virt_base: u64, phys_base: u64) Error!void {
        for (segments) |segment| try self.map(
            segment.virt,
            segment.virt - virt_base + phys_base,
            segment.mappedSize(),
            .{ .write = segment.write, .execute = segment.execute },
            .small_pages,
        );
    }

    pub fn mapDirect(self: *AddressSpace, regions: []const boot.MemoryRegion, framebuffer: ?Range) Error!void {
        for (regions) |region| {
            if (inDirectMap(region.kind)) try self.mapDirectRange(region.base, region.length);
        }
        if (framebuffer) |range| {
            const pages = wholePages(range);
            try self.mapDirectRange(pages.base, pages.length);
        }
    }

    fn mapDirectRange(self: *AddressSpace, base: u64, length: u64) Error!void {
        if (base > direct_map_limit or length > direct_map_limit - base) return error.PhysicalAddressTooHigh;
        try self.map(hhdm_offset + base, base, length, .{ .write = true, .execute = false }, .large_pages);
    }

    /// Mapping a page a second time is fine only if nothing about it changes.
    pub fn map(
        self: *AddressSpace,
        virt: u64,
        phys: u64,
        length: u64,
        access: Access,
        largest: enum { small_pages, large_pages },
    ) Error!void {
        const flags = present |
            (if (access.write) writable else 0) |
            (if (access.execute) 0 else no_execute);
        var done: u64 = 0;
        while (done < length) {
            const v = virt + done;
            const p = phys + done;
            const directory = try self.child(try self.child(&self.pool[0], index(v, 39)), index(v, 30));
            const entry = &directory[index(v, 21)];
            if (entry.* & large_page != 0) {
                if (entry.* != (p & ~(large_size - 1)) | flags | large_page) return error.PageAlreadyMapped;
                done += large_size - v % large_size;
            } else if (largest == .large_pages and entry.* == 0 and
                v % large_size == 0 and p % large_size == 0 and length - done >= large_size)
            {
                entry.* = p | flags | large_page;
                done += large_size;
            } else {
                const page = &(try self.child(directory, index(v, 21)))[index(v, 12)];
                if (page.* != 0 and page.* != p | flags) return error.PageAlreadyMapped;
                page.* = p | flags;
                done += small_size;
            }
        }
    }

    /// The table behind an entry, created if the entry is empty. Upper levels allow
    /// everything; only the last level restricts.
    fn child(self: *AddressSpace, table: *Table, at: usize) Error!*Table {
        const entry = &table[at];
        if (entry.* == 0) entry.* = try self.newTable() | present | writable;
        const phys = entry.* & address_mask;
        return &self.pool[@intCast((phys - self.pool_phys) / @sizeOf(Table))];
    }

    fn newTable(self: *AddressSpace) Error!u64 {
        if (self.used == self.pool.len) return error.PageTablePoolExhausted;
        @memset(&self.pool[self.used], 0);
        defer self.used += 1;
        return self.pool_phys + self.used * @sizeOf(Table);
    }
};

/// Enough tables for any set of ranges that add up to these numbers: every range needs at
/// most two tables for its unaligned ends, and one per GiB and per 512 GiB it touches.
pub fn tablesNeeded(regions: []const boot.MemoryRegion, framebuffer: ?Range, kernel_size: u64) usize {
    var count: u64 = 1 + tablesForSmallPages(kernel_size) + tablesForSmallPages(2 * small_size);
    for (regions) |region| {
        if (inDirectMap(region.kind)) count += tablesForLargePages(region.length);
    }
    if (framebuffer) |range| count += tablesForLargePages(wholePages(range).length);
    return @intCast(count);
}

/// Upper bound for one more region of ordinary size in the map.
pub const tables_per_extra_region = tablesForLargePages(1 << 30);

fn tablesForSmallPages(length: u64) u64 {
    return length / large_size + 2 + length / (1 << 30) + 2 + length / (1 << 39) + 2;
}

fn tablesForLargePages(length: u64) u64 {
    return 2 + length / (1 << 30) + 2 + length / (1 << 39) + 2;
}

fn inDirectMap(kind: u32) bool {
    return switch (kind) {
        Kind.usable,
        Kind.bootloader_reclaimable,
        Kind.kernel,
        Kind.acpi_reclaimable,
        Kind.acpi_nvs,
        Kind.efi_runtime,
        => true,
        else => false,
    };
}

fn wholePages(range: Range) Range {
    const base = range.base - range.base % small_size;
    return .{ .base = base, .length = std.mem.alignForward(u64, range.length + range.base % small_size, small_size) };
}

fn index(virt: u64, shift: u6) usize {
    return @intCast(virt >> shift & 511);
}

const testing = std.testing;
const test_pool_phys = 0x7000000;

const Mapping = struct {
    phys: u64,
    size: u64,
    write: bool,
    execute: bool,
    /// Whether any level has the U/S bit. One alone opens nothing, but none is ever needed.
    user: bool = false,
};

fn lookup(space: *const AddressSpace, virt: u64) ?Mapping {
    var table: usize = 0;
    var user = false;
    inline for (.{ 39, 30, 21, 12 }) |shift| {
        const entry = space.pool[table][index(virt, shift)];
        if (entry & present == 0) return null;
        user = user or entry & 1 << 2 != 0;
        if (shift == 12 or entry & large_page != 0) {
            const size = @as(u64, 1) << shift;
            return .{
                .phys = (entry & address_mask) + virt % size,
                .size = size,
                .write = entry & writable != 0,
                .execute = entry & no_execute == 0,
                .user = user,
            };
        }
        table = @intCast(((entry & address_mask) - test_pool_phys) / 4096);
    }
    unreachable;
}

fn testRegion(base: u64, length: u64, kind: u32) boot.MemoryRegion {
    return .{ .base = base, .length = length, .kind = kind };
}

test "kernel segments keep their permissions" {
    var pool: [8]Table = undefined;
    var space: AddressSpace = try .init(&pool, test_pool_phys);
    const base = boot.min_kernel_address;
    const segment: Segment = .{
        .virt = base,
        .file_offset = 0,
        .file_size = 1,
        .memory_size = 0x1001,
        .write = false,
        .execute = true,
    };
    var data = segment;
    data.virt = base + 0x3000;
    data.write = true;
    data.execute = false;
    try space.mapKernel(&.{ segment, data }, base, 0x300000);
    const code: Mapping = .{ .phys = 0x301234, .size = 4096, .write = false, .execute = true };
    try testing.expectEqual(code, lookup(&space, base + 0x1234).?);
    // The hole between the segments stays unmapped, and so does everything after the end.
    try testing.expectEqual(null, lookup(&space, base + 0x2000));
    const rest: Mapping = .{ .phys = 0x304000, .size = 4096, .write = true, .execute = false };
    try testing.expectEqual(rest, lookup(&space, base + 0x4000).?);
    try testing.expectEqual(null, lookup(&space, base + 0x5000));
}

test "the direct map holds the listed kinds and the framebuffer, nothing else" {
    const regions = [_]boot.MemoryRegion{
        testRegion(0, 0xa0000, Kind.usable),
        testRegion(0x100000, 0x5000000, Kind.usable), // unaligned start, large pages inside
        testRegion(0x5100000, 0x1000, Kind.reserved),
        testRegion(0x5101000, 0x1000, Kind.acpi_nvs),
        testRegion(0x5102000, 0x1000, Kind.unusable),
        testRegion(0x5103000, 0x1000, Kind.acpi_reclaimable),
        testRegion(0x5104000, 0x1000, Kind.efi_runtime),
        testRegion(0x5105000, 0x1000, Kind.kernel),
        testRegion(0x5106000, 0x1000, Kind.bootloader_reclaimable),
        testRegion(0x100000000, 0x40000000, Kind.usable),
    };
    const framebuffer: Range = .{ .base = 0x80000800, .length = 0x3e8000 };
    const needed = tablesNeeded(&regions, framebuffer, 0);
    const pool = try testing.allocator.alloc(Table, needed);
    defer testing.allocator.free(pool);
    var space: AddressSpace = try .init(pool, test_pool_phys);
    try space.mapDirect(&regions, framebuffer);

    for (regions) |region| {
        // Written out here: asking `inDirectMap` would only compare the code with itself.
        const unmapped = region.base == 0x5100000 or region.base == 0x5102000;
        var at = region.base;
        while (at < region.base + region.length) : (at += 0x1000) {
            const found = lookup(&space, hhdm_offset + at);
            if (unmapped) {
                try testing.expectEqual(null, found);
                continue;
            }
            const page = found orelse return error.RegionNotMapped;
            try testing.expectEqual(at, page.phys);
            try testing.expect(page.write and !page.execute and !page.user);
        }
    }
    try testing.expectEqual(small_size, lookup(&space, hhdm_offset + 0x1ff000).?.size);
    try testing.expectEqual(large_size, lookup(&space, hhdm_offset + 0x200000).?.size);
    try testing.expectEqual(large_size, lookup(&space, hhdm_offset + 0x100000000).?.size);
    // The framebuffer starts and ends in the middle of a page.
    try testing.expectEqual(0x80000000, lookup(&space, hhdm_offset + 0x80000000).?.phys);
    try testing.expect(lookup(&space, hhdm_offset + 0x803e8000) != null);
    for ([_]u64{ 0xa0000, 0x7ffff000, 0x803e9000, 0x140000000 }) |hole|
        try testing.expectEqual(null, lookup(&space, hhdm_offset + hole));
    // No identity mapping appears by accident.
    try testing.expectEqual(null, lookup(&space, 0x200000));
}

test "a framebuffer inside mapped memory is not an error" {
    var pool: [8]Table = undefined;
    var space: AddressSpace = try .init(&pool, test_pool_phys);
    const regions = [_]boot.MemoryRegion{testRegion(0x1ff000, 0x401000, Kind.usable)};
    try space.mapDirect(&regions, .{ .base = 0x1ff000, .length = 0x100000 });
    try testing.expectEqual(large_size, lookup(&space, hhdm_offset + 0x200000).?.size);
}

test "conflicting mappings" {
    var pool: [8]Table = undefined;
    var space: AddressSpace = try .init(&pool, test_pool_phys);
    const data: Access = .{ .write = true, .execute = false };
    const code: Access = .{ .write = false, .execute = true };
    try space.map(0x400000, 0x400000, 0x200000, data, .large_pages);
    try space.map(0x601000, 0x601000, 0x1000, data, .small_pages);
    try testing.expectError(error.PageAlreadyMapped, space.map(0x401000, 0x401000, 0x1000, code, .small_pages));
    try testing.expectError(error.PageAlreadyMapped, space.map(0x401000, 0x801000, 0x1000, data, .small_pages));
    try testing.expectError(error.PageAlreadyMapped, space.map(0x601000, 0x601000, 0x1000, code, .small_pages));
    try testing.expectError(error.PageAlreadyMapped, space.map(0x600000, 0x800000, 0x200000, data, .large_pages));
}

test "limits" {
    var pool: [3]Table = undefined;
    try testing.expectError(error.PageTablePoolExhausted, AddressSpace.init(pool[0..0], test_pool_phys));
    var space: AddressSpace = try .init(&pool, test_pool_phys);
    const one = [_]boot.MemoryRegion{testRegion(0, 0x1000, Kind.usable)};
    try testing.expectError(error.PageTablePoolExhausted, space.mapDirect(&one, null));

    for ([_]boot.MemoryRegion{
        testRegion(direct_map_limit, 0x1000, Kind.usable),
        testRegion(direct_map_limit - 0x1000, 0x2000, Kind.usable),
        testRegion(1 << 63, 0x1000, Kind.usable),
    }) |region| {
        try testing.expectError(error.PhysicalAddressTooHigh, space.mapDirect(&.{region}, null));
    }
}

test "the estimate covers everything the loader maps at its worst" {
    // Every range lies in a different 512 GiB and crosses a boundary of 1 GiB with both ends
    // aligned to nothing.
    const crossing = (1 << 30) - 0x1000;
    for ([_]usize{ 0, 1, 40 }) |count| {
        var storage: [40]boot.MemoryRegion = undefined;
        const regions = storage[0..count];
        for (regions, 0..) |*region, i|
            region.* = testRegion((@as(u64, i) << 39) + crossing, 0x602000, Kind.usable);
        const framebuffer: Range = .{ .base = (50 << 39) + crossing + 0x800, .length = 0x601000 };
        const kernel: Segment = .{
            .virt = boot.min_kernel_address + crossing,
            .file_offset = 0,
            .file_size = 0,
            .memory_size = 0x402000,
            .write = true,
            .execute = false,
        };
        const pool = try testing.allocator.alloc(Table, tablesNeeded(regions, framebuffer, kernel.memory_size));
        defer testing.allocator.free(pool);
        var space: AddressSpace = try .init(pool, test_pool_phys);
        try space.mapKernel(&.{kernel}, kernel.virt, 0x300000);
        try space.mapDirect(regions, framebuffer);
        try space.map(crossing, crossing, 0x2000, .{ .write = false, .execute = true }, .small_pages);
    }
}
