// SPDX-License-Identifier: GPL-2.0-or-later
//! Validates the kernel file. The file is untrusted: nothing outside `parse` looks at its
//! headers, and `parse` returns only values that have been checked against each other.
const std = @import("std");
const boot = @import("boot_info");

pub const max_segments = 16;
/// Far above any kernel this loader is meant for; stops a bad size from eating all memory.
pub const max_image_size = 256 * 1024 * 1024;

const file_header_size = 64;
const program_header_size = 56;
const pt_load = 1;
const pf_x = 1;
const pf_w = 2;
const pf_r = 4;

pub const Error = error{
    TruncatedHeader,
    NotElf,
    Not64Bit,
    NotLittleEndian,
    UnknownElfVersion,
    NotFixedAddressExecutable,
    WrongMachine,
    BadHeaderSize,
    BadProgramHeaderSize,
    NoProgramHeaders,
    ProgramHeadersOutsideFile,
    SectionHeadersOutsideFile,
    TooManySegments,
    NoLoadableSegment,
    SegmentOutsideFile,
    SegmentLargerInFileThanInMemory,
    SegmentNotPageAligned,
    BadSegmentAlignment,
    SegmentBelowKernelAddresses,
    SegmentAddressWraps,
    SegmentNotReadable,
    SegmentWritableAndExecutable,
    SegmentsShareAPage,
    ImageTooLarge,
    EntryNotInExecutableSegment,
};

pub const Segment = struct {
    virt: u64,
    file_offset: usize,
    file_size: usize,
    memory_size: u64,
    write: bool,
    execute: bool,

    /// Bytes the segment occupies in whole pages. `parse` made sure that this cannot overflow.
    pub fn mappedSize(self: Segment) u64 {
        return std.mem.alignForward(u64, self.memory_size, boot.page_size);
    }
};

pub const Image = struct {
    entry: u64,
    /// Lowest segment address and the distance to the end of the highest one, in whole pages.
    base: u64,
    size: u64,
    segment_storage: [max_segments]Segment,
    segment_count: usize,

    pub fn segments(self: *const Image) []const Segment {
        return self.segment_storage[0..self.segment_count];
    }

    /// `memory` is where `base` will be mapped. Everything the file does not cover becomes 0.
    pub fn load(self: *const Image, file: []const u8, memory: []u8) void {
        std.debug.assert(memory.len == self.size);
        @memset(memory, 0);
        for (self.segments()) |segment| {
            const start: usize = @intCast(segment.virt - self.base);
            @memcpy(memory[start..][0..segment.file_size], file[segment.file_offset..][0..segment.file_size]);
        }
    }
};

pub fn parse(file: []const u8) Error!Image {
    if (file.len >= 4 and !std.mem.eql(u8, file[0..4], "\x7fELF")) return error.NotElf;
    if (file.len < file_header_size) return error.TruncatedHeader;
    if (file[4] != 2) return error.Not64Bit;
    if (file[5] != 1) return error.NotLittleEndian;
    if (file[6] != 1 or read(u32, file, 20) != 1) return error.UnknownElfVersion;
    if (read(u16, file, 16) != 2) return error.NotFixedAddressExecutable;
    if (read(u16, file, 18) != 62) return error.WrongMachine;
    if (read(u16, file, 52) != file_header_size) return error.BadHeaderSize;

    const header_count = read(u16, file, 56);
    if (header_count == 0) return error.NoProgramHeaders;
    if (read(u16, file, 54) != program_header_size) return error.BadProgramHeaderSize;
    const headers = slice(file, read(u64, file, 32), @as(u64, header_count) * program_header_size) orelse
        return error.ProgramHeadersOutsideFile;

    var image: Image = .{
        .entry = read(u64, file, 24),
        .base = undefined,
        .size = undefined,
        .segment_storage = undefined,
        .segment_count = 0,
    };
    for (0..header_count) |i| {
        const header = headers[i * program_header_size ..][0..program_header_size];
        if (read(u32, header, 0) != pt_load) continue;
        const segment = try parseSegment(file, header) orelse continue;
        for (image.segments()) |other| {
            if (segment.virt < other.virt + other.mappedSize() and
                other.virt < segment.virt + segment.mappedSize()) return error.SegmentsShareAPage;
        }
        if (image.segment_count == max_segments) return error.TooManySegments;
        image.segment_storage[image.segment_count] = segment;
        image.segment_count += 1;
    }
    if (image.segment_count == 0) return error.NoLoadableSegment;

    var base: u64 = std.math.maxInt(u64);
    var end: u64 = 0;
    var entry_found = false;
    for (image.segments()) |segment| {
        base = @min(base, segment.virt);
        end = @max(end, segment.virt + segment.mappedSize());
        if (segment.execute and image.entry >= segment.virt and image.entry - segment.virt < segment.memory_size)
            entry_found = true;
    }
    image.base = base;
    image.size = end - base;
    if (image.size > max_image_size) return error.ImageTooLarge;
    if (!entry_found) return error.EntryNotInExecutableSegment;

    // Loading does not need the section headers. But linkers put them last, so this notices
    // a file that was cut off behind its last segment.
    const sections = read(u64, file, 40);
    if (sections != 0 and slice(file, sections, @as(u64, read(u16, file, 58)) * read(u16, file, 60)) == null)
        return error.SectionHeadersOutsideFile;
    return image;
}

