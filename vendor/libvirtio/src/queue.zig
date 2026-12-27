const std = @import("std");
const builtin = @import("builtin");

const virtio = @import("virtio.zig");

const page_size = virtio.page_size;

const VIRTIO_F_EVENT_IDX = 1;
const VIRTQ_AVAIL_F_NO_INTERRUPT = 1;
const VIRTQ_USED_F_NO_NOTIFY = 1;
const VQUF_NO_NOTIFY = 1;

/// A configurable-size virtio queue. Is used to communicate with
/// virtio devices.
pub fn VirtQ(comptime queue_size: comptime_int) type {
    return struct {
        const Queue = @This();

        pub const size = queue_size;

        available_descriptors: std.bit_set.IntegerBitSet(queue_size),

        descriptors: [queue_size]Descriptor align(16),
        avail: AvailRing align(2),
        used: UsedRing align(4),

        regs: *volatile virtio.ControlRegs,
        queue_index: u16,

        avail_i: AvailRing.Index = .zero,
        used_i: UsedRing.Index = .zero,

        pub fn init(vq: *Queue, queue_index: u16, regs: *volatile virtio.ControlRegs) error{ AlreadyInUse, QueueExceedsCapacity }!void {
            vq.* = Queue{
                .queue_index = queue_index,
                .regs = regs,

                .available_descriptors = .full,
                .descriptors = undefined,
                .avail = .{ .flags = .{ .no_interrupt = true } },
                .used = .{ .flags = .{ .no_notify = false } },
            };

            regs.queue_sel = queue_index;

            if (regs.queue_ready != 0) {
                return error.AlreadyInUse;
            }

            if (queue_size > regs.queue_num_max) {
                return error.QueueExceedsCapacity;
            }

            regs.queue_num = queue_size;

            vq.avail.flags.no_interrupt = true;

            regs.queue_desc.set(@intFromPtr(&vq.descriptors));
            regs.queue_avail.set(@intFromPtr(&vq.avail));
            regs.queue_used.set(@intFromPtr(&vq.used));

            memory_fence();

            regs.queue_ready = 1;
        }

        pub const DescriptorAccess = enum {
            device_read,
            device_write,

            fn adjust_pointer(comptime access: DescriptorAccess, comptime Ptr: type) type {
                const info = @typeInfo(Ptr).pointer;
                std.debug.assert(info.sentinel_ptr == null);

                const sentinel = if (info.child == anyopaque)
                    null
                else
                    info.sentinel();
                return comptime @Pointer(
                    info.size,
                    .{
                        .@"addrspace" = info.attrs.@"addrspace",
                        .@"allowzero" = info.attrs.@"allowzero",
                        .@"align" = info.attrs.@"align",
                        .@"const" = switch (access) {
                            .device_read => true,
                            .device_write => false,
                        },
                        .@"volatile" = info.attrs.@"volatile",
                    },
                    info.child,
                    sentinel,
                );
            }
        };

        pub const DescriptorBuilder = struct {
            vq: *Queue,

            head_index: ?DescriptorIndex = null,
            tail_index: ?DescriptorIndex = null,

            /// Appends an object as a descriptor.
            pub fn append(b: *DescriptorBuilder, comptime access: DescriptorAccess, comptime T: type, ptr: access.adjust_pointer(*T)) void {
                return b.append_raw(access, ptr, @sizeOf(T));
            }

            /// Appends a slice of objects as a descriptor.
            pub fn append_slice(b: *DescriptorBuilder, comptime access: DescriptorAccess, comptime T: type, slice: access.adjust_pointer([]T)) void {
                return b.append_raw(access, slice.ptr, slice.len * @sizeOf(T));
            }

            /// Appends a span of bytes as a descriptor.
            pub fn append_raw(b: *DescriptorBuilder, comptime access: DescriptorAccess, ptr: access.adjust_pointer(*anyopaque), length: usize) void {
                return b.append_inner(access, @intFromPtr(ptr), length);
            }

            fn append_inner(b: *DescriptorBuilder, access: DescriptorAccess, address: usize, length: usize) void {
                const vq = b.vq;

                const index: DescriptorIndex = @fromBackingInt(@intCast(
                    vq.available_descriptors.toggleFirstSet() orelse @panic("out of descriptors"),
                ));

                if (b.tail_index) |tail_index| {
                    vq.descriptors[tail_index.index()].next = index;
                    vq.descriptors[tail_index.index()].flags.next = true;
                }

                vq.descriptors[index.index()] = Descriptor{
                    .addr = address,
                    .len = length,
                    .flags = .{
                        .write = switch (access) {
                            .device_write => true,
                            .device_read => false,
                        },
                        .next = false,
                        .indirect = false,
                    },
                    .next = .zero, // TODO: This is only correct for out-of-order devices
                };

                b.tail_index = index;
                if (b.head_index == null) {
                    b.head_index = index;
                }
            }

            /// Submits the descriptor chain to the queue.
            pub fn submit(b: *DescriptorBuilder) void {
                const vq: *Queue = b.vq;

                const head_index = b.head_index orelse @panic("empty descriptor cannot be commited.");

                vq.append_avail_ring(head_index);
            }
        };

        /// Starts to build a new descriptor
        pub fn build_descriptor(vq: *Queue) DescriptorBuilder {
            return .{ .vq = vq };
        }

        pub fn submit_descriptor(vq: *Queue, comptime access: DescriptorAccess, comptime T: type, ptr: access.adjust_pointer(*T)) void {
            return vq.submit_descriptor_raw(access, ptr, @sizeOf(T));
        }

        /// Appends a slice of objects as a descriptor.
        pub fn submit_descriptor_slice(vq: *Queue, comptime access: DescriptorAccess, comptime T: type, slice: access.adjust_pointer([]T)) void {
            return vq.submit_descriptor_raw(access, slice.ptr, slice.len * @sizeOf(T));
        }

        /// Appends a span of bytes as a descriptor.
        pub fn submit_descriptor_raw(vq: *Queue, comptime access: DescriptorAccess, ptr: access.adjust_pointer(*anyopaque), length: usize) void {
            var cmd = vq.build_descriptor();
            cmd.append_raw(access, ptr, length);
            cmd.submit();
        }

        /// Releases a chain of descriptors based on their index.
        pub fn release_descriptor(vq: *Queue, index: DescriptorIndex) void {
            var iter = index.index();

            while (true) {
                // assert the buffer is still allocated:
                std.debug.assert(vq.available_descriptors.isSet(iter) == false);

                // Make the buffer available for allocation again:
                vq.available_descriptors.set(iter);

                const desc: Descriptor = vq.descriptors[iter];
                vq.descriptors[iter] = undefined;

                if (!desc.flags.next) {
                    break;
                }
                iter = desc.next.index();
            }
        }

        /// Polls a `UsedItem` from the `used` ring buffer.
        pub fn try_fetch_used(vq: *Queue, mode: ReleaseMode) ?UsedDescriptor {
            const next = vq.used_i;
            if (volatileRead(&vq.used.idx) == vq.used_i) {
                return null;
            }

            memory_fence();

            vq.used_i.increment_self();
            const raw_item = vq.used.ring[next.index()];
            const item: UsedDescriptor = .{
                .id = @fromBackingInt(@intCast(raw_item.id)),
                .len = raw_item.len,
            };
            switch (mode) {
                .auto_release => vq.release_descriptor(item.id),
                .retain => {},
            }
            return item;
        }

        /// Waits for the next `UsedItem` to get consumed
        pub fn wait_used(vq: *Queue, mode: ReleaseMode) UsedDescriptor {
            while (true) {
                if (vq.try_fetch_used(mode)) |item| {
                    return item;
                }
                memorySideEffects();
            }
        }

        /// Waits until all submitted descriptors are used.
        /// Automatically releases the provided descriptors again.
        pub fn wait_settled(vq: *Queue) void {
            while (true) {
                // while we're not done
                _ = vq.try_fetch_used(.auto_release);
                if (@backingInt(vq.used_i) == @backingInt(vq.avail_i)) {
                    break;
                }
            }
            std.debug.assert(@backingInt(vq.used_i) == @backingInt(vq.avail_i));
        }

        /// Appends `item` to the "avail" queue
        fn append_avail_ring(vq: *Queue, item: AvailItem) void {
            // Append the head to the queue:
            vq.avail.ring[vq.avail_i.index()] = item;
            vq.avail_i.increment_self();

            // Then ensure we *and* the CPU actually put everything into the queue:
            memory_fence();

            // Finally notify the device that we've put a descriptor into the queue:
            volatileWrite(&vq.avail.idx, vq.avail_i);

            // ensure the used.flags is read  queue_notify is written *after* avail.idx
            memory_fence();
            if (volatileRead(&vq.used.flags).no_notify == false) {
                vq.regs.queue_notify = vq.queue_index;
            }
        }

        const AvailRing = extern struct {
            flags: Flags,
            idx: Index = .zero,
            ring: [queue_size]AvailItem = undefined, // Indexed by Ring.Index
            event: u16 = 0, // Only used if VIRTIO_F_EVENT_IDX

            const Index = enum(u16) {
                zero = 0,
                _,

                pub fn increment_self(idx: *Index) void {
                    idx.* = @fromBackingInt(@backingInt(idx.*) +% 1);
                }

                pub fn index(idx: Index) usize {
                    return @backingInt(idx) % queue_size;
                }
            };

            const Flags = packed struct(u16) {
                no_interrupt: bool,
                _padding: u15 = 0,
            };
        };

        const UsedRing = extern struct {
            flags: Flags,
            idx: Index = .zero,
            ring: [queue_size]UsedItem = undefined, // Indexed by Ring.Index
            event: u16 = 0, // Only used if VIRTIO_F_EVENT_IDX

            const Index = enum(u16) {
                zero = 0,
                _,

                pub fn increment_self(idx: *Index) void {
                    idx.* = @fromBackingInt(@backingInt(idx.*) +% 1);
                }

                pub fn index(idx: Index) usize {
                    return @backingInt(idx) % queue_size;
                }
            };

            const Flags = packed struct(u16) {
                no_notify: bool,
                _padding: u15 = 0,
            };
        };
    };
}

