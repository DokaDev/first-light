// SPDX-License-Identifier: GPL-2.0-or-later
//! Draws on a linear framebuffer with 32 bits per pixel and any arrangement of the colours.
const std = @import("std");
const boot = @import("boot_info");
const font = @import("font.zig");

/// 0xRRGGBB
pub const Colour = u24;

pub const Text = struct {
    x: u32,
    y: u32,
    scale: u32,
    colour: Colour,
    string: []const u8,
};

pub const Screen = struct {
    memory: [*]volatile u8,
    size: u64,
    width: u32,
    height: u32,
    pitch: u32,
    red_mask: u32,
    green_mask: u32,
    blue_mask: u32,

    /// `address` is where the framebuffer of `info` is mapped. Null if there is none that
    /// this code can draw on: another pixel size, or lines that overlap.
    pub fn init(info: *const boot.BootInfo, address: u64) ?Screen {
        if (info.flags & boot.flag_framebuffer == 0 or info.fb_bpp != 32) return null;
        if (@as(u64, info.fb_width) * 4 > info.fb_pitch) return null;
        return .{
            .memory = @ptrFromInt(address),
            .size = info.fb_size,
            .width = info.fb_width,
            .height = info.fb_height,
            .pitch = info.fb_pitch,
            .red_mask = info.fb_red_mask,
            .green_mask = info.fb_green_mask,
            .blue_mask = info.fb_blue_mask,
        };
    }

    pub fn fill(self: *const Screen, colour: Colour) void {
        const value = self.pixelValue(colour);
        for (0..self.height) |y| {
            if (y * self.pitch >= self.size) break; // whatever the height says
            for (0..self.width) |x| self.put(x, y, value);
        }
    }

    pub fn fits(self: *const Screen, text: Text) bool {
        return text.x + @as(u64, text.string.len) * font.width * text.scale <= self.width and
            text.y + @as(u64, font.height) * text.scale <= self.height;
    }

    pub fn draw(self: *const Screen, text: Text, background: Colour) void {
        const on = self.pixelValue(text.colour);
        const off = self.pixelValue(background);
        for (text.string, 0..) |character, column| {
            const left = text.x + column * font.width * text.scale;
            for (font.glyph(character), 0..) |row, line| {
                for (0..font.width) |bit| {
                    const value = if (row << @intCast(bit) & 0x80 != 0) on else off;
                    self.square(left + bit * text.scale, text.y + line * text.scale, text.scale, value);
                }
            }
        }
    }

    fn square(self: *const Screen, x: usize, y: usize, side: usize, value: u32) void {
        for (y..y + side) |row| {
            for (x..x + side) |column| self.put(column, row, value);
        }
    }

    /// Ignores everything outside the visible area or the memory.
    fn put(self: *const Screen, x: usize, y: usize, value: u32) void {
        if (x >= self.width or y >= self.height) return;
        const offset = y * self.pitch + x * 4;
        if (offset + 4 > self.size) return;
        const pixel: *align(1) volatile u32 = @ptrCast(self.memory + offset);
        pixel.* = value;
    }

    fn pixelValue(self: *const Screen, colour: Colour) u32 {
        return channel(@truncate(colour >> 16), self.red_mask) |
            channel(@truncate(colour >> 8), self.green_mask) |
            channel(@truncate(colour), self.blue_mask);
    }
};

/// Scales 8 bits to the width of the mask, so that full brightness stays full brightness.
fn channel(level: u8, mask: u32) u32 {
    if (mask == 0) return 0;
    const shift: u5 = @intCast(@ctz(mask));
    const max: u64 = mask >> shift;
    return @intCast((level * max + 127) / 255 << shift);
}

const testing = std.testing;

const test_width = 100;
const test_height = 40;
const test_pitch = test_width * 4 + 24;
/// The last line has no padding, and nothing may be written behind it.
const test_size = test_pitch * test_height - 24;
const guard = 0xee;

fn testInfo(red: u32, green: u32, blue: u32) boot.BootInfo {
    var info = std.mem.zeroes(boot.BootInfo);
    info.flags = boot.flag_framebuffer;
    info.fb_size = test_size;
    info.fb_width = test_width;
    info.fb_height = test_height;
    info.fb_pitch = test_pitch;
    info.fb_bpp = 32;
    info.fb_red_mask = red;
    info.fb_green_mask = green;
    info.fb_blue_mask = blue;
    return info;
}

fn pixelAt(memory: []const u8, x: usize, y: usize) u32 {
    return std.mem.readInt(u32, memory[y * test_pitch + x * 4 ..][0..4], .little);
}

