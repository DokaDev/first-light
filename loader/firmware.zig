// SPDX-License-Identifier: GPL-2.0-or-later
//! Everything the loader asks of the firmware.
const std = @import("std");
const uefi = std.os.uefi;
const boot = @import("boot_info");
const console = @import("console.zig");
const cpu = @import("cpu.zig");
const fb = @import("framebuffer.zig");

const BootServices = uefi.tables.BootServices;
const ConfigurationTable = uefi.tables.ConfigurationTable;
const MemoryDescriptor = uefi.tables.MemoryDescriptor;
const protocol = uefi.protocol;

/// From the first ExitBootServices call on, whether it succeeds or not, the firmware may be
/// half shut down. Only the memory services may still be called.
pub var exit_attempted = false;

pub const Memory = []align(boot.page_size) u8;

/// Whole pages of LoaderData, which the kernel will see as BootloaderReclaimable.
pub fn allocate(services: *BootServices, bytes: u64) !Memory {
    const pages = std.math.divCeil(u64, @max(bytes, 1), boot.page_size) catch unreachable;
    return std.mem.sliceAsBytes(try services.allocatePages(.any, .loader_data, @intCast(pages)));
}

pub fn free(services: *BootServices, memory: Memory) void {
    services.freePages(@ptrCast(memory)) catch {};
}

pub const File = struct {
    memory: Memory,
    size: usize,

    pub fn bytes(self: File) []const u8 {
        return self.memory[0..self.size];
    }
};

const max_file_size = 256 * 1024 * 1024;

/// Some firmware fails when it is asked for a large file in one piece.
const max_read = 1024 * 1024;

/// Reads a file from the volume this program was started from.
pub fn readFile(services: *BootServices, path: [*:0]const u16) !File {
    const image = try services.handleProtocol(protocol.LoadedImage, uefi.handle) orelse
        return error.NoLoadedImageProtocol;
    const device = image.device_handle orelse return error.NoBootDevice;
    const volume = try services.handleProtocol(protocol.SimpleFileSystem, device) orelse
        return error.NoFileSystemOnBootDevice;
    const root = try volume.openVolume();
    defer root.close() catch {};
    const file = try root.open(path, .read, .{});
    defer file.close() catch {};

    var info_buffer: [512]u8 align(8) = undefined;
    const info = try file.getInfo(.file, &info_buffer);
    if (info.attribute.directory) return error.IsADirectory;
    if (info.file_size > max_file_size) return error.FileTooLarge;
    const size: usize = @intCast(info.file_size);

    const memory = try allocate(services, size);
    errdefer free(services, memory);
    var done: usize = 0;
    while (done < size) {
        const count = try file.read(memory[done..@min(size, done + max_read)]);
        if (count == 0) return error.FileShorterThanItsSize;
        done += count;
    }
    return .{ .memory = memory, .size = size };
}

/// A display whose pixels can be reached through memory, in the mode it is in; changing that
/// is the kernel's decision. Preferably one that shows the text of the firmware, because
/// a graphics card without a monitor can have a framebuffer too. Null if there is none.
pub fn framebuffer(services: *BootServices) ?fb.Framebuffer {
    const handles = (services.locateHandleBuffer(.{ .by_protocol = &protocol.GraphicsOutput.guid }) catch
        null) orelse return null;
    defer services.freePool(@ptrCast(handles.ptr)) catch {};
    var first: ?fb.Framebuffer = null;
    var reason: []const u8 = "PixelBltOnly";
    for (handles) |handle| {
        const graphics = (services.handleProtocol(protocol.GraphicsOutput, handle) catch null) orelse continue;
        const described = describe(graphics.mode) catch |err| {
            reason = @errorName(err);
            continue;
        };
        const usable = described orelse continue;
        if (isConsole(services, handle)) return usable;
        if (first == null) first = usable;
    }
    if (first == null)
        console.print("loader: no framebuffer on {d} graphics outputs: {s}\r\n", .{ handles.len, reason });
    return first;
}

/// Only a mark on the handle. Firmware may install it without an interface, and then
/// `handleProtocol` returns null as if it were not there.
const ConsoleOutDevice = opaque {
    pub const guid: uefi.Guid = .{
        .time_low = 0xd3b36f2c,
        .time_mid = 0xd551,
        .time_high_and_version = 0x11d4,
        .clock_seq_high_and_reserved = 0x9a,
        .clock_seq_low = 0x46,
        .node = .{ 0x00, 0x90, 0x27, 0x3f, 0xc1, 0x4d },
    };
};

fn isConsole(services: *BootServices, handle: uefi.Handle) bool {
    _ = services.openProtocol(ConsoleOutDevice, handle, .{
        .test_protocol = .{ .agent = uefi.handle, .controller = null },
    }) catch return false;
    return true;
}

fn describe(mode: *const protocol.GraphicsOutput.Mode) fb.Error!?fb.Framebuffer {
    const info = mode.info;
    return fb.describe(.{
        .width = info.horizontal_resolution,
        .height = info.vertical_resolution,
        // Read as a number: std declares an exhaustive enum, but the value is the firmware's.
        .format = @as(*const u32, @ptrCast(&info.pixel_format)).*,
        .red_mask = info.pixel_information.red_mask,
        .green_mask = info.pixel_information.green_mask,
        .blue_mask = info.pixel_information.blue_mask,
        .reserved_mask = info.pixel_information.reserved_mask,
        .pixels_per_line = info.pixels_per_scan_line,
        .base = mode.frame_buffer_base,
        .size = mode.frame_buffer_size,
    });
}

/// Physical address of the ACPI root pointer, 0 if there is none.
pub fn findRsdp() u64 {
    const table = uefi.system_table;
    const entries = table.configuration_table[0..table.number_of_table_entries];
    // The 2.0 entry leads to the 64-bit XSDT; firmware often offers the old one as well.
    for ([_]uefi.Guid{ ConfigurationTable.acpi_20_table_guid, ConfigurationTable.acpi_10_table_guid }) |guid| {
        for (entries) |entry| {
            if (entry.vendor_guid.eql(guid)) return @intFromPtr(entry.vendor_table);
        }
    }
    return 0;
}

pub const MemoryMap = struct {
    raw: []const u8,
    descriptor_size: usize,
    descriptor_version: u32,

    fn of(map: uefi.tables.MemoryMapSlice) MemoryMap {
        return .{
            .raw = map.ptr[0 .. map.info.len * map.info.descriptor_size],
            .descriptor_size = map.info.descriptor_size,
            .descriptor_version = map.info.descriptor_version,
        };
    }
};

const max_exit_attempts = 16;

pub fn memoryMap(services: *const BootServices, buffer: Memory) !MemoryMap {
    return .of(try services.getMemoryMap(buffer));
}

/// Leaves the firmware and returns the final memory map. An error means that nothing has
/// happened yet and it may still be reported. After the first attempt there is no way back:
/// a firmware that keeps refusing ends in a halt.
pub fn exitBootServices(services: *BootServices, buffer: Memory) !MemoryMap {
    for (0..max_exit_attempts) |_| {
        const map = services.getMemoryMap(buffer) catch |err| {
            if (!exit_attempted) return err;
            cpu.halt();
        };
        exit_attempted = true;
        services.exitBootServices(uefi.handle, map.info.key) catch |err| switch (err) {
            // The key is stale: the map changed after it was read, for example in a timer.
            error.InvalidParameter => continue,
            else => cpu.halt(),
        };
        return .of(map);
    }
    cpu.halt();
}
