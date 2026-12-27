const std = @import("std");
const ashet = @import("../../main.zig");
const logger = std.log.scoped(.@"virtio-gpu");
const virtio = @import("virtio");

const Virtio_GPU_Device = @This();
const Color = ashet.abi.Color;
const Resolution = ashet.abi.Size;
const Rectangle = ashet.abi.Rectangle;
const Driver = ashet.drivers.Driver;

const max_width = 800;
const max_height = 600;

gpu: GPU,

graphics_width: u16,
graphics_height: u16,

driver: Driver = .{
    .name = "Virtio GPU Device",
    .class = .{
        .video = .{
            .get_properties_fn = get_properties,
            .begin_write_pixels_fn = begin_write_pixels,
            .vblank_fns = null, // VirtIO does not support vertical blanking events
            .mapping_fns = null, // VirtIO does not support memory mappings of 8bpp graphics
        },
    },
},

pub fn init(allocator: std.mem.Allocator, index: usize, regs: *volatile virtio.ControlRegs) !*Virtio_GPU_Device {
    _ = index;
    const vd = try allocator.create(Virtio_GPU_Device);
    errdefer allocator.destroy(vd);

    vd.* = Virtio_GPU_Device{
        .gpu = .{},
        .graphics_width = undefined,
        .graphics_height = undefined,
    };

    try vd.gpu.initialize(allocator, regs);

    vd.graphics_width = @intCast(@min(max_width, vd.gpu.fb_width));
    vd.graphics_height = @intCast(@min(max_height, vd.gpu.fb_height));

    logger.info("write initial flush", .{});

    // The GPU was successfully initialized, so present a single default-colored image:
    @memset(vd.gpu.fb_mem, vd.pal(ashet.video.defaults.border_color));
    vd.gpu.flushFramebuffer(null, true);

    return vd;
}

const palette_lut: [256]u32 = blk: {
    @setEvalBranchQuota(10_000);
    var palette: [256]u32 = undefined;
    for (&palette, 0..) |*rgb, index| {
        const index8: u8 = @intCast(index);
        const color: Color = @bitCast(index8);
        rgb.* = @backingInt(color.to_abgr8888());
    }

    break :blk palette;
};

inline fn pal(vd: *Virtio_GPU_Device, color: Color) u32 {
    _ = vd;
    @setRuntimeSafety(false);
    return palette_lut[color.to_u8()];
}

fn generic_pal(_: ?*anyopaque, color: Color) u32 {
    @setRuntimeSafety(false);
    return palette_lut[color.to_u8()];
}

fn begin_write_pixels(
    driver: *Driver,
    call: *ashet.overlapped.AsyncCall,
    rectangle: ashet.abi.Rectangle,
    pixels: []const Color,
    stride: usize,
    mode: ashet.abi.video.PresentMode,
) void {
    const vd: *Virtio_GPU_Device = @alignCast(@fieldParentPtr("driver", driver));

    ashet.video.utils.copy_pixels(
        u32,
        .{
            .dst_buffer = .{
                .data = vd.gpu.fb_mem.ptr,
                .width = vd.gpu.fb_width,
                .height = vd.gpu.fb_height,
                .stride = vd.gpu.fb_width,
            },
            .dst_pos = .{
                .x = @intCast(rectangle.x),
                .y = @intCast(rectangle.y),
            },
            .src_buffer = .{
                .data = pixels.ptr,
                .width = rectangle.width,
                .height = rectangle.height,
                .stride = stride,
            },
        },
        generic_pal,
    );

    switch (mode) {
        .immediate, .vblank => vd.gpu.flushFramebuffer(rectangle, true),
        .dont_care => vd.gpu.flushFramebuffer(rectangle, false),
    }

    return call.finalize(ashet.abi.video.WritePixels, .{});
}

fn get_properties(driver: *Driver) ashet.video.DeviceProperties {
    const vd: *Virtio_GPU_Device = @alignCast(@fieldParentPtr("driver", driver));
    return .{
        .resolution = .{
            .width = vd.graphics_width,
            .height = vd.graphics_height,
        },
        .buffer_support = .none,
        .flags = .{
            .allows_partial_update = true,
            .allows_unsynchronized_present = true,
            .allows_synchronized_present = false,
            .allows_nonpresenting_upload = true,
        },
    };
}

