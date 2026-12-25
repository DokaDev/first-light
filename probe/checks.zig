// SPDX-License-Identifier: GPL-2.0-or-later
//! The checks of docs/test-signals.md. Every one looks at the machine itself and compares
//! it with docs/boot-info.md; none of them takes the loader's word for anything it can see.
const std = @import("std");
const boot = @import("boot_info");
const cpu = @import("cpu.zig");
const Kind = boot.Kind;
const Regions = @import("regions.zig").Regions;
const Walker = @import("page_walk.zig").Walker;

const page_size = boot.page_size;
const upper_half: u64 = 0xffff800000000000;

/// Everything the checks look at. The unit tests build one by hand.
pub const Handoff = struct {
    state: *const cpu.EntryState,
    info: *const boot.BootInfo,
    regions: Regions,
    walker: Walker,
    gdt: cpu.TablePointer,
    image: Image,

    /// Physical memory through the direct map, or null if a part of it is not mapped.
    fn read(self: *const Handoff, phys: u64, length: u64) ?[]const u8 {
        const virt = self.info.hhdm_offset +% phys;
        if (phys == 0 or !self.walker.isMapped(virt, length)) return null;
        return @as([*]const u8, @ptrFromInt(virt))[0..@intCast(length)];
    }

    /// The other direction, for addresses that must lie in the direct map.
    fn physical(self: *const Handoff, virt: u64) u64 {
        return virt -% self.info.hhdm_offset;
    }

    /// Low addresses are the loader's business. In the upper half there is the direct map, which
    /// has a check of its own, and the kernel.
    fn mayMap(self: *const Handoff, virt: u64, length: u64) bool {
        if (virt < upper_half) return true;
        if (virt < boot.min_kernel_address) return virt >= self.info.hhdm_offset;
        const image = self.image;
        const size = std.mem.alignForward(u64, image.end - image.code, page_size);
        return virt >= image.code and virt - image.code < size and length <= size - (virt - image.code);
    }

    fn framebufferPages(self: *const Handoff) struct { base: u64, end: u64 } {
        if (self.info.flags & boot.flag_framebuffer == 0) return .{ .base = 0, .end = 0 };
        // An end that no page can have is for the framebuffer check to report.
        const start = self.info.fb_addr;
        const last_page = std.math.maxInt(u64) - (page_size - 1);
        return .{
            .base = start - start % page_size,
            .end = std.mem.alignForward(u64, @min(start +| self.info.fb_size, last_page), page_size),
        };
    }
};

/// Where the linker script put the segments of the probe. They follow each other, and all
/// but the end are page aligned.
pub const Image = struct {
    code: u64,
    constant: u64,
    variable: u64,
    end: u64,
};

pub const Detail = struct {
    buffer: [160]u8 = undefined,
    length: usize = 0,

    pub fn text(self: *const Detail) []const u8 {
        return self.buffer[0..self.length];
    }

    fn fail(self: *Detail, comptime format: []const u8, args: anytype) Failed {
        var writer: std.Io.Writer = .fixed(&self.buffer);
        writer.print(format, args) catch {}; // too long: cut
        self.length = writer.buffered().len;
        return error.CheckFailed;
    }
};

const Failed = error{CheckFailed};

pub const Check = struct {
    name: []const u8,
    run: *const fn (*const Handoff, *Detail) Failed!void,
};

pub const all = [_]Check{
    .{ .name = "boot_info", .run = bootInfo },
    .{ .name = "segments", .run = segments },
    .{ .name = "flags", .run = flags },
    .{ .name = "stack", .run = stack },
    .{ .name = "control", .run = control },
    .{ .name = "page_tables", .run = pageTables },
    .{ .name = "memory_map", .run = memoryMap },
    .{ .name = "ownership", .run = ownership },
    .{ .name = "bss", .run = bss },
    .{ .name = "kernel_pages", .run = kernelPages },
    .{ .name = "direct_map", .run = directMap },
    .{ .name = "framebuffer", .run = framebuffer },
    .{ .name = "acpi", .run = acpi },
    .{ .name = "efi_tables", .run = efiTables },
    .{ .name = "memory_kinds", .run = memoryKinds },
};

