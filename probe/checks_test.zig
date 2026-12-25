// SPDX-License-Identifier: GPL-2.0-or-later
//! A small made-up machine that passes all checks, and the ways to break it. A check that
//! cannot fail proves nothing.
const std = @import("std");
const boot = @import("boot_info");
const checks = @import("checks.zig");
const cpu = @import("cpu.zig");
const Kind = boot.Kind;
const testing = std.testing;
const uefi = std.os.uefi;

const memory_size = 4 * 1024 * 1024;
const kernel_virt = boot.min_kernel_address;

// Physical addresses in the made-up machine.
const tables_at = 0x100000;
const info_at = 0x110000;
const gdt_at = 0x110100;
const map_at = 0x111000;
const stack_top = 0x131000;
const efi_map_at = 0x138000;
const kernel_at = 0x140000;
const rsdp_at = 0x160010;
const old_rsdp_at = 0x160100;
const system_table_at = 0x180000;
const configuration_at = 0x180200;
const framebuffer_at = 0x30000000;
const switch_code_at = 0x148000;

const map_stride = 32; // larger than an entry, which readers must cope with
const good_map = [_]boot.MemoryRegion{
    .{ .base = 0, .length = 0x100000, .kind = Kind.usable },
    .{ .base = 0x100000, .length = 0x40000, .kind = Kind.bootloader_reclaimable },
    .{ .base = kernel_at, .length = 0x5000, .kind = Kind.kernel },
    .{ .base = 0x145000, .length = 0xb000, .kind = Kind.bootloader_reclaimable },
    .{ .base = 0x150000, .length = 0x10000, .kind = Kind.reserved },
    .{ .base = 0x160000, .length = 0x10000, .kind = Kind.acpi_reclaimable },
    .{ .base = 0x170000, .length = 0x10000, .kind = Kind.acpi_nvs },
    .{ .base = 0x180000, .length = 0x10000, .kind = Kind.efi_runtime },
    .{ .base = 0x190000, .length = 0x10000, .kind = Kind.unusable },
    .{ .base = 0x200000, .length = 0x200000, .kind = Kind.usable },
};

/// The raw UEFI map behind `good_map`: type, base, end. Finer, in no order, and with two
/// things that the list above leaves out because they are Reserved.
const good_efi_map = [_][3]u64{
    .{ 4, 0x200000, 0x280000 },
    .{ 7, 0x280000, 0x400000 },
    .{ 7, 0, 0x80000 },
    .{ 3, 0x80000, 0x100000 },
    .{ 1, 0x100000, 0x108000 },
    .{ 2, 0x108000, 0x141000 }, // ends inside the kernel
    .{ 2, 0x141000, 0x150000 },
    .{ 0, 0x150000, 0x160000 },
    .{ 9, 0x160000, 0x170000 },
    .{ 10, 0x170000, 0x180000 },
    .{ 5, 0x180000, 0x188000 },
    .{ 6, 0x188000, 0x190000 },
    .{ 8, 0x190000, 0x1a0000 },
    .{ 14, 0x1a0000, 0x1b0000 }, // persistent memory
    .{ 11, 0xfec00000, 0xfec01000 }, // MMIO
};
const efi_stride = 48;

const present = 1;
const write = 2;
const user = 4;
const write_through = 0x8;
const cache_disable = 0x10;
const large = 0x80;
const no_execute = 1 << 63;

