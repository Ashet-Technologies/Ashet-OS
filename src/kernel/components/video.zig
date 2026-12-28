const std = @import("std");
const builtin = @import("builtin");
const ashet = @import("../main.zig");
const astd = @import("ashet-std");
const logger = std.log.scoped(.video);

pub const Color = ashet.abi.Color;
pub const OutputID = ashet.abi.video.VideoOutputID;
pub const Resolution = ashet.abi.Size;
pub const BufferKind = ashet.abi.video.BufferKind;

const Rectangle = ashet.abi.Rectangle;
const PresentMode = ashet.abi.video.PresentMode;

pub const DeviceProperties = struct {
    /// The video resolution of the device.
    resolution: Resolution,

    /// Determines how buffer mappings work with the device.
    buffer_support: MappableBufferSupport,

    flags: ashet.abi.video.OutputProperties.Flags,

    pub const MappableBufferSupport = enum {
        /// The device does not support memory-mappable buffers.
        none,

        /// The device only supports a front buffer, which keeps
        /// its address between swaps.
        front_stable,

        pub fn supports_buffer(support: MappableBufferSupport, kind: BufferKind) bool {
            return switch (support) {
                .none => false,
                .front_stable => (kind == .front_buffer),
            };
        }
    };
};

/// A raw device-backed video memory buffer.
pub const VideoMemory = struct {
    /// A pointer to the first pixel.
    ///
    /// The pixel layout is row-major. This means that we have a
    /// sequence of image lines, each line `width` elements long.
    ///
    /// Lines in the video memory are `stride` elements apart, so
    /// the index of a pixel is `stride * y + x`.
    base: [*]Color,

    /// The distance of two pixel rows in memory.
    /// This unit is provided in "number of `base` indices".
    ///
    /// NOTE: For the 8 bit color format we use, this is also
    ///       a byte offset.
    stride: usize,

    pub fn get_slice(vm: VideoMemory, size: ashet.abi.Size) []align(1) Color {
        return vm.base[0 .. @as(usize, size.height -| 1) * vm.stride + size.width];
    }

    comptime {
        std.debug.assert(@sizeOf(Color) == 1);
    }
};

