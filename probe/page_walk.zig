// SPDX-License-Identifier: GPL-2.0-or-later
//! Reads the live page tables the way the CPU does. Shares nothing with the loader's code
//! that builds them, or a mistake in one would be repeated in the other.
const std = @import("std");

const entry_present = 0x001;
const entry_write = 0x002;
const entry_user = 0x004;
const entry_write_through = 0x008;
const entry_cache_disable = 0x010;
const entry_large = 0x080;
const entry_global = 0x100;
const entry_pat_small = 0x080;
const entry_pat_large = 0x1000;
const entry_no_execute = 1 << 63;

const low_end = 0x0000_8000_0000_0000;
const high_start = 0xffff_8000_0000_0000;

/// The number is the lowest address bit that selects an entry in a table of this level.
pub const Level = enum(u6) { pml4 = 39, pdpt = 30, pd = 21, pt = 12 };

pub const Page = struct {
    /// Physical address the looked-up address translates to.
    phys: u64,
    /// Bytes from the looked-up address to the end of its page.
    left: u64,
    writable: bool,
    executable: bool,
};

pub const Lookup = union(enum) {
    page: Page,
    /// Not mapped, and neither is anything else for this many bytes. An entry with a reserved
    /// bit maps nothing, and neither does one that leads to a table outside the direct map.
    hole: u64,
};

/// A present entry.
pub const Entry = struct {
    /// First address that it translates.
    virt: u64,
    value: u64,
    level: Level,
    /// Those of its bits that this CPU wants to be 0.
    reserved: u64,
    /// Those of its bits that select a memory type: PWT, PCD and, for a page, PAT.
    cache: u64,
    /// Whether the U/S bit is set here and on every level above. One 0 closes a page.
    user: bool,
    /// Physical address of the table that it leads to. Null if it maps a page.
    table: ?u64,
};

pub const Walker = struct {
    cr3: u64,
    /// Where physical address 0 can be read.
    window: u64,
    /// The two things about page tables in which CPUs differ: MAXPHYADDR, and whether a PDPT
    /// entry can map a page.
    address_bits: u6,
    gib_pages: bool,

    pub fn lookup(self: Walker, virt: u64) Lookup {
        return self.translate(virt, .checked);
    }

    /// Whether every byte can be read. Never true for a range that starts at address 0, where
    /// no pointer can point, or that goes on there after the end of the address space.
    pub fn isMapped(self: Walker, virt: u64, length: u64) bool {
        return self.allows(virt, length, .read);
    }

    pub fn isWritable(self: Walker, virt: u64, length: u64) bool {
        return self.allows(virt, length, .write);
    }

    fn allows(self: Walker, virt: u64, length: u64, access: enum { read, write }) bool {
        if (virt == 0 or length > 0 -% virt) return false;
        var done: u64 = 0;
        while (done < length) switch (self.lookup(virt + done)) {
            .page => |page| {
                if (access == .write and !page.writable) return false;
                done += page.left;
            },
            .hole => return false,
        };
        return true;
    }

    /// Whether this CPU has physical addresses for all of it.
    pub fn isPhysical(self: Walker, base: u64, length: u64) bool {
        const end = @as(u64, 1) << self.address_bits;
        return base < end and length <= end - base;
    }

    /// Whether the direct map leads to this table. Finding that out takes the tables of the
    /// direct map itself, which nobody can vouch for. Without them the probe would not have
    /// got as far as its boot info.
    pub fn canRead(self: Walker, table: u64) bool {
        return switch (self.translate(self.window +% table, .trusted)) {
            .page => |page| page.phys == table,
            .hole => false,
        };
    }

    fn translate(self: Walker, virt: u64, tables: enum { checked, trusted }) Lookup {
        // Only addresses whose upper 17 bits are equal exist.
        if (virt >= low_end and virt < high_start) return .{ .hole = high_start - virt };
        var table = self.top();
        var writable = true;
        var executable = true;
        for (std.enums.values(Level)) |level| {
            const shift = @backingInt(level);
            const span = @as(u64, 1) << shift;
            const left = span - virt % span;
            const entry = self.readEntry(table, virt >> shift & 0x1ff);
            if (entry & entry_present == 0 or self.reservedBits(entry, level) != 0) return .{ .hole = left };
            writable = writable and entry & entry_write != 0;
            executable = executable and entry & entry_no_execute == 0;
            if (mapsPage(entry, level)) return .{ .page = .{
                .phys = (physical(entry) & ~(span - 1)) + virt % span,
                .left = left,
                .writable = writable,
                .executable = executable,
            } };
            table = physical(entry);
            if (tables == .checked and !self.canRead(table)) return .{ .hole = left };
        }
        unreachable; // an entry of the last level always maps a page
    }

    /// The bits for which the CPU refuses an entry: Intel SDM volume 3 section 4.5.4, AMD APM
    /// volume 2 sections 5.3 and 5.4. The no-execute bit is missing because it is only
    /// reserved while EFER.NXE is 0.
    fn reservedBits(self: Walker, entry: u64, level: Level) u64 {
        const too_high = physical(entry) >> self.address_bits << self.address_bits;
        const always: u64 = switch (level) {
            // Intel ignores the global bit in this level, AMD reserves it.
            .pml4 => entry_large | entry_global,
            .pdpt => if (self.gib_pages) 0 else entry_large,
            .pd, .pt => 0,
        };
        // A large page has no use for the low part of the address. Bit 12 is its PAT bit.
        const low_part: u64 = if (level != .pt and mapsPage(entry, level))
            (@as(u64, 1) << @backingInt(level)) - (1 << 13)
        else
            0;
        return too_high | (entry & (always | low_part));
    }

    pub fn entries(self: Walker) Entries {
        var result: Entries = .{ .walker = self, .path = undefined, .depth = 1 };
        result.path[0] = .{ .phys = self.top(), .virt = 0, .user = true };
        return result;
    }

    /// Physical address of the PML4.
    pub fn top(self: Walker) u64 {
        return physical(self.cr3);
    }

    /// PWT and PCD for the PML4, as far as they are set.
    pub fn topCache(self: Walker) u64 {
        return self.cr3 & (entry_write_through | entry_cache_disable);
    }

    fn readEntry(self: Walker, table: u64, index: u64) u64 {
        const pointer: *const volatile u64 = @ptrFromInt(self.window +% table +% index * 8);
        return pointer.*;
    }
};

