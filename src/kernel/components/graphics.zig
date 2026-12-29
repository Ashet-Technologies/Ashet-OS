const std = @import("std");
const ashet = @import("../main.zig");
const libashet = @import("ashet");
const agp = @import("agp");
const agp_swrast = @import("agp-swrast");
const agp_tiled_rast = @import("agp-tiled-rast");

const logger = std.log.scoped(.graphics);

const fonts = agp_swrast.fonts;
const software_renderer = @import("graphics/software_renderer.zig");

const Rasterizer = agp_swrast.Rasterizer;
const Rectangle = ashet.abi.Rectangle;
const Point = ashet.abi.Point;
const Size = ashet.abi.Size;
const Color = ashet.abi.Color;

pub const RasterizerBackend = enum {
    /// The reference rasterizer in agp-swrast.
    ///
    /// This is a really baseline straightforward implementation without any acceleration techniques.
    linear_async,

    linear_sync,

    /// The tiled rasterizer utilizing cache locality.
    tiled_async,

    tiled_sync,

    pub fn is_async(rab: RasterizerBackend) bool {
        return switch (rab) {
            .linear_async, .tiled_async => true,
            .linear_sync, .tiled_sync => false,
        };
    }
};

pub var selected_rasterizer: RasterizerBackend = .linear_sync;
pub var use_perfctrl: bool = false;

comptime {
    std.debug.assert(Color == agp.Color);
}

var tiled_rasterizer: agp_tiled_rast.Rasterizer = undefined;

var render_thread_stack: [4096]u8 align(4096) = undefined;

var render_thread: *ashet.scheduler.Thread = undefined;

var render_queue: ashet.overlapped.WorkQueue = .{
    .wakeup_thread = null,
};

pub fn initialize() !void {
    try initialize_system_fonts();

    render_thread = try ashet.scheduler.Thread.spawn(handle_render_tasks, null, .{
        .name = "graphics.work_thread",
        .external_stack = ashet.utils.target_dependent_value(?[]align(4096) u8, null, &.{
            .on_machine(.@"arm-ashet-hc", &render_thread_stack),
        }),
    });

    render_queue.wakeup_thread = render_thread;

    render_thread.start() catch unreachable;

    // Immediately suspend the worker thread as it has no work to do anyways:
    render_thread.@"suspend"();

    tiled_rasterizer = .{};
}

const RenderJob = struct {
    target: ashet.abi.Framebuffer,
    auto_invalidate: bool,
    sequence: [32768]u8,
    sequence_len: usize,
};

pub fn render_async(call: *ashet.overlapped.AsyncCall, inputs: ashet.abi.draw.Render.Inputs) void {
    if (selected_rasterizer.is_async()) {
        const job = ashet.memory.type_pool(RenderJob).alloc() catch {
            return call.finalize(ashet.abi.draw.Render, error.SystemResources);
        };

        job.* = .{
            .auto_invalidate = inputs.auto_invalidate,
            .target = inputs.target,
            .sequence = undefined,
            .sequence_len = inputs.sequence_len,
        };

        @memcpy(job.sequence[0..job.sequence_len], inputs.sequence_ptr[0..job.sequence_len]);

        render_queue.enqueue(call, job);
    } else {
        // Complete the render tasks synchronously
        const result = render_one_task(call, inputs);

        call.finalize(ashet.abi.draw.Render, result);
    }
}

/// Asynchronous thread running in the background that will
/// collect and process render tasks.
fn handle_render_tasks(_: ?*anyopaque) callconv(.ashetos) noreturn {
    while (true) {
        while (render_queue.dequeue()) |packed_task| {
            const call, const job_ptr = packed_task;

            const job: *RenderJob = @ptrCast(@alignCast(job_ptr));
            defer ashet.memory.type_pool(RenderJob).free(job);

            const result = render_one_task(call, .{
                .auto_invalidate = job.auto_invalidate,
                .sequence_len = job.sequence_len,
                .sequence_ptr = &job.sequence,
                .target = job.target,
            });

            call.finalize(ashet.abi.draw.Render, result);
        }

        // After we've completed all work tasks
        render_queue.wakeup_thread.?.@"suspend"();
    }
}