pub const VideoDevice = struct {
    pub const MappingFunctions = struct {
        create_mapped_buffer_fn: *const fn (
            driver: *ashet.drivers.Driver,
            buffer: BufferKind,
        ) error{ SystemResources, Unsupported }!void,

        get_mapped_buffer_fn: *const fn (
            driver: *ashet.drivers.Driver,
            buffer: BufferKind,
        ) VideoMemory,

        destroy_mapped_buffer_fn: *const fn (
            driver: *ashet.drivers.Driver,
            buffer: BufferKind,
        ) void,

        begin_present_buffer_fn: *const fn (
            driver: *ashet.drivers.Driver,
            call: *ashet.overlapped.AsyncCall,
            mapping: *BufferMapping,
            mode: PresentMode,
        ) void,
    };

    pub const VBlankFunctions = struct {
        get_one_vblank_event_fn: *const fn (*ashet.drivers.Driver) bool,
    };

    get_properties_fn: *const fn (*ashet.drivers.Driver) DeviceProperties,

    begin_write_pixels_fn: *const fn (
        driver: *ashet.drivers.Driver,
        call: *ashet.overlapped.AsyncCall,
        rectangle: Rectangle,
        pixels: []const Color,
        stride: usize,
        mode: PresentMode,
    ) void,

    vblank_fns: ?VBlankFunctions,
    mapping_fns: ?MappingFunctions,

    fn get_properties(vd: *VideoDevice) DeviceProperties {
        return vd.get_properties_fn(ashet.drivers.resolveDriver(.video, vd));
    }

    /// Returns true if the video device does support waiting for vertical blanking intervals.
    fn supports_vblank_event(vd: *VideoDevice) bool {
        return vd.vblank_fns != null;
    }

    /// Returns `true` if a vertical blanking interval has happened since the last call.
    fn get_one_vblank_event(vd: *VideoDevice) bool {
        if (vd.vblank_fns) |*funcs| {
            return funcs.get_one_vblank_event_fn(ashet.drivers.resolveDriver(.video, vd));
        } else {
            @panic("invalid API use");
        }
    }

    pub fn create_mapped_buffer(
        vd: *VideoDevice,
        buffer: BufferKind,
    ) error{ SystemResources, Unsupported }!void {
        const fns = vd.mapping_fns orelse @panic("kernel bug: should never be called when unsupported.");
        return fns.create_mapped_buffer_fn(ashet.drivers.resolveDriver(.video, vd), buffer);
    }

    pub fn get_mapped_buffer(
        vd: *VideoDevice,
        buffer: BufferKind,
    ) VideoMemory {
        const fns = vd.mapping_fns orelse @panic("kernel bug: should never be called when unsupported.");
        return fns.get_mapped_buffer_fn(ashet.drivers.resolveDriver(.video, vd), buffer);
    }

    pub fn destroy_mapped_buffer(
        vd: *VideoDevice,
        buffer: BufferKind,
    ) void {
        const fns = vd.mapping_fns orelse @panic("kernel bug: should never be called when unsupported.");
        return fns.destroy_mapped_buffer_fn(ashet.drivers.resolveDriver(.video, vd), buffer);
    }

    pub fn begin_write_pixels(
        vd: *VideoDevice,
        call: *ashet.overlapped.AsyncCall,
        rectangle: Rectangle,
        pixels: []const Color,
        stride: usize,
        mode: PresentMode,
    ) void {
        vd.begin_write_pixels_fn(
            ashet.drivers.resolveDriver(.video, vd),
            call,
            rectangle,
            pixels,
            stride,
            mode,
        );
    }

    pub fn begin_present_buffer(
        vd: *VideoDevice,
        call: *ashet.overlapped.AsyncCall,
        mapping: *BufferMapping,
        mode: PresentMode,
    ) void {
        const fns = vd.mapping_fns orelse @panic("kernel bug: should never be called when unsupported.");
        return fns.begin_present_buffer_fn(ashet.drivers.resolveDriver(.video, vd), call, mapping, mode);
    }

    pub fn default_create_mapped_buffer_front(
        driver: *ashet.drivers.Driver,
        buffer: BufferKind,
    ) error{ SystemResources, Unsupported }!void {
        _ = driver;
        switch (buffer) {
            .front_buffer => {},
            .back_buffer => return error.Unsupported,
        }
    }

    pub fn default_create_mapped_buffer_back(
        driver: *ashet.drivers.Driver,
        buffer: BufferKind,
    ) error{ SystemResources, IoError, Unsupported }!void {
        _ = driver;
        switch (buffer) {
            .front_buffer => return error.Unsupported,
            .back_buffer => {},
        }
    }

    pub fn default_create_mapped_buffer_both(
        driver: *ashet.drivers.Driver,
        buffer: BufferKind,
    ) error{ SystemResources, IoError, Unsupported }!void {
        _ = driver;
        _ = buffer;
    }

    pub fn destroy_mapped_buffer_noop(
        driver: *ashet.drivers.Driver,
        buffer: BufferKind,
    ) void {
        _ = driver;
        _ = buffer;
    }
};

