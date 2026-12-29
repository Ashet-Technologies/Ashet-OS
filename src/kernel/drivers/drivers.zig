const std = @import("std");
const astd = @import("ashet-std");
const ashet = @import("../main.zig");
const logger = std.log.scoped(.drivers);
const builtin = @import("builtin");

pub const block = struct {
    // pub const ata = @import("block-device/ata.zig");
    pub const CFI_NOR_Flash = @import("block/CFI_NOR_Flash.zig");
    pub const AT_Attachment = @import("block/AT_Attachment.zig");
    pub const RAM_Disk = @import("block/ram-disk.zig").RAM_Disk;
    pub const Host_Disk_Image = @import("block/Host_Disk_Image.zig");
    pub const Virtio_Block_Device = @import("block/Virtio_Block_Device.zig");
    pub const Memory_Mapped_Flash = @import("block/Memory_Mapped_Flash.zig");
    pub const Ashet_Block_Dev = @import("block/Ashet_Block_Dev.zig");
};

pub const serial = struct {
    pub const ns16c550 = @import("serial/NS16C550.zig");
    pub const PL011 = @import("serial/PL011.zig");
    pub const RP2xxx = @import("serial/RP2xxx.zig");
    pub const Host_TCP_Serial = @import("serial/Host_TCP_Serial.zig");
    pub const Dummy_Serial = @import("serial/Dummy_Serial.zig");
    pub const Virtio_Console_Device = @import("serial/Virtio_Console_Device.zig");
};

pub const timer = struct {
    pub const Programmable_Interval_Timer = @import("timer/Programmable_Interval_Timer.zig");
};

pub const filesystem = struct {
    pub const AshetFS = @import("filesystem/AshetFS.zig");
    pub const VFAT = @import("filesystem/VFAT.zig");
};

pub const rtc = struct {
    pub const Dummy_RTC = @import("rtc/Dummy_RTC.zig");
    pub const CMOS = @import("rtc/CMOS.zig");
    pub const Goldfish = @import("rtc/Goldfish.zig");
    pub const PL031 = @import("rtc/PL031.zig");
    pub const HostedSystemClock = @import("rtc/HostedSystemClock.zig");
    pub const Ashet_RTC = @import("rtc/Ashet_RTC.zig");
};

pub const video = struct {
    /// Memory mapped virtio GPU
    pub const Virtio_GPU_Device = @import("video/Virtio_GPU_Device.zig");
    pub const VESA_BIOS_Extension = @import("video/VESA_BIOS_Extension.zig");
    pub const VGA = @import("video/VGA.zig");
    pub const Virtual_Video_Output = @import("video/Virtual_Video_Output.zig");
    pub const Externally_Managed_Output = @import("video/Externally_Managed_Output.zig");
    pub const Host_SDL_Output = @import("video/Host_SDL_Output.zig");
    pub const Host_SHM_Output = @import("video/Host_SHM_Output.zig");
    pub const Host_TCP_Output = @import("video/Host_TCP_Output.zig");
    pub const ILI9488 = @import("video/ILI9488.zig");
    pub const HSTX_DVI = @import("video/HSTX_DVI.zig");
    pub const HSTX_DVI_2 = @import("video/HSTX_DVI_2.zig");
    pub const Multiboot_Framebuffer = @import("video/Multiboot_Framebuffer.zig");
    pub const Memory_Mapped_Framebuffer = @import("video/Memory_Mapped_Framebuffer.zig");
    pub const Ashet_Framebuffer = @import("video/Ashet_Framebuffer.zig");

    pub const AVAPv1_Framebuffer = @import("video/AVAPv1_Framebuffer.zig");
};

pub const network = struct {
    /// Memory mapped virtio network device
    pub const Virtio_Net_Device = @import("network/Virtio_Net_Device.zig");

    pub const ENC28J60 = @import("network/ENC28J60.zig");
};

pub const input = struct {
    /// Memory mapped virtio input device
    pub const Virtio_Input_Device = @import("input/Virtio_Input_Device.zig");

    /// PC Keyboard (and mouse) Controller
    pub const PC_KBC = @import("input/PC_KBC.zig");

    pub const Host_VNC_Input = @import("input/Host_VNC_Input.zig");
    pub const Host_SDL_Input = @import("input/Host_SDL_Input.zig");
    pub const Host_EvDev_Input = @import("input/Host_EvDev_Input.zig");
    pub const Host_TCP_Input = @import("input/Host_TCP_Input.zig");

    pub const Generic_PS2_Device = @import("input/Generic_PS2_Device.zig");
    pub const PropIO_PS2_Device = @import("input/PropIO_PS2_Device.zig");

    pub const Ashet_Input = @import("input/Ashet_Input.zig");
};

