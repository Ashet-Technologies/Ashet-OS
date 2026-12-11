const std = @import("std");
const ashet = @import("../../main.zig");
const Read_Result = ashet.drivers.Serial_Device.Read_Result;

pub const Parity = enum(u3) {
    none = 0b000,
    odd = 0b001,
    even = 0b011,
    mark = 0b101,
    space = 0b111,
};

pub const DataBits = enum(u2) {
    five = 0b00,
    six = 0b01,
    seven = 0b10,
    eight = 0b11,
};

pub const StopBits = enum(u1) {
    one = 0,
    two = 1,
};

/// A 16550 driver using the given register access interface.
pub fn NS16C550(comptime IO: type) type {
    return struct {
        const Port = @This();

        driver: ashet.drivers.Driver,
        io: IO,

        pub fn init(io: IO, id: ashet.abi.io.serial.SerialPortID, name: []const u8) Port {
            return .{
                .driver = .{
                    .name = name,
                    .class = .{ .serial_device = .{
                        .id = id,
                        .read_ready = dri_read,
                        .write_ready = dri_write,
                    } },
                },
                .io = io,
            };
        }

        fn dri_read(driver: *ashet.drivers.Driver, bytes: []u8) Read_Result {
            return driver.resolve(Port, "driver").read_ready(bytes);
        }

        fn dri_write(driver: *ashet.drivers.Driver, bytes: []const u8) usize {
            return driver.resolve(Port, "driver").write_ready(bytes);
        }

        fn out(port: *const Port, reg: Register, value: u8) void {
            port.io.write(reg, value);
        }

        fn in(port: *const Port, reg: Register) u8 {
            return port.io.read(reg);
        }

        /// Programs the baud rate, framing, and FIFOs for this UART.
        pub fn configure(port: *const Port, baud_rate: u32, data_bits: DataBits, parity: Parity, stop_bits: StopBits) void {
            const divisor: u16 = @intCast(115_200 / baud_rate);

            var divisor_bits: [2]u8 = undefined;
            std.mem.writeInt(u16, &divisor_bits, divisor, .little);

            // disable interrupts
            port.out(.ier_divh, 0x00);

            // set DLAB, disable everything else
            port.out(.lcr, @bitCast(LCR{
                .data_bits = @fromBackingInt(@intCast(0)),
                .stop_bits = @fromBackingInt(@intCast(0)),
                .parity = @fromBackingInt(@intCast(0)),
                .break_control = false,
                .divisor_latch_access = true,
            }));

            // Set divisor:
            port.out(.data_divl, divisor_bits[0]);
            port.out(.ier_divh, divisor_bits[1]);

            // Configure port
            port.out(.lcr, @bitCast(LCR{
                .parity = parity,
                .data_bits = data_bits,
                .stop_bits = stop_bits,
                .break_control = false,
                .divisor_latch_access = false,
            }));

            // Finalize initialization
            port.out(.iir_fcr, @bitCast(FCR{
                .fifo_enable = true,
                .rx_fifo = .clear,
                .tx_fifo = .clear,
                .dma = .disabled,
                .receiver_trigger = .fourteen,
            }));
            port.out(.mcr, @bitCast(MCR{
                .dtr = true,
                .rts = true,
                .out1 = false,
                .out2 = true,
                .loopback = false,
                .auto_flow_control = false,
            }));
        }

        fn get_lsr(port: *const Port) LSR {
            return @bitCast(port.in(.lsr));
        }

        pub fn can_write(port: *const Port) bool {
            return port.get_lsr().transmit_holding_register == .empty;
        }

        /// Waits for transmit readiness and writes one byte.
        pub fn write_byte(port: *const Port, value: u8) void {
            while (!port.can_write()) {
                // TODO: Add timeout here
            }
            port.out(.data_divl, value);
        }

        /// With the FIFO enabled, THRE indicates that all 16 slots are free.
        pub fn write_ready(port: *const Port, bytes: []const u8) usize {
            if (!port.can_write())
                return 0;
            const count = @min(bytes.len, 16);
            for (bytes[0..count]) |byte| {
                port.out(.data_divl, byte);
            }
            return count;
        }

        /// Reports whether the receive FIFO contains a byte.
        pub fn can_read(port: *const Port) bool {
            return port.get_lsr().data_ready;
        }

        /// Waits for receive readiness and reads one byte.
        pub fn read_byte(port: *const Port) u8 {
            while (!port.can_read()) {
                // TODO: Add timeout here
            }
            return port.in(.data_divl);
        }

        /// Drains the receive FIFO and returns both progress and the reception status.
        pub fn read_ready(port: *const Port, bytes: []u8) Read_Result {
            for (bytes, 0..) |*byte, count| {
                const status = port.get_lsr();
                const available = if (status.data_ready)
                    port.in(.data_divl)
                else
                    null;
                if (status.overrun_error)
                    return .{ count, .overrun_error };
                if (status.break_interrupt)
                    return .{ count, .break_detected };
                if (status.parity_error)
                    return .{ count, .parity_error };
                if (status.framing_error)
                    return .{ count, .framing_error };
                byte.* = available orelse return .{ count, .none };
            }
            return .{ bytes.len, .none };
        }

        /// Probes for a UART using its scratch register and restores the register.
        pub fn is_present(port: *const Port) bool {
            const saved = port.in(.scratch);
            defer port.out(.scratch, saved);
            port.out(.scratch, 0xA5);
            if (port.in(.scratch) != 0xA5)
                return false;
            port.out(.scratch, 0x5A);
            return port.in(.scratch) == 0x5A;
        }
    };
}

const LCR = packed struct(u8) {
    data_bits: DataBits,
    stop_bits: StopBits,
    parity: Parity,
    break_control: bool,
    divisor_latch_access: bool,
};

const FCR = packed struct(u8) {
    fifo_enable: bool,
    rx_fifo: enum(u1) { keep = 0, clear = 1 },
    tx_fifo: enum(u1) { keep = 0, clear = 1 },
    dma: enum(u1) { disabled = 0, enabled = 1 },
    _reserved: u2 = 0,
    receiver_trigger: enum(u2) {
        one = 0b00,
        four = 0b01,
        eight = 0b10,
        fourteen = 0b11,
    },
};

const MCR = packed struct(u8) {
    dtr: bool,
    rts: bool,
    out1: bool,
    out2: bool,
    loopback: bool,
    auto_flow_control: bool,
    _reserved: u2 = 0,
};

const LSR = packed struct(u8) {
    data_ready: bool,
    overrun_error: bool,
    parity_error: bool,
    framing_error: bool,
    break_interrupt: bool,
    transmit_holding_register: enum(u1) { full = 0, empty = 1 },
    transmitter: enum(u1) { busy = 1, idle = 0 },
    rx_fifo_error: bool,
};

pub const Register = enum(u3) {
    data_divl = 0,
    ier_divh = 1,
    iir_fcr = 2,
    lcr = 3,
    mcr = 4,
    lsr = 5,
    msr = 6,
    scratch = 7,
};