/// Null for a segment that occupies no memory.
fn parseSegment(file: []const u8, header: *const [program_header_size]u8) Error!?Segment {
    const flags = read(u32, header, 4);
    const offset = read(u64, header, 8);
    const virt = read(u64, header, 16);
    const file_size = read(u64, header, 32);
    const memory_size = read(u64, header, 40);
    const alignment = read(u64, header, 48);

    if (file_size > memory_size) return error.SegmentLargerInFileThanInMemory;
    if (memory_size == 0) return null;
    if (slice(file, offset, file_size) == null) return error.SegmentOutsideFile;
    if (virt < boot.min_kernel_address) return error.SegmentBelowKernelAddresses;
    if (virt % boot.page_size != 0) return error.SegmentNotPageAligned;
    // Room for rounding up to a whole page, so that no later sum of address and size wraps.
    const end = std.math.add(u64, virt, memory_size) catch return error.SegmentAddressWraps;
    if (end > std.math.maxInt(u64) - boot.page_size) return error.SegmentAddressWraps;
    if (alignment > 1 and (!std.math.isPowerOfTwo(alignment) or offset % alignment != virt % alignment))
        return error.BadSegmentAlignment;
    // Pages cannot be made write-only or execute-only, so such a request cannot be honoured.
    if (flags & pf_r == 0) return error.SegmentNotReadable;
    if (flags & pf_w != 0 and flags & pf_x != 0) return error.SegmentWritableAndExecutable;
    return .{
        .virt = virt,
        .file_offset = @intCast(offset),
        .file_size = @intCast(file_size),
        .memory_size = memory_size,
        .write = flags & pf_w != 0,
        .execute = flags & pf_x != 0,
    };
}

fn read(comptime T: type, bytes: []const u8, offset: usize) T {
    return std.mem.readInt(T, bytes[offset..][0..@sizeOf(T)], .little);
}

fn slice(file: []const u8, offset: u64, length: u64) ?[]const u8 {
    if (offset > file.len or length > file.len - offset) return null;
    return file[@intCast(offset)..][0..@intCast(length)];
}

const testing = std.testing;

const TestSegment = struct {
    flags: u32 = pf_r,
    offset: u64 = 0x1000,
    virt: u64 = boot.min_kernel_address,
    file_size: u64 = 0x10,
    memory_size: u64 = 0x10,
    alignment: u64 = 0x1000,
    kind: u32 = pt_load,
};

const test_file_size = 0x5000;

fn testFile(segments: []const TestSegment, entry: u64) [test_file_size]u8 {
    var file: [test_file_size]u8 = undefined;
    for (&file, 0..) |*byte, i| byte.* = @truncate(i *% 7 +% i / 256);
    @memset(file[0..file_header_size], 0);
    @memcpy(file[0..7], "\x7fELF\x02\x01\x01");
    put(u16, &file, 16, 2);
    put(u16, &file, 18, 62);
    put(u32, &file, 20, 1);
    put(u64, &file, 24, entry);
    put(u64, &file, 32, file_header_size);
    put(u16, &file, 52, file_header_size);
    put(u16, &file, 54, program_header_size);
    put(u16, &file, 56, @intCast(segments.len));
    for (segments, 0..) |segment, i| {
        const at = file_header_size + i * program_header_size;
        put(u32, &file, at, segment.kind);
        put(u32, &file, at + 4, segment.flags);
        put(u64, &file, at + 8, segment.offset);
        put(u64, &file, at + 16, segment.virt);
        put(u64, &file, at + 24, 0);
        put(u64, &file, at + 32, segment.file_size);
        put(u64, &file, at + 40, segment.memory_size);
        put(u64, &file, at + 48, segment.alignment);
    }
    return file;
}