const Machine = struct {
    reserved: []u8,
    memory: []u8,
    state: cpu.EntryState,
    handoff: checks.Handoff,
    used_tables: u64,

    /// In place, because `handoff` points into the machine itself.
    fn init(self: *Machine) !void {
        // The direct map must start at a multiple of 1 GiB, more than Zig can align to. Pages
        // that are never touched cost nothing; `alloc` would fill all of them.
        const reserved_size = (1 << 30) + memory_size;
        const reserved = std.heap.page_allocator.rawAlloc(reserved_size, .@"1", @returnAddress()) orelse
            return error.OutOfMemory;
        self.reserved = reserved[0..reserved_size];
        const start = std.mem.alignForward(usize, @intFromPtr(reserved), 1 << 30) - @intFromPtr(reserved);
        self.memory = self.reserved[start..][0..memory_size];
        @memset(self.memory, 0);
        self.used_tables = 1;

        for (good_map) |entry| switch (entry.kind) {
            Kind.reserved, Kind.unusable => {},
            else => {
                var phys = entry.base;
                while (phys < entry.base + entry.length) : (phys += 4096)
                    self.map(self.window() + phys, phys, write | no_execute);
            },
        };
        for (0..2) |i| self.map(self.window() + framebuffer_at + i * 4096, framebuffer_at + i * 4096, write | no_execute);
        for ([_]u64{ 0, 0, no_execute, write | no_execute, write | no_execute }, 0..) |access, i|
            self.map(kernel_virt + i * 4096, kernel_at + i * 4096, access);
        self.map(switch_code_at, switch_code_at, 0);

        self.at([3]u64, gdt_at).* = .{ 0, 0x00af9a000000ffff, 0x00cf92000000ffff };
        self.at([8]u8, system_table_at).* = "IBI SYST".*;
        self.at([2]u64, system_table_at + 104).* = .{ 3, configuration_at };
        self.configure(0, uefi.tables.ConfigurationTable.smbios_table_guid, 0xf0000);
        self.configure(1, uefi.tables.ConfigurationTable.acpi_10_table_guid, old_rsdp_at);
        self.configure(2, uefi.tables.ConfigurationTable.acpi_20_table_guid, rsdp_at);
        const old_rsdp = self.at([20]u8, old_rsdp_at);
        old_rsdp.* = "RSD PTR \x00FIRST \x00\x00\x00\x00\x00".*;
        old_rsdp[8] = checksum(old_rsdp);
        const rsdp = self.at([36]u8, rsdp_at);
        rsdp.* = "RSD PTR \x00FIRST \x02".* ++ @as([20]u8, @splat(0));
        rsdp[20] = 36;
        self.fixRsdp();

        const info = self.bootInfo();
        info.magic = boot.magic;
        info.minor = 1;
        info.total_size = 168;
        info.flags = boot.flag_framebuffer;
        info.hhdm_offset = self.window();
        info.memmap_addr = map_at;
        info.memmap_count = good_map.len;
        info.memmap_stride = map_stride;
        info.fb_addr = framebuffer_at;
        info.fb_size = 320 * 16;
        info.fb_width = 64;
        info.fb_height = 16;
        info.fb_pitch = 320;
        info.fb_bpp = 32;
        info.fb_red_mask = 0xff0000;
        info.fb_green_mask = 0x00ff00;
        info.fb_blue_mask = 0x0000ff;
        info.rsdp_addr = rsdp_at;
        info.kernel_phys_base = kernel_at;
        info.kernel_virt_base = kernel_virt;
        info.kernel_size = 0x5000;
        info.efi_system_table = system_table_at;
        info.efi_memmap_addr = efi_map_at;
        info.efi_memmap_size = good_efi_map.len * efi_stride;
        info.efi_desc_size = efi_stride;
        info.efi_desc_version = 1;
        for (good_map, 0..) |entry, i| self.region(i).* = entry;
        for (good_efi_map, 0..) |entry, i| self.setDescriptor(i, entry[0], entry[1], entry[2]);

        self.state = .{
            .rsp = self.window() + stack_top - 8,
            .rdi = self.window() + info_at,
            .rflags = 0x2,
            .cr0 = 0x80010033,
            .cr3 = tables_at,
            .cr4 = 0x60,
            .efer = 0xd00,
            .cs = 0x08,
            .ss = 0x10,
            .ds = 0x10,
            .es = 0x10,
            .dirty_bss = 0,
        };
        self.handoff = .{
            .state = &self.state,
            .info = info,
            .regions = .{ .bytes = self.memory[map_at..][0 .. good_map.len * map_stride], .stride = map_stride },
            .walker = .{
                .cr3 = tables_at,
                .window = self.window(),
                .address_bits = 40,
                .gib_pages = true,
            },
            .gdt = .{ .limit = 23, .base = self.window() + gdt_at },
            .image = .{
                .code = kernel_virt,
                .constant = kernel_virt + 0x2000,
                .variable = kernel_virt + 0x3000,
                .end = kernel_virt + 0x4123,
            },
        };
    }

    fn deinit(self: *Machine) void {
        std.heap.page_allocator.rawFree(self.reserved, .@"1", @returnAddress());
    }

    fn window(self: *const Machine) u64 {
        return @intFromPtr(self.memory.ptr);
    }

    fn at(self: *Machine, comptime T: type, phys: u64) *align(1) T {
        return @ptrCast(self.memory[phys..][0..@sizeOf(T)]);
    }

    fn bootInfo(self: *Machine) *boot.BootInfo {
        return @ptrFromInt(self.window() + info_at);
    }

    fn region(self: *Machine, index: usize) *align(1) boot.MemoryRegion {
        return self.at(boot.MemoryRegion, map_at + index * map_stride);
    }

    fn setDescriptor(self: *Machine, index: usize, uefi_type: u64, base: u64, end: u64) void {
        const descriptor = self.at([efi_stride]u8, efi_map_at + index * efi_stride);
        @memset(descriptor, 0xee); // the padding and what a newer firmware appends
        std.mem.writeInt(u32, descriptor[0..4], @intCast(uefi_type), .little);
        std.mem.writeInt(u64, descriptor[8..16], base, .little);
        std.mem.writeInt(u64, descriptor[24..32], (end - base) / 4096, .little);
    }

    fn setPages(self: *Machine, index: usize, pages: u64) void {
        const descriptor = self.at([efi_stride]u8, efi_map_at + index * efi_stride);
        std.mem.writeInt(u64, descriptor[24..32], pages, .little);
    }

    fn map(self: *Machine, virt: u64, phys: u64, access: u64) void {
        self.leaf(virt).* = phys | access | present;
    }

    fn unmap(self: *Machine, virt: u64) void {
        self.leaf(virt).* = 0;
    }

    /// The bit on every level, which is what it takes.
    fn openToUser(self: *Machine, virt: u64) void {
        for ([_]u6{ 39, 30, 21, 12 }) |shift| self.entryAt(virt, shift).* |= user;
    }

    fn leaf(self: *Machine, virt: u64) *align(1) u64 {
        return self.entryAt(virt, 12);
    }

    /// The entry that selects with the address bits from `last` up. Makes the tables above it
    /// if needed.
    fn entryAt(self: *Machine, virt: u64, last: u6) *align(1) u64 {
        var table: u64 = tables_at;
        var shift: u6 = 39;
        while (true) : (shift -= 9) {
            const found = self.at(u64, table + (virt >> shift & 511) * 8);
            if (shift == last) return found;
            if (found.* == 0) {
                found.* = (tables_at + self.used_tables * 4096) | present | write;
                self.used_tables += 1;
            }
            table = found.* & 0x000ffffffffff000;
        }
    }

    fn configure(self: *Machine, index: usize, guid: uefi.Guid, address: u64) void {
        const entry = self.at([24]u8, configuration_at + index * 24);
        entry[0..16].* = std.mem.toBytes(guid);
        std.mem.writeInt(u64, entry[16..24], address, .little);
    }

    /// Another place, and the firmware says the same.
    fn moveRsdp(self: *Machine, address: u64) void {
        self.bootInfo().rsdp_addr = address;
        self.configure(2, uefi.tables.ConfigurationTable.acpi_20_table_guid, address);
    }

    fn hideConfiguration(self: *Machine) void {
        self.at(u64, system_table_at + 112).* = 0x150000;
    }

    fn fixRsdp(self: *Machine) void {
        const rsdp = self.at([36]u8, rsdp_at);
        rsdp[8] = 0;
        rsdp[8] = checksum(rsdp[0..20]);
        rsdp[32] = 0;
        rsdp[32] = checksum(rsdp);
    }
};

/// The byte that makes the sum 0.
fn checksum(bytes: []const u8) u8 {
    var sum: u8 = 0;
    for (bytes) |byte| sum -%= byte;
    return sum;
}

test "a correct machine passes every check" {
    var machine: Machine = undefined;
    try machine.init();
    defer machine.deinit();
    for (checks.all) |check| {
        var detail: checks.Detail = .{};
        check.run(&machine.handoff, &detail) catch {
            std.debug.print("{s}: {s}\n", .{ check.name, detail.text() });
            return error.TestUnexpectedResult;
        };
    }
}

test "an old RSDP and a missing framebuffer pass as well" {
    var machine: Machine = undefined;
    try machine.init();
    defer machine.deinit();
    const rsdp = machine.at([36]u8, rsdp_at);
    rsdp[15] = 0;
    @memset(rsdp[20..], 0xff); // not part of an ACPI 1.0 structure
    rsdp[8] +%= 2;
    const info = machine.bootInfo();
    info.flags = 0;
    inline for (@typeInfo(boot.BootInfo).@"struct".field_names) |name| {
        if (comptime std.mem.startsWith(u8, name, "fb_")) @field(info, name) = 0;
    }
    for (0..2) |i| machine.unmap(machine.window() + framebuffer_at + i * 4096);
    for (checks.all) |check| {
        var detail: checks.Detail = .{};
        try check.run(&machine.handoff, &detail);
    }
}

const Break = struct {
    check: []const u8,
    /// Must be a part of the reported detail.
    detail: []const u8,
    apply: *const fn (*Machine) void,
};