fn render_one_task(
    call: *ashet.overlapped.AsyncCall,
    inputs: ashet.abi.draw.Render.Inputs,
) ashet.abi.draw.Render.Error!ashet.abi.draw.Render.Outputs {
    const has_perfctr = @hasDecl(ashet.machine, "perfctr");

    if (has_perfctr and use_perfctrl) {
        const perfctr = ashet.machine.perfctr;

        perfctr.setup(
            .xip_main0_access,
            .xip_main0_access_contested,
            .xip_main1_access,
            .xip_main1_access_contested,
        );

        logger.debug("{t} render of {} bytes:", .{ selected_rasterizer, inputs.sequence_len });

        perfctr.reset();
        const output = blk: {
            var csr: ashet.CriticalSection = .enter();
            defer csr.leave();

            perfctr.start();

            const output = render_sync(call, inputs);

            perfctr.stop();
            break :blk output;
        };
        perfctr.dump();

        return output;
    } else {
        const start = ashet.time.Instant.now();
        const result = render_sync(call, inputs);
        const end = ashet.time.Instant.now();

        logger.debug("{t} render of {} bytes took {} ms", .{
            selected_rasterizer,
            inputs.sequence_len,
            end.ms_since(start),
        });

        return result;
    }
}

pub const Bitmap = struct {
    width: u16, // width of the image
    height: u16, // height of the image
    stride: u32, // row length in pixels
    pixels: [*]align(64) Color, // height * stride pixels
};