fn put(comptime T: type, file: []u8, offset: usize, value: T) void {
    std.mem.writeInt(T, file[offset..][0..@sizeOf(T)], value, .little);
}

const kernel_base = boot.min_kernel_address;
const good_segments = [_]TestSegment{
    .{ .flags = pf_r | pf_x, .file_size = 0x1000, .memory_size = 0x1000 },
    .{ .offset = 0x2000, .virt = kernel_base + 0x1000, .file_size = 0x123, .memory_size = 0x123 },
    .{ .flags = pf_r | pf_w, .offset = 0x3000, .virt = kernel_base + 0x2000, .file_size = 0x10, .memory_size = 0x2001 },
};

test "a good file is accepted and loaded with the rest zeroed" {
    const file = testFile(&good_segments, kernel_base + 0x20);
    const image = try parse(&file);
    try testing.expectEqual(3, image.segments().len);
    try testing.expectEqual(kernel_base, image.base);
    try testing.expectEqual(0x5000, image.size);
    try testing.expect(image.segments()[0].execute and !image.segments()[0].write);
    try testing.expect(!image.segments()[1].execute and !image.segments()[1].write);
    try testing.expect(!image.segments()[2].execute and image.segments()[2].write);

    var memory: [0x5000]u8 = @splat(0xaa);
    image.load(&file, &memory);
    try testing.expectEqualSlices(u8, file[0x1000..0x2000], memory[0..0x1000]);
    try testing.expectEqualSlices(u8, file[0x2000..0x2123], memory[0x1000..0x1123]);
    try testing.expect(std.mem.allEqual(u8, memory[0x1123..0x2000], 0));
    try testing.expectEqualSlices(u8, file[0x3000..0x3010], memory[0x2000..0x2010]);
    try testing.expect(std.mem.allEqual(u8, memory[0x2010..], 0));
}

test "segments may come in any order, others and empty ones are ignored" {
    const file = testFile(&.{
        .{ .kind = 6, .virt = 0, .offset = std.math.maxInt(u64) },
        .{ .virt = kernel_base + 0x3000 },
        .{ .virt = 1, .file_size = 0, .memory_size = 0 },
        .{ .flags = pf_r | pf_x, .virt = kernel_base + 0x1000 },
    }, kernel_base + 0x1000);
    const image = try parse(&file);
    try testing.expectEqual(2, image.segments().len);
    try testing.expectEqual(kernel_base + 0x1000, image.base);
    try testing.expectEqual(0x3000, image.size);
}

test "damaged file headers" {
    const good = testFile(&good_segments, kernel_base);
    const Damage = struct { u16, u8, Error };
    const cases = [_]Damage{
        .{ 0, 'E', error.NotElf },
        .{ 4, 1, error.Not64Bit },
        .{ 5, 2, error.NotLittleEndian },
        .{ 6, 0, error.UnknownElfVersion },
        .{ 16, 3, error.NotFixedAddressExecutable },
        .{ 18, 183, error.WrongMachine },
        .{ 20, 2, error.UnknownElfVersion },
        .{ 52, 52, error.BadHeaderSize },
        .{ 54, 32, error.BadProgramHeaderSize },
        .{ 56, 0, error.NoProgramHeaders },
        .{ 33, 0xff, error.ProgramHeadersOutsideFile },
        .{ 39, 0xff, error.ProgramHeadersOutsideFile },
    };
    for (cases) |case| {
        var file = good;
        file[case[0]] = case[1];
        try testing.expectError(case[2], parse(&file));
    }
    var sections = good;
    put(u64, &sections, 40, test_file_size - 128);
    put(u16, &sections, 58, 64);
    put(u16, &sections, 60, 2);
    _ = try parse(&sections);
    try testing.expectError(error.SectionHeadersOutsideFile, parse(sections[0 .. test_file_size - 1]));
    var wrapping = good;
    put(u64, &wrapping, 32, std.math.maxInt(u64) - 15);
    try testing.expectError(error.ProgramHeadersOutsideFile, parse(&wrapping));
}

