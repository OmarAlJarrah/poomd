//! poomd pauses the process that is filling memory, then asks what to do with it.
//!
//! When RAM available falls below `available_percent_low`, or will by the next check at the rate
//! it falls, and keeps falling, poomd pauses (SIGSTOP) the process that grew the most within the
//! window, the last 10 s at most, and with it every other that grew at least half as much; then
//! the next ones while memory still falls: a greedy choice, at most `pauses_per_episode_max`
//! times an episode. A paused process keeps its memory but takes no more, which leaves time to
//! answer the notification: Kill it, Resume, or Open System Monitor.
//!
//! The desktop comes first. poomd acts while RAM is still free, before the desktop is swapped
//! out, and never pauses the desktop itself: only processes in the user manager's app.slice and
//! background.slice qualify (kwin and plasmashell live in session.slice), minus terminals and
//! multiplexers, whose loss takes every session inside them along.
//!
//! poomd locks its memory, so it is not swapped out exactly when it is needed, and refuses to
//! run when the lock fails.
//!
//! The cost, roughly: a check reads /proc/meminfo every 500 ms. Only when RAM available is
//! within twice the threshold, now or by the next check, does it scan /proc: the cgroup file of
//! every process on the system, kernel threads included, then a pinned /proc/PID directory
//! descriptor and the cgroup, status and stat files of those in app.slice and background.slice,
//! two reads a file. Each of the two scan tables takes 192 KiB: 4096 processes of 40 bytes, and
//! beside each its size when the window started.
//!
//! Measured at 82ef8fc, under CachyOS and Plasma with Linux 7.3, on a 24-thread Core Ultra 9
//! 275HX with 31 GiB of RAM: /proc/meminfo is 1.6 KiB, and a check takes 39 to 48 us of CPU with
//! the wait around it. A scan reads the cgroup files of some 560 processes, and the status and
//! stat files of those in the two slices, 104 of which qualify, in 1.2 ms of CPU. One thread
//! faults memory in at 4.4 GB/s in small pages, and at 14 GB/s in huge pages once memory is
//! compacted.
//!
//! On those 31 GiB the threshold is 4.6 GiB. Looking one interval ahead, poomd scans from the
//! first check that finds memory near low by the next, and pauses at the first that finds it
//! low by the next: a runaway is paused before RAM available falls under the threshold at any
//! rate under about 10 GB/s, the threshold an interval, and before RAM runs out at any rate
//! under about 20 GB/s.
//!
//! Falls and growth add up over the window, so that a slow leak counts: one that loses 64 MiB
//! within 10 s, 6.4 MiB/s, is caught; a slower one is as much noise as leak.
//!
//! This file only wires the parts together; daemon.zig decides, desktop.zig acts.

const std = @import("std");
const assert = std.debug.assert;
const linux = std.os.linux;

const build_options = @import("build_options");
const clock = @import("linux/clock.zig");
const Config = @import("config.zig").Config;
const ConfigInvalid = @import("config.zig").Invalid;
const config_parse = @import("config.zig").parse;
const names_protected_user_max = @import("config.zig").names_protected_user_max;
const ParseOptions = @import("config.zig").ParseOptions;
const DaemonType = @import("daemon.zig").DaemonType;
const Desktop = @import("desktop.zig").Desktop;
const log = @import("log.zig");
const notifications = @import("dbus/notifications.zig");
const process = @import("linux/process.zig");
const process_scan = @import("linux/process_scan.zig");
const procfs = @import("linux/procfs.zig");
const state_file = @import("state_file.zig");

/// No segfault handler, and so none of the 256 KiB signal stack it runs on: poomd locks all of
/// its memory under an 8 MiB limit. A panic still prints its trace; a segfault shows in the
/// journal as the signal that ended poomd.
pub const std_options: std.Options = .{
    .enable_segfault_handler = false,
    .signal_stack_size = null,
};

pub fn main() noreturn {
    const config = config_read();
    state_paths_init();
    desktop_open(config.cgroup_required, config.names_protected_user_slice());
    memory_lock();
    daemon.init(&desktop, &config);
    state_restore();

    if (build_options.test_switches) {
        log.info("a build for tests: POOMD_ONLY_CGROUP and POOMD_TEST_ANSWER are read", .{});
    }
    if (config.names_protected_user_count > 0) {
        names_protected_log(config.names_protected_user_slice());
    }
    log.info("watching: pauses the biggest growers below {d}% of RAM available while it falls", .{
        config.available_percent_low,
    });
    // The watch loop has no end: main returns noreturn, which the compiler holds it to.
    while (true) {
        const tick_ms = clock.monotonic_ms();
        daemon.tick(desktop.events.slice(), tick_ms);
        desktop.events.clear();
        assert(daemon.pauses.count <= daemon.pauses.buffer.len);
        if (daemon.state_dirty) state_save();
        process.children_reap(children_reaped_max);
        switch (desktop.wait_until(tick_ms + config.interval_ms)) {
            .connected => {},
            .disconnected => {
                desktop.deinit();
                exit(.disconnected, "lost the session bus", .{});
            },
        }
    }
}