pub const Framebuffer = struct {
    pub const Destructor = ashet.resources.Destructor(@This(), _internal_destroy);

    pub const VideoOut = struct {
        memory: ashet.video.VideoMemory,
        output: *ashet.video.Output,
    };

    pub const Type = union(ashet.abi.FramebufferType) {
        memory: Bitmap,
        video: *ashet.video.BufferMapping,
        window: *ashet.gui.Window,
        widget: *ashet.gui.Widget,
    };

    system_resource: ashet.resources.SystemResource = .{ .type = .framebuffer },
    type: Type,
    link: ashet.video.BufferMapping.FramebufferLink = .{ .data = {} },

    pub fn from_link(link: *ashet.video.BufferMapping.FramebufferLink) *Framebuffer {
        const fb: *Framebuffer = @fieldParentPtr("link", link);
        std.debug.assert(fb.type == .video);
        std.debug.assert(fb.type.video.linked_framebuffers.contains(link));
        return fb;
    }

    pub fn create_memory(width: u16, height: u16) error{SystemResources}!*Framebuffer {
        const stride: usize = std.mem.alignForward(usize, width, 64);

        const back_buffer = ashet.memory.allocator.alignedAlloc(Color, .@"64", stride * height) catch return error.SystemResources;
        errdefer ashet.memory.allocator.free(back_buffer);

        const fb = ashet.memory.type_pool(Framebuffer).alloc() catch return error.SystemResources;
        errdefer ashet.memory.type_pool(Framebuffer).free(fb);

        fb.* = .{
            .type = .{
                .memory = Bitmap{
                    .width = width,
                    .height = height,
                    .stride = @intCast(stride),
                    .pixels = back_buffer.ptr,
                },
            },
        };

        return fb;
    }

    pub fn create_video_output(output: *ashet.video.Output) error{SystemResources}!*Framebuffer {
        const mapping = output.get_or_create_buffer_mapping(.back_buffer, .shared) catch |err| {
            return switch (err) {
                error.SystemResources => |e| return e,
                error.Unsupported, error.AlreadyExists => @panic("kernel bug: soft backbuffer sharing must always be supported"),
            };
        };
        errdefer if (!mapping.has_any_user()) {
            // The mapping has to be destroyed iff no framebuffer shares exist and no exclusive user exists.
            mapping.destroy();
        };

        const fb = ashet.memory.type_pool(Framebuffer).alloc() catch return error.SystemResources;
        errdefer ashet.memory.type_pool(Framebuffer).free(fb);

        fb.* = .{
            .type = .{ .video = mapping },
        };

        errdefer @compileError("No error must happen linking the framebuffer to the video output:");
        mapping.add_framebuffer_link(&fb.link);

        return fb;
    }

    pub fn create_window(window: *ashet.gui.Window) error{SystemResources}!*Framebuffer {
        const fb = ashet.memory.type_pool(Framebuffer).alloc() catch return error.SystemResources;
        errdefer ashet.memory.type_pool(Framebuffer).free(fb);

        fb.* = .{
            .type = .{ .window = window },
        };

        return fb;
    }

    pub fn create_widget(widget: *ashet.gui.Widget) error{SystemResources}!*Framebuffer {
        const fb = ashet.memory.type_pool(Framebuffer).alloc() catch return error.SystemResources;
        errdefer ashet.memory.type_pool(Framebuffer).free(fb);

        fb.* = .{
            .type = .{ .widget = widget },
        };

        return fb;
    }

    pub const destroy = Destructor.destroy;

    fn _internal_destroy(fb: *Framebuffer) void {
        switch (fb.type) {
            .memory => |bmp| {
                const back_buffer = bmp.pixels[0 .. @as(usize, bmp.width) * bmp.stride];
                ashet.memory.allocator.free(back_buffer);
            },
            .video => |mapping| mapping.remove_framebuffer_link(&fb.link),
            .window => {},
            .widget => {},
        }
        ashet.memory.type_pool(Framebuffer).free(fb);
    }

    pub fn get_size(fb: Framebuffer) Size {
        return switch (fb.type) {
            .memory => |mem| .new(mem.width, mem.height),
            .video => |mapping| mapping.get_resolution(),
            .window => |win| win.size,
            .widget => |widget| widget.bounds.size(),
        };
    }

    pub fn get_render_target(fb: Framebuffer) agp_swrast.RenderTarget {
        return fb.get_image_buffer(agp_swrast.RenderTarget);
    }

    pub fn get_image(fb: Framebuffer) agp_swrast.Image {
        return fb.get_image_buffer(agp_swrast.Image);
    }

    fn get_image_buffer(fb: Framebuffer, comptime T: type) T {
        return switch (fb.type) {
            .memory => |mem| .{
                .pixels = mem.pixels,
                .width = mem.width,
                .height = mem.height,
                .stride = mem.stride,
            },
            .video => |mapping| blk: {
                const mem = mapping.get_video_memory();
                break :blk .{
                    .pixels = mem.base,
                    .height = mem.height,
                    .width = mem.width,
                    .stride = mem.stride,
                };
            },
            .window => |win| .{
                .pixels = win.pixels.ptr,
                .width = win.size.width,
                .height = win.size.height,
                .stride = std.mem.alignForward(usize, win.max_size.width, 64),
            },
            .widget => |widget| .{
                .pixels = widget.pixels.ptr,
                .width = widget.bounds.width,
                .height = widget.bounds.height,
                .stride = std.mem.alignForward(usize, widget.bounds.width, 64),
            },
        };
    }

    pub fn invalidate(fb: *Framebuffer, region: Rectangle) error{Unsupported}!void {
        if (fb.type != .memory)
            return error.Unsupported;

        logger.err("TODO:Framebuffer.invalidate({f})", .{region});

        @panic("TODO(gpu_support): Implement memory framebuffer invalidation!");
    }

    pub fn resolve_font(fb: *Framebuffer, font_handle: ashet.abi.Font) !*const fonts.FontInstance {
        _ = fb;
        _ = font_handle;
        @panic("undefined");
    }

    pub fn resolve_framebuffer(fb: *Framebuffer, fb_handle: ashet.abi.Framebuffer) !*Framebuffer {
        _ = fb;
        _ = fb_handle;
        @panic("undefined");
    }
};

pub const Font = struct {
    pub const Destructor = ashet.resources.Destructor(@This(), _internal_destroy);

    system_resource: ashet.resources.SystemResource = .{ .type = .font },

    system_font: bool,
    raw_data: []const u8,

    font_data: fonts.FontInstance,

    pub fn create(userland_data: []const u8) error{ InvalidData, SystemResources }!*Font {
        _ = fonts.FontInstance.load(userland_data, .{}) catch return error.InvalidData;

        const data = ashet.memory.allocator.dupe(u8, userland_data) catch return error.SystemResources;
        errdefer ashet.memory.allocator.free(data);

        const font = ashet.memory.type_pool(Font).alloc() catch return error.SystemResources;
        errdefer ashet.memory.type_pool(Font).free(font);

        font.* = .{
            .system_font = false,
            .raw_data = data,
            .font_data = fonts.FontInstance.load(data, .{}) catch unreachable,
        };

        return font;
    }

    pub const destroy = Destructor.destroy;

    fn _internal_destroy(font: *Font) void {
        if (font.system_font) {
            // statically allocated objects
            return;
        }
        ashet.memory.allocator.free(font.raw_data);
        ashet.memory.type_pool(Font).free(font);
    }

    pub fn measure_text_size(font: *const Font, text: []const u8) Size {
        return font.font_data.measure_text_size(text);
    }
};

