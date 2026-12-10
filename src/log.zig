//! poomd's log: a line on standard error, which systemd keeps in the journal. Tests print nothing.

const std = @import("std");
const builtin = @import("builtin");

pub fn info(comptime format: []const u8, args: anytype) void {
    comptime std.debug.assert(format.len > 0);
    comptime std.debug.assert(format[format.len - 1] != '\n'); // The newline is added here.
    if (builtin.is_test) return;
    std.debug.print("poomd: " ++ format ++ "\n", args);
}