test "text, background and padding with both byte orders" {
    const orders = [_]struct { boot.BootInfo, u32, u32 }{
        .{ testInfo(0xff0000, 0x00ff00, 0x0000ff), 0x102040, 0xc8d4e8 },
        .{ testInfo(0x0000ff, 0x00ff00, 0xff0000), 0x402010, 0xe8d4c8 },
        .{ testInfo(0xff000000, 0x00ff0000, 0x0000ff00), 0x10204000, 0xc8d4e800 },
    };
    for (orders) |order| {
        const info, const background, const foreground = order;
        // One byte off, as nothing promises an aligned address.
        var buffer: [test_size + 65]u8 = @splat(guard);
        const memory = buffer[1..];
        const screen = Screen.init(&info, @intFromPtr(memory)).?;
        screen.fill(0x102040);
        const text: Text = .{ .x = 10, .y = 3, .scale = 2, .colour = 0xc8d4e8, .string = "Fg|" };
        screen.draw(text, 0x102040);

        for (0..test_height) |y| {
            for (0..test_width) |x| {
                var expected = background;
                if (x >= 10 and x < 10 + 3 * 16 and y >= 3 and y < 3 + 32) {
                    const row = font.glyph(text.string[(x - 10) / 16])[(y - 3) / 2];
                    if (row >> @intCast(7 - (x - 10) / 2 % 8) & 1 == 1) expected = foreground;
                }
                try testing.expectEqual(expected, pixelAt(memory, x, y));
            }
            if (y + 1 < test_height)
                try testing.expect(std.mem.allEqual(u8, memory[y * test_pitch + test_width * 4 ..][0..24], guard));
        }
        try testing.expectEqual(guard, buffer[0]);
        try testing.expect(std.mem.allEqual(u8, memory[test_size..], guard));
    }
}

test "drawing over the edge is cut, also by a size that is too small" {
    var info = testInfo(0xff0000, 0x00ff00, 0x0000ff);
    info.fb_size = test_pitch * 20;
    var memory: [test_size]u8 = @splat(guard);
    const screen = Screen.init(&info, @intFromPtr(&memory)).?;
    screen.draw(.{ .x = 90, .y = 10, .scale = 3, .colour = 0xffffff, .string = "##" }, 0);
    screen.draw(.{ .x = 4_000_000_000, .y = 4_000_000_000, .scale = 1, .colour = 0, .string = "#" }, 0);
    try testing.expect(std.mem.allEqual(u8, memory[0 .. test_pitch * 10], guard));
    try testing.expect(std.mem.allEqual(u8, memory[test_pitch * 20 ..], guard));
    for (10..20) |y| {
        const line = memory[y * test_pitch ..][0..test_pitch];
        try testing.expect(std.mem.allEqual(u8, line[0 .. 90 * 4], guard));
        try testing.expect(!std.mem.allEqual(u8, line[90 * 4 ..][0..40], guard));
        try testing.expect(std.mem.allEqual(u8, line[400..], guard));
    }
}

test "what fits" {
    const info = testInfo(0xff0000, 0x00ff00, 0x0000ff);
    const screen = Screen.init(&info, 0x1000).?;
    var text: Text = .{ .x = 4, .y = 8, .scale = 2, .colour = 0, .string = "123456" };
    try testing.expect(screen.fits(text)); // ends exactly at 100, 40
    text.x += 1;
    try testing.expect(!screen.fits(text));
    text.x -= 1;
    text.y += 1;
    try testing.expect(!screen.fits(text));
    text.x = std.math.maxInt(u32);
    try testing.expect(!screen.fits(text));
}

test "other pixel sizes are not drawn on" {
    var info = testInfo(0xf800, 0x07e0, 0x001f);
    info.fb_bpp = 16;
    try testing.expectEqual(null, Screen.init(&info, 0x1000));
    try testing.expectEqual(null, Screen.init(&std.mem.zeroes(boot.BootInfo), 0));
}

test "sizes that make no sense end the drawing early" {
    var info = testInfo(0xff0000, 0x00ff00, 0x0000ff);
    var memory: [test_size + 4]u8 align(4) = @splat(guard);
    info.fb_height = std.math.maxInt(u32);
    Screen.init(&info, @intFromPtr(&memory)).?.fill(0x123456);
    try testing.expect(std.mem.allEqual(u8, memory[test_size..], guard));

    info.fb_width = info.fb_pitch / 4 + 1;
    try testing.expectEqual(null, Screen.init(&info, @intFromPtr(&memory)));
    info.fb_width = std.math.maxInt(u32);
    try testing.expectEqual(null, Screen.init(&info, @intFromPtr(&memory)));
    info.fb_width = 1;
    info.fb_pitch = 0;
    try testing.expectEqual(null, Screen.init(&info, @intFromPtr(&memory)));
}

test "colours scale to the width of the mask" {
    try testing.expectEqual(0x3ff00000, channel(255, 0x3ff00000));
    try testing.expectEqual(0, channel(0, 0x3ff00000));
    try testing.expectEqual(0x1f, channel(255, 0x1f));
    try testing.expectEqual(0x10, channel(128, 0x1f));
    try testing.expectEqual(0xffffffff, channel(255, 0xffffffff));
    try testing.expectEqual(0, channel(255, 0));
}