var system_fonts: std.array_hash_map.String(Font) = undefined;

fn initialize_system_fonts() !void {
    return initialize_system_fonts_impl() catch |e| {
        logger.err("failed to load system fonts: {s}", .{@errorName(e)});
        return e;
    };
}

fn initialize_system_fonts_impl() !void {
    system_fonts = .{};

    var fonts_dir = try libashet.fs.Directory.openDrive(.system, "system/fonts");
    defer fonts_dir.close();

    while (try fonts_dir.next()) |entry| {
        const name = entry.getName();
        if (!std.mem.endsWith(u8, name, ".font"))
            continue;
        load_system_font(fonts_dir, entry) catch {};
    }
}

fn load_system_font(dir: libashet.fs.Directory, info: ashet.abi.FileInfo) !void {
    const file_name = info.getName();
    const ext = std.fs.path.extension(file_name);

    const font_name = try ashet.memory.static_memory_allocator.dupe(u8, file_name[0 .. file_name.len - ext.len]);
    errdefer ashet.memory.static_memory_allocator.free(font_name);

    logger.info("Loading system font '{s}'...", .{font_name});
    return load_system_font_data(dir, info, file_name, font_name) catch |err| {
        logger.err("failed to load font '{s}': {s}", .{ font_name, @errorName(err) });
        return err;
    };
}

fn load_system_font_data(dir: libashet.fs.Directory, info: ashet.abi.FileInfo, file_name: []const u8, font_name: []const u8) !void {
    const font_size = std.math.cast(usize, info.size) orelse return error.FileTooBig;

    var font_file = try dir.openFile(file_name, .read_only, .open_existing);
    defer font_file.close();

    const font_data = try ashet.memory.static_memory_allocator.alloc(u8, font_size);
    errdefer ashet.memory.static_memory_allocator.free(font_data);

    if (try font_file.read(0, font_data) != font_data.len)
        return error.InsufficientRead;

    const instance = try fonts.FontInstance.load(font_data, .{});

    try system_fonts.put(ashet.memory.static_memory_allocator, font_name, Font{
        .system_font = true,
        .raw_data = font_data,
        .font_data = instance,
    });
}

pub fn get_system_font(font_name: []const u8) error{FileNotFound}!*Font {
    return system_fonts.getPtr(font_name) orelse return error.FileNotFound;
}

const WindowFramebufferOverlay = struct {
    framebuffer_rect: Rectangle,
    image_src: Point,
    pixels: [*]align(64) const Color,
    width: u16,
    height: u16,
    stride: u32,
    transparency_key: ?Color = null,

    fn as_swrast_image(overlay: WindowFramebufferOverlay) agp_swrast.Image {
        return .{
            .pixels = overlay.pixels,
            .width = overlay.width,
            .height = overlay.height,
            .stride = overlay.stride,
            .transparency_key = overlay.transparency_key,
        };
    }

    fn as_tiled_overlay(overlay: WindowFramebufferOverlay) agp_tiled_rast.FramebufferOverlay {
        return .{
            .framebuffer_rect = overlay.framebuffer_rect,
            .image_src = overlay.image_src,
            .image = .{
                .pixels = overlay.pixels,
                .width = overlay.width,
                .height = overlay.height,
                .stride = overlay.stride,
                .transparency_key = overlay.transparency_key,
            },
        };
    }
};

const WindowFramebufferOverlaySink = struct {
    ctx: *anyopaque,
    emit_fn: *const fn (*anyopaque, WindowFramebufferOverlay) void,

    fn emit(sink: WindowFramebufferOverlaySink, overlay: WindowFramebufferOverlay) void {
        sink.emit_fn(sink.ctx, overlay);
    }
};