const pauses_max = 16;

const Daemon = DaemonType(Desktop, Desktop.effects, .{
    .processes_max = 4096,
    .pauses_max = pauses_max,
    .spared_max = 64,
});

const Exit = enum(u8) {
    disconnected = 1,
    desktop_missing = 2,
    memory_unlocked = 3,
    config_invalid = 4,

    /// Whether a restart cannot mend it, so that systemd must not try: all but a lost bus.
    fn permanent(code: Exit) bool {
        return code != .disconnected;
    }
};

const call_timeout_us = 5 * std.time.us_per_s;
const server_attempts_max = 24;
const server_attempt_interval_ms = 5 * std.time.ms_per_s;
/// The launchers of the system monitor that one tick collects at most.
const children_reaped_max = 64;
const names_protected_separator = ", ";
const names_protected_log_length_max = names_protected_user_max *
    process_scan.name_length_max +
    (names_protected_user_max - 1) * names_protected_separator.len;
const config_invalid_variable_length_max = 32;
const config_invalid_value_length_max = 256;
const config_invalid_reason_length_max = reason_max: {
    var max: usize = 0;
    for (std.enums.values(ConfigInvalid.Reason)) |reason| {
        max = @max(max, reason.text().len);
    }
    break :reason_max max;
};
const config_invalid_length_max = config_invalid_variable_length_max +
    config_invalid_value_length_max +
    config_invalid_reason_length_max +
    process_scan.name_length_max +
    "= is invalid:  (\"\")".len;

/// The unit's line that keeps systemd from restarting poomd after a permanent exit.
const restart_prevent_line = line: {
    var line: []const u8 = "RestartPreventExitStatus=";
    var separator: []const u8 = "";
    for (std.enums.values(Exit)) |code| {
        if (!code.permanent()) continue;
        line = line ++ separator ++ std.fmt.comptimePrint("{d}", .{@backingInt(code)});
        separator = " ";
    }
    break :line line ++ "\n";
};

comptime {
    // The unit must list exactly the permanent exits: a build fails rather than poomd
    // restarting in a loop, or staying down when it could have come back.
    // At the start of a line, so that a commented-out line does not pass.
    @setEvalBranchQuota(100_000);
    if (std.mem.indexOf(u8, @embedFile("poomd.service"), "\n" ++ restart_prevent_line) == null) {
        @compileError("poomd.service must say: " ++ restart_prevent_line);
    }
    assert(Daemon.records_max <= state_file.records_max);
    assert(notifications.pending_max >= 2 * pauses_max);
    // Static buffers stay well below LimitMEMLOCK=8M, leaving room for code, libc and libsystemd:
    // main's, and those of the files that keep their own, which
    // `grep -n '^var ' src/*.zig src/*/*.zig` lists, up to each file's first test.
    const static_bytes = @sizeOf(Desktop) + @sizeOf(Daemon) + @sizeOf(@TypeOf(records)) +
        @sizeOf(@TypeOf(state_path_buffer)) + @sizeOf(@TypeOf(state_path_new_buffer)) +
        @sizeOf(@TypeOf(state_path_unreadable_buffer)) + procfs.buffers_bytes +
        process_scan.buffers_bytes + state_file.buffers_bytes;
    assert(static_bytes <= 1024 * 1024);
    // Startup waits at most five minutes for the notification server, timeouts included.
    const wait_ms_max = (server_attempts_max - 1) * server_attempt_interval_ms +
        server_attempts_max * (call_timeout_us / std.time.us_per_ms);
    assert(wait_ms_max <= 5 * 60 * std.time.ms_per_s);
}

