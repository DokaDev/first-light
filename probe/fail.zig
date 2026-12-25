// SPDX-License-Identifier: GPL-2.0-or-later
const cpu = @import("cpu.zig");
const serial = @import("serial.zig");

// In .data on purpose, like everything on this path: .bss may be what is broken, and a
// fault while reporting a fault would end in a silent reset.
var stopping linksection(".data") = false;

/// The end for everything that makes going on pointless.
pub fn stop(comptime format: []const u8, args: anytype) noreturn {
    // A second failure while reporting the first one.
    if (stopping) cpu.exit(.failure);
    stopping = true;
    serial.ensureInit();
    // The line before may be unfinished.
    serial.print("\nPANIC " ++ format ++ "\n", args);
    cpu.exit(.failure);
}