pub const i2c_device = struct {
    pub const RP2xxx_I2C_Device = @import("i2c_device/RP2xxx_I2C_Device.zig");
};

const DriverInstallation = struct {
    head: ?*Driver = null,
    count: usize = 0,
};

var driver_lists: std.EnumArray(DriverClass, DriverInstallation) = .initFill(.{});

export var driver_lists_ptr = &driver_lists;

/// Adds a driver to the system.
pub fn install(driver: *Driver) void {
    std.debug.assert(driver.next == null);

    std.debug.assert(!ashet.memory.isPointerToKernelStack(driver));

    const installation = driver_lists.getPtr(driver.class);

    driver.next = installation.head;
    installation.head = driver;
    installation.count += 1;

    logger.info("installed {s} driver '{s}'", .{ @tagName(driver.class), driver.name });

    if (builtin.mode == .debug) {
        var cnt: usize = 0;
        var head = installation.head;
        while (head) |item| {
            head = item.next;
            cnt += 1;
        }
        if (cnt != installation.count) {
            std.log.err("Driver installation corrupted: Install count is {}, list length is {}", .{
                installation.count,
                cnt,
            });
            @panic("Driver installation corrupted");
        }
    }
}

/// Returns the
pub fn first(comptime class: DriverClass) ?*ResolvedDriverInterface(class) {
    const head = driver_lists.get(class).head orelse return null;
    std.debug.assert(head.class == class);
    return &@field(head.class, @tagName(class));
}

/// Returns the total count of installed drivers for a certain driver class.
pub fn get_available_count(class: DriverClass) usize {
    return driver_lists.get(class).count;
}

/// Returns an iterator that will return all devices currently registered for that `class`.
pub fn enumerate(comptime class: DriverClass) DriverIterator(class) {
    return DriverIterator(class).init();
}

/// An iterator type that will return all devices currently registered for that `class`.
pub fn DriverIterator(comptime class: DriverClass) type {
    return struct {
        const Iterator = @This();

        next_item: ?*Driver,

        pub fn init() Iterator {
            return Iterator{ .next_item = driver_lists.get(class).head };
        }

        pub fn next(iter: *Iterator) ?*ResolvedDriverInterface(class) {
            const item = iter.next_item orelse return null;
            iter.next_item = item.next;
            item.validate(class);
            return &@field(item.class, @tagName(class));
        }
    };
}

fn ResolvedDriverInterface(comptime class: DriverClass) type {
    return @FieldType(DriverInterface, @tagName(class));
}

pub fn getDriverName(comptime class: DriverClass, intf: *ResolvedDriverInterface(class)) []const u8 {
    // if (@offsetOf(DriverInterface, @tagName(class)) != 0) @compileError("oh no!");

    // if (@import("builtin").mode == .debug) {
    //     const dummyValue = @unionInit(DriverInterface, @tagName(class), undefined);
    //     const field_ptr = &@field(&dummyValue, @tagName(class));
    //     const field_as_dummy: *const DriverInterface = @ptrCast(field_ptr);

    //     std.debug.assert(&dummyValue == field_as_dummy);
    // }

    const di: *DriverInterface = @as(*DriverInterface, @ptrCast(intf));

    std.debug.assert(@intFromPtr(di) == @intFromPtr(&@field(di, @tagName(class))));

    const dri: *Driver = @fieldParentPtr("class", di);
    dri.validate(class);
    return dri.name;
}

/// Generic driver interface, used to chain drivers together.
/// Drivers provide hardware interfaces.
pub const Driver = struct {
    name: []const u8,
    next: ?*Driver = null,
    class: DriverInterface,

    fn validate(dri: *Driver, comptime class: DriverClass) void {
        if (dri.class != class) {
            logger.err("bad driver {f}", .{ashet.CodeLocation{ .pointer = @intFromPtr(dri) }});
            logger.err("expected class {s}, but found {s}", .{ comptime @tagName(class), @tagName(dri.class) });
            logger.err("driver data: {any}", .{dri.*});
            @panic("driver corrupted");
        }
    }

    /// Returns the parent structure of the driver.
    /// Assumes `<Actual>.<field_name>` is a field to a `Driver` type.
    pub fn resolve(dri: *Driver, comptime Actual: type, comptime field_name: []const u8) *Actual {
        return @alignCast(@fieldParentPtr(field_name, dri));
    }
};

