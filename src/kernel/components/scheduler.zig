//! This file implements the thread scheduler.
//! The scheduler starts and suspends threads in a cooperative manner.
//!
//!
//! RISC-V32 ABI:
//!
//!     Register | ABI Name | Description                      Saver
//!     ---------+----------+----------------------------------------
//!     x0       | zero     | Hard-wired zero                  —
//!     x1       | ra       | Return address                   Caller
//!     x2       | sp       | Stack pointer                    Callee
//!     x3       | gp       | Global pointer                   —
//!     x4       | tp       | Thread pointer                   —
//!     x5–7     | t0–2     | Temporaries                      Caller
//!     x8       | s0/fp    | Saved register/frame pointer     Callee
//!     x9       | s1       | Saved register                   Callee
//!     x10–11   | a0–1     | Function arguments/return values Caller
//!     x12–17   | a2–7     | Function arguments               Caller
//!     x18–27   | s2–11    | Saved registers                  Callee
//!     x28–31   | t3–6     | Temporaries                      Caller
//!     ---------+----------+----------------------------------------
//!     f0–7     | ft0–7    | FP temporaries                   Caller
//!     f8–9     | fs0–1    | FP saved registers               Callee
//!     f10–11   | fa0–1    | FP arguments/return values       Caller
//!     f12–17   | fa2–7    | FP arguments                     Caller
//!     f18–27   | fs2–11   | FP saved registers               Callee
//!     f28–31   | ft8–11   | FP temporaries                   Caller
//!
//! x86 ABI:
//!
//!     Saved on stack:
//!     - EAX
//!     - EBX
//!     - ECX
//!     - EDX
//!     - EBP
//!     - ESI
//!     - EDI
//!     - EFLAGS
//!     Externally saved:
//!     - ESP
//!     - EIP
//!
//! Arm/Thumb EABI:
//!     armv8-m uses AAPCS
//!         https://developer.arm.com/documentation/107656/0101/Getting-started-with-Armv8-M-based-systems/Procedure-Call-Standard-for-Arm-Architecture--AAPCS-?lang=en
//!     AAPCS is documented on GitHub
//!         https://github.com/ARM-software/abi-aa/blob/main/aapcs32/aapcs32.rst
//!
//!     Register | ABI Name | ABI Saver   | Saved | Description
//!     ---------+----------+-------------+-------+----------------------------------------
//!     r0, a1   |          | Caller      | yes   | Argument / result / scratch register 1.
//!     r1, a2   |          | Caller      | yes   | Argument / result / scratch register 2.
//!     r2, a3   |          | Caller      | yes   | Argument / scratch register 3.
//!     r3, a4   |          | Caller      | yes   | Argument / scratch register 4.
//!     r4, v1   |          | Callee      | yes   | Variable-register 1.
//!     r5, v2   |          | Callee      | yes   | Variable-register 2.
//!     r6, v3   |          | Callee      | yes   | Variable-register 3.
//!     r7, v4   |          | Callee      | yes   | Variable-register 4.
//!     r8, v5   |          | Callee      | yes   | Variable-register 5.
//!     r9, v6   | TR       | Callee      | yes   | The meaning of this register is defined by the platform standard.
//!              | SB       |             | yes   | Platform register or Variable-register 6.
//!     r10, v7  |          | Callee      | yes   | Variable-register 7.
//!     r11, v8  | FP       | Callee      | yes   | Frame Pointer or Variable-register 8.
//!     r12      | IP       | Special     | yes   | The Intra-Procedure-call scratch register.
//!     r13      | SP       | Special     | no    | The Stack Pointer.
//!     r14      | LR       | Special     | no    | The Link Register.
//!     r15      | PC       | Special     | no    | The Program Counter.
//!
//!
//!
//!
//!

const std = @import("std");
const builtin = @import("builtin");
const astd = @import("ashet-std");
const logger = std.log.scoped(.scheduler);
const ashet = @import("../main.zig");
const target = @import("builtin").target.cpu.arch;

const debug_mode = builtin.mode == .debug;

const redzone_size = ashet.memory.page_size;

/// If this is true, the kernel will fill the stack of a thread with a pseudorandom pattern
/// on init and will probe the stack usage on task switch.
///
/// This pattern will allow us detecting both stack smashing as well as general stack usage.
pub var use_live_stack_pattern_probing = false;

/// This size determines how many bytes of the stack canary must be intact before the kernel
/// considers the stack overflown.
const stack_pattern_probing_redzone_size = 128;

/// Most hardware platforms require either 4, 8 or 16 bytes stack alignment, so we're going
/// with the most generic option:
const min_stack_alignment = 16;