const breaks = [_]Break{
    .{ .check = "boot_info", .detail = "magic is ", .apply = struct {
        fn f(m: *Machine) void {
            m.bootInfo().magic ^= 1;
        }
    }.f },
    .{ .check = "boot_info", .detail = "major is 1", .apply = struct {
        fn f(m: *Machine) void {
            m.bootInfo().major = 1;
        }
    }.f },
    .{ .check = "boot_info", .detail = "minor is 0", .apply = struct {
        fn f(m: *Machine) void {
            m.bootInfo().minor = 0;
        }
    }.f },
    .{ .check = "boot_info", .detail = "total_size is 176", .apply = struct {
        fn f(m: *Machine) void {
            m.bootInfo().total_size = 176;
        }
    }.f },
    .{ .check = "boot_info", .detail = "flags are 3", .apply = struct {
        fn f(m: *Machine) void {
            m.bootInfo().flags = 3;
        }
    }.f },
    .{ .check = "boot_info", .detail = "reserved0 is 1", .apply = struct {
        fn f(m: *Machine) void {
            m.bootInfo().reserved0 = 1;
        }
    }.f },
    .{ .check = "boot_info", .detail = "reserved1 is 1", .apply = struct {
        fn f(m: *Machine) void {
            m.bootInfo().reserved1 = 1;
        }
    }.f },
    .{ .check = "boot_info", .detail = "4 is not 8-byte aligned", .apply = struct {
        fn f(m: *Machine) void {
            m.state.rdi += 4;
        }
    }.f },
    .{ .check = "segments", .detail = "cs is 38", .apply = struct {
        fn f(m: *Machine) void {
            m.state.cs = 0x38;
        }
    }.f },
    .{ .check = "segments", .detail = "es is 0", .apply = struct {
        fn f(m: *Machine) void {
            m.state.es = 0;
        }
    }.f },
    .{
        .check = "segments",
        .detail = "gdt entry 08 is ",
        .apply = struct {
            fn f(m: *Machine) void {
                m.at([3]u64, gdt_at)[1] = 0x00cf9a000000ffff; // 32-bit code
            }
        }.f,
    },
    .{
        .check = "segments",
        .detail = "gdt entry 10 is ",
        .apply = struct {
            fn f(m: *Machine) void {
                m.at([3]u64, gdt_at)[2] = 0x00cf90000000ffff; // read-only data
            }
        }.f,
    },
    .{ .check = "segments", .detail = "gdt limit is f", .apply = struct {
        fn f(m: *Machine) void {
            m.handoff.gdt.limit = 15;
        }
    }.f },
    .{ .check = "flags", .detail = "IF is 1", .apply = struct {
        fn f(m: *Machine) void {
            m.state.rflags = 0x202;
        }
    }.f },
    .{ .check = "flags", .detail = "DF is 1", .apply = struct {
        fn f(m: *Machine) void {
            m.state.rflags = 0x402;
        }
    }.f },
    .{ .check = "stack", .detail = "rsp%16 is 0", .apply = struct {
        fn f(m: *Machine) void {
            m.state.rsp -= 8;
        }
    }.f },
    .{ .check = "stack", .detail = "return address is dead", .apply = struct {
        fn f(m: *Machine) void {
            m.at(u64, stack_top - 8).* = 0xdead;
        }
    }.f },
    .{ .check = "stack", .detail = "64 KiB below", .apply = struct {
        fn f(m: *Machine) void {
            m.state.rsp = m.window() + tables_at + 0xfff8;
        }
    }.f },
    .{ .check = "stack", .detail = "is not in the direct map", .apply = struct {
        fn f(m: *Machine) void {
            m.state.rsp = 0x1008;
        }
    }.f },
    .{ .check = "control", .detail = "CR0.WP is 0", .apply = struct {
        fn f(m: *Machine) void {
            m.state.cr0 &= ~@as(u64, 1 << 16);
        }
    }.f },
    .{ .check = "control", .detail = "EFER.NXE is 0", .apply = struct {
        fn f(m: *Machine) void {
            m.state.efer &= ~@as(u64, 1 << 11);
        }
    }.f },
    .{
        .check = "control",
        .detail = "CR4 is 668, but only PAE and MCE may be set",
        .apply = struct {
            fn f(m: *Machine) void {
                m.state.cr4 = 0x668; // as OVMF leaves it
            }
        }.f,
    },
    .{ .check = "control", .detail = "CR4.LA57 is 1", .apply = struct {
        fn f(m: *Machine) void {
            m.state.cr4 |= 1 << 12;
        }
    }.f },
    .{ .check = "page_tables", .detail = "148000 is open to user mode", .apply = struct {
        fn f(m: *Machine) void {
            m.openToUser(switch_code_at);
        }
    }.f },
    .{ .check = "page_tables", .detail = "ffffffff80002000 is open to user mode", .apply = struct {
        fn f(m: *Machine) void {
            m.openToUser(kernel_virt + 0x2000);
        }
    }.f },
    .{ .check = "page_tables", .detail = "110000 is open to user mode", .apply = struct {
        fn f(m: *Machine) void {
            m.openToUser(m.window() + info_at);
        }
    }.f },
    // A large page.
    .{ .check = "page_tables", .detail = "40000000 is open to user mode", .apply = struct {
        fn f(m: *Machine) void {
            m.entryAt(0x40000000, 21).* = 0x200000 | present | large | user;
            m.entryAt(0, 39).* |= user;
            m.entryAt(0x40000000, 30).* |= user;
        }
    }.f },
    .{ .check = "page_tables", .detail = "CR3 has cache bits 8", .apply = struct {
        fn f(m: *Machine) void {
            m.handoff.walker.cr3 |= write_through;
        }
    }.f },
    .{ .check = "page_tables", .detail = "CR3 has cache bits 10", .apply = struct {
        fn f(m: *Machine) void {
            m.handoff.walker.cr3 |= cache_disable;
        }
    }.f },
    .{ .check = "page_tables", .detail = "pml4 entry for 0 has cache bits 10", .apply = struct {
        fn f(m: *Machine) void {
            m.entryAt(switch_code_at, 39).* |= cache_disable;
        }
    }.f },
    .{ .check = "page_tables", .detail = "pdpt entry for ffffffff80000000 has cache bits 8", .apply = struct {
        fn f(m: *Machine) void {
            m.entryAt(kernel_virt, 30).* |= write_through;
        }
    }.f },
    .{ .check = "page_tables", .detail = "pd entry for 0 has cache bits 18", .apply = struct {
        fn f(m: *Machine) void {
            m.entryAt(switch_code_at, 21).* |= write_through | cache_disable;
        }
    }.f },
    .{ .check = "page_tables", .detail = "pt entry for 148000 has cache bits 10", .apply = struct {
        fn f(m: *Machine) void {
            m.leaf(switch_code_at).* |= cache_disable;
        }
    }.f },
    .{ .check = "page_tables", .detail = "pt entry for ffffffff80001000 has cache bits 80", .apply = struct {
        fn f(m: *Machine) void {
            m.leaf(kernel_virt + 0x1000).* |= 0x80;
        }
    }.f },
    .{ .check = "page_tables", .detail = "pd entry for 40000000 has cache bits 1000", .apply = struct {
        fn f(m: *Machine) void {
            m.entryAt(0x40000000, 21).* = 0x201000 | present | large;
        }
    }.f },
    .{ .check = "page_tables", .detail = "pml4 entry for 0 has reserved bits 80", .apply = struct {
        fn f(m: *Machine) void {
            m.entryAt(switch_code_at, 39).* |= large;
        }
    }.f },
    .{ .check = "page_tables", .detail = "pml4 entry for 0 has reserved bits 100", .apply = struct {
        fn f(m: *Machine) void {
            m.entryAt(switch_code_at, 39).* |= 0x100;
        }
    }.f },
    .{ .check = "page_tables", .detail = "pdpt entry for 40000000 has reserved bits 20000000", .apply = struct {
        fn f(m: *Machine) void {
            m.entryAt(0x40000000, 30).* = 0x60000000 | present | large;
        }
    }.f },
    .{ .check = "page_tables", .detail = "pdpt entry for 40000000 has reserved bits 80", .apply = struct {
        fn f(m: *Machine) void {
            m.handoff.walker.gib_pages = false;
            m.entryAt(0x40000000, 30).* = 0x40000000 | present | large;
        }
    }.f },
    .{ .check = "page_tables", .detail = "pd entry for 40000000 has reserved bits 2000", .apply = struct {
        fn f(m: *Machine) void {
            m.entryAt(0x40000000, 21).* = 0x202000 | present | large;
        }
    }.f },
    .{ .check = "page_tables", .detail = "pt entry for 148000 has reserved bits 10000000000", .apply = struct {
        fn f(m: *Machine) void {
            m.leaf(switch_code_at).* |= 1 << 40;
        }
    }.f },
    .{ .check = "page_tables", .detail = "pdpt entry for 0 has reserved bits 8000000000000", .apply = struct {
        fn f(m: *Machine) void {
            m.entryAt(switch_code_at, 30).* |= 1 << 51;
        }
    }.f },
    // Upper half: beside the kernel, right behind it, larger than it, below the direct map.
    .{ .check = "page_tables", .detail = "ffffffff90000000 is mapped, but belongs to neither", .apply = struct {
        fn f(m: *Machine) void {
            m.map(0xffffffff90000000, 0x5000, write);
        }
    }.f },
    .{ .check = "page_tables", .detail = "ffffffff80005000 is mapped, but belongs to neither", .apply = struct {
        fn f(m: *Machine) void {
            m.map(kernel_virt + 0x5000, 0x5000, no_execute);
        }
    }.f },
    .{ .check = "page_tables", .detail = "ffffffff80000000 is mapped, but belongs to neither", .apply = struct {
        fn f(m: *Machine) void {
            m.entryAt(kernel_virt, 21).* = 0x200000 | present | large;
        }
    }.f },
    .{ .check = "page_tables", .detail = "ffff880000000000 is mapped, but belongs to neither", .apply = struct {
        fn f(m: *Machine) void {
            m.bootInfo().hhdm_offset = 0xffff900000000000;
            m.map(0xffff880000000000, 0x5000, write | no_execute);
        }
    }.f },
    // Reading one of these would be a fault, in the test, too.
    .{ .check = "page_tables", .detail = "pdpt entry for 40000000 leads to a table at 7ffffff000, outside the direct map", .apply = struct {
        fn f(m: *Machine) void {
            m.entryAt(0x40000000, 30).* = 0x7ffffff000 | present;
        }
    }.f },
    .{ .check = "page_tables", .detail = "pd entry for 40000000 leads to a table at 200000000, outside the direct map", .apply = struct {
        fn f(m: *Machine) void {
            m.entryAt(0x40000000, 21).* = 0x200000000 | present;
        }
    }.f },
    // In loader memory, but missing in the direct map.
    .{ .check = "page_tables", .detail = "leads to a table at 148000, outside the direct map", .apply = struct {
        fn f(m: *Machine) void {
            m.entryAt(0x40000000, 21).* = switch_code_at | present;
            m.unmap(m.window() + switch_code_at);
        }
    }.f },
    .{ .check = "memory_map", .detail = "no entries", .apply = struct {
        fn f(m: *Machine) void {
            m.handoff.regions.bytes = m.handoff.regions.bytes[0..0];
        }
    }.f },
    .{ .check = "memory_map", .detail = "address 111004 is not 8-byte aligned", .apply = struct {
        fn f(m: *Machine) void {
            m.bootInfo().memmap_addr += 4;
        }
    }.f },
    .{ .check = "memory_map", .detail = "entry 9 is empty", .apply = struct {
        fn f(m: *Machine) void {
            m.region(9).length = 0;
        }
    }.f },
    .{ .check = "memory_map", .detail = "entry 0 is not page aligned", .apply = struct {
        fn f(m: *Machine) void {
            m.region(0).length -= 1;
        }
    }.f },
    .{ .check = "memory_map", .detail = "entry 9 wraps", .apply = struct {
        fn f(m: *Machine) void {
            m.region(9).length = 0xfffffffffffff000;
        }
    }.f },
    .{ .check = "memory_map", .detail = "starts before", .apply = struct {
        fn f(m: *Machine) void {
            m.region(0).length += 0x1000;
        }
    }.f },
    .{ .check = "memory_map", .detail = "starts before", .apply = struct {
        fn f(m: *Machine) void {
            std.mem.swap(boot.MemoryRegion, @alignCast(m.region(6)), @alignCast(m.region(7)));
        }
    }.f },
    .{ .check = "memory_map", .detail = "entry 4 has kind 8", .apply = struct {
        fn f(m: *Machine) void {
            m.region(4).kind = 8;
        }
    }.f },
    .{ .check = "memory_map", .detail = "entry 1 has reserved=1", .apply = struct {
        fn f(m: *Machine) void {
            m.region(1).reserved = 1;
        }
    }.f },
    .{ .check = "ownership", .detail = "is not all Kernel", .apply = struct {
        fn f(m: *Machine) void {
            m.region(2).kind = Kind.usable;
        }
    }.f },
    .{ .check = "ownership", .detail = "bytes are Kernel, but", .apply = struct {
        fn f(m: *Machine) void {
            m.region(3).kind = Kind.kernel;
        }
    }.f },
    .{ .check = "ownership", .detail = "BootInfo at ", .apply = struct {
        fn f(m: *Machine) void {
            m.state.rdi = m.window() + 0x5000;
        }
    }.f },
    .{ .check = "ownership", .detail = "memory map at 5000", .apply = struct {
        fn f(m: *Machine) void {
            m.bootInfo().memmap_addr = 0x5000;
        }
    }.f },
    .{ .check = "ownership", .detail = "UEFI memory map at 5000", .apply = struct {
        fn f(m: *Machine) void {
            m.bootInfo().efi_memmap_addr = 0x5000;
        }
    }.f },
    .{ .check = "ownership", .detail = "GDT at ", .apply = struct {
        fn f(m: *Machine) void {
            m.handoff.gdt.base = m.window() + 0x5000;
        }
    }.f },
    .{
        .check = "ownership",
        .detail = "page table at 7000",
        .apply = struct {
            fn f(m: *Machine) void {
                m.at(u64, tables_at + 8).* = 0x7000 | present; // an otherwise harmless extra table
            }
        }.f,
    },
    .{ .check = "ownership", .detail = "page table at 100000 is not", .apply = struct {
        fn f(m: *Machine) void {
            m.region(0).length += 0x1000;
            m.region(1).base += 0x1000;
            m.region(1).length -= 0x1000;
        }
    }.f },
    .{ .check = "ownership", .detail = "page table at 7ffffff000 is not", .apply = struct {
        fn f(m: *Machine) void {
            m.entryAt(0x40000000, 30).* = 0x7ffffff000 | present;
        }
    }.f },
    .{ .check = "kernel_pages", .detail = "ffffffff80001000 is not mapped", .apply = struct {
        fn f(m: *Machine) void {
            m.leaf(kernel_virt + 0x1000).* |= 1 << 51;
        }
    }.f },
    .{ .check = "direct_map", .detail = "30000000 is not mapped", .apply = struct {
        fn f(m: *Machine) void {
            m.leaf(m.window() + framebuffer_at).* |= 1 << 51;
        }
    }.f },
    // Two things in the same place.
    .{ .check = "ownership", .detail = "page table at 100000+1000 overlaps the stack at ffff8+10008", .apply = struct {
        fn f(m: *Machine) void {
            m.state.rsp = m.window() + tables_at + 0xfff8;
        }
    }.f },
    .{ .check = "ownership", .detail = "stack at 108ff8+10008 overlaps the BootInfo at 110000+a8", .apply = struct {
        fn f(m: *Machine) void {
            m.state.rsp = m.window() + 0x118ff8;
        }
    }.f },
    .{ .check = "ownership", .detail = "memory map at 1100a0+140 overlaps the BootInfo at 110000+a8", .apply = struct {
        fn f(m: *Machine) void {
            m.bootInfo().memmap_addr = info_at + 160;
        }
    }.f },
    .{ .check = "ownership", .detail = "UEFI memory map at 110d38+2d0 overlaps the memory map at 111000+140", .apply = struct {
        fn f(m: *Machine) void {
            m.bootInfo().efi_memmap_addr = map_at - good_efi_map.len * efi_stride + 8;
        }
    }.f },
    .{ .check = "ownership", .detail = "GDT at 1382c8+18 overlaps the UEFI memory map at 138000+2d0", .apply = struct {
        fn f(m: *Machine) void {
            m.handoff.gdt.base = m.window() + efi_map_at + good_efi_map.len * efi_stride - 8;
        }
    }.f },
    .{ .check = "ownership", .detail = "page table at 102000+1000 overlaps the GDT at 102ff8+18", .apply = struct {
        fn f(m: *Machine) void {
            m.handoff.gdt.base = m.window() + tables_at + 0x2ff8;
        }
    }.f },
    .{ .check = "bss", .detail = "not zero at ffffffff80003ff8", .apply = struct {
        fn f(m: *Machine) void {
            m.state.dirty_bss = kernel_virt + 0x3ff8;
        }
    }.f },
    .{ .check = "kernel_pages", .detail = "ffffffff80002000 is writable", .apply = struct {
        fn f(m: *Machine) void {
            m.leaf(kernel_virt + 0x2000).* |= write;
        }
    }.f },
    .{ .check = "kernel_pages", .detail = "ffffffff80004000 is executable", .apply = struct {
        fn f(m: *Machine) void {
            m.leaf(kernel_virt + 0x4000).* &= ~@as(u64, no_execute);
        }
    }.f },
    .{ .check = "kernel_pages", .detail = "ffffffff80001000 is at 144000, not 141000", .apply = struct {
        fn f(m: *Machine) void {
            m.map(kernel_virt + 0x1000, kernel_at + 0x4000, 0);
        }
    }.f },
    .{ .check = "kernel_pages", .detail = "ffffffff80003000 is not mapped", .apply = struct {
        fn f(m: *Machine) void {
            m.unmap(kernel_virt + 0x3000);
        }
    }.f },
    .{ .check = "kernel_pages", .detail = "kernel_size is 6000", .apply = struct {
        fn f(m: *Machine) void {
            m.bootInfo().kernel_size = 0x6000;
        }
    }.f },
    .{ .check = "kernel_pages", .detail = "kernel_virt_base is ", .apply = struct {
        fn f(m: *Machine) void {
            m.bootInfo().kernel_virt_base += 0x1000;
        }
    }.f },
    .{ .check = "direct_map", .detail = "is not 1 GiB aligned", .apply = struct {
        fn f(m: *Machine) void {
            m.bootInfo().hhdm_offset += 0x1000;
        }
    }.f },
    .{ .check = "direct_map", .detail = "175000 is not mapped", .apply = struct {
        fn f(m: *Machine) void {
            m.unmap(m.window() + 0x175000);
        }
    }.f },
    .{ .check = "direct_map", .detail = "175000 leads to 176000", .apply = struct {
        fn f(m: *Machine) void {
            m.map(m.window() + 0x175000, 0x176000, write | no_execute);
        }
    }.f },
    .{ .check = "direct_map", .detail = "140000 is read-only", .apply = struct {
        fn f(m: *Machine) void {
            m.map(m.window() + 0x140000, 0x140000, no_execute);
        }
    }.f },
    .{ .check = "direct_map", .detail = "3ff000 is executable", .apply = struct {
        fn f(m: *Machine) void {
            m.map(m.window() + 0x3ff000, 0x3ff000, write);
        }
    }.f },
    .{ .check = "direct_map", .detail = "30001000 is not mapped", .apply = struct {
        fn f(m: *Machine) void {
            m.unmap(m.window() + framebuffer_at + 0x1000);
        }
    }.f },
    .{ .check = "direct_map", .detail = "150000 is mapped, but should not be", .apply = struct {
        fn f(m: *Machine) void {
            m.map(m.window() + 0x150000, 0x150000, write | no_execute);
        }
    }.f },
    .{ .check = "direct_map", .detail = "30002000 is mapped, but should not be", .apply = struct {
        fn f(m: *Machine) void {
            m.map(m.window() + 0x30002000, 0x30002000, write | no_execute);
        }
    }.f },
    .{ .check = "framebuffer", .detail = "fffffffffffff000+2000 is not physical memory", .apply = struct {
        fn f(m: *Machine) void {
            m.bootInfo().fb_addr = 0xfffffffffffff000;
            m.bootInfo().fb_size = 0x2000;
        }
    }.f },
    .{ .check = "framebuffer", .detail = "fffffff000+1400 is not physical memory", .apply = struct {
        fn f(m: *Machine) void {
            m.bootInfo().fb_addr = (1 << 40) - 0x1000;
        }
    }.f },
    .{ .check = "direct_map", .detail = "fffffff000 is not mapped", .apply = struct {
        fn f(m: *Machine) void {
            m.bootInfo().fb_addr = (1 << 40) - 0x1000;
        }
    }.f },
    .{ .check = "framebuffer", .detail = "pitch 252 is too small", .apply = struct {
        fn f(m: *Machine) void {
            m.bootInfo().fb_pitch = 252;
        }
    }.f },
    .{ .check = "framebuffer", .detail = "is too small for 17 lines", .apply = struct {
        fn f(m: *Machine) void {
            m.bootInfo().fb_height = 17;
        }
    }.f },
    .{ .check = "framebuffer", .detail = "bpp is 30", .apply = struct {
        fn f(m: *Machine) void {
            m.bootInfo().fb_bpp = 30;
        }
    }.f },
    .{ .check = "framebuffer", .detail = "mask ff00 overlaps another", .apply = struct {
        fn f(m: *Machine) void {
            m.bootInfo().fb_blue_mask = 0xff00;
        }
    }.f },
    .{ .check = "framebuffer", .detail = "has gaps", .apply = struct {
        fn f(m: *Machine) void {
            m.bootInfo().fb_blue_mask = 0x5f;
        }
    }.f },
    .{ .check = "framebuffer", .detail = "masks use ffffff at 16 bpp", .apply = struct {
        fn f(m: *Machine) void {
            m.bootInfo().fb_bpp = 16;
        }
    }.f },
    .{ .check = "framebuffer", .detail = "without a framebuffer", .apply = struct {
        fn f(m: *Machine) void {
            m.bootInfo().flags = 0;
        }
    }.f },
    .{ .check = "framebuffer", .detail = "overlaps Usable memory at 200000", .apply = struct {
        fn f(m: *Machine) void {
            m.bootInfo().fb_addr = 0x1ff000;
        }
    }.f },
    .{ .check = "framebuffer", .detail = "overlaps BootloaderReclaimable memory at 100000", .apply = struct {
        fn f(m: *Machine) void {
            m.bootInfo().fb_addr = 0x13f000;
        }
    }.f },
    .{ .check = "framebuffer", .detail = "overlaps Kernel memory at 140000", .apply = struct {
        fn f(m: *Machine) void {
            m.bootInfo().fb_addr = 0x143000;
        }
    }.f },
    .{ .check = "acpi", .detail = "no RSDP", .apply = struct {
        fn f(m: *Machine) void {
            m.bootInfo().rsdp_addr = 0;
        }
    }.f },
    .{ .check = "acpi", .detail = "no signature at 160010", .apply = struct {
        fn f(m: *Machine) void {
            m.at(u8, rsdp_at).* ^= 1;
        }
    }.f },
    // A virtual address, the table that is too old, and one more wrong address.
    .{ .check = "acpi", .detail = "but UEFI has the ACPI 2.0 table at 160010", .apply = struct {
        fn f(m: *Machine) void {
            m.bootInfo().rsdp_addr += m.window();
        }
    }.f },
    .{ .check = "acpi", .detail = "rsdp_addr is 160100, but UEFI has the ACPI 2.0 table at 160010", .apply = struct {
        fn f(m: *Machine) void {
            m.bootInfo().rsdp_addr = old_rsdp_at;
        }
    }.f },
    .{ .check = "acpi", .detail = "rsdp_addr is 150000, but UEFI has the ACPI 2.0 table at 160010", .apply = struct {
        fn f(m: *Machine) void {
            m.bootInfo().rsdp_addr = 0x150000;
        }
    }.f },
    .{ .check = "acpi", .detail = "but UEFI has the ACPI 1.0 table at 160100", .apply = struct {
        fn f(m: *Machine) void {
            m.at(u64, system_table_at + 104).* = 2;
        }
    }.f },
    .{ .check = "acpi", .detail = "UEFI has no ACPI table", .apply = struct {
        fn f(m: *Machine) void {
            m.at(u64, system_table_at + 104).* = 1;
        }
    }.f },
    // Nothing to compare with.
    .{ .check = "acpi", .detail = " is not physical memory", .apply = struct {
        fn f(m: *Machine) void {
            m.hideConfiguration();
            m.bootInfo().rsdp_addr += m.window();
        }
    }.f },
    .{ .check = "acpi", .detail = "10000000000 is not physical memory", .apply = struct {
        fn f(m: *Machine) void {
            m.at(u64, system_table_at + 104).* = std.math.maxInt(u64);
            m.bootInfo().rsdp_addr = 1 << 40;
        }
    }.f },
    .{ .check = "acpi", .detail = "161000 is not mapped", .apply = struct {
        fn f(m: *Machine) void {
            m.hideConfiguration();
            m.bootInfo().rsdp_addr = 0x161000;
            m.unmap(m.window() + 0x161000);
        }
    }.f },
    .{ .check = "acpi", .detail = "no signature at 160800", .apply = struct {
        fn f(m: *Machine) void {
            m.hideConfiguration();
            m.bootInfo().rsdp_addr = 0x160800;
        }
    }.f },
    .{ .check = "acpi", .detail = "checksum of the first 20 bytes is 1", .apply = struct {
        fn f(m: *Machine) void {
            m.at(u8, rsdp_at + 9).* += 1;
        }
    }.f },
    .{ .check = "acpi", .detail = "checksum of all 36 bytes is 1", .apply = struct {
        fn f(m: *Machine) void {
            m.at(u8, rsdp_at + 24).* += 1;
        }
    }.f },
    // Long enough to run from the mapped page into the unmapped ones behind it.
    .{ .check = "acpi", .detail = "RSDP length is 4096", .apply = struct {
        fn f(m: *Machine) void {
            m.unmap(m.window() + rsdp_at / 4096 * 4096 + 4096);
            m.at(u8, rsdp_at + 20).* = 0;
            m.at(u8, rsdp_at + 21).* = 0x10;
        }
    }.f },
    .{ .check = "acpi", .detail = "RSDP length is 35", .apply = struct {
        fn f(m: *Machine) void {
            m.at(u8, rsdp_at + 20).* = 35;
        }
    }.f },
    .{ .check = "efi_tables", .detail = "no system table signature", .apply = struct {
        fn f(m: *Machine) void {
            m.bootInfo().efi_system_table += 8;
        }
    }.f },
    .{ .check = "efi_tables", .detail = "is not a multiple of 48", .apply = struct {
        fn f(m: *Machine) void {
            m.bootInfo().efi_memmap_size += 40;
        }
    }.f },
    // Entries that overlap, with the list as if they did not.
    .{ .check = "memory_kinds", .detail = "16f000 is AcpiReclaimable, but UEFI type 10 must be AcpiNvs", .apply = struct {
        fn f(m: *Machine) void {
            m.setDescriptor(9, 10, 0x16f000, 0x180000);
        }
    }.f },
    .{ .check = "memory_kinds", .detail = "150000 is Usable, but UEFI type 0 must be Reserved", .apply = struct {
        fn f(m: *Machine) void {
            m.setDescriptor(14, 7, 0x150000, 0x151000);
            m.region(4).kind = Kind.usable;
        }
    }.f },
    .{ .check = "memory_kinds", .detail = "110000 is loader memory, but UEFI types 2 and 9 claim it", .apply = struct {
        fn f(m: *Machine) void {
            m.setDescriptor(14, 9, 0x110000, 0x111000);
        }
    }.f },
    // Entry 1 ends beyond 64 bits, so nothing backs its part of the list.
    .{ .check = "memory_kinds", .detail = "280000 is Usable, but not in the UEFI map", .apply = struct {
        fn f(m: *Machine) void {
            m.setPages(1, 1 << 52);
        }
    }.f },
    .{ .check = "memory_kinds", .detail = "170000 is Usable, but UEFI type 10 must be AcpiNvs", .apply = struct {
        fn f(m: *Machine) void {
            m.region(6).kind = Kind.usable;
        }
    }.f },
    .{ .check = "memory_kinds", .detail = "150000 is Usable, but UEFI type 0 must be Reserved", .apply = struct {
        fn f(m: *Machine) void {
            m.region(4).kind = Kind.usable;
        }
    }.f },
    .{ .check = "memory_kinds", .detail = "144000 is BootloaderReclaimable, but UEFI type 2 must be Kernel", .apply = struct {
        fn f(m: *Machine) void {
            m.region(2).length -= 0x1000;
            m.region(3).base -= 0x1000;
            m.region(3).length += 0x1000;
        }
    }.f },
    .{ .check = "memory_kinds", .detail = "145000 is Kernel, but UEFI type 2 must be BootloaderReclaimable", .apply = struct {
        fn f(m: *Machine) void {
            m.region(3).kind = Kind.kernel;
        }
    }.f },
    // Missing regions: a whole one, and only the end of one.
    .{ .check = "memory_kinds", .detail = "200000 is not listed, but UEFI type 4 must be Usable", .apply = struct {
        fn f(m: *Machine) void {
            m.handoff.regions.bytes = m.handoff.regions.bytes[0 .. (good_map.len - 1) * map_stride];
        }
    }.f },
    .{ .check = "memory_kinds", .detail = "3ff000 is not listed, but UEFI type 7 must be Usable", .apply = struct {
        fn f(m: *Machine) void {
            m.region(9).length -= 0x1000;
        }
    }.f },
    // Invented ones: longer than the firmware's, over memory that must be Reserved, and
    // where the firmware reported nothing at all.
    .{ .check = "memory_kinds", .detail = "400000 is Usable, but not in the UEFI map", .apply = struct {
        fn f(m: *Machine) void {
            m.region(9).length += 0x1000;
        }
    }.f },
    .{ .check = "memory_kinds", .detail = "1a0000 is Unusable, but UEFI type 14 must be Reserved", .apply = struct {
        fn f(m: *Machine) void {
            m.region(8).length += 0x1000;
        }
    }.f },
    .{ .check = "memory_kinds", .detail = "fec00000 is EfiRuntime, but UEFI type 11 must be Reserved", .apply = struct {
        fn f(m: *Machine) void {
            m.region(4).* = .{ .base = 0xfec00000, .length = 0x1000, .kind = Kind.efi_runtime };
        }
    }.f },
    .{ .check = "memory_kinds", .detail = "80000000 is Usable, but not in the UEFI map", .apply = struct {
        fn f(m: *Machine) void {
            m.region(4).* = .{ .base = 0x80000000, .length = 0x1000, .kind = Kind.usable };
        }
    }.f },
    // Read from the wrong place, the entries end beyond 64 bits and do not count.
    .{ .check = "memory_kinds", .detail = "0 is Usable, but not in the UEFI map", .apply = struct {
        fn f(m: *Machine) void {
            m.bootInfo().efi_memmap_addr += 8;
        }
    }.f },
    .{ .check = "memory_kinds", .detail = "UEFI map entry 14 starts at fec00800", .apply = struct {
        fn f(m: *Machine) void {
            m.at(u8, efi_map_at + 14 * efi_stride + 9).* = 8;
        }
    }.f },
    // 15 entries of 48 bytes are also 18 of 40, so the size alone does not give it away.
    .{ .check = "memory_kinds", .detail = "UEFI map entry ", .apply = struct {
        fn f(m: *Machine) void {
            m.bootInfo().efi_desc_size = 40;
        }
    }.f },
    .{ .check = "memory_kinds", .detail = "UEFI map of 720 bytes cannot have entries of 56", .apply = struct {
        fn f(m: *Machine) void {
            m.bootInfo().efi_desc_size = 56;
        }
    }.f },
    .{ .check = "memory_kinds", .detail = "UEFI map of 720 bytes cannot have entries of 0", .apply = struct {
        fn f(m: *Machine) void {
            m.bootInfo().efi_desc_size = 0;
        }
    }.f },
    .{ .check = "memory_kinds", .detail = "UEFI map at 150000 is not in the direct map", .apply = struct {
        fn f(m: *Machine) void {
            m.bootInfo().efi_memmap_addr = 0x150000;
        }
    }.f },
    .{ .check = "efi_tables", .detail = "descriptor size is 0", .apply = struct {
        fn f(m: *Machine) void {
            m.bootInfo().efi_desc_size = 0;
        }
    }.f },
    .{ .check = "efi_tables", .detail = "descriptor version is 2", .apply = struct {
        fn f(m: *Machine) void {
            m.bootInfo().efi_desc_version = 2;
        }
    }.f },
};

