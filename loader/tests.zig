// SPDX-License-Identifier: GPL-2.0-or-later
//! The parts of the loader that need no firmware.
test {
    _ = @import("elf.zig");
    _ = @import("memory_map.zig");
    _ = @import("paging.zig");
    _ = @import("framebuffer.zig");
    _ = @import("fuzz_test.zig");
}