fn enumerate_window_framebuffer_overlays(window: *ashet.gui.Window, source_rect: Rectangle, sink: WindowFramebufferOverlaySink) void {
    if (window.widgets.len == 0)
        return;

    var iter = window.widgets.first;
    while (iter) |node| : (iter = node.next) {
        const widget = ashet.gui.Widget.from_link(node);

        const left_edge = @max(source_rect.x, widget.bounds.x);
        const top_edge = @max(source_rect.y, widget.bounds.y);
        const right_edge = @min(@as(i32, source_rect.x) + source_rect.width, @as(i32, widget.bounds.x) + widget.bounds.width);
        const bottom_edge = @min(@as(i32, source_rect.y) + source_rect.height, @as(i32, widget.bounds.y) + widget.bounds.height);

        if (right_edge <= left_edge) continue;
        if (bottom_edge <= top_edge) continue;

        const width: u16 = @intCast(right_edge - left_edge);
        const height: u16 = @intCast(bottom_edge - top_edge);

        const src_dx = @max(0, left_edge - widget.bounds.x);
        const src_dy = @max(0, top_edge - widget.bounds.y);

        std.debug.assert(width <= widget.bounds.width);
        std.debug.assert(height <= widget.bounds.height);

        sink.emit(.{
            .framebuffer_rect = .{
                .x = left_edge,
                .y = top_edge,
                .width = width,
                .height = height,
            },
            .image_src = .new(src_dx, src_dy),
            .pixels = widget.pixels.ptr,
            .width = widget.bounds.width,
            .height = widget.bounds.height,
            .stride = @intCast(std.mem.alignForward(usize, widget.bounds.width, 64)),
            .transparency_key = null,
        });
    }
}

fn resolve_render_font(ctx: *anyopaque, handle: agp.Font) ?*const agp_swrast.fonts.FontInstance {
    const resource_owner: *ashet.multi_tasking.Process = @ptrCast(@alignCast(ctx));

    const font = ashet.resources.resolve(Font, resource_owner, handle.as_resource()) catch |err| {
        logger.warn("failed to resolve font resource: {t}", .{err});
        return null;
    };

    return &font.font_data;
}

fn resolve_render_framebuffer(ctx: *anyopaque, handle: agp.Framebuffer) ?agp_tiled_rast.Image {
    const resource_owner: *ashet.multi_tasking.Process = @ptrCast(@alignCast(ctx));

    const framebuffer = ashet.resources.resolve(Framebuffer, resource_owner, handle.as_resource()) catch |err| {
        logger.warn("failed to resolve framebuffer resource: {t}", .{err});
        return null;
    };

    const rt = framebuffer.get_render_target();
    return .{
        .width = rt.width,
        .height = rt.height,
        .stride = rt.stride,
        .pixels = rt.pixels,
    };
}

fn resolve_render_framebuffer_overlays(ctx: *anyopaque, handle: agp.Framebuffer, source_rect: Rectangle, sink: agp_tiled_rast.OverlaySink) void {
    const resource_owner: *ashet.multi_tasking.Process = @ptrCast(@alignCast(ctx));

    const framebuffer = ashet.resources.resolve(Framebuffer, resource_owner, handle.as_resource()) catch |err| {
        logger.warn("failed to resolve framebuffer resource for overlays: {t}", .{err});
        return;
    };

    switch (framebuffer.type) {
        .window => |window| {
            const TiledOverlayEmitter = struct {
                fn emit(inner_ctx: *anyopaque, overlay: WindowFramebufferOverlay) void {
                    const inner_sink: *const agp_tiled_rast.OverlaySink = @ptrCast(@alignCast(inner_ctx));
                    inner_sink.emit(overlay.as_tiled_overlay());
                }
            };

            var sink_copy = sink;

            enumerate_window_framebuffer_overlays(window, source_rect, .{
                .ctx = &sink_copy,
                .emit_fn = TiledOverlayEmitter.emit,
            });
        },
        .widget, .video, .memory => {},
    }
}