pub const Output = struct {
    pub const Destructor = ashet.resources.Destructor(@This(), _destroy_internal);

    system_resource: ashet.resources.SystemResource = .{ .type = .video_video_output },

    buffer_mappings: std.EnumArray(ashet.abi.video.BufferKind, ?*BufferMapping) = .initFill(null),

    video_driver: *ashet.drivers.VideoDevice,
    properties: DeviceProperties,

    vsync_awaiters: ashet.overlapped.WorkQueue = .{
        .wakeup_thread = null,
    },

    fn _destroy_internal(output: *Output) void {
        logger.warn("destroy Output...", .{});

        for (&output.buffer_mappings.values) |*mapping_ptr| {
            const mapping: *BufferMapping = mapping_ptr.* orelse continue;
            mapping.destroy();
            mapping_ptr.* = null;
        }

        // Do not destroy the "Output" resource, as it's a device
        // resource and not ephemeral.
    }

    pub fn get_resolution(output: *const Output) Resolution {
        return output.properties.resolution;
    }

    pub fn begin_write_pixels(output: *const Output, call: *ashet.overlapped.AsyncCall, destination: Rectangle, pixels: []const Color, stride: usize, mode: PresentMode) error{
        BufferSize,
        InvalidStride,
        InvalidRegion,
        InvalidOperation,
    }!void {
        const resolution = output.get_resolution();

        const screen_rect: Rectangle = .new(.zero, resolution);

        if (!screen_rect.containsRectangle(destination)) {
            // No updates allowed outside the screen boundaries
            return error.InvalidRegion;
        }

        if (!output.properties.flags.allows_partial_update and !destination.eql(screen_rect)) {
            // No partial updates allowed
            return error.InvalidOperation;
        }

        if (stride < destination.width) {
            // Check if each row contains at least the actual row length of pixels.
            return error.InvalidStride;
        }

        const expected_pixel_count = stride * @max(0, destination.height -| 1) + destination.width;
        if (pixels.len < expected_pixel_count) {
            // Check if the buffer is big enough to be written
            return error.BufferSize;
        }

        if (destination.width == 0 or destination.height == 0) {
            // Trivial case: Immediate completion when empty target.
            return call.finalize(ashet.abi.video.WritePixels, .{});
        }

        return output.video_driver.begin_write_pixels(
            call,
            destination,
            pixels,
            stride,
            mode,
        );
    }

    pub fn begin_present_buffer(output: *Output, call: *ashet.overlapped.AsyncCall, mapping: *BufferMapping, mode: ashet.abi.video.PresentMode) void {
        std.debug.assert(output.buffer_mappings.get(mapping.kind) == mapping);

        if (!mapping.is_soft_buffer) {
            // For hardware-mapped buffers, we just put responsibility
            // into the hand of the driver.
            return output.video_driver.begin_present_buffer(call, mapping, mode);
        }

        if (mapping.present_write_pixels_scheduled) {
            return call.finalize(ashet.abi.video.Present, error.AlreadyScheduled);
        }

        // For software buffers, we have to invoke an internal "write pixels"
        // on behalf of the caller to forward the pixels.

        const size = mapping.output.properties.resolution;
        mapping.present_write_pixels = .new(undefined); // we don't care about the ARC params
        mapping.present_write_pixels_scheduled = true;
        mapping.present_write_pixels.arc.tag = @intFromPtr(call); // safe original call

        const nested_call = ashet.overlapped.schedule_without_forward(
            call.resource_owner,
            call.context,
            &mapping.present_write_pixels.arc,
            .init(*BufferMapping, end_present_buffer, mapping),
        ) catch |err| switch (err) {
            //  prevented by present_write_pixels_scheduled
            error.AlreadyScheduled => unreachable,

            // Forward exhaustion to userland
            error.SystemResources => return call.finalize(ashet.abi.video.Present, error.SystemResources),
        };
        errdefer @compileError("must not error after this");

        // Manually pass the ARC params here:
        output.begin_write_pixels(
            nested_call,
            .new(.zero, size),
            mapping.video_memory.get_slice(size),
            mapping.video_memory.stride,
            mode,
        ) catch |err| switch (err) {
            error.InvalidRegion,
            error.InvalidOperation,
            error.InvalidStride,
            error.BufferSize,
            => unreachable, // We never meet any of these problems
        };
    }

    /// Continuation for the `begin_present_buffer` for software-mapped
    /// buffers that are implemented through `WritePixels`.
    fn end_present_buffer(mapping: *BufferMapping, pixels_call: *ashet.overlapped.AsyncCall) void {
        _ = pixels_call;

        std.debug.assert(mapping.present_write_pixels_scheduled == true);

        const present_call: *ashet.overlapped.AsyncCall = @ptrFromInt(mapping.present_write_pixels.arc.tag); // restore original call
        mapping.present_write_pixels = undefined;
        mapping.present_write_pixels_scheduled = false;
        present_call.finalize(ashet.abi.video.Present, .{});
    }

    pub const MappingSharing = enum { shared, exclusive };

    pub fn get_or_create_buffer_mapping(output: *Output, buffer_kind: BufferKind, sharing: MappingSharing) error{ SystemResources, Unsupported, AlreadyExists }!*BufferMapping {
        if (output.buffer_mappings.get(buffer_kind)) |mapping| {
            std.log.info("re-used {t} {t} mapping (exclusive = {})", .{ sharing, buffer_kind, mapping.has_exclusive_user });

            switch (sharing) {
                // when a shared buffer is requested (by e.g. an internal video framebuffer),
                // we always accept the buffer mapping
                .shared => {},

                // Exclusive buffers are created with buffer mappings in mind,
                // and these are mutually exclusive.
                .exclusive => if (mapping.has_exclusive_user) {
                    return error.AlreadyExists;
                } else {
                    mapping.has_exclusive_user = true;
                },
            }

            return mapping;
        }

        const has_hw_support = output.properties.buffer_support.supports_buffer(buffer_kind);
        const use_hw_buffer = blk: switch (buffer_kind) {
            // Front buffers always require hardware support, otherwise our changes
            // might not be directly visible.
            .front_buffer => {
                if (!has_hw_support) {
                    return error.Unsupported;
                }
                break :blk true;
            },

            // We can always create a backbuffer through software emulation if we
            // don't have hardware support.
            .back_buffer => has_hw_support,
        };

        // Create buffer mapping:
        const maybe_sw_buffer: ?[]Color = if (use_hw_buffer) blk: {
            try output.video_driver.create_mapped_buffer(buffer_kind);
            break :blk null;
        } else blk: {
            const total_size = @as(usize, output.properties.resolution.width) * output.properties.resolution.height;
            break :blk ashet.memory.page_allocator.alloc(Color, total_size) catch return error.SystemResources;
        };
        errdefer if (maybe_sw_buffer) |buffer| {
            ashet.memory.page_allocator.free(buffer);
        };

        const mapping = ashet.memory.type_pool(BufferMapping).alloc() catch return error.SystemResources;
        errdefer ashet.memory.type_pool(BufferMapping).free(mapping);

        mapping.* = .{
            .output = output,

            .kind = buffer_kind,
            .is_soft_buffer = !use_hw_buffer,
            .video_memory = if (use_hw_buffer)
                output.video_driver.get_mapped_buffer(buffer_kind)
            else
                .{
                    .base = maybe_sw_buffer.?.ptr,
                    .stride = output.properties.resolution.width,
                },

            .has_exclusive_user = switch (sharing) {
                .exclusive => true,
                .shared => false,
            },
        };

        std.debug.assert(output.buffer_mappings.get(buffer_kind) == null);
        output.buffer_mappings.set(buffer_kind, mapping);

        return mapping;
    }

    /// Notifies all overlapped events that wait for V-Blank on this output.
    pub fn notify_vblank_awaiters(output: *Output) void {
        while (output.vsync_awaiters.dequeue()) |tup| {
            const call, _ = tup;
            call.finalize(ashet.abi.video.WaitForVBlank, .{});
        }
    }
};