comptime {
    std.debug.assert(std.mem.isAligned(redzone_size, ashet.memory.page_size));

    const expected_cc: std.lang.CallingConvention = switch (builtin.cpu.arch) {
        .x86 => .{ .x86_stdcall = .{ .incoming_stack_alignment = 4 } },
        .thumb => .{ .arm_aapcs = .{ .incoming_stack_alignment = 8 } },
        .riscv32 => .{ .riscv32_ilp32 = .{ .incoming_stack_alignment = 16 } },
        else => @compileError("unsupported scheduler architecture"),
    };
    const thread_cc = @typeInfo(@typeInfo(ThreadFunction).pointer.child).@"fn".attrs.@"callconv";
    std.debug.assert(ashet.abi.cc.eql(expected_cc));
    std.debug.assert(thread_cc.eql(expected_cc));
}

pub fn dumpStats() void {
    logger.info("stat dump:", .{});

    if (current_thread) |thread| {
        logger.info("active thread:", .{});

        logger.info("  [-] {f}, stack usage={Bi:.3}, stack size={Bi}", .{
            thread,
            thread.get_stack_usage(),
            thread.stack_memory.len,
        });
    }

    logger.info("waiting threads:", .{});
    {
        var index: usize = 0;
        var queue: ThreadIterator = .init(.waiting);
        while (queue.next()) |thread| : (index += 1) {
            logger.info("  [{d}] {f}, stack usage={Bi:.3}, stack size={Bi}", .{
                index,
                thread,
                thread.get_stack_usage(),
                thread.stack_memory.len,
            });
        }
    }

    logger.info("suspended threads:", .{});
    {
        var index: usize = 0;
        var queue: ThreadIterator = .init(.suspended);
        while (queue.next()) |thread| : (index += 1) {
            logger.info("  [{d}] {f}, stack usage={Bi:.3}, stack size={Bi}", .{
                index,
                thread,
                thread.get_stack_usage(),
                thread.stack_memory.len,
            });
        }
    }

    logger.info("  total:     {}", .{global_stats.total_count});
    logger.info("  waiting:   {}", .{wait_queue.len});
    logger.info("  suspended: {}", .{global_stats.suspended_count});
    logger.info("  running:   {}", .{global_stats.running_count});
}

pub const global_stats = struct {
    var total_count: usize = 0;
    var suspended_count: usize = 0;
    var running_count: usize = 0;
};

pub const ExitCode = ashet.abi.process.ExitCode;
pub const ThreadFunction = ashet.abi.process.thread.ThreadFunction;

pub const Stats = struct {
    times_scheduled: u32 = 0,
    total_execution_time_ms: u64 = 0,

    schedule_time: ?ashet.time.Instant = null,

    pub fn reset(stats: *Stats) void {
        stats.times_scheduled = 0;
        stats.total_execution_time_ms = 0;
    }
};

