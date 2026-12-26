const std = @import("std");
const ashet = @import("root");

// From "2.7.2 Legacy Interfaces: A Note on Virtqueue Layout":
//  Each virtqueue occupies two or more physically-contiguous pages
//  (usually defined as 4096 bytes, but depending on the transport;
//  henceforth referred to as Queue Align) and consists of three parts:
pub const page_size = 4096;

pub const queue = @import("queue.zig");
pub const gpu = @import("gpu.zig");
pub const input = @import("input.zig");
pub const network = @import("network.zig");
pub const block = @import("block.zig");
pub const console = @import("console.zig");

pub const ControlRegs = extern struct {
    pub const expected_magic: u32 = @bitCast(@as([4]u8, "virt".*));

    magic: u32, // "virt"
    version: u32,
    device_id: DeviceId,
    vendor_id: u32,
    device_features: u32,
    device_features_sel: u32,
    reserved0: [8]u8,
    driver_features: u32,
    driver_features_sel: u32,
    legacy_guest_page_size: u32,
    reserved1: [4]u8,
    queue_sel: u32,
    queue_num_max: u32,
    queue_num: u32,
    legacy_queue_align: u32,
    legacy_queue_pfn: u32,
    queue_ready: u32,
    reserved2: [8]u8,
    queue_notify: u32,
    reserved3: [12]u8,
    interrupt_status: u32,
    interrupt_ack: u32,
    reserved4: [8]u8,
    status: u32, // DeviceStatus
    reserved5: [12]u8,
    queue_desc_lo: u32,
    queue_desc_hi: u32,
    reserved6: [8]u8,
    queue_avail_lo: u32,
    queue_avail_hi: u32,
    reserved7: [8]u8,
    queue_used_lo: u32,
    queue_used_hi: u32,
    reserved8: [8]u8,

    reserved9: [0x40]u8,

    reserved10: [12]u8,
    config_generation: u32,

    device: DeviceInfo,

    pub const DeviceInfo = extern union {
        gpu: gpu.Config,
        input: input.Config,
        network: network.Config,
        block: block.Config,
        console: console.Config,
    };

    pub fn isLegacy(regs: *volatile ControlRegs) bool {
        if (regs.version < 2)
            return true;

        var features: FeatureSet = .empty;

        regs.device_features_sel = 0;
        features.set_low_bits(regs.device_features);
        regs.device_features_sel = 1;
        features.set_high_bits(regs.device_features);

        return !features.contains(.version_1);
    }

    pub fn negotiateFeatures(regs: *volatile ControlRegs, requested_features: FeatureSet) !FeatureSet {
        // this sequence must be done exactly like this:
        regs.status = DeviceStatus.reset;
        regs.status |= DeviceStatus.acknowledge;
        regs.status |= DeviceStatus.driver;

        var offered_features: FeatureSet = .empty;

        regs.device_features_sel = 0;
        offered_features.set_low_bits(regs.device_features);
        regs.device_features_sel = 1;
        offered_features.set_high_bits(regs.device_features);

        const selected_features = offered_features.intersect_with(requested_features);

        const legacy = regs.isLegacy();

        regs.driver_features_sel = 0;
        regs.driver_features = selected_features.get_low_bits();

        if (!legacy) {
            regs.driver_features_sel = 1;
            regs.driver_features = selected_features.get_high_bits();
        }

        if (legacy) {
            regs.legacy_guest_page_size = page_size;
        } else {
            regs.status |= DeviceStatus.features_ok;

            if ((regs.status & DeviceStatus.features_ok) == 0) {
                return error.DeviceDoesNotAcceptFeatures;
            }
        }

        return selected_features;
    }
};

pub const DeviceStatus = struct {
    pub const reset: u32 = 0;
    pub const acknowledge: u32 = 1;
    pub const driver: u32 = 2;
    pub const driver_ok: u32 = 4;
    pub const features_ok: u32 = 8;
    pub const device_needs_reset: u32 = 64;
    pub const failed: u32 = 128;
};

