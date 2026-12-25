// SPDX-License-Identifier: GPL-2.0-or-later
//! UEFI bootloader. The order of the steps follows docs/boot-info.md section 6.
const std = @import("std");
const uefi = std.os.uefi;
const boot = @import("boot_info");
const console = @import("console.zig");
const cpu = @import("cpu.zig");
const elf = @import("elf.zig");
const firmware = @import("firmware.zig");
const fb = @import("framebuffer.zig");
const memory_map = @import("memory_map.zig");
const paging = @import("paging.zig");

const BootServices = uefi.tables.BootServices;
const Memory = firmware.Memory;

const kernel_path = std.unicode.utf8ToUtf16LeStringLiteral("\\boot\\kernel.elf");

/// One page more than promised, so that the kernel finds 64 KiB below its first RSP.
const stack_size = boot.min_stack_size + boot.page_size;

/// Entries that may still appear in the UEFI memory map between measuring it and leaving.
const spare_descriptors = 32;

pub const panic = std.debug.FullPanic(struct {
    fn panic(message: []const u8, _: ?usize) noreturn {
        if (firmware.exit_attempted) cpu.halt();
        console.print("LOADER_ERROR {s}: panic: {s}\r\n", .{ stage, message });
        waitForReader();
        if (uefi.system_table.boot_services) |services|
            services.exit(uefi.handle, .aborted, null) catch {};
        cpu.halt();
    }
}.panic);

/// What the loader was doing, for the error message.
var stage: []const u8 = "starting";

pub fn main() uefi.Status {
    console.print("\r\nLOADER_START v1\r\n", .{});
    start() catch |err| {
        console.print("LOADER_ERROR {s}: {s}\r\n", .{ stage, @errorName(err) });
        waitForReader();
        return switch (err) {
            error.NotFound => .not_found,
            error.OutOfResources => .out_of_resources,
            error.NoExecuteUnsupported, error.FiveLevelPagingActive => .unsupported,
            else => .load_error,
        };
    };
}

/// On a real PC the firmware goes on at once and clears the screen.
fn waitForReader() void {
    const services = uefi.system_table.boot_services orelse return;
    services.stall(3_000_000) catch {};
}

fn start() !noreturn {
    stage = "checking the CPU";
    try cpu.check();
    const services = uefi.system_table.boot_services orelse return error.NoBootServices;

    const kernel = try loadKernel(services);
    errdefer firmware.free(services, kernel.memory);

    stage = "preparing the handoff";
    var handoff: Handoff = try .prepare(services, .{
        .kernel = kernel,
        .framebuffer = firmware.framebuffer(services),
        .rsdp = firmware.findRsdp(),
    });
    errdefer handoff.free(services);

    stage = "leaving the firmware";
    const map = try firmware.exitBootServices(services, handoff.raw_map);
    cpu.disableInterrupts();
    // From here on there is nobody left to tell.
    handoff.enter(map) catch cpu.halt();
}

const Kernel = struct {
    image: elf.Image,
    memory: Memory,

    fn physical(self: Kernel) memory_map.Range {
        return .{ .base = @intFromPtr(self.memory.ptr), .length = self.image.size };
    }
};

fn loadKernel(services: *BootServices) !Kernel {
    stage = "reading \\boot\\kernel.elf";
    const file = try firmware.readFile(services, kernel_path);
    defer firmware.free(services, file.memory);

    stage = "checking \\boot\\kernel.elf";
    const image = try elf.parse(file.bytes());

    stage = "loading \\boot\\kernel.elf";
    const memory = try firmware.allocate(services, image.size);
    image.load(file.bytes(), memory);
    return .{ .image = image, .memory = memory };
}

/// The page that BootInfo and the GDT live in.
const HandoffPage = extern struct {
    info: boot.BootInfo,
    gdt: [cpu.gdt.len]u64,
    gdt_pointer: cpu.TablePointer,
};

const Found = struct {
    kernel: Kernel,
    framebuffer: ?fb.Framebuffer,
    rsdp: u64,

    fn framebufferRange(self: Found) ?memory_map.Range {
        const framebuffer = self.framebuffer orelse return null;
        return .{ .base = framebuffer.addr, .length = framebuffer.size };
    }
};