/// Thread management structure.
/// Is allocated in such a way that is is stored at the end of the last page of thread stack.
pub const Thread = struct {
    pub const Destructor = ashet.resources.Destructor(@This(), kill);

    pub const DebugInfo = struct {
        entry_point: usize = 0,
        name: [32]u8 = @splat(0),
    };

    pub const Flags = packed struct(u32) {
        suspended: bool = false,
        started: bool = false,
        finished: bool = false,
        detached: bool = false,
        has_redzone: bool = false,
        canary_warning: bool = false,
        has_external_stack: bool,
        padding: u25 = 0,
    };

    pub const default_stack_size = 32768;

    system_resource: ashet.resources.SystemResource = .{ .type = .thread },

    stack_memory: []align(ashet.memory.page_size) u8,

    ip: usize,
    sp: usize,
    exit_code: u32,

    /// The queue the thread currently is in.
    queue: ?*ThreadQueue = null,

    /// The queue node we use to enqueue/dequeue the thread between different queues.
    node: ThreadQueue.Node = .{ .data = {} },

    flags: Flags,

    debug_info: DebugInfo = .{},

    /// Stores runtime statistics of this thread.
    stats: Stats = .{},

    /// The link into the owning process for this thread.
    process_link: ashet.multi_tasking.ProcessThreadList.Node,

    /// If set, the thread is currently executing inside the context of another
    /// thread. If set, this must be used to get the resource context:
    alt_process_context: ?*ashet.multi_tasking.Process = null,

    /// Returns a pointer to the current thread.
    pub fn current() ?*Thread {
        return current_thread;
    }

    pub const ThreadSpawnOptions = struct {
        name: ?[]const u8 = null,
        stack_size: usize = Thread.default_stack_size,
        process: ?*ashet.multi_tasking.Process = null,
        external_stack: ?[]align(ashet.memory.page_size) u8 = null,
    };

    /// Creates a new thread which isn't started yet.
    ///
    /// **NOTE:** When choosing `stack_size`, one should remember that it will also include the management structures
    /// for the thread
    pub fn spawn(func: ThreadFunction, arg: ?*anyopaque, options: ThreadSpawnOptions) error{OutOfMemory}!*Thread {
        const use_redzone, const stack_memory = if (options.external_stack) |external_stack| blk: {
            std.debug.assert(std.mem.isAligned(external_stack.len, min_stack_alignment));

            break :blk .{ false, external_stack };
        } else blk: {
            const use_redzone = ashet.memory.protection.is_enabled();

            // the canary requires a single page at the "bottom" of the stack:
            const additional_stack_size: usize = if (use_redzone)
                redzone_size
            else
                0;

            const stack_size = std.mem.alignForward(usize, options.stack_size + additional_stack_size, ashet.memory.page_size);

            // Requires the use of `ThreadAllocator`.
            // See `ashet_scheduler_threadExit` and `internalDestroy` for more explanation.
            const stack_memory = try ashet.memory.ThreadAllocator.alloc(stack_size);

            break :blk .{ use_redzone, stack_memory };
        };

        errdefer if (options.external_stack == null) {
            ashet.memory.ThreadAllocator.free(stack_memory);
        };

        const thread_proc = options.process orelse ashet.multi_tasking.get_kernel_process();

        const thread = try ashet.memory.type_pool(Thread).alloc();
        errdefer ashet.memory.type_pool(Thread).free(thread);

        thread.* = Thread{
            .stack_memory = stack_memory,

            .sp = @intFromPtr(stack_memory.ptr) + stack_memory.len, // sp points to end of stack
            .ip = @intFromPtr(&ashet_scheduler_threadTrampoline),
            .exit_code = 0,
            .process_link = .{ .data = .{
                .thread = thread,
                .process = thread_proc,
            } },
            .flags = .{
                .has_redzone = use_redzone,
                .has_external_stack = (options.external_stack != null),
            },

            .debug_info = .{
                .entry_point = @intFromPtr(func),
                .name = @splat(0),
            },
        };

        if (options.name) |name| {
            thread.setName(name);
        }

        if (use_redzone) {
            // make the stack canary forbidden:
            ashet.memory.protection.change(ashet.memory.Range.from_slice(
                stack_memory[0..redzone_size],
            ), .forbidden);
        }

        thread.initialize_canary();

        errdefer comptime @compileError("No failures allowed after setting the stack canary.");

        thread_proc.threads.append(&thread.process_link);

        switch (target) {
            .riscv32 => {
                thread.push(0x0000_0000); //      x3  ; gp Global pointer
                thread.push(0x0000_0000); //      x4  ; tp Thread pointer
                thread.push(0x0000_0000); //      x8  ; s0
                thread.push(0x0000_0000); //      x9  ; s1
                thread.push(@intFromPtr(func)); // x18  ; s2
                thread.push(@intFromPtr(arg)); //  x19  ; s3
                thread.push(0x0000_0000); //     x20
                thread.push(0x0000_0000); //     x21
                thread.push(0x0000_0000); //     x22
                thread.push(0x0000_0000); //     x23
                thread.push(0x0000_0000); //     x24
                thread.push(0x0000_0000); //     x25
                thread.push(0x0000_0000); //     x26
                thread.push(0x0000_0000); //     x27
            },

            .x86 => {
                thread.push(thread.ip); // return address

                // thread.push(0x0000_0000); // EFLAGS
                thread.push(0x0000_0000); // EDI
                thread.push(0x0000_0000); // ESI
                thread.push(0x0000_0000); // EBP
                thread.push(0x0000_0000); // EDX
                thread.push(0x0000_0000); // ECX
                thread.push(@intFromPtr(arg)); // EBX
                thread.push(@intFromPtr(func)); // EAX
            },

            .thumb => {
                // push {r0-r10,fp,ip} pushes "ip" first and "r0" last.
                thread.push(@intFromPtr(func)); // ip
                thread.push(0x0000_0000); // fp
                thread.push(0x0000_0000); // r10
                thread.push(0x0000_0000); // r9
                thread.push(0x0000_0000); // r8
                thread.push(0x0000_0000); // r7
                thread.push(0x0000_0000); // r6
                thread.push(0x0000_0000); // r5
                thread.push(0x0000_0000); // r4
                thread.push(0x0000_0000); // r3
                thread.push(0x0000_0000); // r2
                thread.push(0x0000_0000); // r1
                thread.push(@intFromPtr(arg)); // r0
            },

            else => @compileError(std.fmt.comptimePrint("{s} is not a supported platform", .{@tagName(target)})),
        }

        global_stats.total_count += 1;

        logger.info("Created thread {f}, stack memory=0x{X:0>8}", .{ thread, @intFromPtr(thread.stack_memory.ptr) });

        return thread;
    }

    /// Returns true if the thread is currently scheduled,
    /// but not runnig.
    pub fn isScheduled(thread: *Thread) bool {
        return (thread.queue != null);
    }

    /// Returns true if the thread is the currently active thread.
    pub fn isCurrent(thread: *Thread) bool {
        return (current_thread orelse return false) == thread;
    }

    /// Returns true if the thread was detached and must not be killed.
    pub fn isDetached(thread: *Thread) bool {
        return thread.flags.detached;
    }

    /// Returns true if the thread was already started.
    pub fn isStarted(thread: *Thread) bool {
        return thread.flags.started;
    }

    /// Returns true when the thread was started and has
    /// exited already.
    pub fn isFinished(thread: *Thread) bool {
        return thread.flags.finished;
    }

    /// Returns true when the thread is currently running.
    pub fn isRunning(thread: *Thread) bool {
        return thread.isStarted() and !thread.isFinished();
    }

    /// Returns the process that owns this thread.
    ///
    /// NOTE: This is not necessarily the process that must be used to resolve
    ///       resource handles. As we can perform a virtual context switch on
    ///       the same stack, the resource context can change for the current thread.
    ///
    ///       Use `get_executing_process` to get the process that is the current
    ///       context.
    pub fn get_owning_process(thread: *Thread) *ashet.multi_tasking.Process {
        return thread.process_link.data.process;
    }

    /// Returns the process that is currently executed by this thread.
    ///
    /// NOTE: This may change through a virtual context switch, and is not always the
    ///       process that owns this thread.
    pub fn get_executing_process(thread: *Thread) *ashet.multi_tasking.Process {
        return thread.alt_process_context orelse thread.get_owning_process();
    }

    /// Starts the thread.
    pub fn start(thread: *Thread) error{AlreadyStarted}!void {
        if (thread.isStarted())
            return error.AlreadyStarted;

        logger.info("enqueuing {f} with stack size {}", .{ thread, thread.stack_memory.len });

        thread.flags.started = true;
        enqueueThread(&wait_queue, thread);

        global_stats.running_count += 1;
    }

    pub fn detach(thread: *Thread) void {
        if (thread.isRunning()) {
            thread.flags.detached = true;
        } else {
            // thread is already done or not started yet, so we can kill it safely
            internalDestroy(thread);
        }
    }

    /// Removes the thread from the scheduling queue and halts it until `resume` is called.
    pub fn @"suspend"(thread: *Thread) void {
        if (!thread.flags.started or thread.flags.finished or thread.flags.suspended)
            return;

        thread.flags.suspended = true;
        global_stats.suspended_count += 1;

        if (thread.isCurrent()) {
            // current thread will be yielded, and because it's suspended, we won't
            // requeue it into the wait queue.

            // We must not be in the waiting thread queue, as this would imply we're not
            // the active thread, thus a compiler bug:
            std.debug.assert(!wait_queue.contains(&thread.node));
            suspend_queue.append(&thread.node);

            yield();
        } else {
            // non-current thread is still in the queue, so we have to dequeue it:
            std.debug.assert(thread.queue == &wait_queue);
            thread.queue = null;
            wait_queue.remove(&thread.node);

            suspend_queue.append(&thread.node);
        }
    }

    /// Moves the thread back into the scheduling queue. Must be called after `suspend` to
    /// resume code execution.
    pub fn @"resume"(thread: *Thread) void {
        if (!thread.flags.started or thread.flags.finished)
            return;
        if (!thread.flags.suspended)
            return;

        if (thread.isCurrent()) {
            // This situation doesn't really make sense at all, but as it's still possible for a
            // thread to just call resume() on itself, we're just doing some sanity checks here
            // and continue business as usual:
            std.debug.assert(!wait_queue.contains(&thread.node));
            std.debug.assert(!suspend_queue.contains(&thread.node));
            return;
        }

        suspend_queue.remove(&thread.node);

        std.debug.assert(thread.queue == null);
        enqueueThread(&wait_queue, thread);
        thread.flags.suspended = false;
        global_stats.suspended_count -= 1;
    }

    /// Kills the thread and releases all of its resources.
    /// **NOTE:** No cleanup functions are run inside the thread!
    pub fn kill(thread: *Thread) void {
        if (thread.isCurrent()) {
            // Special case when the thread we kill is the thread current
            // executing our code.
            //
            // This is solved by detaching the thread and then immediatly
            // exiting the thread. By this, we can be sure that we have no
            // control flow after this function.
            thread.detach();
            exit(@backingInt(ExitCode.killed));
            unreachable;
        }

        internalDestroy(thread);
    }

    fn internalDestroy(thread: *Thread) void {
        if (thread.queue) |queue| {
            // when the thread is still queued,
            // we have to remove it from that queue,
            // otherwise we would accidently requeue the
            // thread even if it is already dead.
            queue.remove(&thread.node);

            global_stats.running_count -= 1;
        }

        if (thread.flags.suspended) {
            std.debug.assert(suspend_queue.contains(&thread.node));
            suspend_queue.remove(&thread.node);
        }

        logger.info("killing thread {f}", .{thread});

        std.debug.assert(thread.process_link.data.thread == thread);
        const proc = thread.process_link.data.process;
        proc.threads.remove(&thread.process_link);

        if (!proc.is_zombie() and proc.stay_resident == false and proc.threads.len == 0) {
            proc.kill(.success);
        }

        if (thread.flags.has_redzone) {
            // make the stack canary writable again:
            ashet.memory.protection.change(ashet.memory.Range.from_slice(
                thread.stack_memory[0..redzone_size],
            ), .read_write);
        }

        if (!thread.flags.has_external_stack) {
            // we have to use the ThreadAlloactor that doesn't invalidate
            // the memory.
            // `ashet_scheduler_threadExit` relies on the assumption that the memory
            // is not changed between the free and the `performSwitch` call.
            ashet.memory.ThreadAllocator.free(thread.stack_memory);
        }
        ashet.memory.type_pool(Thread).free(thread);

        global_stats.total_count -= 1;
    }

    fn push(thread: *Thread, value: u32) void {
        thread.sp -= 4;
        @as(*u32, @ptrFromInt(thread.sp)).* = value;
    }

    fn pop(thread: *Thread) u32 {
        const val = @as(*u32, @ptrFromInt(thread.sp)).*;
        thread.sp += 4;
        return val;
    }

    pub fn setName(thread: *Thread, name: []const u8) void {
        const len = @min(name.len, thread.debug_info.name.len);
        @memcpy(thread.debug_info.name[0..len], name[0..len]);
        @memset(thread.debug_info.name[len..], 0);
        if (len < name.len) {
            logger.warn("Truncating thread name from \"{f}\" to \"{f}\"", .{
                std.zig.fmtString(name),
                std.zig.fmtString(thread.getName()),
            });
        }
    }

    pub fn getName(thread: *const Thread) []const u8 {
        if (@import("builtin").mode == .debug) {
            return std.mem.sliceTo(&thread.debug_info.name, 0);
        } else {
            return "<optimized out>";
        }
    }

    pub fn format(self: *const Thread, writer: *std.Io.Writer) !void {
        if (@import("builtin").mode == .debug) {
            try writer.print("Thread(0x{X:0>8}, name={s}, ep=0x{X:0>8})", .{
                @intFromPtr(self),
                std.mem.sliceTo(&self.debug_info.name, 0),
                self.debug_info.entry_point,
            });
        } else {
            try writer.print("Thread(0x{X:0>8})", .{@intFromPtr(self)});
        }
    }

    const CanaryPrng = std.Random.Xoroshiro128;

    fn get_mutable_stack_view(thread: *Thread) []u8 {
        return if (thread.flags.has_redzone)
            thread.stack_memory[redzone_size..]
        else
            thread.stack_memory;
    }

    /// Creates a new, unique-per-thread PRNG to generate canary values:
    fn init_prng(thread: *Thread) CanaryPrng {
        // We just use the threads pointer to seed the PRNG,
        // as it's a unique value per thread *and* it's a stable value:
        return .init(@intFromPtr(thread));
    }

    fn initialize_canary(thread: *Thread) void {
        var rng = thread.init_prng();

        // Just fill the whole stack with a u64 pattern:
        const stack_as_u64 = std.mem.bytesAsSlice(u64, thread.get_mutable_stack_view());
        for (stack_as_u64) |*element| {
            element.* = rng.next();
        }
    }

    /// Computes the stack usage for the thread by checking if the stack memory aligns
    /// with what we've seeded into it in 'initialize_canary'.
    ///
    /// As we're comparing entities of u64, it's very unlikely an application will ever
    /// hit a pseudorandom u64 pattern perfectly, so we use that as a test
    /// to see how much of the stack memory is still intact.
    pub fn get_stack_usage(thread: *Thread) usize {
        var rng = thread.init_prng();

        const stack_memory = thread.get_mutable_stack_view();

        // Just fill the whole stack with a u64 pattern:
        const stack_as_u64 = std.mem.bytesAsSlice(u64, stack_memory);
        const untouched_canaries = for (stack_as_u64, 0..) |element, i| {
            if (element != rng.next()) {
                break i;
            }
        } else stack_as_u64.len;

        const untouched_stack_bytes = @sizeOf(u64) * untouched_canaries;

        if (untouched_stack_bytes <= stack_pattern_probing_redzone_size) {
            std.log.err("detected stack smashing/overflow for thread {f}. Remaining safe stack bytes: {Bi}", .{ thread, untouched_stack_bytes });
            // TODO: We can actually safely shut the thread down
            @panic("stack overflow");
        }

        if (thread.flags.canary_warning == false) {
            if (untouched_stack_bytes < stack_memory.len / 10) {
                std.log.warn("stack level warning for thread {f}: Remaining safe stack bytes {Bi} is less than 10% of stack size", .{ thread, untouched_stack_bytes });
                thread.flags.canary_warning = true;
            }
        }

        return stack_memory.len - untouched_stack_bytes;
    }

    /// Returns the number of used bytes on the stack:
    pub inline fn check_canary(thread: *Thread) void {
        if (!use_live_stack_pattern_probing)
            return;

        // Just querying the stack usage will perform the safety checks for the thread
        // anyways:
        _ = thread.get_stack_usage();
    }
};