test "every check notices what it is for" {
    var seen: [checks.all.len]bool = @splat(false);
    for (breaks, 0..) |item, number| {
        var machine: Machine = undefined;
        try machine.init();
        defer machine.deinit();
        item.apply(&machine);
        const index = for (checks.all, 0..) |check, i| {
            if (std.mem.eql(u8, check.name, item.check)) break i;
        } else return error.NoSuchCheck;
        seen[index] = true;
        var detail: checks.Detail = .{};
        if (checks.all[index].run(&machine.handoff, &detail)) |_| {
            std.debug.print("break {d} ({s}, {s}) was not noticed\n", .{ number, item.check, item.detail });
            return error.TestUnexpectedResult;
        } else |_| {}
        if (std.mem.indexOf(u8, detail.text(), item.detail) == null) {
            std.debug.print("break {d} ({s}): \"{s}\" instead of \"{s}\"\n", .{ number, item.check, detail.text(), item.detail });
            return error.TestUnexpectedResult;
        }
    }
    try testing.expect(std.mem.allEqual(bool, &seen, true));
}

test "two entries for the same memory: the stricter kind is the right one" {
    var machine: Machine = undefined;
    try machine.init();
    defer machine.deinit();
    const memory_kinds = for (checks.all) |check| {
        if (std.mem.eql(u8, check.name, "memory_kinds")) break check;
    } else unreachable;
    // UEFI type and kind, weakest first.
    const order = [_][2]u32{
        .{ 7, Kind.usable },      .{ 9, Kind.acpi_reclaimable }, .{ 10, Kind.acpi_nvs },
        .{ 6, Kind.efi_runtime }, .{ 8, Kind.unusable },         .{ 0, Kind.reserved },
    };
    for (order, 0..) |weak, i| {
        for (order[i + 1 ..]) |strict| {
            for ([_][2]u32{ .{ weak[0], strict[0] }, .{ strict[0], weak[0] } }) |types| {
                machine.setDescriptor(12, types[0], 0x190000, 0x1a0000);
                machine.setDescriptor(14, types[1], 0x190000, 0x1a0000);
                var detail: checks.Detail = .{};
                machine.region(8).kind = strict[1];
                try memory_kinds.run(&machine.handoff, &detail);
                machine.region(8).kind = weak[1];
                try testing.expectError(error.CheckFailed, memory_kinds.run(&machine.handoff, &detail));
            }
        }
    }
}