const GPU = struct {

    // // Chosen by virtio-gpu
    const CURSOR_W = 64;
    const CURSOR_H = 64;

    fb_width: u32 = 0,
    fb_height: u32 = 0,
    fb_mem: []u32 = undefined,

    vq: virtio.queue.VirtQ(4) = undefined,
    // cursor_vq: virtio.queue.VirtQ(4) = undefined;

    gpu_command: virtio.gpu.GPUCommand align(16) = undefined,
    gpu_command2: virtio.gpu.GPUCommand align(16) = undefined,
    gpu_response: virtio.gpu.Response align(16) = undefined,

    // cursor_commands: [cursor_vq.size]virtio.gpu.CursorCommand align(16) = undefined,

    const Scanout = enum(u32) { first = 0, _ };
    const ResourceId = enum(u32) { invalid = 0, framebuffer = 1, cursor = 2, _ };

    fn initialize(gpu: *GPU, allocator: std.mem.Allocator, regs: *volatile virtio.ControlRegs) !void {
        logger.info("initializing gpu {*}", .{regs});

        _ = try regs.negotiateFeatures(.default);

        const num_scanouts = &regs.device.gpu.num_scanouts;
        if (num_scanouts.* < 1) {
            logger.err("gpu does not provide any scanouts!", .{});
            return error.NoScanout;
        }

        logger.debug("initialize gpu.vq", .{});
        try gpu.vq.init(0, regs);
        // try cursor_vq.init(1, regs);

        regs.status |= virtio.DeviceStatus.driver_ok;

        //     for (int i = 0; i < QUEUE_SIZE; i++) {
        //         vq_push_descriptor(&cursor_vq, &cursor_commands[i],
        //                            sizeof(struct VirtIOGPUCursorCommand),
        //                            false, true, true);
        //     }
        //     // Those descriptors are not full, so reset avail_i
        //     cursor_vq.avail_i = 0;

        logger.debug("get display info...", .{});
        const di = (try gpu.getDisplayInfo()) orelse {
            logger.err("failed to query gpu display info!", .{});
            return error.NoDisplayInfo;
        };

        for (di.pmodes[0..num_scanouts.*], 0..) |mode, i| {
            logger.info("Scanout({}{s}): {}x{}:{}x{}", .{
                i,            "",
                mode.r.x,     mode.r.y,
                mode.r.width, mode.r.height,
            });
        }

        const width = di.pmodes[0].r.width;
        const height = di.pmodes[0].r.height;

        logger.info("detected framebuffer size: {}x{}", .{ width, height });

        logger.debug("setup framebuffer...", .{});
        gpu.fb_mem = gpu.setupFramebuffer(allocator, Scanout.first, ResourceId.framebuffer, width, height) catch |err| {
            logger.err("failed to setup framebuffer: {s}", .{@errorName(err)});
            return err;
        };
        errdefer allocator.free(gpu.fb_mem);

        gpu.fb_width = width;
        gpu.fb_height = height;

        logger.info("gpu ready with {}x{} @ {*}", .{ gpu.fb_width, gpu.fb_height, gpu.fb_mem });
    }

    fn execCommand(gpu: *GPU) !void {
        var cmd = gpu.vq.build_descriptor();
        cmd.append(.device_read, virtio.gpu.GPUCommand, &gpu.gpu_command);
        cmd.append(.device_write, virtio.gpu.Response, &gpu.gpu_response);
        cmd.submit();
        _ = gpu.vq.wait_used(.auto_release);

        const ok = gpu.gpu_response.hdr.type >= virtio.gpu.resp.ok_nodata and
            gpu.gpu_response.hdr.type < virtio.gpu.resp.err_unspec;

        if (!ok) return switch (gpu.gpu_response.hdr.type) {
            virtio.gpu.resp.err_unspec => error.Unspecified,
            virtio.gpu.resp.err_out_of_memory => error.OutOfMemory,
            virtio.gpu.resp.err_invalid_scanout_id => error.InvalidScanoutId,
            virtio.gpu.resp.err_invalid_resource_id => error.InvalidResourceId,
            virtio.gpu.resp.err_invalid_context_id => error.InvalidContextId,
            virtio.gpu.resp.err_invalid_parameter => error.InvalidParameter,
            else => return error.Unknown,
        };
    }

    fn getDisplayInfo(gpu: *GPU) !?*virtio.gpu.DisplayInfo {
        gpu.vq.wait_settled();
        gpu.gpu_command.hdr = .{
            .type = virtio.gpu.cmd.get_display_info,
        };
        try gpu.execCommand();
        if (gpu.gpu_response.hdr.type != virtio.gpu.resp.ok_display_info) {
            return null;
        }
        return &gpu.gpu_response.display_info;
    }

    fn create2dResource(gpu: *GPU, id: ResourceId, format: virtio.gpu.Format, width: u32, height: u32) !void {
        gpu.vq.wait_settled();

        gpu.gpu_command.res_create_2d = .{
            .resource_id = @backingInt(id),
            .format = format,
            .width = width,
            .height = height,
        };

        try gpu.execCommand();
    }

    fn resourceAttachBacking(gpu: *GPU, id: ResourceId, memory: []const u8) !void {
        gpu.vq.wait_settled();

        gpu.gpu_command.res_attach_backing = .{
            .resource_id = @backingInt(id),
            .nr_entries = 1,
        };

        gpu.gpu_command.res_attach_backing.entries()[0] = .{
            .addr = @intFromPtr(memory.ptr),
            .length = memory.len,
        };

        try gpu.execCommand();
    }

    fn setScanout(gpu: *GPU, scanout: Scanout, res_id: ResourceId, width: u32, height: u32) !void {
        gpu.vq.wait_settled();
        gpu.gpu_command.set_scanout = .{
            .r = .{
                .x = 0,
                .y = 0,
                .width = width,
                .height = height,
            },
            .scanout_id = @backingInt(scanout),
            .resource_id = @backingInt(res_id),
        };
        try gpu.execCommand();
    }

    fn calcStrideBytes(width: u32, bpp: u32) usize {
        return ((width * bpp + 31) / 32) * @sizeOf(u32);
    }

    fn setupFramebuffer(gpu: *GPU, allocator: std.mem.Allocator, scanout: Scanout, res_id: ResourceId, width: u32, height: u32) ![]u32 {
        try gpu.create2dResource(res_id, virtio.gpu.Format.r8g8b8x8_unorm, width, height);

        const stride = @divExact(calcStrideBytes(width, 32), @sizeOf(u32));

        const frame_backing = try allocator.alignedAlloc(u32, .of(u32), height * stride);
        errdefer allocator.free(frame_backing);

        try gpu.resourceAttachBacking(res_id, std.mem.sliceAsBytes(frame_backing));

        try gpu.setScanout(scanout, res_id, width, height);

        return frame_backing;
    }

    fn flushFramebuffer(gpu: *GPU, rectangle: ?Rectangle, flush: bool) void {
        const x: u32 = @intCast(@max(0, if (rectangle) |rect| rect.x else 0));
        const y: u32 = @intCast(@max(0, if (rectangle) |rect| rect.y else 0));
        const width: u32 = if (rectangle) |rect| rect.width else gpu.fb_width;
        const height: u32 = if (rectangle) |rect| rect.height else gpu.fb_height;

        gpu.vq.wait_settled();

        gpu.gpu_command.transfer_to_host_2d = .{
            .r = .{
                .x = x,
                .y = y,
                .width = width,
                .height = height,
            },
            .offset = y * calcStrideBytes(gpu.fb_width, 32) + x * 4,
            .resource_id = @backingInt(ResourceId.framebuffer),
        };
        gpu.gpu_command2.res_flush = .{
            .r = .{
                .x = 0,
                .y = 0,
                .width = gpu.fb_width,
                .height = gpu.fb_height,
            },
            .resource_id = @backingInt(ResourceId.framebuffer),
        };

        {
            var cmd = gpu.vq.build_descriptor();
            cmd.append(.device_read, virtio.gpu.GPUCommand, &gpu.gpu_command);
            cmd.append(.device_write, virtio.gpu.Response, &gpu.gpu_response);
            cmd.submit();
        }

        if (flush) {
            var cmd = gpu.vq.build_descriptor();
            cmd.append(.device_read, virtio.gpu.GPUCommand, &gpu.gpu_command2);

            // We don't care about the result anyway, might as well just
            // overwrite the previous one
            cmd.append(.device_write, virtio.gpu.Response, &gpu.gpu_response);
            cmd.submit();
        }
    }
};