pub const ThreadIterator = struct {
    pub const Group = enum { waiting, suspended };

    current: ?*ThreadQueue.Node,

    pub fn init(grp: Group) ThreadIterator {
        return ThreadIterator{
            .current = switch (grp) {
                .waiting => wait_queue.first,
                .suspended => suspend_queue.first,
            },
        };
    }

    pub fn next(self: *ThreadIterator) ?*Thread {
        const node = self.current orelse return null;
        self.current = node.next;
        return nodeToThread(node);
    }
};

const ThreadQueue = astd.DoublyLinkedList(void, .{ .tag = opaque {} });

/// The queue of threads that are waiting to be executed:
var wait_queue: ThreadQueue = .{};

/// The queue of threads that is currently suspended:
var suspend_queue: ThreadQueue = .{};

var current_thread: ?*Thread = null;

pub fn initialize() void {
    // nothing to be done here at the moment.
}

export var ashet_scheduler_save_thread: *Thread = undefined;
export var ashet_scheduler_restore_thread: *Thread = undefined;

// Reserve enough storage to save the kernel thread backup from
var kernel_thread_backup: [256]u8 align(4096) = undefined;

var kernel_thread: Thread = .{
    .sp = undefined,
    .ip = undefined,
    .debug_info = if (debug_mode) .{ .name = "kernel".* ++ @as([26]u8, @splat(0)) } else .{},
    .exit_code = 0,
    .stack_memory = &kernel_thread_backup,
    .process_link = .{ .data = undefined },
    .flags = .{ .has_external_stack = true },
};

