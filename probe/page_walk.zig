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
const entry_pat_small = 0x080;
const entry_pat_large = 0x1000;
const entry_no_execute = 1 << 63;

const low_end = 0x0000_8000_0000_0000;
const high_start = 0xffff_8000_0000_0000;

pub const Page = struct {
    /// Physical address the looked-up address translates to.
    phys: u64,
    /// Bytes from the looked-up address to the end of its page.
    left: u64,
    writable: bool,
    executable: bool,
    /// Open to user mode. That takes the U/S bit on every level; one 0 closes the page.
    user: bool,
    /// All PWT, PCD and PAT bits on the way are 0.
    default_cache: bool,
};

pub const Lookup = union(enum) {
    page: Page,
    /// Not mapped, and neither is anything else for this many bytes.
    hole: u64,
};

pub const Walker = struct {
    cr3: u64,
    /// Where physical address 0 can be read.
    window: u64,

    pub fn lookup(self: Walker, virt: u64) Lookup {
        // Only addresses whose upper 17 bits are equal exist.
        if (virt >= low_end and virt < high_start) return .{ .hole = high_start - virt };
        var table = self.top();
        var writable = true;
        var executable = true;
        var user = true;
        var default_cache = self.cr3 & (entry_write_through | entry_cache_disable) == 0;
        var shift: u6 = 39;
        while (true) : (shift -= 9) {
            const span = @as(u64, 1) << shift;
            const left = span - virt % span;
            const entry = self.readEntry(table, virt >> shift & 0x1ff);
            if (entry & entry_present == 0) return .{ .hole = left };
            writable = writable and entry & entry_write != 0;
            executable = executable and entry & entry_no_execute == 0;
            user = user and entry & entry_user != 0;
            default_cache = default_cache and entry & (entry_write_through | entry_cache_disable) == 0;

            const last = shift == 12 or isLarge(entry, shift);
            if (!last) {
                table = physical(entry);
                continue;
            }
            const pat: u64 = if (shift == 12) entry_pat_small else entry_pat_large;
            return .{ .page = .{
                .phys = (physical(entry) & ~(span - 1)) + virt % span,
                .left = left,
                .writable = writable,
                .executable = executable,
                .user = user,
                .default_cache = default_cache and entry & pat == 0,
            } };
        }
    }

    /// Whether every byte can be read.
    pub fn isMapped(self: Walker, virt: u64, length: u64) bool {
        var done: u64 = 0;
        while (done < length) switch (self.lookup(virt +% done)) {
            .page => |page| done += page.left,
            .hole => return false,
        };
        return true;
    }

    /// Calls `visit` with the physical address of every table until it returns an error.
    pub fn visitTables(self: Walker, context: anytype, visit: fn (@TypeOf(context), u64) anyerror!void) anyerror!void {
        try self.visitBelow(self.top(), 39, context, visit);
    }

    fn visitBelow(
        self: Walker,
        table: u64,
        shift: u6,
        context: anytype,
        visit: fn (@TypeOf(context), u64) anyerror!void,
    ) anyerror!void {
        try visit(context, table);
        if (shift == 12) return;
        for (0..512) |i| {
            const value = self.readEntry(table, i);
            if (value & entry_present != 0 and !isLarge(value, shift))
                try self.visitBelow(physical(value), shift - 9, context, visit);
        }
    }

    fn top(self: Walker) u64 {
        return physical(self.cr3);
    }

    fn readEntry(self: Walker, table: u64, index: u64) u64 {
        const pointer: *const volatile u64 = @ptrFromInt(self.window +% table +% index * 8);
        return pointer.*;
    }
};

fn physical(entry: u64) u64 {
    return entry & 0x000f_ffff_ffff_f000;
}

fn isLarge(entry: u64, shift: u6) bool {
    return (shift == 30 or shift == 21) and entry & entry_large != 0;
}

const testing = std.testing;

/// Tables whose physical address is their distance from the start of the array.
const TestTables = struct {
    tables: [6][512]u64 align(4096) = @splat(@splat(0)),

    fn walker(self: *const TestTables) Walker {
        return .{ .cr3 = 0, .window = @intFromPtr(self) };
    }

    fn at(index: u64) u64 {
        return index * 4096;
    }
};