test "every truncation is an error, never a crash" {
    const good = testFile(&good_segments, kernel_base);
    // The last file byte used by a segment is at 0x3010.
    for (0..0x3010) |length| {
        if (parse(good[0..length])) |_| return error.TestUnexpectedResult else |_| {}
    }
    _ = try parse(good[0..0x3010]);
    try testing.expectError(error.TruncatedHeader, parse(good[0..0]));
    try testing.expectError(error.TruncatedHeader, parse(good[0..63]));
    try testing.expectError(error.ProgramHeadersOutsideFile, parse(good[0..200]));
    try testing.expectError(error.SegmentOutsideFile, parse(good[0..0x3000]));
}

test "damaged segments" {
    const max = std.math.maxInt(u64);
    const Case = struct { TestSegment, Error };
    const cases = [_]Case{
        .{ .{ .flags = pf_r | pf_w | pf_x }, error.SegmentWritableAndExecutable },
        .{ .{ .flags = pf_w }, error.SegmentNotReadable },
        .{ .{ .flags = pf_x }, error.SegmentNotReadable },
        .{ .{ .virt = kernel_base + 0x1008 }, error.SegmentNotPageAligned },
        .{ .{ .virt = kernel_base - 0x1000 }, error.SegmentBelowKernelAddresses },
        .{ .{ .virt = 0x200000 }, error.SegmentBelowKernelAddresses },
        .{ .{ .file_size = 0x11 }, error.SegmentLargerInFileThanInMemory },
        .{ .{ .offset = test_file_size }, error.SegmentOutsideFile },
        .{ .{ .offset = max - 0xfff }, error.SegmentOutsideFile },
        .{ .{ .file_size = max, .memory_size = max }, error.SegmentOutsideFile },
        .{ .{ .memory_size = max }, error.SegmentAddressWraps },
        .{ .{ .memory_size = 1 << 40 }, error.SegmentAddressWraps },
        .{ .{ .virt = max - 0xfff, .memory_size = 0x1000 }, error.SegmentAddressWraps },
        .{ .{ .virt = max - 0x1fff, .memory_size = 0x1000 }, error.SegmentAddressWraps },
        .{ .{ .memory_size = max_image_size }, error.ImageTooLarge },
        .{ .{ .alignment = 3 }, error.BadSegmentAlignment },
        .{ .{ .alignment = 0x2000, .offset = 0x1000, .virt = kernel_base + 0x2000 }, error.BadSegmentAlignment },
        .{ .{ .virt = kernel_base }, error.SegmentsShareAPage },
    };
    for (cases) |case| {
        var bad = case[0];
        // The first segment sits at `kernel_base`; keep the default of the bad one clear of it.
        if (bad.virt == kernel_base and case[1] != error.SegmentsShareAPage) bad.virt = kernel_base + 0x1000;
        const file = testFile(&.{ .{ .flags = pf_r | pf_x }, bad }, kernel_base);
        try testing.expectError(case[1], parse(&file));
    }
    // One byte into the page that the first segment ends in.
    const shared = testFile(&.{
        .{ .flags = pf_r | pf_x, .virt = kernel_base, .memory_size = 0x1001 },
        .{ .virt = kernel_base + 0x1000 },
    }, kernel_base);
    try testing.expectError(error.SegmentsShareAPage, parse(&shared));
}

test "entry point and segment count" {
    for ([_]u64{ 0, kernel_base - 1, kernel_base + 0x1000, kernel_base + 0x2000, std.math.maxInt(u64) }) |entry| {
        const file = testFile(&good_segments, entry);
        try testing.expectError(error.EntryNotInExecutableSegment, parse(&file));
    }
    var many: [max_segments + 1]TestSegment = undefined;
    for (&many, 0..) |*segment, i| segment.* = .{ .flags = pf_r | pf_x, .virt = kernel_base + i * 0x1000 };
    const too_many = testFile(&many, kernel_base);
    try testing.expectError(error.TooManySegments, parse(&too_many));
    const enough = testFile(many[0..max_segments], kernel_base);
    try testing.expectEqual(max_segments, (try parse(&enough)).segments().len);
    const none = testFile(&.{.{ .kind = 4 }}, kernel_base);
    try testing.expectError(error.NoLoadableSegment, parse(&none));
}
