const std = @import("std");
const ashet = @import("../../main.zig");
const logger = std.log.scoped(.ashet_fb);
const machine = ashet.machine.peripherals;

const Ashet_Framebuffer = @This();
const Driver = ashet.drivers.Driver;
const Color = ashet.abi.Color;
const Resolution = ashet.abi.Size;

pub const width = 640;
pub const height = 400;

driver: Driver = .{
    .name = "Ashet Framebuffer",
    .class = .{
        .video = .{
            .get_properties_fn = get_properties,
            .begin_write_pixels_fn = begin_write_pixels,
            .vblank_fns = null,
            .mapping_fns = null,
        },
    },
},

framebuffer: *align(ashet.memory.page_size) volatile [256_000]Color,
control: *volatile machine.VideoControl,

pub fn init(
    control: *volatile machine.VideoControl,
    framebuffer: *align(ashet.memory.page_size) volatile [256_000]Color,
) Ashet_Framebuffer {
    framebuffer.* = @splat(ashet.video.defaults.border_color);
    ashet.video.load_splash_screen(.{
        .base = @ptrCast(@volatileCast(framebuffer)),
        .width = 640,
        .height = 400,
        .stride = 640,
    });

    control.flush = 1;

    return .{
        .control = control,
        .framebuffer = framebuffer,
    };
}

fn get_properties(_: *Driver) ashet.video.DeviceProperties {
    return .{
        .buffer_support = .none,
        .resolution = .{
            .width = width,
            .height = height,
        },
        .flags = .{
            .allows_partial_update = true,
            .allows_unsynchronized_present = false,
            .allows_synchronized_present = true,
            .allows_nonpresenting_upload = true,
        },
    };
}

fn begin_write_pixels(
    driver: *Driver,
    call: *ashet.overlapped.AsyncCall,
    rectangle: ashet.abi.Rectangle,
    pixels: []const Color,
    stride: usize,
    mode: ashet.abi.video.PresentMode,
) void {
    const vd = driver.resolve(Ashet_Framebuffer, "driver");

    const x: usize = @intCast(rectangle.x);
    const y: usize = @intCast(rectangle.y);
    for (0..rectangle.height) |row| {
        const source = pixels[row * stride ..][0..rectangle.width];
        const offset = (y + row) * width + x;
        @memcpy(vd.framebuffer[offset..][0..rectangle.width], source);
    }

    switch (mode) {
        .dont_care => {},
        .immediate, .vblank => vd.control.flush = 1,
    }

    return call.finalize(ashet.abi.video.WritePixels, .{});
}