fn bootInfo(handoff: *const Handoff, detail: *Detail) Failed!void {
    const info = handoff.info;
    const address = handoff.state.rdi;
    if (address % @alignOf(boot.BootInfo) != 0) return detail.fail("address {x} is not 8-byte aligned", .{address});
    if (info.magic != boot.magic) return detail.fail("magic is {x}", .{info.magic});
    if (info.major != boot.major) return detail.fail("major is {d}", .{info.major});
    // A later minor version may only append fields.
    if (info.minor < boot.minor) return detail.fail("minor is {d}", .{info.minor});
    const size = @sizeOf(boot.BootInfo);
    if (info.total_size < size or (info.minor == boot.minor and info.total_size != size))
        return detail.fail("total_size is {d}", .{info.total_size});
    if (info.flags & ~boot.flag_framebuffer != 0) return detail.fail("flags are {x}", .{info.flags});
    if (info.reserved0 != 0) return detail.fail("reserved0 is {x}", .{info.reserved0});
    if (info.reserved1 != 0) return detail.fail("reserved1 is {x}", .{info.reserved1});
}

fn segments(handoff: *const Handoff, detail: *Detail) Failed!void {
    const state = handoff.state;
    if (state.cs != boot.code_selector) return detail.fail("cs is {x}", .{state.cs});
    inline for (.{ "ss", "ds", "es" }) |name| {
        const selector = @field(state, name);
        if (selector != boot.data_selector) return detail.fail(name ++ " is {x}", .{selector});
    }
    // The selectors alone could be left over from another table.
    const gdt = handoff.gdt;
    if (gdt.limit < 3 * 8 - 1) return detail.fail("gdt limit is {x}", .{gdt.limit});
    if (!handoff.walker.isMapped(gdt.base, 3 * 8)) return detail.fail("gdt at {x} is not mapped", .{gdt.base});
    const table: *align(1) const [3]u64 = @ptrFromInt(gdt.base);
    // Present, ring 0, code or data; then code with the L bit, or writable data.
    const code = table[1] >> 40;
    if (code & 0xf8 != 0x98 or code & 0x6000 != 0x2000) return detail.fail("gdt entry 08 is {x}", .{table[1]});
    if (table[2] >> 40 & 0xfa != 0x92) return detail.fail("gdt entry 10 is {x}", .{table[2]});
}

fn flags(handoff: *const Handoff, detail: *Detail) Failed!void {
    const value = handoff.state.rflags;
    if (value & 1 << 9 != 0) return detail.fail("IF is 1, rflags={x}", .{value});
    if (value & 1 << 10 != 0) return detail.fail("DF is 1, rflags={x}", .{value});
}

fn stack(handoff: *const Handoff, detail: *Detail) Failed!void {
    const rsp = handoff.state.rsp;
    if (rsp % 16 != 8) return detail.fail("rsp={x}, rsp%16 is {d}", .{ rsp, rsp % 16 });
    const phys = handoff.physical(rsp);
    const slot = handoff.read(phys, 8) orelse return detail.fail("rsp={x} is not in the direct map", .{rsp});
    const value = std.mem.readInt(u64, slot[0..8], .little);
    if (value != 0) return detail.fail("return address is {x}", .{value});
    if (phys < boot.min_stack_size or
        !handoff.regions.covers(phys - boot.min_stack_size, boot.min_stack_size + 8, &.{Kind.bootloader_reclaimable}))
        return detail.fail("64 KiB below rsp={x} are not all BootloaderReclaimable", .{rsp});
}

fn control(handoff: *const Handoff, detail: *Detail) Failed!void {
    const state = handoff.state;
    const Bit = struct { []const u8, u64, u6, u1 };
    for ([_]Bit{
        .{ "CR0.WP", state.cr0, 16, 1 },
        .{ "CR0.PG", state.cr0, 31, 1 },
        .{ "CR4.PAE", state.cr4, 5, 1 },
        .{ "EFER.LME", state.efer, 8, 1 },
        .{ "EFER.NXE", state.efer, 11, 1 },
        .{ "CR4.LA57", state.cr4, 12, 0 },
    }) |bit| {
        const name, const register, const position, const wanted = bit;
        const found: u1 = @truncate(register >> position);
        if (found != wanted) return detail.fail("{s} is {d}", .{ name, found });
    }
    const allowed_cr4 = 1 << 5 | 1 << 6; // PAE and MCE
    if (state.cr4 & ~@as(u64, allowed_cr4) != 0)
        return detail.fail("CR4 is {x}, but only PAE and MCE may be set", .{state.cr4});
}

