// SPDX-License-Identifier: GPL-2.0-or-later
//! What docs/test-signals.md puts on the screen.
const std = @import("std");
const font = @import("font.zig");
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
    checks: usize,
    /// Names of the checks that failed.
    failed: []const []const u8,
};

const margin = 48;
const body_scale = 2;
const body_lines = 6;
/// Every number at its longest still fits.
const line_size = 64;

pub const Storage = struct {
    lines: [body_lines][line_size]u8,
    texts: [1 + body_lines]screen.Text,
};

/// The last line is there only if a check failed.
pub fn compose(facts: Facts, storage: *Storage) []const screen.Text {
    const lines = &storage.lines;
    const body = [body_lines][]const u8{
        line(&lines[0], "screen", "{d}x{d}, {d} bpp", .{ facts.width, facts.height, facts.bpp }),
        line(&lines[1], "memory", "{d} MiB usable", .{facts.usable_bytes >> 20}),
        line(&lines[2], "map", "{d} regions", .{facts.regions}),
        line(&lines[3], "kernel", "{x:0>16}", .{facts.kernel}),
        line(&lines[4], "checks", "{d} of {d} passed", .{ facts.checks - facts.failed.len, facts.checks }),
        failedLine(&lines[5], facts),
    };
    const texts = &storage.texts;
    texts[0] = .{ .x = margin, .y = 48, .scale = 4, .colour = title_colour, .string = "FIRST LIGHT" };
    for (body, texts[1..], 0..) |string, *text, i| text.* = .{
        .x = margin,
        .y = @intCast(144 + 40 * i),
        .scale = body_scale,
        .colour = body_colour,
        .string = string,
    };
    return if (facts.failed.len == 0) texts[0..body_lines] else texts;
}

/// Cut to what fits on the screen, because a line that is too long is not drawn at all.
fn failedLine(buffer: *[line_size]u8, facts: Facts) []const u8 {
    const columns = (facts.width -| margin) / (font.width * body_scale);
    var writer: std.Io.Writer = .fixed(buffer[0..@min(buffer.len, columns)]);
    writer.print("{s: <9}", .{"failed"}) catch {};
    for (facts.failed) |name| writer.print(" {s}", .{name}) catch break;
    return std.mem.trimEnd(u8, writer.buffered(), " ");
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
        .checks = 14,
        .failed = &.{},
    }, &storage);
    const expected = [_][]const u8{
        "FIRST LIGHT",
        "screen    1280x800, 32 bpp",
        "memory    230 MiB usable",
        "map       19 regions",
        "kernel    ffffffff80000000",
        "checks    14 of 14 passed",
    };
    try std.testing.expectEqual(expected.len, texts.len);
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
        .checks = max,
        .failed = &.{},
    }, &storage);
}

test "the names of the failed checks" {
    const names = [_][]const u8{ "stack", "kernel_pages", "direct_map", "framebuffer", "memory_kinds" };
    const Case = struct { width: u32, failed: usize, expected: []const u8 };
    for ([_]Case{
        .{ .width = 1280, .failed = 1, .expected = "failed    stack" },
        .{ .width = 1280, .failed = 2, .expected = "failed    stack kernel_pages" },
        // 64 characters, the size of a line.
        .{ .width = 1280, .failed = 5, .expected = "failed    stack kernel_pages direct_map framebuffer memory_kinds"[0..64] },
        // (800 - 48) / 16 characters fit on this screen, (640 - 48) / 16 on that.
        .{ .width = 800, .failed = 5, .expected = "failed    stack kernel_pages direct_map framebuffer"[0..47] },
        .{ .width = 640, .failed = 5, .expected = "failed    stack kernel_pages direct_m" },
    }) |case| {
        var storage: Storage = undefined;
        const texts = compose(.{
            .width = case.width,
            .height = 800,
            .bpp = 32,
            .usable_bytes = 0,
            .regions = 0,
            .kernel = 0,
            .checks = 14,
            .failed = names[0..case.failed],
        }, &storage);
        try std.testing.expectEqual(1 + body_lines, texts.len);
        const last = texts[texts.len - 1];
        try std.testing.expectEqualStrings(case.expected, last.string);
        try std.testing.expectEqual(344, last.y);
        try std.testing.expect(last.x + last.string.len * 16 <= case.width);
    }
    // No room for a single character is not an error either.
    var buffer: [line_size]u8 = undefined;
    var facts: Facts = undefined;
    facts.width = 10;
    facts.failed = &names;
    try std.testing.expectEqualStrings("", failedLine(&buffer, facts));
}