var desktop: Desktop = undefined;
var daemon: Daemon = undefined;
var records: [Daemon.records_max]state_file.Record = undefined;
/// The state file's paths: XDG_RUNTIME_DIR's "/poomd.state"; the same with ".new", which the file
/// is written to first; and with ".unreadable", where a file poomd cannot read is moved. The
/// kernel opens no path longer than PATH_MAX, its terminating zero included, so the longest of
/// them is held to it.
var state_path_buffer: [linux.PATH_MAX - state_suffix_length_max]u8 = undefined;
var state_path_new_buffer: [linux.PATH_MAX]u8 = undefined;
var state_path_unreadable_buffer: [linux.PATH_MAX]u8 = undefined;
var state_path: [:0]const u8 = undefined;
var state_path_new: [:0]const u8 = undefined;
var state_path_unreadable: [:0]const u8 = undefined;
const state_suffix_length_max: u32 = @max(".new".len, ".unreadable".len);

/// Reads the settings, or refuses to run with a wrong one: a guard misconfigured is worse than
/// none, since it looks like protection.
fn config_read() Config {
    const Environment = struct {
        pub fn get(_: @This(), name: [*:0]const u8) ?[]const u8 {
            const value = std.c.getenv(name) orelse return null;
            return std.mem.span(value);
        }
    };
    const options = ParseOptions{ .test_switches = build_options.test_switches };
    return switch (config_parse(Environment{}, options)) {
        .valid => |config| config: {
            assert(config.interval_ms > 0);
            assert(config.pauses_per_episode_max > 0);
            break :config config;
        },
        .invalid => |invalid| config_invalid_exit(invalid),
    };
}

fn config_invalid_exit(invalid: ConfigInvalid) noreturn {
    var buffer: [config_invalid_length_max]u8 = undefined;
    exit(.config_invalid, "{s}", .{config_invalid_format(invalid, &buffer)});
}

/// Formats an invalid setting for the startup log into `buffer`, sanitizing `invalid.value` so no
/// control characters, bidi overrides or invalid UTF-8 reach stderr. For `.name_too_long`, appends
/// the sanitized 15-byte prefix the kernel keeps.
fn config_invalid_format(
    invalid: ConfigInvalid,
    buffer: *[config_invalid_length_max]u8,
) []const u8 {
    assert(invalid.variable.len > 0);
    assert(invalid.variable.len <= config_invalid_variable_length_max);
    var value_buffer: [config_invalid_value_length_max]u8 = undefined;
    const value_length = process_scan.text_sanitize(invalid.value, &value_buffer);
    const value = value_buffer[0..value_length];

    const text = switch (invalid.reason) {
        .name_too_long => text: {
            assert(invalid.value.len > process_scan.name_length_max);
            var prefix_buffer: [process_scan.name_length_max]u8 = undefined;
            const prefix_length = process_scan.name_sanitize(
                invalid.value[0..process_scan.name_length_max],
                &prefix_buffer,
            );
            break :text std.fmt.bufPrint(buffer, "{s}={s} is invalid: {s} (\"{s}\")", .{
                invalid.variable,
                value,
                invalid.reason.text(),
                prefix_buffer[0..prefix_length],
            }) catch unreachable;
        },
        else => std.fmt.bufPrint(buffer, "{s}={s} is invalid: {s}", .{
            invalid.variable,
            value,
            invalid.reason.text(),
        }) catch unreachable,
    };
    assert(text.len > 0);
    assert(std.unicode.utf8ValidateSlice(text));
    return text;
}

fn names_protected_log(names: []const []const u8) void {
    assert(names.len > 0);
    assert(names.len <= names_protected_user_max);
    var buffer: [names_protected_log_length_max]u8 = undefined;
    const text = names_protected_format(names, &buffer);
    log.info("also protecting: {s}", .{text});
}

/// Joins `names` with `names_protected_separator` into `buffer`, which holds the longest list.
fn names_protected_format(
    names: []const []const u8,
    buffer: *[names_protected_log_length_max]u8,
) []const u8 {
    assert(names.len > 0);
    assert(names.len <= names_protected_user_max);
    const separator = names_protected_separator;
    var length: usize = 0;
    for (names, 0..) |name, index| {
        assert(name.len > 0);
        assert(name.len <= process_scan.name_length_max);
        if (index > 0) {
            @memcpy(buffer[length..][0..separator.len], separator);
            length += separator.len;
        }
        @memcpy(buffer[length..][0..name.len], name);
        length += name.len;
    }
    assert(length > 0);
    assert(length <= buffer.len);
    return buffer[0..length];
}