/// The rules for every mapping, those at low addresses included.
fn pageTables(handoff: *const Handoff, detail: *Detail) Failed!void {
    const walker = handoff.walker;
    if (walker.topCache() != 0) return detail.fail("CR3 has cache bits {x}", .{walker.topCache()});
    var entries = walker.entries();
    while (entries.next()) |entry| {
        const name = @tagName(entry.level);
        if (entry.reserved != 0)
            return detail.fail("{s} entry for {x} has reserved bits {x}", .{ name, entry.virt, entry.reserved });
        if (entry.cache != 0)
            return detail.fail("{s} entry for {x} has cache bits {x}", .{ name, entry.virt, entry.cache });
        if (entry.table) |table| {
            if (!walker.canRead(table)) return detail.fail(
                "{s} entry for {x} leads to a table at {x}, outside the direct map",
                .{ name, entry.virt, table },
            );
        } else {
            if (entry.user) return detail.fail("{x} is open to user mode", .{entry.virt});
            if (!handoff.mayMap(entry.virt, @as(u64, 1) << @backingInt(entry.level)))
                return detail.fail("{x} is mapped, but belongs to neither the direct map nor the kernel", .{entry.virt});
        }
    }
}

fn memoryMap(handoff: *const Handoff, detail: *Detail) Failed!void {
    const regions = handoff.regions;
    if (regions.count() == 0) return detail.fail("no entries", .{});
    const address = handoff.info.memmap_addr;
    if (address % @alignOf(boot.MemoryRegion) != 0) return detail.fail("address {x} is not 8-byte aligned", .{address});
    var last_end: u64 = 0;
    for (0..regions.count()) |i| {
        const region = regions.at(i);
        if (region.length == 0) return detail.fail("entry {d} is empty", .{i});
        if (region.base % page_size != 0 or region.length % page_size != 0)
            return detail.fail("entry {d} is not page aligned: {x}+{x}", .{ i, region.base, region.length });
        if (region.length > std.math.maxInt(u64) - region.base)
            return detail.fail("entry {d} wraps: {x}+{x}", .{ i, region.base, region.length });
        if (region.base < last_end)
            return detail.fail("entry {d} at {x} starts before {x}", .{ i, region.base, last_end });
        if (region.kind > Kind.unusable) return detail.fail("entry {d} has kind {d}", .{ i, region.kind });
        if (region.reserved != 0) return detail.fail("entry {d} has reserved={x}", .{ i, region.reserved });
        last_end = region.base + region.length;
    }
}

fn ownership(handoff: *const Handoff, detail: *Detail) Failed!void {
    const info = handoff.info;
    const regions = handoff.regions;
    if (!regions.covers(info.kernel_phys_base, info.kernel_size, &.{Kind.kernel}))
        return detail.fail("kernel at {x}+{x} is not all Kernel", .{ info.kernel_phys_base, info.kernel_size });
    const kernel_total = regions.total(Kind.kernel);
    if (kernel_total != info.kernel_size)
        return detail.fail("{x} bytes are Kernel, but the kernel has {x}", .{ kernel_total, info.kernel_size });

    const top_of_stack = handoff.physical(handoff.state.rsp);
    const things = [_]Thing{
        .{ .name = "BootInfo", .base = handoff.physical(handoff.state.rdi), .length = info.total_size },
        .{ .name = "memory map", .base = info.memmap_addr, .length = regions.bytes.len },
        .{ .name = "UEFI memory map", .base = info.efi_memmap_addr, .length = info.efi_memmap_size },
        .{ .name = "GDT", .base = handoff.physical(handoff.gdt.base), .length = @as(u64, handoff.gdt.limit) + 1 },
        // Where it lies is for the stack check. What lies in it would be overwritten.
        .{
            .name = "stack",
            .base = top_of_stack -| boot.min_stack_size,
            .length = @min(top_of_stack, boot.min_stack_size) + 8,
        },
    };
    for (things, 0..) |thing, i| {
        if (i < things.len - 1 and !regions.covers(thing.base, thing.length, &.{Kind.bootloader_reclaimable}))
            return detail.fail("{s} at {x}+{x} is not BootloaderReclaimable", .{ thing.name, thing.base, thing.length });
        try thing.apartFrom(things[0..i], detail);
    }

    try ownedTable(regions, &things, handoff.walker.top(), detail);
    var entries = handoff.walker.entries();
    while (entries.next()) |entry| {
        if (entry.table) |table| try ownedTable(regions, &things, table, detail);
    }
}