pub fn getKernelThread() *Thread {
    return &kernel_thread;
}

fn nodeToThread(node: *ThreadQueue.Node) *Thread {
    return @alignCast(@fieldParentPtr("node", node));
}

fn fetchThread(queue: *ThreadQueue) ?*Thread {
    if (queue.popFirst()) |node| {
        const thread = nodeToThread(node);
        std.debug.assert(thread.queue == queue);
        thread.queue = null;
        return thread;
    } else {
        return null;
    }
}

fn enqueueThread(queue: *ThreadQueue, thread: *Thread) void {
    std.debug.assert(thread.queue == null);
    thread.queue = queue;
    queue.append(&thread.node);
}

pub fn start() void {
    std.debug.assert(current_thread == null);

    current_thread = getKernelThread();

    // we have to pre-seed the kernel stack as well, as otherwise we'll get
    // an immediate crash in the performSwitch below:
    current_thread.?.initialize_canary();

    // save state to kernel thread and jump into first queued thread
    performSwitch(getKernelThread(), fetchThread(&wait_queue) orelse {
        logger.warn("no threads to schedule, not starting...", .{});
        return;
    });

    // Clean up:
    current_thread = null;
}

var delete_previous_thread: ?*Thread = null;

fn performSwitch(from: *Thread, to: *Thread) void {
    logger.debug("switch thread from 0x{X:0>8} (name=\"{f}\", sp=0x{X:0>8}) to 0x{X:0>8} (name=\"{f}\", sp=0x{X:0>8})", .{
        @intFromPtr(from), std.zig.fmtString(from.getName()), from.sp,
        @intFromPtr(to),   std.zig.fmtString(to.getName()),   to.sp,
    });

    std.debug.assert(current_thread.? == from);

    // Update timings
    const now = ashet.time.Instant.now();
    if (from.stats.schedule_time) |schedule_time| {
        from.stats.total_execution_time_ms += now.ms_since(schedule_time);
    }
    to.stats.schedule_time = now;
    to.stats.times_scheduled += 1;

    from.check_canary();

    // Prepare task switch:
    ashet_scheduler_save_thread = from;
    ashet_scheduler_restore_thread = to;
    current_thread = to;

    ashet_scheduler_switchTasks();

    if (delete_previous_thread) |true_previous| {
        logger.info("delete previous thread ('{s}', {f}).", .{ true_previous.getName(), ashet.CodeLocation{ .pointer = true_previous.debug_info.entry_point } });
        delete_previous_thread = null;

        // If the previous thread was marked for deletion, we can
        // now safely assume it won't be resumed ever again, and we've
        // switched the stack to one that won't get deleted.
        //
        // thus, we can free the memory:
        true_previous.internalDestroy();
    }
}