/// Validates XDG_RUNTIME_DIR and formats the state file's paths before connecting to the bus, so
/// a bad path fails at once rather than after waiting for the notification server.
fn state_paths_init() void {
    const runtime_directory_raw = std.mem.span(std.c.getenv("XDG_RUNTIME_DIR") orelse
        exit(.desktop_missing, "XDG_RUNTIME_DIR is not set", .{}));
    if (!std.mem.startsWith(u8, runtime_directory_raw, "/")) {
        exit(.config_invalid, "XDG_RUNTIME_DIR={s} is not an absolute path", .{
            runtime_directory_raw,
        });
    }
    const runtime_directory = std.mem.trimEnd(u8, runtime_directory_raw, "/");
    state_path = std.mem.printSentinel(&state_path_buffer, "{s}/poomd.state", .{
        runtime_directory,
    }, 0) catch exit(.config_invalid, "XDG_RUNTIME_DIR is too long", .{});
    state_path_new = std.mem.printSentinel(&state_path_new_buffer, "{s}.new", .{
        state_path,
    }, 0) catch unreachable;
    const unreadable_buffer = &state_path_unreadable_buffer;
    state_path_unreadable = std.mem.printSentinel(unreadable_buffer, "{s}.unreadable", .{
        state_path,
    }, 0) catch unreachable;
    assert(state_path[0] == '/');
    assert(state_path_new.len == state_path.len + ".new".len);
    assert(state_path_unreadable.len == state_path.len + ".unreadable".len);
}

/// Connects to the notification server, waiting for it while the session starts.
fn desktop_open(
    cgroup_required: []const u8,
    names_protected_user: []const []const u8,
) void {
    const client = notifications.Client.open(call_timeout_us) orelse
        exit(.desktop_missing, "no session bus: poomd asks before it acts", .{});
    desktop.init(client, cgroup_required, names_protected_user);
    // Subscribed before the server is asked its name, which tells the client the name's first
    // owner: every later change then comes as a signal, read after that reply.
    if (!desktop.subscribe()) {
        desktop.deinit();
        exit(.desktop_missing, "could not subscribe to the notification server's signals", .{});
    }
    for (0..server_attempts_max) |attempt| {
        if (desktop.client.server_check()) break;
        log.info("no notification server yet (attempt {d} of {d})", .{
            attempt + 1, server_attempts_max,
        });
        if (attempt + 1 < server_attempts_max) {
            const slept = clock.sleep_ms(server_attempt_interval_ms);
            if (!slept) log.info("could not wait out the interval between attempts", .{});
        }
    } else {
        desktop.deinit();
        exit(.desktop_missing, "no notification server answered: poomd asks before it acts", .{});
    }
    // The signals that came while poomd waited for the server, changes of owner among them,
    // become events now, which the first tick applies before it asks anything. Read after it,
    // a change older than the server's reply would count its questions as sent to a server
    // that left, and have them asked twice.
    switch (desktop.wait_until(clock.monotonic_ms())) {
        .connected => {},
        .disconnected => {
            desktop.deinit();
            exit(.disconnected, "lost the session bus", .{});
        },
    }
}

/// Locks poomd's memory, now and as it grows, or refuses to run: unlocked, poomd could be
/// swapped out exactly when memory runs out, and be too slow to help.
fn memory_lock() void {
    const locked = linux.mlockall(.{ .CURRENT = true, .FUTURE = true, .ONFAULT = false });
    const result = linux.errno(locked);
    if (result == .SUCCESS) return;
    desktop.tell(
        "poomd is not running",
        "It could not lock its memory, so it could be swapped out exactly when memory runs " ++
            "out. See journalctl --user --unit poomd.",
    );
    desktop.deinit();
    exit(.memory_unlocked, "could not lock its memory ({s}); refusing to run", .{
        @tagName(result),
    });
}

fn state_restore() void {
    const paths = state_file.Paths{ .path = state_path, .path_unreadable = state_path_unreadable };
    const count = state_file.load(paths, &records);
    assert(count <= records.len);
    daemon.restore(records[0..count]);
    assert(daemon.pauses.count + daemon.spared.count <= count); // Restored only what was there.
}

fn state_save() void {
    const count = daemon.records_write(&records);
    assert(count <= records.len);
    if (!state_file.save(state_path, state_path_new, records[0..count])) {
        log.info("could not write {s}", .{state_path});
    }
    // A failed write is tried again at the next change, not at every tick.
    daemon.state_dirty = false;
}

fn exit(code: Exit, comptime format: []const u8, args: anytype) noreturn {
    assert(@backingInt(code) != 0); // A refusal never looks like success to systemd.
    log.info(format, args);
    std.process.exit(@backingInt(code));
}