pub const BufferMapping = struct {
    const FramebufferList = astd.DoublyLinkedList(void, .{
        .tag = struct {},
        .address_pinning = true, // BufferMapping has a stable address
    });

    pub const FramebufferLink = FramebufferList.Node;

    pub const Destructor = ashet.resources.Destructor(@This(), destroy_mapping_handle);

    system_resource: ashet.resources.SystemResource = .{ .type = .video_buffer_mapping },

    output: *Output,
    kind: BufferKind,

    /// If true, the buffer was created through a "create_buffer_mapping" call,
    /// and is currently held by userland accessible system resource.
    has_exclusive_user: bool,

    linked_framebuffers: FramebufferList = .empty,

    /// If true, the buffer is a software-emulated buffer instead of a hardware buffer.
    is_soft_buffer: bool,

    video_memory: VideoMemory,

    present_write_pixels: ashet.abi.video.WritePixels = undefined,
    present_write_pixels_scheduled: bool = false,

    pub const destroy = Destructor.destroy;

    /// Destroys the resource if it doesn't also have framebuffers attached.
    ///
    /// This is the destruction path through the resource system.
    fn destroy_mapping_handle(mapping: *BufferMapping) void {
        logger.warn("destroy_mapping_handle(fbc={}, exclusive={}, soft={})...", .{
            mapping.linked_framebuffers.len,
            mapping.has_exclusive_user,
            mapping.is_soft_buffer,
        });

        // When destroying a resource, it must still have a stable
        // resource mapping:
        std.debug.assert(mapping.has_exclusive_user);
        mapping.has_exclusive_user = false;

        // Only destroy the kernel object when the resource was the last
        // reference. When linked framebuffers remain, don't destroy the resource.
        if (mapping.linked_framebuffers.len == 0) {
            mapping.destroy_now();
        }
    }

    /// Actually destroys the resource, independent of existing mappings.
    fn destroy_now(mapping: *BufferMapping) void {

        // destroy potentially remaining attached framebuffers
        if (mapping.linked_framebuffers.len > 0) {
            // If we have any linked framebuffer resources, invalidate them
            // as the mapping is also gone:

            var prev_count = mapping.linked_framebuffers.len;
            while (mapping.linked_framebuffers.first) |head| {
                // Destroy
                ashet.graphics.Framebuffer.from_link(head).destroy();
                prev_count -= 1;
                std.debug.assert(mapping.linked_framebuffers.len == prev_count);
            }
            std.debug.assert(prev_count == 0);
            std.debug.assert(mapping.linked_framebuffers.len == 0);
        }

        if (mapping.is_soft_buffer) {
            const total_size = @as(usize, mapping.output.properties.resolution.width) * mapping.output.properties.resolution.height;
            std.debug.assert(mapping.video_memory.stride == mapping.output.properties.resolution.width);

            const buffer = mapping.video_memory.base[0..total_size];
            ashet.memory.page_allocator.free(buffer);
        } else {
            mapping.output.video_driver.destroy_mapped_buffer(mapping.kind);
        }

        // Reset the internally stored pointer
        mapping.output.buffer_mappings.set(mapping.kind, null);

        ashet.memory.type_pool(BufferMapping).free(mapping);
    }

    /// Returns true if either an exclusive access (explicit buffer mapping) exists,
    /// or a shared framebuffer.
    pub fn has_any_user(mapping: *const BufferMapping) bool {
        if (mapping.has_exclusive_user)
            return true;
        if (mapping.linked_framebuffers.len > 0)
            return true;
        return false;
    }

    /// The raw exposed video memory. Writing to this will change the content
    /// on the screen.
    /// Memory is interpreted with the current video mode to produce an image.
    pub fn get_video_memory(mapping: *const BufferMapping) ashet.abi.video.VideoMemory {
        return .{
            .base = mapping.video_memory.base,
            .stride = mapping.video_memory.stride,
            .width = mapping.output.properties.resolution.width,
            .height = mapping.output.properties.resolution.height,
        };
    }

    pub fn add_framebuffer_link(mapping: *BufferMapping, link: *FramebufferLink) void {
        mapping.linked_framebuffers.append(link);
    }

    pub fn remove_framebuffer_link(mapping: *BufferMapping, link: *FramebufferLink) void {
        mapping.linked_framebuffers.remove(link);

        if (!mapping.has_exclusive_user and mapping.linked_framebuffers.len == 0) {
            logger.err("TODO: remove_framebuffer_link lead to a *destruction* event", .{});
            mapping.destroy_now();
        }
    }

    pub fn get_resolution(mapping: *const BufferMapping) Resolution {
        return mapping.output.properties.resolution;
    }
};