pub const DeviceId = enum(u32) {
    reserved = 0,
    network = 1,
    block = 2,
    console = 3,
    entropy_source = 4,
    memory_balloon_legacy = 5,
    iomemory = 6,
    rpmsg = 7,
    scsi_host = 8,
    @"9_p" = 9,
    @"80211" = 10,
    rproc_serial = 11,
    caif = 12,
    memory_balloon = 13,
    gpu = 16,
    timer = 17,
    input = 18,
    _,
};

pub const FeatureSet = enum(u64) {
    empty = 0,

    default = FeatureFlag.version_1.mask() | FeatureFlag.any_layout.mask(),

    _,

    pub fn add(set: FeatureSet, flag: FeatureFlag) FeatureSet {
        return @fromBackingInt(@intCast(
            @backingInt(set) | flag.mask(),
        ));
    }

    pub fn remove(set: FeatureSet, flag: FeatureFlag) FeatureSet {
        return @fromBackingInt(@intCast(
            @backingInt(set) & ~flag.mask(),
        ));
    }

    pub fn intersect_with(lhs: FeatureSet, rhs: FeatureSet) FeatureSet {
        return @fromBackingInt(@intCast(
            @backingInt(lhs) & @backingInt(rhs),
        ));
    }

    pub fn union_with(lhs: FeatureSet, rhs: FeatureSet) FeatureSet {
        return @fromBackingInt(@intCast(
            @backingInt(lhs) | @backingInt(rhs),
        ));
    }

    /// Returns `true` if `set` contains `flag`.
    pub fn contains(set: FeatureSet, flag: FeatureFlag) bool {
        return (@backingInt(set) & flag.mask()) != 0;
    }

    /// Replaces the lower 32 bit of the feature set with `low`.
    pub fn set_low_bits(set: *FeatureSet, low: u32) void {
        var value = @backingInt(set.*);
        value &= 0xFFFFFFFF_00000000;
        value |= low;
        set.* = @fromBackingInt(value);
    }

    /// Replaces the upper 32 bit of the feature set with `high`.
    pub fn set_high_bits(set: *FeatureSet, high: u32) void {
        var value = @backingInt(set.*);
        value &= 0x00000000_FFFFFFFF;
        value |= @as(u64, high) << 32;
        set.* = @fromBackingInt(value);
    }

    pub fn get_low_bits(set: FeatureSet) u32 {
        return @truncate(@backingInt(set) >> 0);
    }

    pub fn get_high_bits(set: FeatureSet) u32 {
        return @truncate(@backingInt(set) >> 32);
    }

    pub fn format(fs: FeatureSet, writer: *std.Io.Writer) !void {
        if (fs == .empty) {
            try writer.writeAll("virtio.FeatureSet.empty");
            return;
        }

        try writer.writeAll("virtio.FeatureSet(");

        var any = false;
        for (0..64) |i| {
            const flag: FeatureFlag = @fromBackingInt(@intCast(i));
            if (!fs.contains(flag))
                continue;

            if (any) {
                try writer.writeAll(" | ");
            }
            any = true;

            if (std.enums.tagName(FeatureFlag, flag)) |tag| {
                try writer.writeAll(tag);
            } else {
                try writer.print("(1<<{})", .{i});
            }
        }

        try writer.writeAll(")");
    }
};