/// All memory the last steps need, allocated while allocation is still possible.
const Handoff = struct {
    found: Found,
    page: Memory,
    stack: Memory,
    raw_map: Memory,
    regions: Memory,
    tables: Memory,

    fn prepare(services: *BootServices, found: Found) !Handoff {
        const page = try firmware.allocate(services, @sizeOf(HandoffPage));
        errdefer firmware.free(services, page);
        const stack = try firmware.allocate(services, stack_size);
        errdefer firmware.free(services, stack);

        const measured = try services.getMemoryMapInfo();
        const descriptors = measured.len + spare_descriptors;
        const raw_map = try firmware.allocate(services, descriptors * measured.descriptor_size);
        errdefer firmware.free(services, raw_map);
        const regions = try firmware.allocate(services, memory_map.maxRegions(descriptors) * @sizeOf(boot.MemoryRegion));
        errdefer firmware.free(services, regions);

        var handoff: Handoff = .{
            .found = found,
            .page = page,
            .stack = stack,
            .raw_map = raw_map,
            .regions = regions,
            .tables = undefined,
        };
        const converted = try handoff.convert(try firmware.memoryMap(services, raw_map));
        const tables = paging.tablesNeeded(converted, found.framebufferRange(), found.kernel.image.size) +
            memory_map.maxRegions(spare_descriptors) * paging.tables_per_extra_region;
        handoff.tables = try firmware.allocate(services, tables * @sizeOf(paging.Table));
        errdefer firmware.free(services, handoff.tables);

        // A rehearsal. The result is thrown away, because the map can still change, but
        // whatever is wrong with this machine can be reported now and not later.
        _ = try handoff.buildTables(try handoff.convert(try firmware.memoryMap(services, raw_map)));
        return handoff;
    }

    fn free(self: *const Handoff, services: *BootServices) void {
        for ([_]Memory{ self.page, self.stack, self.raw_map, self.regions, self.tables }) |memory|
            firmware.free(services, memory);
    }

    fn convert(self: *const Handoff, map: firmware.MemoryMap) ![]boot.MemoryRegion {
        const storage: []boot.MemoryRegion = @ptrCast(self.regions[0 .. self.regions.len -
            self.regions.len % @sizeOf(boot.MemoryRegion)]);
        return memory_map.convert(map.raw, map.descriptor_size, self.found.kernel.physical(), storage);
    }

    fn buildTables(self: *const Handoff, regions: []const boot.MemoryRegion) !paging.AddressSpace {
        const image = &self.found.kernel.image;
        var space: paging.AddressSpace = try .init(@ptrCast(self.tables), @intFromPtr(self.tables.ptr));
        try space.mapKernel(image.segments(), image.base, self.found.kernel.physical().base);
        try space.mapDirect(regions, self.found.framebufferRange());
        const code = cpu.switchCode();
        try space.map(code.base, code.base, code.length, .{ .write = false, .execute = true }, .small_pages);
        return space;
    }

    /// Runs after ExitBootServices, on the firmware's page tables and stack.
    fn enter(self: *const Handoff, map: firmware.MemoryMap) !noreturn {
        const regions = try self.convert(map);
        const space = try self.buildTables(regions);

        const page: *HandoffPage = @ptrCast(self.page);
        page.* = .{
            .info = self.bootInfo(map, regions),
            .gdt = cpu.gdt,
            .gdt_pointer = .{
                .limit = @sizeOf(@TypeOf(cpu.gdt)) - 1,
                .base = direct(&page.gdt),
            },
        };
        cpu.enter_kernel(
            space.root(),
            direct(self.stack.ptr) + self.stack.len,
            direct(&page.gdt_pointer),
            self.found.kernel.image.entry,
            direct(&page.info),
        );
    }

    fn bootInfo(self: *const Handoff, map: firmware.MemoryMap, regions: []const boot.MemoryRegion) boot.BootInfo {
        const kernel = self.found.kernel;
        var info: boot.BootInfo = std.mem.zeroes(boot.BootInfo);
        info.magic = boot.magic;
        info.major = boot.major;
        info.minor = boot.minor;
        info.total_size = @sizeOf(boot.BootInfo);
        info.hhdm_offset = paging.hhdm_offset;
        info.memmap_addr = @intFromPtr(regions.ptr);
        info.memmap_count = regions.len;
        info.memmap_stride = @sizeOf(boot.MemoryRegion);
        if (self.found.framebuffer) |framebuffer| {
            info.flags |= boot.flag_framebuffer;
            info.fb_addr = framebuffer.addr;
            info.fb_size = framebuffer.size;
            info.fb_width = framebuffer.width;
            info.fb_height = framebuffer.height;
            info.fb_pitch = framebuffer.pitch;
            info.fb_bpp = framebuffer.bpp;
            info.fb_red_mask = framebuffer.red_mask;
            info.fb_green_mask = framebuffer.green_mask;
            info.fb_blue_mask = framebuffer.blue_mask;
        }
        info.rsdp_addr = self.found.rsdp;
        info.kernel_phys_base = kernel.physical().base;
        info.kernel_virt_base = kernel.image.base;
        info.kernel_size = kernel.image.size;
        info.efi_system_table = @intFromPtr(uefi.system_table);
        info.efi_memmap_addr = @intFromPtr(map.raw.ptr);
        info.efi_memmap_size = map.raw.len;
        info.efi_desc_size = @intCast(map.descriptor_size);
        info.efi_desc_version = map.descriptor_version;
        return info;
    }
};

/// Where the kernel finds an object of the loader. The firmware maps memory at its
/// physical address, so a pointer is a physical address here.
fn direct(pointer: *const anyopaque) u64 {
    return paging.hhdm_offset + @intFromPtr(pointer);
}