var video_outputs: []Output = &.{};

var next_expected_synthetic_frame: ashet.time.Instant = .system_start;

const synthetic_frame_time_ms = 33; // roughly 30 FPS for synthetic video outputs

pub fn initialize() !void {
    const count: usize = blk: {
        var drivers = ashet.drivers.enumerate(.video);
        var count: usize = 0;
        while (drivers.next() != null) {
            count += 1;
        }
        break :blk count;
    };

    video_outputs = try ashet.memory.allocator.alloc(Output, count);
    {
        var drivers = ashet.drivers.enumerate(.video);
        var index: usize = 0;
        while (drivers.next()) |driver| : (index += 1) {
            video_outputs[index] = Output{
                .video_driver = driver,
                .properties = driver.get_properties(),
            };

            const output = &video_outputs[index];

            logger.info("found video output {}: {f}", .{
                index,
                output.get_resolution(),
            });
        }
    }
    next_expected_synthetic_frame = ashet.time.Instant.now().add_ms(synthetic_frame_time_ms);
}

/// Loads the splash screen memory to all screens that support
pub fn load_splash_screens() !void {
    const splash = &defaults.splash_screen;

    const vmem: VideoMemory = .{ .base = splash.base, .stride = splash.stride };

    const splash_mem = vmem.get_slice(.new(splash.width, splash.height));

    for (video_outputs) |*output| {
        const resolution = output.properties.resolution;

        const dst_res: ashet.abi.Size = .new(
            @min(resolution.width, splash.width),
            @min(resolution.height, splash.height),
        );

        var write_pixels: ashet.abi.video.WritePixels = .new(undefined);

        const call = try ashet.overlapped.schedule_without_forward(
            ashet.multi_tasking.get_kernel_process(),
            &ashet.multi_tasking.get_kernel_process().async_context,
            &write_pixels.arc,
            null,
        );
        errdefer call.finalize(ashet.abi.video.WritePixels, error.IoError);

        try output.begin_write_pixels(
            call,
            .{
                .x = @intCast((resolution.width - dst_res.width) / 2),
                .y = @intCast((resolution.height - dst_res.height) / 2),
                .width = dst_res.width,
                .height = dst_res.height,
            },
            splash_mem,
            splash.stride,
            .immediate,
        );

        var completed: [1]?*ashet.abi.overlapped.ARC = .{&write_pixels.arc};
        const cnt = try ashet.overlapped.await_completion_of(
            &ashet.multi_tasking.get_kernel_process().async_context,
            &completed,
        );
        std.debug.assert(cnt == 1);
    }
}