/// Something that the loader left behind, by its physical address.
const Thing = struct {
    name: []const u8,
    base: u64,
    length: u64,

    fn apartFrom(self: Thing, others: []const Thing, detail: *Detail) Failed!void {
        for (others) |other| {
            if (self.base < other.base +| other.length and other.base < self.base +| self.length) return detail.fail(
                "{s} at {x}+{x} overlaps the {s} at {x}+{x}",
                .{ self.name, self.base, self.length, other.name, other.base, other.length },
            );
        }
    }
};

/// Two entries may lead to the same table. It is still one table, and what it maps is checked
/// at both places.
fn ownedTable(regions: Regions, things: []const Thing, table: u64, detail: *Detail) Failed!void {
    if (!regions.covers(table, page_size, &.{Kind.bootloader_reclaimable}))
        return detail.fail("page table at {x} is not BootloaderReclaimable", .{table});
    try (Thing{ .name = "page table", .base = table, .length = page_size }).apartFrom(things, detail);
}

fn bss(handoff: *const Handoff, detail: *Detail) Failed!void {
    const dirty = handoff.state.dirty_bss;
    if (dirty != 0) return detail.fail("not zero at {x}", .{dirty});
}

fn kernelPages(handoff: *const Handoff, detail: *Detail) Failed!void {
    const info = handoff.info;
    const image = handoff.image;
    if (info.kernel_virt_base != image.code)
        return detail.fail("kernel_virt_base is {x}, linked at {x}", .{ info.kernel_virt_base, image.code });
    const size = std.mem.alignForward(u64, image.end - image.code, page_size);
    if (info.kernel_size != size) return detail.fail("kernel_size is {x}, not {x}", .{ info.kernel_size, size });

    var offset: u64 = 0;
    while (offset < size) : (offset += page_size) {
        const virt = image.code + offset;
        const executable = virt < image.constant;
        const writable = virt >= image.variable;
        const page = switch (handoff.walker.lookup(virt)) {
            .page => |page| page,
            .hole => return detail.fail("{x} is not mapped", .{virt}),
        };
        const phys = info.kernel_phys_base +% offset;
        if (page.phys != phys) return detail.fail("{x} is at {x}, not {x}", .{ virt, page.phys, phys });
        if (page.writable != writable)
            return detail.fail("{x} is {s}", .{ virt, if (page.writable) "writable" else "read-only" });
        if (page.executable != executable)
            return detail.fail("{x} is {s}", .{ virt, if (page.executable) "executable" else "not executable" });
    }
}

const direct_kinds = [_]u32{
    Kind.usable,           Kind.bootloader_reclaimable, Kind.kernel,
    Kind.acpi_reclaimable, Kind.acpi_nvs,               Kind.efi_runtime,
};

fn directMap(handoff: *const Handoff, detail: *Detail) Failed!void {
    const offset = handoff.info.hhdm_offset;
    if (offset % boot.hhdm_alignment != 0) return detail.fail("hhdm_offset {x} is not 1 GiB aligned", .{offset});

    // What must be there is there.
    const regions = handoff.regions;
    for (0..regions.count()) |i| {
        const region = regions.at(i);
        if (std.mem.findScalar(u32, &direct_kinds, region.kind) != null)
            try directRange(handoff, detail, region.base, region.base +| region.length);
    }
    const screen = handoff.framebufferPages();
    try directRange(handoff, detail, screen.base, screen.end);

    // What is there may be there.
    var virt = offset;
    while (virt < boot.min_kernel_address) switch (handoff.walker.lookup(virt)) {
        .hole => |length| virt +|= length,
        .page => |page| {
            const end = virt + page.left;
            while (virt < end) {
                const phys = virt - offset;
                const wanted = if (phys >= screen.base and phys < screen.end)
                    screen.end - phys
                else
                    regions.extent(phys, &direct_kinds);
                if (wanted == 0) return detail.fail("{x} is mapped, but should not be", .{phys});
                virt +|= @min(wanted, end - virt);
            }
        },
    };
}

