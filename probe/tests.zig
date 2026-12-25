// SPDX-License-Identifier: GPL-2.0-or-later
//! The parts of the probe that do not touch the hardware.
test {
    _ = @import("checks_test.zig");
    _ = @import("first_screen.zig");
    _ = @import("font.zig");
    _ = @import("page_walk.zig");
    _ = @import("screen.zig");
}