/// Goes through all present entries, an entry before the table that it leads to. Leaves out
/// what is behind a table outside the direct map.
pub const Entries = struct {
    walker: Walker,
    /// The tables from the PML4 down to the current one.
    path: [4]Table,
    depth: usize,

    const Table = struct { phys: u64, virt: u64, user: bool, next: u64 = 0 };

    pub fn next(self: *Entries) ?Entry {
        while (self.depth > 0) {
            const table = &self.path[self.depth - 1];
            if (table.next == 512) {
                self.depth -= 1;
                continue;
            }
            const index = table.next;
            table.next += 1;
            const value = self.walker.readEntry(table.phys, index);
            if (value & entry_present == 0) continue;

            const level = std.enums.values(Level)[self.depth - 1];
            const is_page = mapsPage(value, level);
            const pat: u64 = if (!is_page) 0 else if (level == .pt) entry_pat_small else entry_pat_large;
            // The upper half of the address space starts with 17 ones.
            const extension: u64 = if (level == .pml4 and index >= 256) high_start else 0;
            const entry: Entry = .{
                .virt = table.virt | extension | index << @backingInt(level),
                .value = value,
                .level = level,
                .reserved = self.walker.reservedBits(value, level),
                .cache = value & (entry_write_through | entry_cache_disable | pat),
                .user = table.user and value & entry_user != 0,
                .table = if (is_page) null else physical(value),
            };
            if (entry.table) |below| if (self.walker.canRead(below)) {
                self.path[self.depth] = .{ .phys = below, .virt = entry.virt, .user = entry.user };
                self.depth += 1;
            };
            return entry;
        }
        return null;
    }
};

fn physical(entry: u64) u64 {
    return entry & 0x000f_ffff_ffff_f000;
}

fn mapsPage(entry: u64, level: Level) bool {
    return switch (level) {
        .pml4 => false,
        .pdpt, .pd => entry & entry_large != 0,
        .pt => true,
    };
}

const testing = std.testing;