test "a wrong stride that fits the size is noticed by memory_kinds only" {
    var machine: Machine = undefined;
    try machine.init();
    defer machine.deinit();
    machine.bootInfo().efi_desc_size = 40;
    for (checks.all) |check| {
        var detail: checks.Detail = .{};
        const passed = if (check.run(&machine.handoff, &detail)) |_| true else |_| false;
        try testing.expectEqual(!std.mem.eql(u8, check.name, "memory_kinds"), passed);
    }
}

test "what the contract leaves open passes every check" {
    const allowed = [_]*const fn (*Machine) void{
        struct {
            fn withoutMachineChecks(m: *Machine) void {
                m.state.cr4 = 0x20;
            }
        }.withoutMachineChecks,
        // Reserved memory, memory that is not listed, and the end of what is mapped.
        struct {
            fn rsdpInReservedMemory(m: *Machine) void {
                m.moveRsdp(0x150000);
            }
        }.rsdpInReservedMemory,
        struct {
            fn rsdpInUnlistedMemory(m: *Machine) void {
                m.moveRsdp(0xe0000000);
            }
        }.rsdpInUnlistedMemory,
        struct {
            fn rsdpHalfInReservedMemory(m: *Machine) void {
                m.moveRsdp(0x150000 - 16);
            }
        }.rsdpHalfInReservedMemory,
        struct {
            fn onlyAcpi1(m: *Machine) void {
                m.at(u64, system_table_at + 104).* = 2;
                m.bootInfo().rsdp_addr = old_rsdp_at;
            }
        }.onlyAcpi1,
        // Then nobody can say where it should be.
        struct {
            fn configurationInReservedMemory(m: *Machine) void {
                m.hideConfiguration();
                m.bootInfo().rsdp_addr = 0xe0000000;
            }
        }.configurationInReservedMemory,
        struct {
            fn thingsSideBySide(m: *Machine) void {
                m.handoff.gdt.base = m.window() + info_at + 168;
                m.at([3]u64, info_at + 168).* = m.at([3]u64, gdt_at).*;
                // The stack from the end of the memory map to the start of the other one.
                m.state.rsp = m.window() + efi_map_at - 8;
                m.bootInfo().memmap_addr = efi_map_at - boot.min_stack_size - 8 - good_map.len * map_stride;
            }
        }.thingsSideBySide,
        struct {
            fn oneTableForTwoPlaces(m: *Machine) void {
                m.entryAt(0x40000000, 30).* = m.entryAt(switch_code_at, 30).*;
            }
        }.oneTableForTwoPlaces,
        // Overlapping entries that the list resolves to the strictest kind, a duplicate, and
        // an entry that ends beyond 64 bits.
        struct {
            fn overlapWithStricterKind(m: *Machine) void {
                m.setDescriptor(9, 10, 0x16f000, 0x180000);
                m.region(5).length -= 0x1000;
                m.region(6).base -= 0x1000;
                m.region(6).length += 0x1000;
            }
        }.overlapWithStricterKind,
        struct {
            fn sameEntryTwice(m: *Machine) void {
                m.setDescriptor(14, 7, 0x280000, 0x400000);
            }
        }.sameEntryTwice,
        struct {
            fn entryBeyondTheEnd(m: *Machine) void {
                m.setDescriptor(14, 7, 0x50000000, 0x50001000);
                m.setPages(14, std.math.maxInt(u64));
            }
        }.entryBeyondTheEnd,
        // Some displays use ordinary memory, which the firmware reserves for them.
        struct {
            fn framebufferInReservedMemory(m: *Machine) void {
                m.bootInfo().fb_addr = 0x150000;
                for (0..2) |i| {
                    m.map(m.window() + 0x150000 + i * 4096, 0x150000 + i * 4096, write | no_execute);
                    m.unmap(m.window() + framebuffer_at + i * 4096);
                }
            }
        }.framebufferInReservedMemory,
        // The U/S bit opens a page only if every level has it.
        struct {
            fn userBitOnOneLevel(m: *Machine) void {
                m.leaf(kernel_virt).* |= user;
                m.leaf(m.window() + info_at).* |= user;
                m.leaf(switch_code_at).* |= user;
            }
        }.userBitOnOneLevel,
        struct {
            fn userBitOnAllLevelsButOne(m: *Machine) void {
                m.openToUser(switch_code_at);
                m.entryAt(switch_code_at, 21).* ^= user;
            }
        }.userBitOnAllLevelsButOne,
        struct {
            fn noIdentityMapping(m: *Machine) void {
                m.entryAt(switch_code_at, 39).* = 0;
            }
        }.noIdentityMapping,
        // Large pages, the bits that the CPU ignores, and those that it sets by itself.
        struct {
            fn otherMappingsAtLowAddresses(m: *Machine) void {
                m.entryAt(0x40000000, 30).* = 0x40000000 | present | large | 0x60;
                m.entryAt(0x80000000, 21).* = 0x200000 | present | large | 0xe00 | 0x3ff << 52;
            }
        }.otherMappingsAtLowAddresses,
    };
    for (allowed) |apply| {
        var machine: Machine = undefined;
        try machine.init();
        defer machine.deinit();
        apply(&machine);
        for (checks.all) |check| {
            var detail: checks.Detail = .{};
            try check.run(&machine.handoff, &detail);
        }
    }
}