fn directRange(handoff: *const Handoff, detail: *Detail, base: u64, end: u64) Failed!void {
    var phys = base;
    while (phys < end) {
        const page = switch (handoff.walker.lookup(handoff.info.hhdm_offset +% phys)) {
            .page => |page| page,
            .hole => return detail.fail("{x} is not mapped", .{phys}),
        };
        if (page.phys != phys) return detail.fail("{x} leads to {x}", .{ phys, page.phys });
        if (!page.writable) return detail.fail("{x} is read-only", .{phys});
        if (page.executable) return detail.fail("{x} is executable", .{phys});
        phys +|= page.left;
    }
}

fn framebuffer(handoff: *const Handoff, detail: *Detail) Failed!void {
    const info = handoff.info;
    if (info.flags & boot.flag_framebuffer == 0) {
        inline for (@typeInfo(boot.BootInfo).@"struct".field_names) |name| {
            if (comptime !std.mem.startsWith(u8, name, "fb_")) continue;
            const value = @field(info, name);
            if (value != 0) return detail.fail(name ++ " is {x} without a framebuffer", .{value});
        }
        return;
    }
    if (info.fb_addr == 0) return detail.fail("fb_addr is 0", .{});
    if (!handoff.walker.isPhysical(info.fb_addr, info.fb_size))
        return detail.fail("{x}+{x} is not physical memory", .{ info.fb_addr, info.fb_size });
    if (info.fb_width == 0 or info.fb_height == 0)
        return detail.fail("size is {d}x{d}", .{ info.fb_width, info.fb_height });
    if (info.fb_bpp == 0 or info.fb_bpp > 32 or info.fb_bpp % 8 != 0)
        return detail.fail("bpp is {d}", .{info.fb_bpp});
    if (info.fb_pitch < @as(u64, info.fb_width) * (info.fb_bpp / 8))
        return detail.fail("pitch {d} is too small for width {d}", .{ info.fb_pitch, info.fb_width });
    if (@as(u64, info.fb_pitch) * info.fb_height > info.fb_size)
        return detail.fail("fb_size {x} is too small for {d} lines", .{ info.fb_size, info.fb_height });

    var used: u64 = 0;
    for ([_]u32{ info.fb_red_mask, info.fb_green_mask, info.fb_blue_mask }) |mask| {
        if (mask == 0) return detail.fail("a mask is 0", .{});
        const bits = mask >> @intCast(@ctz(mask));
        if (bits & (bits +% 1) != 0) return detail.fail("mask {x} has gaps", .{mask});
        if (used & mask != 0) return detail.fail("mask {x} overlaps another", .{mask});
        used |= mask;
    }
    if (used >> @intCast(info.fb_bpp) != 0) return detail.fail("masks use {x} at {d} bpp", .{ used, info.fb_bpp });

    // Whoever uses that memory would draw on the screen, and the other way round.
    const other_owners = [_]u32{ Kind.usable, Kind.bootloader_reclaimable, Kind.kernel };
    if (handoff.regions.overlapping(info.fb_addr, info.fb_size, &other_owners)) |region|
        return detail.fail("overlaps {s} memory at {x}", .{ kindName(region.kind), region.base });
}

fn acpi(handoff: *const Handoff, detail: *Detail) Failed!void {
    const address = handoff.info.rsdp_addr;
    if (address == 0) return detail.fail("no RSDP", .{});
    if (try configuredRsdp(handoff, detail)) |wanted| {
        if (address != wanted.address) return detail.fail(
            "rsdp_addr is {x}, but UEFI has the ACPI {s} table at {x}",
            .{ address, wanted.version, wanted.address },
        );
    } else {
        // Nothing to compare with, but these cannot be right.
        if (!handoff.walker.isPhysical(address, 1)) return detail.fail("{x} is not physical memory", .{address});
        if (handoff.regions.extent(address, &direct_kinds) != 0 and handoff.read(address, 1) == null)
            return detail.fail("{x} is not mapped", .{address});
    }
    const old_size = 20;
    // Some PCs keep it in Reserved memory, which is rightly not in the direct map.
    const old = handoff.read(address, old_size) orelse return;
    if (!std.mem.eql(u8, old[0..8], "RSD PTR ")) return detail.fail("no signature at {x}", .{address});
    if (sum(old) != 0) return detail.fail("checksum of the first {d} bytes is {x}", .{ old_size, sum(old) });
    const revision = old[15];
    if (revision < 2) return;

    const new_size = 36;
    const new = handoff.read(address, new_size) orelse return;
    const length = std.mem.readInt(u32, new[20..24], .little);
    const whole = (if (length < new_size or length > page_size) null else handoff.read(address, length)) orelse
        return detail.fail("RSDP length is {d}", .{length});
    if (sum(whole) != 0) return detail.fail("checksum of all {d} bytes is {x}", .{ length, sum(whole) });
}