pub fn yield() void {
    ashet.stackCheck(); // check if we're doing a sane yield or if we violated the stack boundary

    const old_thread = current_thread orelse @panic("called scheduler.exit() from outside a thread!");
    std.debug.assert(old_thread.queue == null); // thread must not be in a queue right now

    if (!old_thread.flags.suspended) {
        // we must enqueue old thread again before popping new_thread, so we can execute a single thread as well:
        enqueueThread(&wait_queue, old_thread);
    } else if (wait_queue.len == 0) {
        @panic("kernel panic: no thread active anymore, we can't resume. this is a critical failure!");
    }

    const new_thread = fetchThread(&wait_queue) orelse unreachable; // we can be sure that we have a thread as we enqueue one a moment before
    std.debug.assert(new_thread.queue == null); // thread must not be in a queue right now

    performSwitch(old_thread, new_thread);
}

// Export `exit` as an alias as well
pub const exit = ashet_scheduler_threadExit;

/// Exits the current thread and writes it `exit_code`.
export fn ashet_scheduler_threadExit(code: u32) callconv(.ashetos) noreturn {
    const old_thread = current_thread orelse @panic("called scheduler.exit() from outside a thread!");
    std.debug.assert(old_thread.queue == null); // thread must not be in a queue right now
    old_thread.exit_code = code;
    old_thread.flags.finished = true;

    const new_thread = fetchThread(&wait_queue) orelse getKernelThread(); // we can either schedule the next thread or we return control to the kernel
    std.debug.assert(new_thread.queue == null); // thread must not be in a queue right now

    if (old_thread.isDetached()) {
        // Destroy detached threads when they're finished. We don't need them anymore.
        // We have to delay deletion though, for a short period of time until after the
        // task switch.
        // Otherwise, memory protection will kill our stack and we will triple-fault.
        std.debug.assert(delete_previous_thread == null);
        delete_previous_thread = old_thread;
    }

    // We save the thread we switch to into dummy storage
    performSwitch(old_thread, new_thread);

    @panic("resumed dead thread. implementation bug in the scheduler.");
}

