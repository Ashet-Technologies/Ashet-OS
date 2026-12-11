//! PrimeCell UART (PL011)
//! https://developer.arm.com/documentation/ddi0183/g
const std = @import("std");
const ashet = @import("../../main.zig");
const Driver = ashet.drivers.Driver;
const serial = ashet.abi.io.serial;
const Read_Result = ashet.drivers.Serial_Device.Read_Result;

const PL011 = @This();

driver: Driver,
regs: *volatile Registers,

/// Enables the UART for polled byte transfers and assigns its serial port ID.
pub fn init(base: usize, id: serial.SerialPortID, name: []const u8) PL011 {
    const regs: *volatile Registers = @ptrFromInt(base);
    var control = regs.CR;
    control.uart_enabled = false;
    regs.CR = control;
    regs.IMSC = 0;
    const line_control: Line_Control = .{ .fifo_enabled = true, .data_bits = .eight };
    regs.LCR_H = line_control;
    control.uart_enabled = true;
    control.tx_enabled = true;
    control.rx_enabled = true;
    regs.CR = control;

    return .{
        .driver = .{
            .name = name,
            .class = .{ .serial_device = .{
                .id = id,
                .read_ready = read_ready,
                .write_ready = write_ready,
            } },
        },
        .regs = regs,
    };
}

/// Writes debug output before the driver is installed or outside the serial queue.
pub fn write_debug(base: usize, bytes: []const u8) void {
    const regs: *volatile Registers = @ptrFromInt(base);
    const saved = regs.CR;
    var control = saved;
    control.uart_enabled = true;
    control.tx_enabled = true;
    regs.CR = control;
    defer regs.CR = saved;

    for (bytes) |byte| {
        while (regs.FR.tx_full) {}
        write_byte(regs, byte);
    }
}

fn read_ready(driver: *Driver, bytes: []u8) Read_Result {
    const regs = driver.resolve(PL011, "driver").regs;
    for (bytes, 0..) |*byte, count| {
        if (regs.FR.rx_empty)
            return .{ count, .none };

        const data = regs.DR;
        const status = receive_error(data);
        if (status != .none) {
            regs.RSR_ECR = 0;
            return .{ count, status };
        }
        byte.* = data.byte;
    }
    return .{ bytes.len, .none };
}

fn receive_error(data: Data) serial.SerialPortError {
    if (data.overrun_error)
        return .overrun_error;
    if (data.break_detected)
        return .break_detected;
    if (data.parity_error)
        return .parity_error;
    if (data.framing_error)
        return .framing_error;
    return .none;
}

fn write_ready(driver: *Driver, bytes: []const u8) usize {
    const regs = driver.resolve(PL011, "driver").regs;
    for (bytes, 0..) |byte, count| {
        if (regs.FR.tx_full)
            return count;

        write_byte(regs, byte);
    }
    return bytes.len;
}

fn write_byte(regs: *volatile Registers, byte: u8) void {
    // Construct the value separately so Zig writes DR once per byte.
    const data: Data = .{ .byte = byte };
    regs.DR = data;
}

const Data = packed struct(u32) {
    byte: u8,
    framing_error: bool = false,
    parity_error: bool = false,
    break_detected: bool = false,
    overrun_error: bool = false,
    _reserved: u20 = 0,
};

const Flags = packed struct(u32) {
    clear_to_send: bool,
    data_set_ready: bool,
    data_carrier_detect: bool,
    busy: bool,
    rx_empty: bool,
    tx_full: bool,
    rx_full: bool,
    tx_empty: bool,
    ring_indicator: bool,
    _reserved: u23,
};

const Line_Control = packed struct(u32) {
    send_break: bool = false,
    parity_enabled: bool = false,
    even_parity: bool = false,
    two_stop_bits: bool = false,
    fifo_enabled: bool,
    data_bits: enum(u2) { five, six, seven, eight },
    stick_parity: bool = false,
    _reserved: u24 = 0,
};

const Control = packed struct(u32) {
    uart_enabled: bool,
    irda_enabled: bool,
    irda_low_power: bool,
    _reserved0: u4,
    loopback: bool,
    tx_enabled: bool,
    rx_enabled: bool,
    data_terminal_ready: bool,
    request_to_send: bool,
    out1: bool,
    out2: bool,
    rts_flow_control: bool,
    cts_flow_control: bool,
    _reserved1: u16,
};

/// The PL011 register block with 32-bit MMIO access.
pub const Registers = extern struct {
    //!
    //! https://developer.arm.com/documentation/ddi0183/g/programmers-model/summary-of-registers
    //!

    DR: Data, // 0x000
    RSR_ECR: u32, // 0x004
    _reserved0: [4]u32, // 0x008 … 0x014
    FR: Flags, // 0x018
    _reserved1: u32, // 0x01C
    ILPR: u32, // 0x020
    IBRD: u32, // 0x024
    FBRD: u32, // 0x028
    LCR_H: Line_Control, // 0x02C
    CR: Control, // 0x030
    IFLS: u32, // 0x034
    IMSC: u32, // 0x038
    RIS: u32, // 0x03C
    MIS: u32, // 0x040
    ICR: u32, // 0x044
    DMACR: u32, // 0x048

    _reserved2: [997]u32, // 0x04C…0xFDC

    PeriphID0: u32, // 0xFE0
    PeriphID1: u32, // 0xFE4
    PeriphID2: u32, // 0xFE8
    PeriphID3: u32, // 0xFEC
    PCellID0: u32, // 0xFF0
    PCellID1: u32, // 0xFF4
    PCellID2: u32, // 0xFF8
    PCellID3: u32, // 0xFFC

    comptime {
        if (@sizeOf(@This()) != 0x1000) {
            @compileError(std.fmt.comptimePrint("PL011 registers must be exactly 0x1000 bytes large, but is 0x{X}.", .{@sizeOf(@This())}));
        }
    }

    comptime {
        if (@alignOf(@This()) != 4) {
            @compileError("PL011 registers must be aligned to 4.");
        }
    }

    comptime {
        for (register_info) |reg| {
            const offset, const name = reg;
            if (@offsetOf(@This(), name) != offset) {
                @compileError(std.fmt.comptimePrint("Expected '{s}' to have offset 0x{X:0>3}, but found 0x{X:0>3}.", .{
                    name, offset, @offsetOf(@This(), name),
                }));
            }
        }
    }
};

const register_info = [_]struct { u32, []const u8 }{
    .{ 0x000, "DR" },
    .{ 0x004, "RSR_ECR" },
    .{ 0x018, "FR" },
    .{ 0x020, "ILPR" },
    .{ 0x024, "IBRD" },
    .{ 0x028, "FBRD" },
    .{ 0x02C, "LCR_H" },
    .{ 0x030, "CR" },
    .{ 0x034, "IFLS" },
    .{ 0x038, "IMSC" },
    .{ 0x03C, "RIS" },
    .{ 0x040, "MIS" },
    .{ 0x044, "ICR" },
    .{ 0x048, "DMACR" },
    .{ 0xFE0, "PeriphID0" },
    .{ 0xFE4, "PeriphID1" },
    .{ 0xFE8, "PeriphID2" },
    .{ 0xFEC, "PeriphID3" },
    .{ 0xFF0, "PCellID0" },
    .{ 0xFF4, "PCellID1" },
    .{ 0xFF8, "PCellID2" },
    .{ 0xFFC, "PCellID3" },
};
