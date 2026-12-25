// SPDX-License-Identifier: GPL-2.0-or-later
//! Text on the UEFI console. Must not be used after the first ExitBootServices call.
const std = @import("std");
const uefi = std.os.uefi;

const max_length = 256;

/// ASCII only. Longer text is cut; output errors are ignored, there is nowhere to report them.
pub fn print(comptime format: []const u8, args: anytype) void {
    const out = uefi.system_table.con_out orelse return;
    var ascii: [max_length]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&ascii);
    writer.print(format, args) catch {};
    var wide: [max_length:0]u16 = undefined;
    const text = writer.buffered();
    for (text, wide[0..text.len]) |byte, *unit| unit.* = byte;
    wide[text.len] = 0;
    _ = out.outputString(&wide) catch {};
}