const Rsdp = struct { version: []const u8, address: u64 };

/// What the firmware says, or null if its table is out of reach.
fn configuredRsdp(handoff: *const Handoff, detail: *Detail) Failed!?Rsdp {
    // UEFI specification section 4.3: NumberOfTableEntries, then ConfigurationTable.
    const fields = handoff.read(handoff.info.efi_system_table +| 104, 16) orelse return null;
    const count = std.mem.readInt(u64, fields[0..8], .little);
    const table = handoff.read(std.mem.readInt(u64, fields[8..16], .little), count *| 24) orelse return null;
    // As they are in memory: the first three parts of a GUID are little-endian.
    const versions = .{
        .{ "2.0", "\x71\xe8\x68\x88\xf1\xe4\xd3\x11\xbc\x22\x00\x80\xc7\x3c\x88\x81" },
        .{ "1.0", "\x30\x2d\x9d\xeb\x88\x2d\xd3\x11\x9a\x16\x00\x90\x27\x3f\xc1\x4d" },
    };
    inline for (versions) |version| {
        for (0..table.len / 24) |i| {
            const entry = table[i * 24 ..][0..24];
            if (std.mem.eql(u8, entry[0..16], version[1]))
                return .{ .version = version[0], .address = std.mem.readInt(u64, entry[16..24], .little) };
        }
    }
    return detail.fail("UEFI has no ACPI table", .{});
}

fn sum(bytes: []const u8) u8 {
    var result: u8 = 0;
    for (bytes) |byte| result +%= byte;
    return result;
}

fn efiTables(handoff: *const Handoff, detail: *Detail) Failed!void {
    const info = handoff.info;
    const signature = handoff.read(info.efi_system_table, 8) orelse
        return detail.fail("system table at {x} is not in the direct map", .{info.efi_system_table});
    if (!std.mem.eql(u8, signature, "IBI SYST"))
        return detail.fail("no system table signature at {x}", .{info.efi_system_table});
    // 40 bytes is the descriptor of version 1; firmware may append to it.
    if (info.efi_desc_size < 40) return detail.fail("descriptor size is {d}", .{info.efi_desc_size});
    if (info.efi_memmap_size == 0 or info.efi_memmap_size % info.efi_desc_size != 0)
        return detail.fail("map size {d} is not a multiple of {d}", .{ info.efi_memmap_size, info.efi_desc_size });
    if (info.efi_desc_version != 1) return detail.fail("descriptor version is {d}", .{info.efi_desc_version});
    if (handoff.read(info.efi_memmap_addr, info.efi_memmap_size) == null)
        return detail.fail("map at {x} is not in the direct map", .{info.efi_memmap_addr});
}

const UefiType = std.os.uefi.tables.MemoryType;

/// The raw map is the only witness for what the loader made of it. Steps from one place
/// where anything changes to the next, so the size of the memory does not matter.
fn memoryKinds(handoff: *const Handoff, detail: *Detail) Failed!void {
    const info = handoff.info;
    const raw = handoff.read(info.efi_memmap_addr, info.efi_memmap_size) orelse
        return detail.fail("UEFI map at {x} is not in the direct map", .{info.efi_memmap_addr});
    if (info.efi_desc_size < 40 or raw.len % info.efi_desc_size != 0)
        return detail.fail("UEFI map of {d} bytes cannot have entries of {d}", .{ raw.len, info.efi_desc_size });

    var phys: u64 = 0;
    while (phys != std.math.maxInt(u64)) {
        const reported = try reportedAt(raw, phys, info, detail);
        const listed = handoff.regions.locate(phys);
        // What is not in the list is Reserved.
        const kind = listed.kind orelse Kind.reserved;
        if (reported.kind) |wanted| {
            if (kind != wanted) return detail.fail(
                "{x} is {s}, but UEFI type {d} must be {s}",
                .{ phys, kindName(listed.kind), reported.uefi_type, kindName(wanted) },
            );
        } else if (kind != Kind.reserved) {
            return detail.fail("{x} is {s}, but not in the UEFI map", .{ phys, kindName(kind) });
        }
        phys +|= @min(reported.left, listed.left);
    }
}