///Ticks the video subsystem
pub fn tick() void {
    const had_synthetic_virtual_vblank = get_one_synthetic_vblank_event();

    // Go through all video outputs and check if they had a vertical blanking event:
    for (video_outputs) |*video_output| {
        const had_vblank_event = if (video_output.video_driver.supports_vblank_event())
            video_output.video_driver.get_one_vblank_event()
        else
            had_synthetic_virtual_vblank;

        if (had_vblank_event) {
            video_output.notify_vblank_awaiters();
        }
    }
}

fn get_one_synthetic_vblank_event() bool {
    const now = ashet.time.Instant.now();

    var had_vblank_event = false;
    while (next_expected_synthetic_frame.less_or_equal(now)) {
        next_expected_synthetic_frame = next_expected_synthetic_frame.add_ms(16);
        had_vblank_event = true;
    }
    return had_vblank_event;
}

pub fn enumerate(maybe_ids: ?[]OutputID) usize {
    if (maybe_ids) |ids| {
        const count = @min(ids.len, video_outputs.len);
        for (ids[0..count], 0..count) |*id, index| {
            id.* = @fromBackingInt(@intCast(index));
        }
        for (ids[count..]) |*id| {
            id.* = comptime @fromBackingInt(std.math.maxInt(std.meta.BackingInt(OutputID)));
        }
    }
    return video_outputs.len;
}

pub fn acquire_output(output_id: OutputID) error{ InvalidId, OutputInUse }!*Output {
    const index = @backingInt(output_id);
    if (index >= video_outputs.len)
        return error.InvalidId;
    const output = &video_outputs[index];
    if (output.system_resource.owners.len > 0)
        return error.OutputInUse;
    return output;
}

pub fn wait_for_vblank_async(call: *ashet.overlapped.AsyncCall, inputs: ashet.abi.video.WaitForVBlank.Inputs) void {
    const output: *Output = ashet.resources.resolve(Output, call.resource_owner, inputs.output.as_resource()) catch {
        call.finalize(ashet.abi.video.WaitForVBlank, error.InvalidHandle);
        return;
    };
    output.vsync_awaiters.enqueue(call, null);
}

pub fn write_pixels_async(call: *ashet.overlapped.AsyncCall, inputs: ashet.abi.video.WritePixels.Inputs) void {
    const output: *Output = ashet.resources.resolve(Output, call.resource_owner, inputs.output.as_resource()) catch {
        return call.finalize(ashet.abi.video.WritePixels, error.InvalidHandle);
    };

    output.begin_write_pixels(
        call,
        inputs.destination,
        inputs.pixels_ptr[0..inputs.pixels_len],
        inputs.stride,
        inputs.mode,
    ) catch |err| {
        return call.finalize(ashet.abi.video.WritePixels, err);
    };
}

pub fn present_async(call: *ashet.overlapped.AsyncCall, inputs: ashet.abi.video.Present.Inputs) void {
    const owner = call.resource_owner;
    const mapping: *BufferMapping = ashet.resources.resolve(BufferMapping, owner, inputs.buffer.as_resource()) catch |err| {
        logger.warn("process {f} used invalid buffer mapping handle {f}: {s}", .{ owner, inputs.buffer, @errorName(err) });
        return call.finalize(ashet.abi.video.Present, error.InvalidHandle);
    };
    const output = mapping.output;
    const mode = inputs.mode;

    return output.begin_present_buffer(
        call,
        mapping,
        mode,
    );
}