/// Tables whose physical address is their distance from the start of the array. The tests
/// use the first six; the rest puts all of them into the direct map, as on a real machine.
const TestTables = struct {
    tables: [16][512]u64 align(4096),
    used: u64,

    fn init(self: *TestTables) void {
        self.* = .{ .tables = @splat(@splat(0)), .used = 6 };
        for (0..self.tables.len) |i| {
            const virt = @intFromPtr(self) + at(i);
            var table: u64 = 0;
            for ([_]u6{ 39, 30, 21 }) |shift| {
                const entry = &self.tables[table][virt >> shift & 511];
                if (entry.* == 0) {
                    entry.* = at(self.used) | open;
                    self.used += 1;
                }
                table = physical(entry.*) / 4096;
            }
            self.tables[table][virt >> 12 & 511] = at(i) | open;
        }
    }

    fn walker(self: *const TestTables) Walker {
        return .{ .cr3 = 0, .window = @intFromPtr(self), .address_bits = 48, .gib_pages = true };
    }

    /// The entry of this level for an address, as the walk over all entries reports it.
    fn find(self: *const TestTables, level: Level, virt: u64) !Entry {
        var all = self.walker().entries();
        while (all.next()) |entry| if (entry.level == level and entry.virt == virt) return entry;
        return error.NoSuchEntry;
    }

    fn at(index: u64) u64 {
        return index * 4096;
    }
};

const open = entry_present | entry_write;

/// One 4 KiB page at `test_page`, through the tables 0 to 3.
const test_page: u64 = 0xffff_8000_0000_0000 + (3 << 30) + (5 << 21) + (7 << 12);

fn mapTestPage(tables: *[16][512]u64) [4]*u64 {
    const path = [4]*u64{ &tables[0][256], &tables[1][3], &tables[2][5], &tables[3][7] };
    for (path[0..3], 1..) |entry, i| entry.* = TestTables.at(i) | open;
    path[3].* = 0x1234_5000 | open;
    return path;
}

test "permissions add up over all levels" {
    var memory: TestTables = undefined;
    memory.init();
    const path = mapTestPage(&memory.tables);
    const walker = memory.walker();
    try testing.expectEqual(Page{
        .phys = 0x1234_5678,
        .left = 0x988,
        .writable = true,
        .executable = true,
    }, walker.lookup(test_page + 0x678).page);

    for (path) |entry| {
        const before = entry.*;
        defer entry.* = before;
        entry.* = before & ~@as(u64, entry_write);
        try testing.expect(!walker.lookup(test_page).page.writable);
        entry.* = before | entry_no_execute;
        try testing.expect(!walker.lookup(test_page).page.executable);
        entry.* = before & ~@as(u64, entry_present);
        try testing.expect(walker.lookup(test_page) == .hole);
        try testing.expect(!walker.isMapped(test_page, 1));
    }
    try testing.expect(walker.isMapped(test_page, 4096));
    try testing.expect(!walker.isMapped(test_page, 4097));
}

test "large pages and holes" {
    var memory: TestTables = undefined;
    memory.init();
    const tables = &memory.tables;
    tables[0][2] = TestTables.at(1) | open;
    tables[1][0] = TestTables.at(2) | open;
    tables[1][1] = 0x4000_0000 | open | entry_large;
    tables[2][2] = 0x0060_0000 | open | entry_large | entry_pat_large;

    const walker = memory.walker();
    const base = 2 << 39;
    try testing.expectEqual(0x61_2345, walker.lookup(base + 0x41_2345).page.phys);
    try testing.expectEqual(0x20_0000 - 0x1_2345, walker.lookup(base + 0x41_2345).page.left);
    try testing.expectEqual(0x5234_5678, walker.lookup(base + 0x5234_5678).page.phys);
    try testing.expectEqual(0x4000_0000 - 0x1234_5678, walker.lookup(base + 0x5234_5678).page.left);

    try testing.expectEqual(0x20_0000 - 1, walker.lookup(base + 1).hole);
    try testing.expectEqual(0x4000_0000, walker.lookup(base + 0x8000_0000).hole);
    try testing.expectEqual(1 << 39, walker.lookup(3 << 39).hole);
    try testing.expectEqual(high_start - low_end, walker.lookup(low_end).hole);
}

