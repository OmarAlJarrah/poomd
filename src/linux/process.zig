//! A process by its identity, and what can be done to one: read its state, signal it, start a
//! new one, and collect the children that exited.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const linux = std.os.linux;

const procfs = @import("procfs.zig");

/// A process, told apart from a later one with the same PID by its start time.
pub const Identity = struct {
    pid: linux.pid_t,
    start_ticks: u64,

    pub fn eql(identity: Identity, other: Identity) bool {
        assert(identity.pid > 0);
        if (identity.pid != other.pid) return false;
        return identity.start_ticks == other.start_ticks;
    }
};

pub const State = enum {
    /// Exited, exiting, or its PID now names another process.
    gone,
    /// Stopped by a signal, or held by a tracer.
    stopped,
    running,
};

pub const Signal = enum {
    stop,
    terminate,
    @"resume",
    kill,

    fn number(signal: Signal) linux.SIG {
        return switch (signal) {
            .stop => .STOP,
            .terminate => .TERM,
            .@"resume" => .CONT,
            .kill => .KILL,
        };
    }
};

extern "c" fn posix_spawnp(
    pid: *linux.pid_t,
    file: [*:0]const u8,
    file_actions: ?*const anyopaque,
    attributes: ?*const anyopaque,
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
) c_int;

comptime {
    // pidfd_open came in Linux 5.3; a target that may run an older kernel fails the build here.
    const linux_version_min = std.SemanticVersion{ .major = 5, .minor = 3, .patch = 0 };
    assert(builtin.os.isAtLeast(.linux, linux_version_min).?);
}

/// A process that cannot be read counts as gone: the read fails only when it is, short of the
/// kernel failing a small allocation.
pub fn state_of(identity: Identity) State {
    assert(identity.pid > 0);
    const stat = procfs.stat_read(identity.pid) orelse return .gone;
    if (stat.start_ticks != identity.start_ticks) return .gone;
    return state_from_letter(stat.state);
}

/// The state that field 3 of /proc/PID/stat names.
pub fn state_from_letter(letter: u8) State {
    return switch (letter) {
        'Z', 'X', 'x' => .gone, // A zombie, or dead.
        'T', 't' => .stopped,
        else => .running, // Running, sleeping, waiting for I/O, or idle.
    };
}

/// Current memory size of `identity`, or null when gone (zombie included) or PID was reused.
pub fn size_of(identity: Identity) ?u64 {
    assert(identity.pid > 0);
    const directory_fd = procfs.directory_open(identity.pid) orelse return null;
    defer _ = linux.close(directory_fd);

    const stat = procfs.stat_read_at(directory_fd) orelse return null;
    if (stat.start_ticks != identity.start_ticks) return null;
    if (state_from_letter(stat.state) == .gone) return null;
    const status = procfs.status_read_at(directory_fd) orelse return null;
    return status.size_bytes();
}

/// Sends `signal` only if the PID still names the process: the pidfd holds that PID's process
/// while its start time is read, so the PID cannot be reused between the check and the signal.
pub fn signal_send(identity: Identity, signal: Signal) bool {
    assert(identity.pid > 0);
    assert(identity.pid != linux.getpid());

    const opened = linux.pidfd_open(identity.pid, 0);
    if (linux.errno(opened) != .SUCCESS) return false;
    const pidfd: linux.fd_t = @intCast(opened);
    defer _ = linux.close(pidfd);

    if (state_of(identity) == .gone) return false;
    return linux.errno(linux.pidfd_send_signal(pidfd, signal.number(), null, 0)) == .SUCCESS;
}

/// Starts `argv` with poomd's environment, searching PATH; the caller collects it later with
/// `children_reap`.
pub fn spawn(argv: [*:null]const ?[*:0]const u8) bool {
    assert(argv[0] != null);
    var pid: linux.pid_t = 0;
    const environment: [*:null]const ?[*:0]const u8 = @ptrCast(std.c.environ);
    if (posix_spawnp(&pid, argv[0].?, null, null, argv, environment) != 0) return false;
    assert(pid > 0);
    return true;
}

/// Collects children that exited, at most `children_max` of them.
pub fn children_reap(children_max: u32) void {
    assert(children_max > 0);
    for (0..children_max) |_| {
        var status: i32 = 0;
        const reaped = linux.wait4(-1, &status, linux.W.NOHANG, null);
        if (linux.errno(reaped) != .SUCCESS) return; // ECHILD: no children left to wait for.
        if (reaped == 0) return; // None has exited yet.
    }
}

test "Identity.eql: the start time tells a reused PID apart" {
    const identity = Identity{ .pid = 7, .start_ticks = 100 };
    try std.testing.expect(identity.eql(.{ .pid = 7, .start_ticks = 100 }));
    try std.testing.expect(!identity.eql(.{ .pid = 7, .start_ticks = 101 }));
    try std.testing.expect(!identity.eql(.{ .pid = 8, .start_ticks = 100 }));
}

test "state_of: this test's own process runs, and a made-up start time is gone" {
    const pid = linux.getpid();
    const stat = procfs.stat_read(pid).?;
    const identity = Identity{ .pid = pid, .start_ticks = stat.start_ticks };
    try std.testing.expectEqual(.running, state_of(identity));
    const reused = Identity{ .pid = pid, .start_ticks = stat.start_ticks + 1 };
    try std.testing.expectEqual(.gone, state_of(reused));
    try std.testing.expect(size_of(identity) != null);
    try std.testing.expectEqual(null, size_of(reused));
}