pub fn query_output(output_id: ashet.abi.video.VideoOutputID) error{ Gone, InvalidId }!ashet.abi.video.OutputProperties {
    const index = @backingInt(output_id);
    if (index >= video_outputs.len)
        return error.InvalidId;
    const output = &video_outputs[index];

    return .{
        .current_resolution = output.properties.resolution,
        .pixel_density = 0, // TODO(work/gpu_support): Implement support
        .front_buffer_mapping = switch (output.properties.buffer_support) {
            .none => .none,
            .front_stable => .stable,
        },
        .back_buffer_mapping = .stable,
        .flags = output.properties.flags,
    };
}

pub fn load_splash_screen(vmem: ashet.abi.video.VideoMemory) void {
    const splash = defaults.splash_screen;
    const clamp_w = @min(vmem.width, splash.width);
    const clamp_h = @min(vmem.height, splash.height);
    const offset_x = (vmem.width -| splash.width) / 2;
    const offset_y = (vmem.height -| splash.height) / 2;

    var src_row: [*]const Color = splash.base;
    var dst_row: [*]Color = vmem.base + vmem.stride * offset_y + offset_x;

    for (0..clamp_h) |_| {
        @memcpy(dst_row[0..clamp_w], src_row[0..clamp_w]);

        src_row += splash.stride;
        dst_row += vmem.stride;
    }
}

/// Contains initialization defaults for the system
pub const defaults = struct {
    /// The splash screen that should be shown until the operating system
    /// has fully bootet. This has to be displayed in 256x128 8bpp video mode.
    pub const splash_screen: ashet.abi.video.VideoMemory = .{
        .width = 256,
        .height = 128,
        .stride = 256,
        .base = @ptrCast(@alignCast(@constCast(@embedFile("splashscreen-256x128.raw")))),
    };

    /// The default border color if the screen is downscaled
    pub const border_color = splash_screen.base[0]; // just use the top-left pixel of the splash screen.
};

pub const utils = struct {
    pub fn PixelBuffer(comptime Pixel: type, mutability: enum { @"const", mut }) type {
        return struct {
            data: switch (mutability) {
                .@"const" => [*]const Pixel,
                .mut => [*]Pixel,
            },
            width: usize,
            height: usize,
            stride: usize,
        };
    }

    pub fn CopyPixelOptions(comptime DstPixel: type) type {
        return struct {
            dst_buffer: PixelBuffer(DstPixel, .mut),
            dst_pos: struct { x: usize, y: usize },

            src_buffer: PixelBuffer(Color, .@"const"),

            convert_ctx: ?*anyopaque = null,
        };
    }

    /// Copies a rectangular portion from src_buffer to dst_buffer,
    /// potentially converting the color data.
    pub fn copy_pixels(
        comptime DstPixel: type,
        options: CopyPixelOptions(DstPixel),
        comptime convert_fn: ?fn (?*anyopaque, Color) DstPixel,
    ) void {
        if (DstPixel != Color and convert_fn == null)
            @compileError("If copying to a non-native target, you have to provide a convert function");

        // Assert that we fit:
        std.debug.assert(options.dst_pos.x +| options.src_buffer.width <= options.dst_buffer.width);
        std.debug.assert(options.dst_pos.y +| options.src_buffer.height <= options.dst_buffer.height);

        var dst_iter: [*]DstPixel = options.dst_buffer.data + options.dst_pos.y * options.dst_buffer.stride + options.dst_pos.x;
        var src_iter: [*]const Color = options.src_buffer.data;

        for (0..options.src_buffer.height) |_| {
            const dst_row = dst_iter;
            const src_row = src_iter;

            for (0..options.src_buffer.width) |x| {
                const src = src_row[x];
                const dst = if (convert_fn) |convert|
                    convert(options.convert_ctx, src)
                else
                    src;
                dst_row[x] = dst;
            }

            dst_iter += options.dst_buffer.stride;
            src_iter += options.src_buffer.stride;
        }
    }
};