pub const DriverClass = enum {
    block,
    rtc,
    video,
    sound,
    input,
    serial,
    network,
    filesystem,
    i2c_device,
};

pub const DriverInterface = union(DriverClass) {
    block: BlockDevice,
    rtc: RTC,
    video: VideoDevice,
    sound: SoundDevice,
    input: InputDevice,
    serial: Serial_Device,
    network: NetworkInterface,
    filesystem: FileSystemDriver,
    i2c_device: I2C_Device,
};

pub fn resolveDriver(comptime class: DriverClass, ptr: *ResolvedDriverInterface(class)) *Driver {
    const container = @as(*DriverInterface, @ptrCast(ptr));
    std.debug.assert(@intFromPtr(container) == @intFromPtr(&@field(container, @tagName(class))));

    const driver: *Driver = @fieldParentPtr("class", container);

    driver.validate(class);
    return driver;
}

pub const VideoDevice = ashet.video.VideoDevice;

pub const BlockDevice = ashet.storage.BlockDevice;

pub const RTC = struct {
    nanoTimestampFn: *const fn (driver: *Driver) i128,

    pub fn nanoTimestamp(clk: *RTC) i128 {
        return clk.nanoTimestampFn(resolveDriver(.rtc, clk));
    }
};

pub const SoundDevice = struct {
    //
    dummy: u8,
};

pub const I2C_Device = ashet.io.i2c.Device;
pub const Serial_Device = ashet.io.serial.Device;

pub const InputDevice = struct {
    pollFn: *const fn (*Driver) void,

    pub fn poll(idev: *InputDevice) void {
        idev.pollFn(resolveDriver(.input, idev));
    }
};

