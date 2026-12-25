// SPDX-License-Identifier: GPL-2.0-or-later
//! What docs/test-signals.md puts on the screen.
const std = @import("std");
const screen = @import("screen.zig");

pub const background: screen.Colour = 0x102040;
const title_colour: screen.Colour = 0xffffff;
const body_colour: screen.Colour = 0xc8d4e8;

pub const Facts = struct {
    width: u32,
    height: u32,
    bpp: u16,
    usable_bytes: u64,
    regions: usize,
    kernel: u64,
    passed: usize,
    checks: usize,
};

pub const line_count = 6;
/// Every number at its longest still fits.
pub const Storage = [line_count][64]u8;

pub fn compose(facts: Facts, storage: *Storage) [line_count]screen.Text {
    const title = "FIRST LIGHT";
    const body = [line_count - 1][]const u8{
        line(&storage[1], "screen", "{d}x{d}, {d} bpp", .{ facts.width, facts.height, facts.bpp }),
        line(&storage[2], "memory", "{d} MiB usable", .{facts.usable_bytes >> 20}),
        line(&storage[3], "map", "{d} regions", .{facts.regions}),
        line(&storage[4], "kernel", "{x:0>16}", .{facts.kernel}),
        line(&storage[5], "checks", "{d} of {d} passed", .{ facts.passed, facts.checks }),
    };
    var texts: [line_count]screen.Text = undefined;
    texts[0] = .{ .x = 48, .y = 48, .scale = 4, .colour = title_colour, .string = title };
    for (body, texts[1..], 0..) |string, *text, i| text.* = .{
        .x = 48,
        .y = @intCast(144 + 40 * i),
        .scale = 2,
        .colour = body_colour,
        .string = string,
    };
    return texts;
}

fn line(buffer: []u8, comptime name: []const u8, comptime format: []const u8, args: anytype) []const u8 {
    return std.mem.print(buffer, "{s: <10}" ++ format, .{name} ++ args) catch unreachable;
}

test "the example of docs/test-signals.md" {
    var storage: Storage = undefined;
    const texts = compose(.{
        .width = 1280,
        .height = 800,
        .bpp = 32,
        .usable_bytes = (231 << 20) - 1,
        .regions = 19,
        .kernel = 0xffffffff80000000,
        .passed = 14,
        .checks = 14,
    }, &storage);
    const expected = [line_count][]const u8{
        "FIRST LIGHT",
        "screen    1280x800, 32 bpp",
        "memory    230 MiB usable",
        "map       19 regions",
        "kernel    ffffffff80000000",
        "checks    14 of 14 passed",
    };
    for (expected, texts, 0..) |string, text, i| {
        try std.testing.expectEqualStrings(string, text.string);
        try std.testing.expectEqual(48, text.x);
        try std.testing.expectEqual(if (i == 0) 48 else 104 + 40 * i, text.y);
        try std.testing.expectEqual(@as(u32, if (i == 0) 4 else 2), text.scale);
    }
}

test "the longest numbers fit" {
    const max = std.math.maxInt(u64);
    var storage: Storage = undefined;
    _ = compose(.{
        .width = std.math.maxInt(u32),
        .height = std.math.maxInt(u32),
        .bpp = std.math.maxInt(u16),
        .usable_bytes = max,
        .regions = max,
        .kernel = max,
        .passed = max,
        .checks = max,
    }, &storage);
}
