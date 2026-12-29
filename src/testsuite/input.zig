//! Input values shared by the test runner and its guest backends.

const abi = @import("ashet-abi");

/// Mouse buttons supported by all guest backends.
pub const Button = enum { left, middle, right };

/// Signed horizontal and vertical motion or wheel increments.
pub const Delta = struct {
    x: i32,
    y: i32,
};

/// An input argument is either literal text or a physical key to tap.
pub const Type_Input = union(enum) {
    text: []const u8,
    key: abi.KeyUsageCode,
};
