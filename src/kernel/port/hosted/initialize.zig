//!
//! This file implements the shared logic between all hosted implementations
//!

const std = @import("std");
const builtin = @import("builtin");
const ashet = @import("../../main.zig");
const logger = std.log.scoped(.hosted);

const sdl_enabled = false;

const args_parser = @import("args");

const VNC_Server = @import("VNC_Server.zig");
const SDL_Display = @import("SDL_Display.zig");

const sdl = @import("SDL2.zig");

const hw = struct {
    //! list of fixed hardware components

    var systemClock: ashet.drivers.rtc.HostedSystemClock = .{};
};

const KernelOptions = struct {
    @"no-color": bool = false,
};

pub var kernel_options: KernelOptions = .{};

pub var process_init: std.process.Init = undefined;

pub fn io() std.Io {
    return process_init.io;
}

var startup_time: ?std.Io.Timestamp = null;

pub fn get_tick_count_ms() u64 {
    if (startup_time) |sutime| {
        const now = std.Io.Clock.awake.now(io());
        return @intCast(sutime.durationTo(now).toMilliseconds());
    } else {
        return 0;
    }
}

fn assertEndOfOptions(option: []const u8, iter: *std.mem.SplitIterator(u8, .scalar)) void {
    if (iter.peek() == null)
        return;
    badKernelOption(option, "excess options: \"{f}\"", .{std.zig.fmtString(iter.rest())});
}

fn badKernelOption(option: []const u8, comptime reason: []const u8, args: anytype) noreturn {
    std.log.err("bad command line interface: component '{f}': " ++ reason, .{std.zig.fmtString(option)} ++ args);
    std.process.exit(1);
}

fn parse_tcp_endpoint(component: []const u8, iter: *std.mem.SplitIterator(u8, .scalar)) std.Io.net.IpAddress {
    const ip = iter.next() orelse badKernelOption(component, "missing TCP IP address", .{});
    const port_text = iter.next() orelse badKernelOption(component, "missing TCP port", .{});
    if (iter.next() != null)
        badKernelOption(component, "unexpected TCP endpoint argument", .{});

    const port = std.fmt.parseInt(u16, port_text, 10) catch
        badKernelOption(component, "invalid TCP port '{s}'", .{port_text});

    const address = std.Io.net.IpAddress.parse(ip, port) catch
        badKernelOption(component, "invalid numeric IP address '{s}'", .{ip});

    if (address.getPort() == 0)
        badKernelOption(component, "TCP port must be nonzero", .{});

    return address;
}

var global_memory_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
pub const global_memory = global_memory_arena.allocator();

pub const VideoDriverOptions = struct {
    video_out_index: usize,
    res_x: u16,
    res_y: u16,
};

pub const VideoDriverCtor = *const fn (VideoDriverOptions) anyerror!void;

