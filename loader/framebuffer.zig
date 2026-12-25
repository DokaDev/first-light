// SPDX-License-Identifier: GPL-2.0-or-later
//! Describes the current video mode in the terms of docs/boot-info.md.
const std = @import("std");

/// What the Graphics Output Protocol reports. Plain integers: an unknown pixel format from
/// the firmware must be an error here, not an invalid enum value.
pub const Mode = struct {
    width: u32,
    height: u32,
    format: u32,
    red_mask: u32,
    green_mask: u32,
    blue_mask: u32,
    reserved_mask: u32,
    pixels_per_line: u32,
    base: u64,
    size: u64,
};

pub const Framebuffer = struct {
    addr: u64,
    size: u64,
    width: u32,
    height: u32,
    pitch: u32,
    bpp: u16,
    red_mask: u32,
    green_mask: u32,
    blue_mask: u32,
};

pub const Error = error{
    UnknownPixelFormat,
    BadPixelMasks,
    BadFramebufferGeometry,
};

/// Null if the mode has no framebuffer in memory (PixelBltOnly).
pub fn describe(mode: Mode) Error!?Framebuffer {
    var result: Framebuffer = .{
        .addr = mode.base,
        .size = mode.size,
        .width = mode.width,
        .height = mode.height,
        .pitch = undefined,
        .bpp = 32,
        .red_mask = 0x0000ff,
        .green_mask = 0x00ff00,
        .blue_mask = 0xff0000,
    };
    switch (mode.format) {
        0 => {},
        1 => std.mem.swap(u32, &result.red_mask, &result.blue_mask),
        2 => {
            const masks = [_]u32{ mode.red_mask, mode.green_mask, mode.blue_mask, mode.reserved_mask };
            var all: u32 = 0;
            for (masks) |mask| {
                if (all & mask != 0) return error.BadPixelMasks;
                all |= mask;
            }
            if (masks[0] == 0 or masks[1] == 0 or masks[2] == 0) return error.BadPixelMasks;
            // The highest used bit tells the size of a pixel.
            result.bpp = std.mem.alignForward(u16, 32 - @as(u16, @clz(all)), 8);
            result.red_mask = mode.red_mask;
            result.green_mask = mode.green_mask;
            result.blue_mask = mode.blue_mask;
        },
        3 => return null,
        else => return error.UnknownPixelFormat,
    }
    result.pitch = std.math.mul(u32, mode.pixels_per_line, result.bpp / 8) catch
        return error.BadFramebufferGeometry;
    if (mode.base == 0 or mode.width == 0 or mode.height == 0 or
        mode.pixels_per_line < mode.width or
        @as(u64, result.pitch) * mode.height > mode.size or
        mode.size > std.math.maxInt(u64) - mode.base) return error.BadFramebufferGeometry;
    return result;
}

const testing = std.testing;

const test_mode: Mode = .{
    .width = 1280,
    .height = 800,
    .format = 1,
    .red_mask = 0,
    .green_mask = 0,
    .blue_mask = 0,
    .reserved_mask = 0,
    .pixels_per_line = 1344,
    .base = 0x80000000,
    .size = 1344 * 4 * 800,
};

test "the two fixed formats" {
    const bgr = (try describe(test_mode)).?;
    try testing.expectEqual(Framebuffer{
        .addr = 0x80000000,
        .size = 1344 * 4 * 800,
        .width = 1280,
        .height = 800,
        .pitch = 1344 * 4,
        .bpp = 32,
        .red_mask = 0xff0000,
        .green_mask = 0x00ff00,
        .blue_mask = 0x0000ff,
    }, bgr);
    var mode = test_mode;
    mode.format = 0;
    const rgb = (try describe(mode)).?;
    try testing.expectEqual(0x0000ff, rgb.red_mask);
    try testing.expectEqual(0x00ff00, rgb.green_mask);
    try testing.expectEqual(0xff0000, rgb.blue_mask);
}

test "bit masks" {
    var mode = test_mode;
    mode.format = 2;
    try testing.expectError(error.BadPixelMasks, describe(mode));
    mode.red_mask = 0xf800;
    mode.green_mask = 0x07e0;
    mode.blue_mask = 0x001f;
    const high_colour = (try describe(mode)).?;
    try testing.expectEqual(16, high_colour.bpp);
    try testing.expectEqual(1344 * 2, high_colour.pitch);
    try testing.expectEqual(0xf800, high_colour.red_mask);
    mode.reserved_mask = 0xff000000;
    try testing.expectEqual(32, (try describe(mode)).?.bpp);
    mode.red_mask = 0x0020;
    try testing.expectError(error.BadPixelMasks, describe(mode));
}

test "no usable framebuffer" {
    var mode = test_mode;
    mode.format = 3;
    try testing.expectEqual(null, try describe(mode));
    mode.format = 4;
    try testing.expectError(error.UnknownPixelFormat, describe(mode));

    const Field = std.meta.FieldEnum(Mode);
    const cases = [_]struct { Field, u32 }{
        .{ .width, 0 },                 .{ .width, 1345 },              .{ .height, 0 },
        .{ .height, 801 },              .{ .pixels_per_line, 1 << 30 }, .{ .base, 0 },
        .{ .size, 1344 * 4 * 800 - 1 },
    };
    inline for (cases) |case| {
        var bad = test_mode;
        @field(bad, @tagName(case[0])) = case[1];
        try testing.expectError(error.BadFramebufferGeometry, describe(bad));
    }
}
