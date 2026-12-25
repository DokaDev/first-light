// SPDX-License-Identifier: GPL-2.0-or-later
//! Reads the MemoryRegion array of the handoff.
const std = @import("std");
const boot = @import("boot_info");
const Region = boot.MemoryRegion;

pub const Regions = struct {
    bytes: []const u8,
    stride: usize,

    pub fn count(self: Regions) usize {
        return self.bytes.len / self.stride;
    }

    pub fn at(self: Regions, index: usize) Region {
        const region: *align(1) const Region = @ptrCast(self.bytes[index * self.stride ..][0..@sizeOf(Region)]);
        return region.*;
    }

    /// Bytes from `address` to the end of the region of one of these kinds that holds it.
    /// 0 if there is none. Does not rely on the order, which may be the thing that is wrong.
    pub fn extent(self: Regions, address: u64, kinds: []const u32) u64 {
        for (0..self.count()) |i| {
            const region = self.at(i);
            if (address < region.base or address - region.base >= region.length) continue;
            if (std.mem.findScalar(u32, kinds, region.kind) != null)
                return region.length - (address - region.base);
        }
        return 0;
    }

    pub const Place = struct {
        /// Null outside all regions.
        kind: ?u32,
        /// Bytes from the address for which the answer stays the same.
        left: u64,
    };

    pub fn locate(self: Regions, address: u64) Place {
        var gap: u64 = std.math.maxInt(u64) - address;
        for (0..self.count()) |i| {
            const region = self.at(i);
            if (address >= region.base and address - region.base < region.length)
                return .{ .kind = region.kind, .left = region.length - (address - region.base) };
            if (region.base > address and region.length > 0) gap = @min(gap, region.base - address);
        }
        return .{ .kind = null, .left = gap };
    }

    pub fn covers(self: Regions, base: u64, length: u64, kinds: []const u32) bool {
        var done: u64 = 0;
        while (done < length) {
            const step = self.extent(base +| done, kinds);
            if (step == 0) return false;
            done +|= step;
        }
        return true;
    }

    /// The first region of one of these kinds that shares memory with the range.
    pub fn overlapping(self: Regions, base: u64, length: u64, kinds: []const u32) ?Region {
        for (0..self.count()) |i| {
            const region = self.at(i);
            if (region.base < base +| length and base < region.base +| region.length and
                std.mem.findScalar(u32, kinds, region.kind) != null) return region;
        }
        return null;
    }

    pub fn total(self: Regions, kind: u32) u64 {
        var sum: u64 = 0;
        for (0..self.count()) |i| {
            const region = self.at(i);
            if (region.kind == kind) sum +|= region.length;
        }
        return sum;
    }
};