/// What the raw map as a whole says about an address.
const Reported = struct {
    /// Null if no entry holds the address.
    kind: ?u32,
    /// The entry that decided it.
    uefi_type: u32,
    /// Bytes from the address for which the answer stays the same.
    left: u64,
};

fn reportedAt(raw: []const u8, phys: u64, info: *const boot.BootInfo, detail: *Detail) Failed!Reported {
    var result: Reported = .{ .kind = null, .uefi_type = undefined, .left = std.math.maxInt(u64) - phys };
    for (0..raw.len / info.efi_desc_size) |i| {
        const entry = raw[i * info.efi_desc_size ..];
        const uefi_type = std.mem.readInt(u32, entry[0..4], .little);
        const base = std.mem.readInt(u64, entry[8..16], .little);
        const pages = std.mem.readInt(u64, entry[24..32], .little);
        // An entry that ends beyond 64 bits does not count.
        if (pages > (std.math.maxInt(u64) - base) / page_size) continue;
        if (base % page_size != 0) return detail.fail("UEFI map entry {d} starts at {x}", .{ i, base });
        const end = base + pages * page_size;

        if (phys < base and base < end) result.left = @min(result.left, base - phys);
        if (phys < base or phys >= end) continue;
        const documented = documentedKind(uefi_type, phys, info);
        result.left = @min(result.left, documented.left, end - phys);
        if (result.kind) |other| {
            if (isLoaderMemory(other) != isLoaderMemory(documented.kind)) return detail.fail(
                "{x} is loader memory, but UEFI types {d} and {d} claim it",
                .{ phys, result.uefi_type, uefi_type },
            );
            if (strictness(documented.kind) <= strictness(other)) continue;
        }
        result.kind = documented.kind;
        result.uefi_type = uefi_type;
    }
    return result;
}

fn isLoaderMemory(kind: u32) bool {
    return kind == Kind.kernel or kind == Kind.bootloader_reclaimable;
}

/// Entries that overlap: the page belongs to the one that allows the least.
fn strictness(kind: u32) u8 {
    return switch (kind) {
        Kind.reserved => 5,
        Kind.unusable => 4,
        Kind.efi_runtime => 3,
        Kind.acpi_nvs => 2,
        Kind.acpi_reclaimable => 1,
        else => 0,
    };
}

/// Section 3 of docs/boot-info.md, and for how many bytes from `phys` the answer holds.
fn documentedKind(uefi_type: u32, phys: u64, info: *const boot.BootInfo) struct { kind: u32, left: u64 } {
    const forever = std.math.maxInt(u64);
    const kind = switch (@as(UefiType, @fromBackingInt(uefi_type))) {
        .conventional_memory, .boot_services_code, .boot_services_data => Kind.usable,
        .loader_code, .loader_data => {
            const kernel = info.kernel_phys_base;
            if (phys < kernel) return .{ .kind = Kind.bootloader_reclaimable, .left = kernel - phys };
            const inside = phys - kernel;
            if (inside >= info.kernel_size) return .{ .kind = Kind.bootloader_reclaimable, .left = forever };
            return .{ .kind = Kind.kernel, .left = info.kernel_size - inside };
        },
        .acpi_reclaim_memory => Kind.acpi_reclaimable,
        .acpi_memory_nvs => Kind.acpi_nvs,
        .runtime_services_code, .runtime_services_data => Kind.efi_runtime,
        .unusable_memory => Kind.unusable,
        else => Kind.reserved,
    };
    return .{ .kind = kind, .left = forever };
}

fn kindName(kind: ?u32) []const u8 {
    const names = [_][]const u8{
        "Reserved", "Usable", "BootloaderReclaimable", "Kernel", "AcpiReclaimable", "AcpiNvs", "EfiRuntime", "Unusable",
    };
    const number = kind orelse return "not listed";
    return if (number < names.len) names[number] else "of an unknown kind";
}