test "permissions and cache bits add up over all levels" {
    var memory: TestTables = .{};
    const tables = &memory.tables;
    const open = entry_present | entry_write;
    const virt: u64 = 0xffff_8000_0000_0000 + (3 << 30) + (5 << 21) + (7 << 12);
    tables[0][256] = TestTables.at(1) | open;
    tables[1][3] = TestTables.at(2) | open;
    tables[2][5] = TestTables.at(3) | open;
    tables[3][7] = 0x1234_5000 | open;

    const walker = memory.walker();
    const good: Page = .{
        .phys = 0x1234_5678,
        .left = 0x988,
        .writable = true,
        .executable = true,
        .user = false,
        .default_cache = true,
    };
    try testing.expectEqual(good, walker.lookup(virt + 0x678).page);

    for ([_]*u64{ &tables[0][256], &tables[1][3], &tables[2][5], &tables[3][7] }) |entry| {
        const before = entry.*;
        defer entry.* = before;
        entry.* = before & ~@as(u64, entry_write);
        try testing.expect(!walker.lookup(virt).page.writable);
        entry.* = before | entry_no_execute;
        try testing.expect(!walker.lookup(virt).page.executable);
        for ([_]u64{ entry_write_through, entry_cache_disable }) |bit| {
            entry.* = before | bit;
            try testing.expect(!walker.lookup(virt).page.default_cache);
        }
        entry.* = before & ~@as(u64, entry_present);
        try testing.expect(walker.lookup(virt) == .hole);
        try testing.expect(!walker.isMapped(virt, 1));
    }

    const levels = [_]*u64{ &tables[0][256], &tables[1][3], &tables[2][5], &tables[3][7] };
    for (levels) |entry| entry.* |= entry_user;
    try testing.expect(walker.lookup(virt).page.user);
    for (levels) |entry| {
        entry.* ^= entry_user;
        try testing.expect(!walker.lookup(virt).page.user);
        entry.* ^= entry_user;
    }

    tables[3][7] |= entry_pat_small;
    try testing.expect(!walker.lookup(virt).page.default_cache);
    tables[3][7] ^= entry_pat_small;
    try testing.expect(walker.isMapped(virt, 4096));
    try testing.expect(!walker.isMapped(virt, 4097));
}

test "large pages and holes" {
    var memory: TestTables = .{};
    const tables = &memory.tables;
    const open = entry_present | entry_write;
    tables[0][0] = TestTables.at(1) | open;
    tables[1][0] = TestTables.at(2) | open;
    tables[1][1] = 0x4000_0000 | open | entry_large;
    tables[2][2] = 0x0060_0000 | open | entry_large;
    tables[2][3] = 0x0060_0000 | open | entry_large | entry_pat_large;

    const walker = memory.walker();
    const page = walker.lookup(0x41_2345).page;
    try testing.expectEqual(0x61_2345, page.phys);
    try testing.expectEqual(0x20_0000 - 0x1_2345, page.left);
    try testing.expect(page.default_cache);
    try testing.expect(!walker.lookup(0x60_0000).page.default_cache);
    try testing.expectEqual(0x5234_5678, walker.lookup(0x5234_5678).page.phys);
    try testing.expectEqual(0x4000_0000 - 0x1234_5678, walker.lookup(0x5234_5678).page.left);

    try testing.expectEqual(0x20_0000 - 1, walker.lookup(1).hole);
    try testing.expectEqual(0x4000_0000, walker.lookup(0x8000_0000).hole);
    try testing.expectEqual(1 << 39, walker.lookup(1 << 39).hole);
    try testing.expectEqual(high_start - low_end, walker.lookup(low_end).hole);

    var seen: u64 = 0;
    try walker.visitTables(&seen, struct {
        fn visit(mask: *u64, table: u64) !void {
            mask.* |= @as(u64, 1) << @intCast(table / 4096);
        }
    }.visit);
    try testing.expectEqual(0b111, seen);
}
