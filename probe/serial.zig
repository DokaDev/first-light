// SPDX-License-Identifier: GPL-2.0-or-later
//! COM1, 115200 8N1, polled. A PC without the port reads 0xff everywhere, which would look
//! like input that is always ready, so the port is used only after it has proved itself.
const std = @import("std");
const cpu = @import("cpu.zig");

const base = 0x3f8;
const data = base + 0; // divisor low byte while DLAB is set
const interrupt_enable = base + 1; // divisor high byte while DLAB is set
const fifo_control = base + 2;
const line_control = base + 3;
const modem_control = base + 4;
const line_status = base + 5;
const scratch = base + 7;

const input_ready: u8 = 1 << 0;
const can_send: u8 = 1 << 5;
const all_sent: u8 = 1 << 6;

/// A full 16-byte FIFO takes 1.4 ms to drain and a port read about 1 us, so a working port
/// never comes near this. A port that does is treated as gone.
const patience = 200_000;

/// In .data because the panic path needs it, see fail.zig.
var state: enum { untested, present, absent } linksection(".data") = .untested;

pub fn init() void {
    state = .absent;
    for ([_]u8{ 0x55, 0xaa }) |pattern| {
        cpu.out8(scratch, pattern);
        if (cpu.in8(scratch) != pattern) return;
    }
    // The last text of the firmware may still be on its way out.
    _ = waitFor(all_sent);

    cpu.out8(interrupt_enable, 0);
    cpu.out8(line_control, 0x80); // DLAB
    cpu.out8(data, 1); // 115200 baud
    cpu.out8(interrupt_enable, 0);
    cpu.out8(line_control, 0x03); // 8N1
    cpu.out8(fifo_control, 0x07); // on, and drop what the firmware has not read

    cpu.out8(modem_control, 0x1e); // loopback
    cpu.out8(data, 0xa5);
    const echoed = waitFor(input_ready) and cpu.in8(data) == 0xa5;
    cpu.out8(modem_control, 0x03); // DTR and RTS
    // The FIFO is empty; this read is for QEMU. It stops asking its other side for input
    // while a byte waits, and a read in loopback does not make it start again.
    _ = cpu.in8(data);
    if (echoed) state = .present;
}

pub fn isPresent() bool {
    return state == .present;
}

/// For the panic path, which can run before `init`.
pub fn ensureInit() void {
    if (state == .untested) init();
}

/// At most one line of 256 characters; the rest is cut.
pub fn print(comptime format: []const u8, args: anytype) void {
    var buffer: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    writer.print(format, args) catch {
        buffer[buffer.len - 1] = '\n';
    };
    for (writer.buffered()) |byte| {
        if (byte == '\n') send('\r');
        send(byte);
    }
}

fn send(byte: u8) void {
    if (state != .present) return;
    if (!waitFor(can_send)) {
        state = .absent;
        return;
    }
    cpu.out8(data, byte);
}

pub fn receive() ?u8 {
    if (state != .present or cpu.in8(line_status) & input_ready == 0) return null;
    return cpu.in8(data);
}

fn waitFor(bit: u8) bool {
    for (0..patience) |_| {
        if (cpu.in8(line_status) & bit != 0) return true;
        cpu.pause();
    }
    return false;
}