fn render_sync(call: *ashet.overlapped.AsyncCall, inputs: ashet.abi.draw.Render.Inputs) ashet.abi.draw.Render.Error!ashet.abi.draw.Render.Outputs {
    const fb = ashet.resources.resolve(Framebuffer, call.resource_owner, inputs.target.as_resource()) catch |err| return switch (err) {
        error.InvalidHandle,
        error.TypeMismatch,
        => error.InvalidHandle,
    };

    const code = inputs.sequence_ptr[0..inputs.sequence_len];

    // Validate code before drawing:
    {
        var decoder: agp.BufferDecoder = .init(code);
        while (true) {
            const maybe_cmd = decoder.next() catch |err| {
                logger.warn("failed to decode AGP: {s}", .{@errorName(err)});
                return error.BadCode;
            };
            if (maybe_cmd == null)
                break;
        }
    }

    // Now render to the framebuffer:

    const target_size = fb.get_size();

    if (target_size.width > 0 and target_size.height > 0) {
        switch (selected_rasterizer) {
            .tiled_sync, .tiled_async => {
                const resolver: agp_tiled_rast.Resolver = .{
                    .ctx = call.resource_owner,
                    .vtable = comptime &.{
                        .resolve_font_fn = resolve_render_font,
                        .resolve_framebuffer_fn = resolve_render_framebuffer,
                        .enumerate_framebuffer_overlays_fn = resolve_render_framebuffer_overlays,
                    },
                };

                const rt = fb.get_render_target();
                tiled_rasterizer.execute(
                    .{
                        .width = rt.width,
                        .height = rt.height,
                        .stride = rt.stride,
                        .pixels = @alignCast(rt.pixels),
                    },
                    resolver,
                    code,
                ) catch |err| {
                    std.log.err("rasterizer error: {t}", .{err});
                    @panic("rasterizer error");
                };
            },

            .linear_sync, .linear_async => {
                var rasterizer = Rasterizer.init(fb.get_render_target());

                var decoder: agp.BufferDecoder = .init(code);
                while (decoder.next() catch unreachable) |cmd| {
                    // logger.debug("execute {s}: {}", .{ @tagName(cmd), cmd });
                    switch (cmd) {
                        .draw_text => |draw_text| {
                            const font = ashet.resources.resolve(Font, call.resource_owner, draw_text.font.as_resource()) catch |err| switch (err) {
                                error.TypeMismatch => return error.BadCode,
                                else => |e| return e,
                            };
                            rasterizer.draw_text(
                                Point.new(draw_text.x, draw_text.y),
                                &font.font_data,
                                draw_text.color,
                                draw_text.text,
                            );
                        },
                        .blit_framebuffer => |blit_framebuffer| {
                            const framebuffer = ashet.resources.resolve(Framebuffer, call.resource_owner, blit_framebuffer.framebuffer.as_resource()) catch |err| switch (err) {
                                error.TypeMismatch => return error.BadCode,
                                else => |e| return e,
                            };
                            rasterizer.blit_image(
                                Point.new(
                                    blit_framebuffer.x,
                                    blit_framebuffer.y,
                                ),
                                framebuffer.get_image(),
                            );
                            switch (framebuffer.type) {
                                .window => |window| blit_window_framebuffer_overlays(
                                    &rasterizer,
                                    window,
                                    Point.new(blit_framebuffer.x, blit_framebuffer.y),
                                    .zero,
                                    framebuffer.get_size(),
                                ),
                                .widget, .video, .memory => {},
                            }
                        },
                        .blit_partial_framebuffer => |blit_framebuffer| {
                            const framebuffer = ashet.resources.resolve(Framebuffer, call.resource_owner, blit_framebuffer.framebuffer.as_resource()) catch |err| switch (err) {
                                error.TypeMismatch => return error.BadCode,
                                else => |e| return e,
                            };
                            rasterizer.blit_partial_image(
                                Rectangle.new(
                                    Point.new(blit_framebuffer.x, blit_framebuffer.y),
                                    Size.new(blit_framebuffer.width, blit_framebuffer.height),
                                ),
                                Point.new(blit_framebuffer.src_x, blit_framebuffer.src_y),
                                framebuffer.get_image(),
                            );
                            switch (framebuffer.type) {
                                .window => |window| blit_window_framebuffer_overlays(
                                    &rasterizer,
                                    window,
                                    Point.new(blit_framebuffer.x, blit_framebuffer.y),
                                    Point.new(blit_framebuffer.src_x, blit_framebuffer.src_y),
                                    Size.new(blit_framebuffer.width, blit_framebuffer.height),
                                ),
                                .widget, .video, .memory => {},
                            }
                        },
                        else => rasterizer.execute(cmd, undefined),
                    }
                }
            },
        }
    }

    if (inputs.auto_invalidate) {

        // switch (fb.type) {
        //     .video => @panic("TODO: Updating a kernel buffer mapping isn't supported yet!"), // TODO(gpu_support): We need to refactor this to include the invalidation of framebuffers only inside the "Render()" routine, so it's asynchronous

        //     .memory => {}, // always ok

        //     .widget => |widget| widget.window.invalidate_region(.{
        //         .x = widget.bounds.x +| region.x,
        //         .y = widget.bounds.y +| region.y,
        //         .width = region.width,
        //         .height = region.height,
        //     }),
        //     .window => |window| window.invalidate_region(region),
        // }

        switch (fb.type) {
            .memory => {}, // no-op, nothing to invalidate
            .video => |mapping| {
                const output = mapping.output;

                const size = mapping.get_resolution();

                const output_handle = ashet.resources.get_handle(
                    call.resource_owner,
                    &output.system_resource,
                ) orelse @panic("TODO: Framebuffer invocator does not also own video output."); // TODO(gpu_support): This one happens when we invalidate a framebuffer which we inherited from another process.

                var write_pixels_call = ashet.abi.video.WritePixels.new(.{
                    .output = output_handle.unsafe_cast(.video_video_output), //  catch @panic("kernel bug: mistake in resource resolution"),
                    .stride = mapping.video_memory.stride,
                    .destination = .new(.zero, size),
                    .mode = .immediate,
                    .pixels_ptr = mapping.video_memory.base,
                    .pixels_len = mapping.video_memory.stride * (size.height -| 1) + size.width,
                });

                ashet.overlapped.schedule(
                    call.resource_owner,
                    call.context,
                    &write_pixels_call.arc,
                    null,
                ) catch |err| return switch (err) {
                    error.AlreadyScheduled => unreachable,
                    error.SystemResources => |e| e,
                };

                var completed: [1]?*ashet.abi.overlapped.ARC = .{&write_pixels_call.arc};
                const count = ashet.overlapped.await_completion_of(
                    call.context,
                    &completed,
                ) catch |err| return switch (err) {
                    error.Unscheduled => unreachable,
                    error.InvalidOperation => unreachable,
                };
                std.debug.assert(count == 1);
                std.debug.assert(completed[0] == &write_pixels_call.arc);

                // @panic("video buffer invalidation not supported"),
            },
            .window => |win| win.invalidate_full(),
            .widget => |widget| widget.window.invalidate_region(widget.bounds),
        }
    }

    return .{};
}

fn blit_window_framebuffer_overlays(
    rast: *Rasterizer,
    window: *ashet.gui.Window,
    target_pos: Point,
    source_pos: Point,
    size: Size,
) void {
    const LegacyOverlayBlitter = struct {
        rast: *Rasterizer,
        target_pos: Point,
        source_pos: Point,

        fn emit(ctx: *anyopaque, overlay: WindowFramebufferOverlay) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.rast.blit_partial_image(.{
                .x = self.target_pos.x +| (overlay.framebuffer_rect.x - self.source_pos.x),
                .y = self.target_pos.y +| (overlay.framebuffer_rect.y - self.source_pos.y),
                .width = overlay.framebuffer_rect.width,
                .height = overlay.framebuffer_rect.height,
            }, overlay.image_src, overlay.as_swrast_image());
        }
    };

    var blitter: LegacyOverlayBlitter = .{
        .rast = rast,
        .target_pos = target_pos,
        .source_pos = source_pos,
    };

    enumerate_window_framebuffer_overlays(window, .{
        .x = source_pos.x,
        .y = source_pos.y,
        .width = size.width,
        .height = size.height,
    }, .{
        .ctx = &blitter,
        .emit_fn = LegacyOverlayBlitter.emit,
    });
}