test "every present entry is reported once, with the address it translates" {
    var memory: TestTables = undefined;
    memory.init();
    const path = mapTestPage(&memory.tables);
    memory.tables[1][4] = 0x4000_0000 | open | entry_large;
    memory.tables[0][1] = TestTables.at(4) | open;
    memory.tables[4][511] = 0x8000_0000 | open | entry_large;

    var present: usize = 0;
    for (memory.tables) |table| {
        for (table) |entry| present += entry & entry_present;
    }
    var seen: usize = 0;
    var all = memory.walker().entries();
    while (all.next()) |_| seen += 1;
    try testing.expectEqual(present, seen);

    const Expected = struct { Level, u64, u64, ?u64 };
    for ([_]Expected{
        .{ .pml4, 0xffff_8000_0000_0000, path[0].*, TestTables.at(1) },
        .{ .pdpt, 0xffff_8000_c000_0000, path[1].*, TestTables.at(2) },
        .{ .pd, 0xffff_8000_c0a0_0000, path[2].*, TestTables.at(3) },
        .{ .pt, test_page, path[3].*, null },
        .{ .pdpt, 0xffff_8001_0000_0000, 0x4000_0000 | open | entry_large, null },
        .{ .pdpt, 0xff_c000_0000, 0x8000_0000 | open | entry_large, null },
    }) |expected| {
        const level, const virt, const value, const table = expected;
        const entry = try memory.find(level, virt);
        try testing.expectEqual(value, entry.value);
        try testing.expectEqual(table, entry.table);
    }
}

test "user access takes the bit on every level, a memory type the bits of one" {
    var memory: TestTables = undefined;
    memory.init();
    const path = mapTestPage(&memory.tables);
    const levels = [_]Level{ .pml4, .pdpt, .pd, .pt };

    for (path) |entry| entry.* |= entry_user;
    try testing.expect((try memory.find(.pt, test_page)).user);
    for (path) |entry| {
        entry.* ^= entry_user;
        try testing.expect(!(try memory.find(.pt, test_page)).user);
        entry.* ^= entry_user;
    }

    for (path, levels) |entry, level| {
        const span = @as(u64, 1) << @backingInt(level);
        try testing.expectEqual(0, (try memory.find(level, test_page & ~(span - 1))).cache);
        for ([_]u64{ entry_write_through, entry_cache_disable }) |bit| {
            entry.* ^= bit;
            try testing.expectEqual(bit, (try memory.find(level, test_page & ~(span - 1))).cache);
            entry.* ^= bit;
        }
    }
    // The PAT bit sits elsewhere in a large page, where bit 7 is what makes it one.
    path[3].* |= entry_pat_small;
    try testing.expectEqual(entry_pat_small, (try memory.find(.pt, test_page)).cache);
    memory.tables[2][6] = 0x20_0000 | open | entry_large;
    const large = 0xffff_8000_c0c0_0000;
    try testing.expectEqual(0, (try memory.find(.pd, large)).cache);
    memory.tables[2][6] |= entry_pat_large;
    try testing.expectEqual(entry_pat_large, (try memory.find(.pd, large)).cache);

    var walker = memory.walker();
    try testing.expectEqual(0, walker.topCache());
    walker.cr3 |= 0xfff;
    try testing.expectEqual(entry_write_through | entry_cache_disable, walker.topCache());
}

test "ranges at the ends of the address space" {
    var memory: TestTables = undefined;
    memory.init();
    // The first and the last page of the address space.
    memory.tables[0][0] = TestTables.at(1) | open;
    memory.tables[0][511] = TestTables.at(1) | open;
    memory.tables[1][0] = TestTables.at(2) | open;
    memory.tables[1][511] = TestTables.at(2) | open;
    memory.tables[2][0] = TestTables.at(3) | open;
    memory.tables[2][511] = TestTables.at(3) | open;
    memory.tables[3][0] = 0x1000 | open;
    memory.tables[3][511] = 0x2000 | entry_present;
    const walker = memory.walker();
    const last = 0 -% @as(u64, 4096);
    try testing.expect(walker.lookup(0) == .page);
    try testing.expect(walker.isMapped(last, 4096));
    try testing.expect(walker.isMapped(last + 4095, 1));
    try testing.expect(!walker.isMapped(last, 4097));
    try testing.expect(!walker.isMapped(last + 4095, 2));
    try testing.expect(!walker.isMapped(last, std.math.maxInt(u64)));
    try testing.expect(!walker.isMapped(0, 1));
    try testing.expect(walker.isMapped(1, 4095));

    try testing.expect(walker.isWritable(1, 4095));
    try testing.expect(!walker.isWritable(last, 1));

    try testing.expect(walker.isPhysical(0, 1 << 48));
    try testing.expect(walker.isPhysical((1 << 48) - 1, 1));
    try testing.expect(!walker.isPhysical((1 << 48) - 1, 2));
    try testing.expect(!walker.isPhysical(1 << 48, 0));
    try testing.expect(!walker.isPhysical(1, std.math.maxInt(u64)));
}