pub const FileSystemDriver = struct {
    pub const CreateError = error{
        /// Returned when the filesystem cannot be identified,
        NoFilesystem,

        /// Returned when the driver assumes that the device has the
        /// correct filesystem, but it is corrupt.
        CorruptFileSystem,

        /// The underlying block device failed,
        DeviceError,

        /// An allocation failed
        OutOfMemory,
    };

    createInstanceFn: *const fn (*Driver, std.mem.Allocator, *BlockDevice) CreateError!*Instance,
    destroyInstanceFn: *const fn (*Driver, std.mem.Allocator, *Instance) void,

    pub fn createInstance(dri: *FileSystemDriver, allocator: std.mem.Allocator, block_device: *BlockDevice) CreateError!*Instance {
        return dri.createInstanceFn(resolveDriver(.filesystem, dri), allocator, block_device);
    }

    pub fn destroyInstance(dri: *FileSystemDriver, allocator: std.mem.Allocator, instance: *Instance) void {
        dri.destroyInstanceFn(resolveDriver(.filesystem, dri), allocator, instance);
    }

    pub const FileHandle = enum(u32) { invalid = std.math.maxInt(u32), _ };
    pub const DirectoryHandle = enum(u32) { invalid = std.math.maxInt(u32), _ };

    pub const BaseError = error{SystemResources};

    pub const AccessError = BaseError || error{DiskError};

    pub const ReadError = AccessError || error{InvalidHandle};
    pub const WriteError = AccessError || error{ InvalidHandle, WriteProtected };
    pub const StatFileError = AccessError || error{InvalidHandle};
    pub const ResizeError = AccessError || error{ InvalidHandle, NoSpaceLeft };
    pub const OpenDirAbsError = AccessError || error{ FileNotFound, InvalidPath };
    pub const OpenFileError = AccessError || error{ FileNotFound, InvalidPath, InvalidHandle, WriteProtected, FileAlreadyExists };
    pub const FlushFileError = AccessError || error{InvalidHandle};
    pub const CreateEnumeratorError = AccessError;
    pub const ResetEnumeratorError = AccessError;
    pub const EnumerateError = AccessError;

    pub const Instance = struct {
        driver: *Driver,
        vtable: *const VTable,

        pub fn openDirFromRoot(instance: *Instance, path: []const u8) !DirectoryHandle {
            return instance.vtable.openDirFromRootFn(instance, path);
        }
        pub fn closeDir(instance: *Instance, handle: DirectoryHandle) void {
            return instance.vtable.closeDirFn(instance, handle);
        }
        pub fn createEnumerator(instance: *Instance, handle: DirectoryHandle) CreateEnumeratorError!*Enumerator {
            return instance.vtable.createEnumeratorFn(instance, handle);
        }
        pub fn destroyEnumerator(instance: *Instance, enumerator: *Enumerator) void {
            return instance.vtable.destroyEnumeratorFn(instance, enumerator);
        }
        pub fn delete(instance: *Instance) !void {
            return instance.vtable.deleteFn(instance);
        }
        pub fn mkdir(instance: *Instance) !void {
            return instance.vtable.mkdirFn(instance);
        }
        pub fn statEntry(instance: *Instance) !void {
            return instance.vtable.statEntryFn(instance);
        }
        pub fn nearMove(instance: *Instance) !void {
            return instance.vtable.nearMoveFn(instance);
        }
        pub fn farMove(instance: *Instance) !void {
            return instance.vtable.farMoveFn(instance);
        }
        pub fn copy(instance: *Instance) !void {
            return instance.vtable.copyFn(instance);
        }
        pub fn openFile(instance: *Instance, dir: DirectoryHandle, path: []const u8, access: ashet.abi.FileAccess, mode: ashet.abi.FileMode) !FileHandle {
            return instance.vtable.openFileFn(instance, dir, path, access, mode);
        }
        pub fn closeFile(instance: *Instance, handle: FileHandle) void {
            return instance.vtable.closeFileFn(instance, handle);
        }
        pub fn flushFile(instance: *Instance, handle: FileHandle) !void {
            return instance.vtable.flushFileFn(instance, handle);
        }
        pub fn read(instance: *Instance, handle: FileHandle, offset: u64, buffer: []u8) !usize {
            return instance.vtable.readFn(instance, handle, offset, buffer);
        }
        pub fn write(instance: *Instance, handle: FileHandle, offset: u64, buffer: []const u8) !usize {
            return instance.vtable.writeFn(instance, handle, offset, buffer);
        }
        pub fn statFile(instance: *Instance, handle: FileHandle) !ashet.abi.FileInfo {
            return instance.vtable.statFileFn(instance, handle);
        }
        pub fn resize(instance: *Instance, handle: FileHandle, length: u64) !void {
            return instance.vtable.resizeFn(instance, handle, length);
        }

        pub const VTable = struct {
            openDirFromRootFn: *const fn (*Instance, []const u8) OpenDirAbsError!DirectoryHandle,
            closeDirFn: *const fn (*Instance, DirectoryHandle) void,
            createEnumeratorFn: *const fn (*Instance, DirectoryHandle) CreateEnumeratorError!*Enumerator,
            destroyEnumeratorFn: *const fn (*Instance, *Enumerator) void,
            deleteFn: *const fn (*Instance) void,
            mkdirFn: *const fn (*Instance) void,
            statEntryFn: *const fn (*Instance) void,
            nearMoveFn: *const fn (*Instance) void,
            farMoveFn: *const fn (*Instance) void,
            copyFn: *const fn (*Instance) void,
            openFileFn: *const fn (*Instance, DirectoryHandle, []const u8, ashet.abi.FileAccess, ashet.abi.FileMode) OpenFileError!FileHandle,
            closeFileFn: *const fn (*Instance, FileHandle) void,
            flushFileFn: *const fn (*Instance, FileHandle) FlushFileError!void,
            readFn: *const fn (*Instance, FileHandle, offset: u64, buffer: []u8) ReadError!usize,
            writeFn: *const fn (*Instance, FileHandle, offset: u64, buffer: []const u8) WriteError!usize,
            statFileFn: *const fn (*Instance, FileHandle) StatFileError!ashet.abi.FileInfo,
            resizeFn: *const fn (*Instance, FileHandle, u64) ResizeError!void,
        };
    };

    pub const Enumerator = struct {
        instance: *Instance,
        vtable: *const VTable,

        pub fn reset(inst: *Enumerator) ResetEnumeratorError!void {
            return inst.vtable.resetFn(inst);
        }
        pub fn next(inst: *Enumerator) EnumerateError!?ashet.abi.FileInfo {
            return inst.vtable.nextFn(inst);
        }

        pub const VTable = struct {
            resetFn: *const fn (*Enumerator) ResetEnumeratorError!void,
            nextFn: *const fn (*Enumerator) EnumerateError!?ashet.abi.FileInfo,
        };
    };
};

pub const NetworkInterface = ashet.network.NetworkInterface;

const virtio = @import("virtio");

pub const VirtIoConfiguration = struct {
    base: usize,
    max_count: usize,
    desc_size: usize,
};