test {
    // Every file, so that Zig compiles the tests of each: tidy.zig checks that none is missing.
    _ = @import("config.zig");
    _ = @import("daemon.zig");
    _ = @import("daemon_test.zig");
    _ = @import("dbus/notifications.zig");
    _ = @import("dbus/sd_bus.zig");
    _ = @import("desktop.zig");
    _ = @import("event.zig");
    _ = @import("integration_grower.zig");
    _ = @import("integration_notifications.zig");
    _ = @import("linux/clock.zig");
    _ = @import("linux/process.zig");
    _ = @import("linux/process_scan.zig");
    _ = @import("linux/procfs.zig");
    _ = @import("log.zig");
    _ = @import("policy.zig");
    _ = @import("question.zig");
    _ = @import("state_file.zig");
    _ = @import("stdx/bounded_array.zig");
}

test names_protected_format {
    // Formats one name, several names, and the longest possible list of 16 names of 15 bytes.
    var buffer: [names_protected_log_length_max]u8 = undefined;
    try std.testing.expectEqualStrings(
        "qemu-system-x86",
        names_protected_format(&.{"qemu-system-x86"}, &buffer),
    );
    try std.testing.expectEqualStrings(
        "qemu-system-x86, Isolated Web Co",
        names_protected_format(&.{ "qemu-system-x86", "Isolated Web Co" }, &buffer),
    );
    const full: [names_protected_user_max][]const u8 = @splat("123456789012345");
    const formatted = names_protected_format(&full, &buffer);
    try std.testing.expectEqual(names_protected_log_length_max, formatted.len);
}

test config_invalid_format {
    // Formats invalid settings with sanitized values, including the 15-byte kernel prefix for
    // `.name_too_long` (even when a multi-byte UTF-8 character crosses byte 15) and stripping
    // control/escape/bidi bytes on every reason.
    var buffer: [config_invalid_length_max]u8 = undefined;
    var check: [config_invalid_length_max]u8 = undefined;

    const firefox = config_invalid_format(.{
        .variable = "POOMD_PROTECT",
        .value = "firefox-developer-edition",
        .reason = .name_too_long,
    }, &buffer);
    try std.testing.expectEqualStrings(
        "POOMD_PROTECT=firefox-developer-edition is invalid: " ++
            "longer than 15 bytes: the kernel keeps the first 15 (\"firefox-develop\")",
        firefox,
    );

    const utf8_split = config_invalid_format(.{
        .variable = "POOMD_PROTECT",
        .value = "\xd1\x8f\xd1\x8f\xd1\x8f\xd1\x8f\xd1\x8f\xd1\x8f\xd1\x8f\xd1\x8f",
        .reason = .name_too_long,
    }, &buffer);
    try std.testing.expect(std.unicode.utf8ValidateSlice(utf8_split));
    try std.testing.expect(std.mem.endsWith(
        u8,
        utf8_split,
        "(\"\xd1\x8f\xd1\x8f\xd1\x8f\xd1\x8f\xd1\x8f\xd1\x8f\xd1\x8f?\")",
    ));

    const dirty_cases = [_]ConfigInvalid{
        .{
            .variable = "POOMD_PROTECT",
            .value = "firefox\x1b[31m-developer-edition",
            .reason = .name_too_long,
        },
        .{
            .variable = "POOMD_PROTECT",
            .value = ",foo\x1b[31m\n",
            .reason = .name_empty,
        },
        .{
            .variable = "POOMD_PROTECT",
            .value = "n1,n2,n3,n4,n5,n6,n7,n8,n9,n10,n11,n12,n13,n14,n15,n16,\x1b[31m\xe2\x80\xae",
            .reason = .names_too_many,
        },
        .{
            .variable = "POOMD_PROTECT",
            .value = "bad\x1bname",
            .reason = .name_unprintable,
        },
        .{
            .variable = "POOMD_LOW_PERCENT",
            .value = "15\x1b[31m\n",
            .reason = .not_a_number,
        },
    };
    for (dirty_cases) |case| {
        const message = config_invalid_format(case, &buffer);
        try std.testing.expect(std.unicode.utf8ValidateSlice(message));
        const sanitized_length = process_scan.text_sanitize(message, &check);
        try std.testing.expectEqualStrings(message, check[0..sanitized_length]);
    }

    // Values longer than the value buffer truncate cleanly without overflowing `buffer`.
    const oversized: [config_invalid_value_length_max + 32]u8 = @splat('x');
    const truncated = config_invalid_format(.{
        .variable = "POOMD_PROTECT",
        .value = &oversized,
        .reason = .name_too_long,
    }, &buffer);
    try std.testing.expect(std.unicode.utf8ValidateSlice(truncated));
    try std.testing.expect(std.mem.endsWith(u8, truncated, "(\"xxxxxxxxxxxxxxx\")"));
}