/// Runs every check. What they say does not matter here, only that they come back.
fn survive(machine: *Machine) void {
    for (checks.all) |check| {
        var detail: checks.Detail = .{};
        check.run(&machine.handoff, &detail) catch {};
    }
}

test "no value in BootInfo or in the maps makes a check panic" {
    var machine: Machine = undefined;
    try machine.init();
    defer machine.deinit();
    const extremes = [_]u64{
        0,                1,          4,                     8,                     0xfff,                 0x1000,              0x7fffffff,
        0x80000000,       0xffffffff, 0x100000000,           (1 << 40) - 0x1000,    1 << 40,               1 << 47,             1 << 52,
        (1 << 63) - 1,    1 << 63,    0 -% machine.window(), 0 -% @as(u64, 0x2000), 0 -% @as(u64, 0x1000), 0 -% @as(u64, 0x18), 0 -% @as(u64, 8),
        0 -% @as(u64, 1),
    };
    const good_info = machine.bootInfo().*;
    const maps = machine.memory[map_at .. map_at + good_map.len * map_stride];
    const raw = machine.memory[efi_map_at .. efi_map_at + good_efi_map.len * efi_stride];
    const good_maps = try testing.allocator.dupe(u8, maps);
    defer testing.allocator.free(good_maps);
    const good_raw = try testing.allocator.dupe(u8, raw);
    defer testing.allocator.free(good_raw);

    // One field at a time, then up to four at once.
    inline for (@typeInfo(boot.BootInfo).@"struct".field_names) |name| {
        for (extremes) |value| {
            @field(machine.bootInfo(), name) = @truncate(value);
            survive(&machine);
            machine.bootInfo().* = good_info;
        }
    }
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();
    for (0..500) |_| {
        for (0..random.intRangeAtMost(usize, 1, 4)) |_| {
            const value = extremes[random.uintLessThan(usize, extremes.len)];
            const bytes = std.mem.toBytes(value);
            switch (random.uintLessThan(u8, 3)) {
                0 => {
                    // hhdm_offset stays: the test can only read where its memory really is.
                    const at = 8 * random.uintLessThan(usize, @sizeOf(boot.BootInfo) / 8);
                    if (at != @offsetOf(boot.BootInfo, "hhdm_offset"))
                        std.mem.asBytes(machine.bootInfo())[at..][0..8].* = bytes;
                },
                1 => maps[8 * random.uintLessThan(usize, maps.len / 8) ..][0..8].* = bytes,
                else => raw[8 * random.uintLessThan(usize, raw.len / 8) ..][0..8].* = bytes,
            }
        }
        survive(&machine);
        machine.bootInfo().* = good_info;
        @memcpy(maps, good_maps);
        @memcpy(raw, good_raw);
    }
}