/// Scans a memory area for virtio devices and installs all found device drivers.
pub fn scanVirtioDevices(allocator: std.mem.Allocator, comptime cfg: VirtIoConfiguration) !void {
    const virtio_base: [*]align(0x200) volatile virtio.ControlRegs = @ptrFromInt(cfg.base);

    if (virtio_base[0].magic != virtio.ControlRegs.expected_magic) {
        @panic("not virt platform!");
    }

    logger.info("sizeof control regs: {}", .{@sizeOf(virtio.ControlRegs)});

    var reg_addr: usize = cfg.base;
    var index: usize = 0;
    for (0..cfg.max_count) |_| {
        const regs: *align(0x200) volatile virtio.ControlRegs = @ptrFromInt(reg_addr);
        if (regs.magic != virtio.ControlRegs.expected_magic)
            break;
        reg_addr += cfg.desc_size;

        if (regs.version != 1 and regs.version != 2) {
            continue;
        }

        switch (regs.device_id) {
            .reserved => continue,
            .gpu => installVirtioDriver(video.Virtio_GPU_Device, allocator, index, regs) catch |err| {
                logger.err("failed to initialize gpu @ 0x{X:0>8}: {s}", .{ @intFromPtr(regs), @errorName(err) });
            },
            .input => installVirtioDriver(input.Virtio_Input_Device, allocator, index, regs) catch |err| {
                logger.err("failed to initialize input @ 0x{X:0>8}: {s}", .{ @intFromPtr(regs), @errorName(err) });
            },
            .network => installVirtioDriver(network.Virtio_Net_Device, allocator, index, regs) catch |err| {
                logger.err("failed to initialize network @ 0x{X:0>8}: {s}", .{ @intFromPtr(regs), @errorName(err) });
            },
            .block => installVirtioDriver(block.Virtio_Block_Device, allocator, index, regs) catch |err| {
                logger.err("failed to initialize block @ 0x{X:0>8}: {s}", .{ @intFromPtr(regs), @errorName(err) });
            },
            .console => _ = serial.Virtio_Console_Device.init(allocator, index, regs) catch |err| {
                logger.err("failed to initialize console @ 0x{X:0>8}: {s}", .{ @intFromPtr(regs), @errorName(err) });
            },
            else => logger.warn("Found unsupported virtio device: {s}", .{@tagName(regs.device_id)}),
        }
        index += 1;
    }
}

fn installVirtioDriver(comptime T: type, allocator: std.mem.Allocator, index: usize, regs: *volatile virtio.ControlRegs) !void {
    const device: *T = try T.init(allocator, index, regs);
    install(&device.driver);
}

pub fn installBuiltinDrivers() void {
    install(&filesystem.AshetFS.driver);
    install(&filesystem.VFAT.driver);
}

/// Types and functions related to the PropIO backplane
/// system.
pub const propio = struct {
    pub const TxFifo = enum(u2) {
        tx_fifo0 = 0,
        tx_fifo1 = 1,
        tx_fifo2 = 2,
        tx_fifo3 = 3,
    };

    pub const RxFifo = enum(u2) {
        rx_fifo0 = 0,
        rx_fifo1 = 1,
        rx_fifo2 = 2,
        rx_fifo3 = 3,
    };

    /// Interface for devices that run via PropIO.
    pub const Device = struct {
        notify_fn: *const fn (*Device, RxFifo, []const u8) void,

        /// Notifies the driver about new data inbound on a RX FIFO.
        pub fn notify_fifo_data(dev: *Device, fifo: RxFifo, data: []const u8) void {
            return dev.notify_fn(dev, fifo, data);
        }
    };

    pub const Module = struct {
        send_fn: *const fn (*Module, TxFifo, []const u8) void,

        pub fn send(module: *Module, fifo: TxFifo, data: []const u8) void {
            return module.send_fn(module, fifo, data);
        }
    };
};

const TickList = astd.DoublyLinkedList(void, .{
    .tag = struct {},
});

pub const Tick = struct {
    pub const Callback = fn (tick: *Tick) void;

    callback: *const Callback,
    node: TickList.Node = .{ .data = {} },

    pub fn init(callback: *const Callback) Tick {
        return .{ .callback = callback };
    }

    pub fn invoke(t: *Tick) void {
        t.callback(t);
    }
};

var registered_ticks: TickList = .empty;

/// Globally ticks all registered drivers.
pub fn tick() void {
    var iter = registered_ticks.first;
    while (iter) |node| : (iter = node.next) {
        const item: *Tick = @fieldParentPtr("node", node);
        item.invoke();
    }
}

/// Registers a global ticker item which is regularly invoked
pub fn register_tick(item: *Tick) void {
    registered_ticks.append(&item.node);
}