extern fn ashet_scheduler_switchTasks() callconv(.ashetos) void;
extern fn ashet_scheduler_threadTrampoline() callconv(.ashetos) void;

comptime {
    const preamble = std.fmt.comptimePrint(
        \\.equ THREAD_SP_OFFSET, {[sp_offset]}
        \\.equ THREAD_IP_OFFSET, {[ip_offset]}
        \\
    , .{
        .sp_offset = @offsetOf(Thread, "sp"),
        .ip_offset = @offsetOf(Thread, "ip"),
    });

    const main_code: []const u8 = switch (target) {
        .riscv32 => (
            \\
            \\ashet_scheduler_threadTrampoline:
            //
            //  we just restored the thread state from scheduler.createThread,
            //  so s1 contains the argument to our thread entry point.
            \\  mv a0,s3
            //
            //  after we successfully restored the argument, just call the actual
            //  thread entry point
            \\  jalr s2
            //
            //  then kill the thread by jumping into the exit function.
            //  leaving a0 unchanged. This means that the return value of the
            //  thread function will be retained into the exit() call.
            //  There's no need to use call/jalr here, as the exit() call won't
            //  ever return here in the first place.
            \\  j ashet_scheduler_threadExit
            \\
            \\ashet_scheduler_switchTasks:
            //
            //  save all registers that are callee-saved to the stack
            \\  addi sp, sp, -56 // push stack frame
            \\  sw  x3, 52(sp)
            \\  sw  x4, 48(sp)
            \\  sw  x8, 44(sp)
            \\  sw  x9, 40(sp)
            \\  sw x18, 36(sp)
            \\  sw x19, 32(sp)
            \\  sw x20, 28(sp)
            \\  sw x21, 24(sp)
            \\  sw x22, 20(sp)
            \\  sw x23, 16(sp)
            \\  sw x24, 12(sp)
            \\  sw x25, 8(sp)
            \\  sw x26, 4(sp)
            \\  sw x27, 0(sp)
            //
            //  load the current thread pointer into a0
            \\  lui     a0, %hi(ashet_scheduler_save_thread)
            \\  lw      a0, %lo(ashet_scheduler_save_thread)(a0)
            //
            //  then create a backup of the current state:
            \\  sw sp, THREAD_SP_OFFSET(a0)
            \\  sw ra, THREAD_IP_OFFSET(a0)
            //
            // then load the new thread pointer
            \\  lui     a0, %hi(ashet_scheduler_restore_thread)
            \\  lw      a0, %lo(ashet_scheduler_restore_thread)(a0)
            //
            //  and restore the previously saved state:
            \\  lw sp, THREAD_SP_OFFSET(a0)
            \\  lw ra, THREAD_IP_OFFSET(a0)
            \\
            //  then restore all registers from the stack
            //  in the same order we saved them above
            \\  lw  x3, 52(sp)
            \\  lw  x4, 48(sp)
            \\  lw  x8, 44(sp)
            \\  lw  x9, 40(sp)
            \\  lw x18, 36(sp)
            \\  lw x19, 32(sp)
            \\  lw x20, 28(sp)
            \\  lw x21, 24(sp)
            \\  lw x22, 20(sp)
            \\  lw x23, 16(sp)
            \\  lw x24, 12(sp)
            \\  lw x25,  8(sp)
            \\  lw x26,  4(sp)
            \\  lw x27,  0(sp)
            \\  addi sp, sp, 56
            //
            //  and jump into the new thread function
            \\  ret
        ),

        .x86 => std.fmt.comptimePrint(
            \\
            \\{[trampoline]s}:
            // Align the stack to 16 bytes before each call. The entry point
            // pops its argument on return, leaving room for the exit code.
            \\  and $-16, %esp
            \\  sub $12, %esp
            \\  push %ebx
            \\  call *%eax
            \\  push %eax
            //
            //  then kill the thread by calling the exit function.
            \\  call {[thread_exit]s}
            //  thread exit should never return:
            \\  ud2
            \\
            \\{[switch_tasks]s}:
            //
            //  save all registers that are callee-saved to the stack
            // \\  pushf
            \\  push %edi
            \\  push %esi
            \\  push %ebp
            \\  push %edx
            \\  push %ecx
            \\  push %ebx
            \\  push %eax
            //
            //  backup the current state:
            \\  mov {[symbol_prefix]s}ashet_scheduler_save_thread, %eax
            \\  mov %esp, THREAD_SP_OFFSET(%eax)
            // \\  movl    %eip, THREAD_IP_OFFSET(%eax) // is stored on the stack on x86
            //
            // restore the new state:
            \\  mov {[symbol_prefix]s}ashet_scheduler_restore_thread, %eax
            \\  mov THREAD_SP_OFFSET(%eax), %esp
            // \\  movl THREAD_IP_OFFSET(%eax), %eip // lol nope
            \\
            //  then restore all registers from the stack
            //  in the same order we saved them above
            \\  pop %eax
            \\  pop %ebx
            \\  pop %ecx
            \\  pop %edx
            \\  pop %ebp
            \\  pop %esi
            \\  pop %edi
            // \\  popf
            //
            //  and jump into the new thread function
            \\  ret
        , .{
            .symbol_prefix = if (builtin.os.tag == .windows) "_" else "",
            .trampoline = x86StdcallSymbol("ashet_scheduler_threadTrampoline", 0),
            .switch_tasks = x86StdcallSymbol("ashet_scheduler_switchTasks", 0),
            .thread_exit = x86StdcallSymbol("ashet_scheduler_threadExit", 4),
        }),

        .thumb => (
            \\
            // \\.thumb
            \\.thumb_func
            \\.global ashet_scheduler_threadTrampoline
            \\.type ashet_scheduler_threadTrampoline, %function
            \\ashet_scheduler_threadTrampoline:
            //
            //  we just restored the thread state from scheduler.createThread,
            //  so a0 already contains the argument to our thread entry point.
            //
            //  after we successfully restored the argument, just call the actual
            //  thread entry point currently stored in the IP register.
            \\  blx ip
            //
            //  then kill the thread by jumping into the exit function.
            //  leaving a0 unchanged. This means that the return value of the
            //  thread function will be retained into the exit() call.
            //  There's no need to use call/jalr here, as the exit() call won't
            //  ever return here in the first place.
            \\  b ashet_scheduler_threadExit
            \\
            \\.thumb_func
            \\.global ashet_scheduler_switchTasks
            \\.type ashet_scheduler_switchTasks, %function
            \\ashet_scheduler_switchTasks:
            //
            //  save all registers that to the stack
            \\  push {r0-r10,fp,ip}
            //
            //  load the current thread pointer into a0
            \\  ldr a1, .save_thread
            \\  ldr a1, [a1]
            //
            //  then create a backup of the current state:
            \\  str sp, [a1, #THREAD_SP_OFFSET]
            \\  str lr, [a1, #THREAD_IP_OFFSET]
            //
            // then load the new thread pointer
            \\  ldr a1, .restore_thread
            \\  ldr a1, [a1]
            //
            //  and restore the previously saved state:
            \\  ldr sp, [a1, #THREAD_SP_OFFSET]
            \\  ldr lr, [a1, #THREAD_IP_OFFSET]
            \\
            //  then restore all registers from the stack:
            \\  pop {r0-r10,fp,ip}
            //
            //  and jump into the new thread function
            \\  bx lr
            \\.save_thread:
            \\  .word ashet_scheduler_save_thread
            \\.restore_thread:
            \\  .word ashet_scheduler_restore_thread
        ),

        else => @compileError(std.fmt.comptimePrint("{s} is not a supported platform", .{@tagName(target)})),
    };

    asm (preamble ++ main_code);
}

fn x86StdcallSymbol(comptime name: []const u8, comptime stack_bytes: usize) []const u8 {
    return if (builtin.os.tag == .windows)
        std.fmt.comptimePrint("\"_{s}@{d}\"", .{ name, stack_bytes })
    else
        name;
}
