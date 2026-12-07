//! Report host I/O failures where the operation and path are known.

const std = @import("std");

pub fn path_error(operation: []const u8, path: []const u8, err: anyerror) error{Reported} {
    std.debug.print("testsuite: could not {s} \"{f}\": {t}\n", .{ operation, std.zig.fmtString(path), err });
    return error.Reported;
}