pub const FeatureFlag = enum(u6) {
    /// Legacy Feature:
    /// If this feature has been negotiated by driver, the device MUST issue
    /// a used buffer notification if the device runs out of available descriptors on a virtqueue, even though
    /// notifications are suppressed using the VIRTQ_AVAIL_F_NO_INTERRUPT flag or the used_event field.
    /// Note: An example of a driver using this feature is the legacy networking driver: it doesn’t need to know
    /// every time a packet is transmitted, but it does need to free the transmitted packets a finite time
    /// after they are transmitted. It can avoid using a timer if the device notifies it when all the packets
    /// are transmitted.
    /// Transitional devices MUST offer, and if offered by the device transitional drivers MUST accept the following:
    notify_on_empty = 24,

    /// This feature indicates that the device accepts arbitrary descriptor layouts,
    /// as described in Section 2.7.4.3 Legacy Interface: Message Framing.
    any_layout = 27,

    /// Negotiating this feature indicates that the driver can use descriptors with
    /// the VIRTQ_DESC_F_INDIRECT flag set, as described in 2.7.5.3 Indirect Descriptors and 2.8.7 Indirect
    /// Flag: Scatter-Gather Support.
    ring_indirect_layout = 28,

    /// This feature enables the used_event and the avail_event fields as described
    /// in 2.7.7, 2.7.8 and 2.8.10.
    ring_event_idx = 29,

    /// Bit 30 is used by qemu’s implementation to check for experimental early versions of virtio
    /// which did not perform correct feature negotiation, and SHOULD NOT be negotiated.
    unused = 30,

    /// This indicates compliance with this specification, giving a simple way to detect
    /// legacy devices or drivers.
    version_1 = 32,

    /// This feature indicates that the device can be used on a platform
    /// where device access to data in memory is limited and/or translated. E.g. this is the case if the device
    /// can be located behind an IOMMU that translates bus addresses from the device into physical addresses
    /// in memory, if the device can be limited to only access certain memory addresses or if special commands
    /// such as a cache flush can be needed to synchronise data in memory with the device. Whether accesses
    /// are actually limited or translated is described by platform-specific means. If this feature bit is set to 0,
    /// then the device has same access to memory addresses supplied to it as the driver has. In particular, the
    /// device will always use physical addresses matching addresses used by the driver (typically meaning
    /// physical addresses used by the CPU) and not translated further, and can access any address supplied
    /// to it by the driver. When clear, this overrides any platform-specific description of whether device access
    /// is limited or translated in any way, e.g. whether an IOMMU may be present.
    access_platform = 33,

    /// This feature indicates support for the packed virtqueue layout as described
    /// in 2.8 Packed Virtqueues.
    ring_packed = 34,

    /// This feature indicates that all buffers are used by the device in the same order
    /// in which they have been made available.
    in_order = 35,

    /// This feature indicates that memory accesses by the driver and the
    /// device are ordered in a way described by the platform.
    /// If this feature bit is negotiated, the ordering in effect for any memory accesses by the driver that need
    /// to be ordered in a specific way with respect to accesses by the device is the one suitable for devices
    /// described by the platform. This implies that the driver needs to use memory barriers suitable for devices
    /// described by the platform; e.g. for the PCI transport in the case of hardware PCI devices.
    /// If this feature bit is not negotiated, then the device and driver are assumed to be implemented in
    /// software, that is they can be assumed to run on identical CPUs in an SMP configuration. Thus a
    /// weaker form of memory barriers is sufficient to yield better performance.
    order_platform = 36,

    /// This feature indicates that the device supports Single Root I/O Virtualization. Cur-
    /// rently only PCI devices support this feature.
    sr_iov = 37,

    /// This feature indicates that the driver passes extra data (besides
    /// identifying the virtqueue) in its device notifications. See 2.9 Driver Notifications.
    notification_data = 38,

    /// This feature indicates that the driver uses the data provided by the
    /// device as a virtqueue identifier in available buffer notifications. As mentioned in section 2.9, when the
    /// driver is required to send an available buffer notification to the device, it sends the virtqueue index to be
    /// notified. The method of delivering notifications is transport specific. With the PCI transport, the device
    /// can optionally provide a per-virtqueue value for the driver to use in driver notifications, instead of the
    /// virtqueue index. Some devices may benefit from this flexibility by providing, for example, an internal
    /// virtqueue identifier, or an internal offset related to the virtqueue index.
    /// This feature indicates the availability of such value. The definition of the data to be provided in driver
    /// notification and the delivery method is transport specific. For more details about driver notifications
    /// over PCI see 4.1.5.2.
    notif_config_data = 39,

    /// This feature indicates that the driver can reset a queue individually. See 2.6.1.
    ring_reset = 40,

    /// This feature indicates that the device exposes one or more administration virtqueues.
    /// At the moment this feature is only supported for devices using 4.1 Virtio Over PCI Bus as the trans-
    /// port and is reserved for future use for devices using other transports (see 2.2.1 and 2.2.2 for handling
    /// features reserved for future use.
    admin_vq = 41,

    _,

    pub fn new(value: u6) FeatureFlag {
        return @fromBackingInt(value);
    }

    pub inline fn mask(flag: FeatureFlag) u64 {
        return @as(u64, 1) << @backingInt(flag);
    }
};