pub fn initialize(comptime video_drivers: std.StaticStringMap(VideoDriverCtor)) !void {
    const shared_video_drivers: []const []const u8 = &.{
        "dummy",
        "vnc",
        "sdl",
        "avap-v1",
        "shm",
        "tcp",
    };

    comptime for (shared_video_drivers) |dri| {
        if (video_drivers.get(dri) != null)
            @compileError("duplicate video driver key: " ++ dri);
    };

    if (sdl_enabled) {
        if (sdl.SDL_Init(sdl.SDL_INIT_EVERYTHING) < 0) {
            @panic("failed to init SDL");
        }
    }

    startup_time = std.Io.Clock.awake.now(io());
    logger.debug("startup time = {?}", .{startup_time});

    ashet.drivers.install(&hw.systemClock.driver);

    var video_out_index: usize = 0;
    var serial_index: u32 = 0;
    var any_sdl_output: bool = false;

    const cli = args_parser.parseForCurrentProcess(KernelOptions, process_init, .print) catch std.process.exit(1);
    kernel_options = cli.options;

    if (kernel_options.@"no-color") {
        ashet.Debug.ansi = false;
    }

    for (cli.positionals) |arg| {
        var iter = std.mem.splitScalar(u8, arg, ';');
        const component = iter.next().?; // first element does always exist

        if (std.mem.eql(u8, component, "drive")) {
            // "drive;<image>;<rw|ro>"
            const disk_file = iter.next() orelse badKernelOption("drive", "missing file name", .{});

            const mode_str = iter.next() orelse "ro";
            const mode: std.Io.Dir.OpenFileOptions.Mode = if (std.mem.eql(u8, mode_str, "ro"))
                std.Io.Dir.OpenFileOptions.Mode.read_only
            else if (std.mem.eql(u8, mode_str, "rw"))
                std.Io.Dir.OpenFileOptions.Mode.read_write
            else
                badKernelOption("drive", "bad mode '{s}'", .{mode_str});

            const file = try std.Io.Dir.cwd().openFile(io(), disk_file, .{ .mode = mode });

            const driver = try global_memory.create(ashet.drivers.block.Host_Disk_Image);

            driver.* = try ashet.drivers.block.Host_Disk_Image.init(file, mode);

            ashet.drivers.install(&driver.driver);
        } else if (std.mem.eql(u8, component, "input")) {
            const device_type = iter.next() orelse badKernelOption("input", "missing input device type", .{});

            if (std.mem.eql(u8, device_type, "evdev")) {
                if (builtin.os.tag == .linux) {
                    // "input;evdev;/dev/input/eventX"
                    const path = iter.next() orelse badKernelOption("input", "missing evdev device path", .{});
                    if (path.len == 0) badKernelOption("input", "empty evdev device path", .{});
                    if (iter.next()) |option| badKernelOption("input", "unexpected option \"{f}\"", .{
                        std.zig.fmtString(option),
                    });

                    const driver = try global_memory.create(ashet.drivers.input.Host_EvDev_Input);
                    driver.* = ashet.drivers.input.Host_EvDev_Input.init(path) catch |err| {
                        badKernelOption("input", "cannot initialize evdev device '{s}': {s}", .{ path, @errorName(err) });
                    };
                    ashet.drivers.install(&driver.driver);
                } else {
                    badKernelOption("input", "evdev is only supported on Linux", .{});
                }
            }
            if (std.mem.eql(u8, device_type, "tcp")) {
                const endpoint = parse_tcp_endpoint(component, &iter);

                const input = try global_memory.create(ashet.drivers.input.Host_TCP_Input);
                input.init(io(), endpoint) catch |err| {
                    badKernelOption("input", "could not connect TCP input to {f}: {t}", .{ endpoint, err });
                };
                ashet.drivers.install(&input.driver);
            } else {
                badKernelOption("input", "bad input device type '{s}'", .{device_type});
            }
        } else if (std.mem.eql(u8, component, "serial")) {
            const id: ashet.abi.io.serial.SerialPortID = @fromBackingInt(serial_index);
            const device_type = iter.next() orelse badKernelOption(arg, "expected serial;dummy or serial;tcp;IP;PORT", .{});

            if (std.mem.eql(u8, device_type, "dummy")) {
                const driver = try global_memory.create(ashet.drivers.Driver);
                driver.* = ashet.drivers.serial.Dummy_Serial.init(id);
                ashet.drivers.install(driver);
            } else if (std.mem.eql(u8, device_type, "tcp")) {
                const endpoint = parse_tcp_endpoint(component, &iter);

                const driver = try global_memory.create(ashet.drivers.serial.Host_TCP_Serial);
                driver.* = ashet.drivers.serial.Host_TCP_Serial.init(io(), endpoint, id) catch |err| {
                    badKernelOption(arg, "could not connect TCP serial to {f}: {t}", .{ endpoint, err });
                };
                ashet.drivers.install(&driver.driver);
            } else {
                badKernelOption(arg, "unknown serial device type '{s}'", .{device_type});
            }

            serial_index += 1;
        } else if (std.mem.eql(u8, component, "video")) {
            // "video;<type>;<width>;<height>;<args>"
            const device_type = iter.next() orelse badKernelOption("video", "missing video device type", .{});

            const res_x_str = iter.next() orelse badKernelOption("video", "missing horizontal resolution", .{});
            const res_y_str = iter.next() orelse badKernelOption("video", "missing vertical resolution", .{});

            const res_x = std.fmt.parseInt(u16, res_x_str, 10) catch badKernelOption("video", "bad horizontal resolution '{s}'", .{res_x_str});
            const res_y = std.fmt.parseInt(u16, res_y_str, 10) catch badKernelOption("video", "bad vertical resolution '{s}'", .{res_y_str});

            if (res_x == 0 or res_y == 0) badKernelOption("video", "resolution must be larger than zero", .{});

            if (std.mem.eql(u8, device_type, "tcp")) {
                const endpoint = parse_tcp_endpoint(component, &iter);

                const screen = try global_memory.create(ashet.drivers.video.Host_TCP_Output);
                screen.init(io(), global_memory, res_x, res_y, endpoint) catch |err| {
                    badKernelOption("video", "could not install {d}x{d} TCP screen at {f}: {t}", .{ res_x, res_y, endpoint, err });
                };
                ashet.drivers.install(&screen.output.driver);
            } else if (std.mem.eql(u8, device_type, "vnc")) {
                // "video;vnc;<width>;<height>;<ip>;<port>"

                const address_str = iter.next() orelse badKernelOption("video", "missing vnc address", .{});
                const port_str = iter.next() orelse badKernelOption("video", "missing vnc port", .{});

                const port = std.fmt.parseInt(u16, port_str, 10) catch badKernelOption("video", "bad vnc endpoint '{s}'", .{port_str});
                const endpoint = std.Io.net.IpAddress.parseIp4(address_str, port) catch badKernelOption("video", "bad vnc endpoint '{s}'", .{address_str});

                const server = try VNC_Server.init(
                    global_memory,
                    endpoint,
                    res_x,
                    res_y,
                );

                ashet.drivers.install(&server.screen.driver);
            } else if (std.mem.eql(u8, device_type, "shm")) {
                const handle_str = iter.next() orelse badKernelOption("video", "missing shared screen handle", .{});
                if (iter.next() != null) {
                    badKernelOption("video", "expected video;shm;<width>;<height>;<handle>", .{});
                }
                const file = parse_screen_file(handle_str) catch {
                    badKernelOption("video", "bad shared screen handle '{s}'", .{handle_str});
                };

                const screen = try global_memory.create(ashet.drivers.video.Host_SHM_Output);
                screen.init(io(), file, res_x, res_y) catch |err| {
                    badKernelOption("video", "could not install shared screen: {t}", .{err});
                };
                ashet.drivers.install(&screen.output.driver);
            } else if (std.mem.eql(u8, device_type, "sdl")) {
                if (sdl_enabled) {
                    const display = try SDL_Display.init(
                        global_memory,
                        video_out_index,
                        res_x,
                        res_y,
                    );

                    ashet.drivers.install(&display.screen.driver);

                    any_sdl_output = true;
                } else {
                    badKernelOption("sdl", "sdl video output disabled!", .{});
                }
            } else if (std.mem.eql(u8, device_type, "dummy")) {
                const driver = try global_memory.create(ashet.drivers.video.Virtual_Video_Output);
                driver.* = ashet.drivers.video.Virtual_Video_Output.init(
                    .new(res_x, res_y),
                );
                ashet.drivers.install(&driver.driver);
            } else if (std.mem.eql(u8, device_type, "avap-v1")) {
                if (res_x != 640 or res_y != 400) badKernelOption("video", "AVAPv1 resolution must be 640x400!", .{});

                const serial_device = iter.next() orelse badKernelOption("video", "missing AVAPv1 serial port", .{});

                const driver = try global_memory.create(ashet.drivers.video.AVAPv1_Framebuffer);
                driver.* = ashet.drivers.video.AVAPv1_Framebuffer.init(serial_device) catch |err| switch (err) {
                    error.BadFile => badKernelOption("video", "bad file: {s}", .{serial_device}),
                    error.DeviceUnresponsive => badKernelOption("video", "AVAP device not responsive", .{}),
                    error.FileNotFound => badKernelOption("video", "missing file: {s}", .{serial_device}),
                    error.IoError => badKernelOption("video", "io error on {s}", .{serial_device}),
                };
                ashet.drivers.install(&driver.driver);
            } else if (video_drivers.get(device_type)) |video_driver_ctor| {
                try video_driver_ctor(.{
                    .video_out_index = video_out_index,
                    .res_x = res_x,
                    .res_y = res_y,
                });
            } else {
                badKernelOption("video", "bad video device type '{s}'", .{device_type});
            }

            if (iter.next()) |option| badKernelOption("video", "unexpected option \"{f}\"", .{
                std.zig.fmtString(option),
            });

            video_out_index += 1;
        } else {
            badKernelOption(component, "does not exist", .{});
        }

        assertEndOfOptions(component, &iter);
    }

    if (sdl_enabled) {
        if (any_sdl_output) {
            const thread = try ashet.scheduler.Thread.spawn(handle_SDL_events, null, .{});
            try thread.setName("sdl.eventloop");
            try thread.start();
            thread.detach();
        }
    }
}

