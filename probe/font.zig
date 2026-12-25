// SPDX-License-Identifier: GPL-2.0-or-later
//! Printable ASCII from the BDF source of the font, converted while compiling.
const std = @import("std");

pub const width = 8;
pub const height = 16;

const first = ' ';
const last = '~';

/// One byte per row, leftmost pixel in the highest bit.
pub const Glyph = [height]u8;

const glyphs: [last - first + 1]Glyph = blk: {
    @setEvalBranchQuota(2_000_000);
    break :blk parse(@embedFile("spleen-8x16.bdf")) catch |err|
        @compileError("spleen-8x16.bdf: " ++ @errorName(err));
};

/// Characters outside printable ASCII are shown as a question mark.
pub fn glyph(character: u8) *const Glyph {
    return &glyphs[(if (character >= first and character <= last) character else '?') - first];
}

const Error = error{ BadNumber, UnexpectedGlyphSize, TruncatedGlyph, MissingGlyph };

fn parse(source: []const u8) Error![last - first + 1]Glyph {
    var result: [last - first + 1]Glyph = undefined;
    var found = 0;
    var code: usize = 0;
    var lines = std.mem.splitScalar(u8, source, '\n');
    // Stops as soon as all are found: the file goes on with a thousand other characters.
    while (found < result.len) {
        const line = lines.next() orelse return error.MissingGlyph;
        if (std.mem.startsWith(u8, line, "ENCODING ")) {
            code = std.fmt.parseInt(usize, line["ENCODING ".len..], 10) catch return error.BadNumber;
        } else if (std.mem.startsWith(u8, line, "BBX ")) {
            if (!std.mem.eql(u8, line, "BBX 8 16 0 -4")) return error.UnexpectedGlyphSize;
        } else if (std.mem.eql(u8, line, "BITMAP") and code >= first and code <= last) {
            for (&result[code - first]) |*row| {
                const digits = lines.next() orelse return error.TruncatedGlyph;
                if (digits.len != 2) return error.TruncatedGlyph;
                row.* = std.fmt.parseInt(u8, digits, 16) catch return error.BadNumber;
            }
            found += 1;
        }
    }
    return result;
}

test "glyphs match the source file" {
    const source = @embedFile("spleen-8x16.bdf");
    for (first..last + 1) |code| {
        var header: [32]u8 = undefined;
        const start = std.mem.indexOf(u8, source, try std.mem.print(&header, "\nENCODING {d}\n", .{code})).?;
        const bitmap = std.mem.indexOfPos(u8, source, start, "BITMAP\n").? + "BITMAP\n".len;
        for (glyph(@intCast(code)), 0..) |row, i| {
            var digits: [2]u8 = undefined;
            try std.testing.expectEqualStrings(
                source[bitmap + i * 3 ..][0..2],
                try std.mem.print(&digits, "{X:0>2}", .{row}),
            );
        }
    }
    try std.testing.expectEqual(glyph('?'), glyph(0x80));
    try std.testing.expectEqual(glyph('?'), glyph('\n'));
}