test "reserved bits of every kind of entry" {
    const Case = struct {
        level: Level,
        large: bool = false,
        address_bits: u6 = 48,
        gib_pages: bool = true,
        /// All bits that are reserved, those above the address field left out.
        reserved: u64,
    };
    const from_48 = 0x000f_0000_0000_0000;
    for ([_]Case{
        .{ .level = .pml4, .reserved = from_48 | 0x180 },
        .{ .level = .pdpt, .reserved = from_48 },
        .{ .level = .pdpt, .large = true, .reserved = from_48 | 0x3fff_e000 },
        .{ .level = .pdpt, .gib_pages = false, .reserved = from_48 },
        .{ .level = .pd, .reserved = from_48 },
        .{ .level = .pd, .large = true, .reserved = from_48 | 0x1f_e000 },
        .{ .level = .pt, .reserved = from_48 },
        .{ .level = .pt, .address_bits = 36, .reserved = 0x000f_fff0_0000_0000 },
        .{ .level = .pt, .address_bits = 40, .reserved = 0x000f_ff00_0000_0000 },
        .{ .level = .pt, .address_bits = 51, .reserved = 0x0008_0000_0000_0000 },
        .{ .level = .pt, .address_bits = 52, .reserved = 0 },
    }) |case| {
        const walker: Walker = .{
            .cr3 = 0,
            .window = 0,
            .address_bits = case.address_bits,
            .gib_pages = case.gib_pages,
        };
        const base: u64 = open | if (case.large) @as(u64, entry_large) else 0;
        for (1..64) |bit| {
            const mask = @as(u64, 1) << @intCast(bit);
            // In these two levels bit 7 makes another kind of entry.
            if (mask == entry_large and (case.level == .pdpt or case.level == .pd)) continue;
            try testing.expectEqual(case.reserved & mask, walker.reservedBits(base | mask, case.level));
        }
    }
    const old: Walker = .{ .cr3 = 0, .window = 0, .address_bits = 48, .gib_pages = false };
    try testing.expectEqual(entry_large, old.reservedBits(open | entry_large, .pdpt));
}

test "an entry with a reserved bit maps nothing, on any level" {
    var memory: TestTables = undefined;
    memory.init();
    const walker = memory.walker();
    for (mapTestPage(&memory.tables), 0..) |entry, i| {
        try testing.expect(walker.lookup(test_page) == .page);
        entry.* ^= 1 << 48;
        try testing.expectEqual(@as(u64, 1) << @intCast(39 - 9 * i), walker.lookup(test_page).hole +
            test_page % (@as(u64, 1) << @intCast(39 - 9 * i)));
        entry.* ^= 1 << 48;
    }
}

test "a table outside the direct map is not read" {
    var memory: TestTables = undefined;
    memory.init();
    const path = mapTestPage(&memory.tables);
    const walker = memory.walker();
    const levels = [_]Level{ .pml4, .pdpt, .pd };
    // Nowhere near the array: beyond the lower half, at its end, wrapped around to 0.
    const wrapped = 0 -% walker.window & 0x000f_ffff_ffff_f000;
    for (path[0..3], levels) |entry, level| {
        const before = entry.*;
        defer entry.* = before;
        for ([_]u64{ 0x7f_0000_0000, 0x7fff_ffff_f000, 0x000f_ffff_ffff_f000, wrapped }) |table| {
            entry.* = table | open;
            try testing.expect(!walker.canRead(table));
            try testing.expect(walker.lookup(test_page) == .hole);
            const span = @as(u64, 1) << @backingInt(level);
            try testing.expectEqual(table, (try memory.find(level, test_page & ~(span - 1))).table.?);
            try testing.expectError(error.NoSuchEntry, memory.find(.pt, test_page));
        }
    }

    // Mapped, but to something else.
    try testing.expect(walker.canRead(TestTables.at(3)));
    const self_map = @intFromPtr(&memory) + TestTables.at(3);
    var all = walker.entries();
    const own = while (all.next()) |entry| {
        if (entry.level == .pt and entry.virt == self_map) break entry;
    } else unreachable;
    for (&memory.tables) |*table| {
        for (table) |*entry| {
            if (entry.* == own.value) entry.* += 4096;
        }
    }
    try testing.expect(!walker.canRead(TestTables.at(3)));
    try testing.expect(walker.lookup(test_page) == .hole);
}