fn parse_screen_file(value: []const u8) !std.Io.File {
    const raw = try std.fmt.parseInt(usize, value, 10);
    if (raw < 3) {
        return error.InvalidScreenHandle;
    }

    // The launcher passes the inherited handle using its native representation.
    const Handle = std.Io.File.Handle;
    const handle: Handle = switch (@typeInfo(Handle)) {
        .pointer => @ptrFromInt(raw),
        .int => std.math.cast(Handle, raw) orelse return error.InvalidScreenHandle,
        else => @compileError("unsupported hosted file handle type"),
    };
    return .{ .handle = handle, .flags = .{ .nonblocking = false } };
}

pub fn debug_write(msg: []const u8) void {
    std.debug.print("{s}", .{msg});
}

var linear_memory: [64 * 1024 * 1024]u8 align(4096) = undefined;

pub fn get_linear_memory_region() ashet.memory.Range {
    return .{
        .base = @intFromPtr(&linear_memory),
        .length = linear_memory.len,
    };
}

fn display_from_sdl_window_id(id: u32) ?*SDL_Display {
    const window = sdl.SDL_GetWindowFromID(id) orelse return null;
    return SDL_Display.from_window(window);
}

fn handle_SDL_events(ptr: ?*anyopaque) callconv(.ashetos) u32 {
    _ = ptr;

    while (true) {
        var event: sdl.SDL_Event = undefined;
        while (sdl.SDL_PollEvent(&event) != 0) {
            switch (event.type) {
                sdl.SDL_QUIT => std.process.exit(1),

                sdl.SDL_MOUSEMOTION => {
                    if (display_from_sdl_window_id(event.motion.windowID)) |display| {
                        // TODO: Handle multiple video outputs

                        var raw_window_width: c_int = 0;
                        var raw_window_height: c_int = 0;

                        sdl.SDL_GetWindowSize(
                            display.window,
                            &raw_window_width,
                            &raw_window_height,
                        );

                        const window_width: i32 = @intCast(raw_window_width);
                        const window_height: i32 = @intCast(raw_window_height);

                        const screen_width: i32 = display.screen.width;
                        const screen_height: i32 = display.screen.height;

                        const window_x: i32 = event.motion.x;
                        const window_y: i32 = event.motion.y;

                        const screen_x: i32 = @divFloor((screen_width - 1) * window_x, window_width - 1);
                        const screen_y: i32 = @divFloor((screen_height - 1) * window_y, window_height - 1);

                        ashet.input.push_raw_event(.{ .mouse_abs_motion = .{
                            .x = @intCast(screen_x),
                            .y = @intCast(screen_y),
                        } });
                    }
                },

                sdl.SDL_MOUSEBUTTONDOWN, sdl.SDL_MOUSEBUTTONUP => blk: {
                    if (display_from_sdl_window_id(event.motion.windowID)) |display| {
                        _ = display;

                        ashet.input.push_raw_event(.{ .mouse_button = .{
                            .button = switch (event.button.button) {
                                sdl.SDL_BUTTON_LEFT => .left,
                                sdl.SDL_BUTTON_MIDDLE => .middle,
                                sdl.SDL_BUTTON_RIGHT => .right,
                                sdl.SDL_BUTTON_X1 => .nav_previous,
                                sdl.SDL_BUTTON_X2 => .nav_next,
                                else => break :blk,
                            },
                            .down = (event.button.state == sdl.SDL_PRESSED),
                        } });
                    }
                },

                else => {
                    logger.debug("unhandled SDL event of type {}", .{event.type});
                },
            }
        }

        ashet.scheduler.yield();
    }
}