pub const Descriptor = extern struct {
    /// Address (guest-physical).
    addr: u64,
    /// Length.
    len: u32,

    /// The flags as indicated above.
    flags: Flags,

    /// Next field if flags & NEXT
    next: DescriptorIndex,

    pub const Flags = packed struct(u16) {
        /// This marks a buffer as continuing via the next field.
        next: bool,
        /// This marks a buffer as device write-only (otherwise device read-only).
        write: bool,
        /// This means the buffer contains a list of buffer descriptors.
        indirect: bool,

        _padding: u13 = 0,
    };
};

/// Index into `VirtQ.descriptors`
pub const DescriptorIndex = enum(u16) {
    zero = 0,

    _,

    pub fn index(desc: DescriptorIndex) usize {
        return @backingInt(desc);
    }
};

const AvailItem = DescriptorIndex;

const UsedItem = extern struct {
    id: u32,
    len: u32,
};

pub const UsedDescriptor = struct {
    id: DescriptorIndex,
    len: usize,
};

fn Volatile(Ptr: type) type {
    var desc = @typeInfo(Ptr);
    desc.pointer.attrs.@"volatile" = true;
    return @Pointer(
        desc.pointer.size,
        desc.pointer.attrs,
        desc.pointer.child,
        desc.pointer.sentinel(),
    );
}

fn volatileWrite(ptr: anytype, value: @TypeOf(ptr.*)) void {
    const vptr: Volatile(@TypeOf(ptr)) = ptr;
    vptr.* = value;
}

fn volatileRead(ptr: anytype) @TypeOf(ptr.*) {
    const vptr: Volatile(@TypeOf(ptr)) = ptr;
    return vptr.*;
}

inline fn memorySideEffects() void {
    asm volatile ("" ::: .{ .memory = true });
}

/// A total memory barrier, for data and i/o memory.
/// Ensures all writes before this code are issued before
/// any reads or writes after this barrier.
fn memory_fence() void {
    switch (builtin.cpu.arch) {
        .x86,
        .x86_64,
        => asm volatile ("mfence" ::: .{ .memory = true }),

        .arm,
        .thumb,
        .thumbeb,
        .armeb,
        .aarch64,
        .aarch64_be,
        => asm volatile ("dmb sy" ::: .{ .memory = true }),

        .riscv32,
        .riscv64,
        => asm volatile ("fence iorw, iorw" ::: .{ .memory = true }),

        else => @compileError("Unsupported architecture"),
    }
}

pub const ReleaseMode = enum {
    auto_release,
    retain,
};
