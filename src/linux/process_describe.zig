//! Describes a paused process from /proc: its command line (only once stopped), its working
//! directory (shortened with $HOME -> ~), and its application from its cgroup v2 unit. Nothing
//! here allocates, and every description is checked against the process's start time after the
//! reads so a reused PID never describes another process.

const std = @import("std");
const assert = std.debug.assert;
const linux = std.os.linux;

const process = @import("process.zig");
const process_scan = @import("process_scan.zig");
const procfs = @import("procfs.zig");
const question = @import("../question.zig");

pub const command_length_max = 256;
pub const directory_length_max = 128;
pub const application_length_max = 64;

const ellipsis = "…";
const cmdline_read_max = command_length_max + 256;

comptime {
    assert(ellipsis.len == 3);
    assert(command_length_max > ellipsis.len);
    assert(directory_length_max > ellipsis.len);
    assert(application_length_max > 0);
}

/// Output buffers for one described process, kept static by the caller.
pub const Buffers = struct {
    command: [command_length_max]u8,
    directory: [directory_length_max]u8,
    application: [application_length_max]u8,
};

pub const DescribeOptions = struct {
    /// Only when true is /proc/PID/cmdline read, avoiding mmap_lock waits on running processes.
    stopped: bool,
    home: ?[]const u8,
    cgroups_admitted: []const []const u8,
};

var cmdline_raw: [cmdline_read_max]u8 = undefined;
var cmdline_joined: [cmdline_read_max]u8 = undefined;
var cmdline_sanitized: [cmdline_read_max]u8 = undefined;
var cwd_raw: [linux.PATH_MAX]u8 = undefined;
var cwd_shortened: [linux.PATH_MAX]u8 = undefined;
var cwd_sanitized: [linux.PATH_MAX]u8 = undefined;
var unit_unescaped: [linux.PATH_MAX]u8 = undefined;
var unit_sanitized: [linux.PATH_MAX]u8 = undefined;

/// The static scratch buffers this file keeps, for main's locked-memory budget check.
pub const buffers_bytes = @sizeOf(@TypeOf(cmdline_raw)) + @sizeOf(@TypeOf(cmdline_joined)) +
    @sizeOf(@TypeOf(cmdline_sanitized)) + @sizeOf(@TypeOf(cwd_raw)) +
    @sizeOf(@TypeOf(cwd_shortened)) + @sizeOf(@TypeOf(cwd_sanitized)) +
    @sizeOf(@TypeOf(unit_unescaped)) + @sizeOf(@TypeOf(unit_sanitized));

/// Reads the command line (only when `options.stopped`), the working directory and the
/// application of `identity` into `buffers`, then checks the start time; returns empty when the
/// process is gone or its start time changed.
pub fn describe(
    identity: process.Identity,
    options: DescribeOptions,
    buffers: *Buffers,
) question.Description {
    assert(identity.pid > 0);
    assert(options.cgroups_admitted.len > 0);

    const directory_fd = procfs.directory_open(identity.pid) orelse return .empty;
    defer _ = linux.close(directory_fd);

    const command: []const u8 = if (options.stopped) cmd: {
        const prefix = procfs.file_read_prefix_at(directory_fd, "cmdline", &cmdline_raw) orelse
            break :cmd "";
        break :cmd command_format(prefix.bytes, prefix.truncated, &buffers.command);
    } else "";

    const directory: []const u8 = dir: {
        const raw = procfs.readlink_at(directory_fd, "cwd", &cwd_raw) orelse break :dir "";
        break :dir directory_format(raw, options.home, &buffers.directory);
    };

    const application: []const u8 = app: {
        const cgroup = procfs.cgroup_read_at(directory_fd) orelse break :app "";
        const unit = cgroup_unit_extract(cgroup, options.cgroups_admitted) orelse break :app "";
        break :app application_from_unit(unit, &buffers.application);
    };

    // Re-read stat after all description reads so a reused PID never leaks another process's text.
    const stat = procfs.stat_read_at(directory_fd) orelse return .empty;
    if (stat.start_ticks != identity.start_ticks) return .empty;

    return .{
        .command = command,
        .directory = directory,
        .application = application,
    };
}

/// Formats raw `/proc/PID/cmdline` bytes into single-space-separated printable UTF-8, cut at a
/// character boundary with a trailing "…" when longer than `command_length_max` or truncated.
pub fn command_format(
    raw: []const u8,
    truncated: bool,
    buffer: *[command_length_max]u8,
) []const u8 {
    assert(raw.len <= cmdline_read_max);
    const trimmed = std.mem.trimEnd(u8, raw, "\x00");
    if (trimmed.len == 0) return "";
    for (trimmed, cmdline_joined[0..trimmed.len]) |byte, *out| {
        out.* = if (byte == 0) ' ' else byte;
    }
    const sanitized_length = process_scan.text_sanitize(
        cmdline_joined[0..trimmed.len],
        &cmdline_sanitized,
    );
    const sanitized = cmdline_sanitized[0..sanitized_length];
    if (!truncated) {
        if (sanitized.len <= command_length_max) {
            @memcpy(buffer[0..sanitized.len], sanitized);
            return buffer[0..sanitized.len];
        }
    }
    const prefix_max = command_length_max - ellipsis.len;
    const prefix_end = utf8_prefix_end(sanitized, prefix_max);
    @memcpy(buffer[0..prefix_end], sanitized[0..prefix_end]);
    @memcpy(buffer[prefix_end..][0..ellipsis.len], ellipsis);
    const total = prefix_end + ellipsis.len;
    assert(total <= command_length_max);
    assert(std.unicode.utf8ValidateSlice(buffer[0..total]));
    return buffer[0..total];
}

/// Formats a working directory path: shortens a valid leading `$HOME` to `~`, makes it printable,
/// and keeps the end with a leading "…" when longer than `directory_length_max`.
pub fn directory_format(
    raw: []const u8,
    home: ?[]const u8,
    buffer: *[directory_length_max]u8,
) []const u8 {
    assert(raw.len <= linux.PATH_MAX);
    if (raw.len == 0) return "";
    const candidate = home_shorten(raw, home, &cwd_shortened);
    const sanitized_length = process_scan.text_sanitize(candidate, &cwd_sanitized);
    const sanitized = cwd_sanitized[0..sanitized_length];
    if (sanitized.len <= directory_length_max) {
        @memcpy(buffer[0..sanitized.len], sanitized);
        return buffer[0..sanitized.len];
    }
    const suffix_max = directory_length_max - ellipsis.len;
    const suffix_start = utf8_suffix_start(sanitized, suffix_max);
    const suffix = sanitized[suffix_start..];
    @memcpy(buffer[0..ellipsis.len], ellipsis);
    @memcpy(buffer[ellipsis.len..][0..suffix.len], suffix);
    const total = ellipsis.len + suffix.len;
    assert(total <= directory_length_max);
    assert(std.unicode.utf8ValidateSlice(buffer[0..total]));
    return buffer[0..total];
}

/// The application of a cgroup v2 component below an admitted slice: drops unit suffix, strips
/// `app-`, `@instance` and scope `-PID`, unescapes `\xNN`, drops `dbus-:addr-`, sanitizes, and
/// cuts at a UTF-8 character boundary within `application_length_max`.
pub fn application_from_unit(
    unit: []const u8,
    buffer: *[application_length_max]u8,
) []const u8 {
    if (unit.len == 0) return "";
    var is_scope = false;
    var rest = unit;
    if (std.mem.endsWith(u8, rest, ".service")) {
        rest = rest[0 .. rest.len - ".service".len];
    } else if (std.mem.endsWith(u8, rest, ".scope")) {
        rest = rest[0 .. rest.len - ".scope".len];
        is_scope = true;
    } else if (std.mem.endsWith(u8, rest, ".slice")) {
        rest = rest[0 .. rest.len - ".slice".len];
    }
    if (std.mem.startsWith(u8, rest, "app-")) {
        rest = rest["app-".len..];
        if (std.mem.indexOfScalar(u8, rest, '@')) |at| {
            rest = rest[0..at];
        }
        if (is_scope) {
            if (std.mem.lastIndexOfScalar(u8, rest, '-')) |dash| {
                if (dash > 0) rest = rest[0..dash];
            }
        }
    }
    const unescaped = systemd_unescape(rest, &unit_unescaped);
    var cleaned = unescaped;
    if (std.mem.startsWith(u8, cleaned, "dbus-:")) {
        if (std.mem.indexOfScalarPos(u8, cleaned, "dbus-:".len, '-')) |dash| {
            if (dash + 1 < cleaned.len) cleaned = cleaned[dash + 1 ..];
        }
    }
    const sanitized_length = process_scan.text_sanitize(cleaned, &unit_sanitized);
    const sanitized = unit_sanitized[0..sanitized_length];
    const end = utf8_prefix_end(sanitized, application_length_max);
    @memcpy(buffer[0..end], sanitized[0..end]);
    assert(end <= application_length_max);
    assert(std.unicode.utf8ValidateSlice(buffer[0..end]));
    return buffer[0..end];
}

/// First cgroup component below any admitted slice prefix in `/proc/PID/cgroup`, or null.
pub fn cgroup_unit_extract(
    cgroup_file: []const u8,
    cgroups_admitted: []const []const u8,
) ?[]const u8 {
    assert(cgroups_admitted.len > 0);
    const path = process_scan.cgroup_v2_path(cgroup_file) orelse return null;
    for (cgroups_admitted) |prefix| {
        assert(prefix.len > 0);
        if (!std.mem.startsWith(u8, path, prefix)) continue;
        const rest = path[prefix.len..];
        if (rest.len == 0) return null;
        const end = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
        if (end == 0) return null;
        return rest[0..end];
    }
    return null;
}

fn home_shorten(raw: []const u8, home_raw: ?[]const u8, scratch: *[linux.PATH_MAX]u8) []const u8 {
    assert(raw.len > 0);
    const home_input = home_raw orelse return raw;
    if (home_input.len == 0) return raw;
    if (home_input[0] != '/') return raw;
    const home = std.mem.trimEnd(u8, home_input, "/");
    if (home.len == 0) return raw; // HOME was "/" (or all slashes).
    if (!std.mem.startsWith(u8, raw, home)) return raw;
    if (raw.len > home.len) {
        if (raw[home.len] != '/') return raw;
    }

    const tail = raw[home.len..];
    assert(1 + tail.len <= scratch.len);
    scratch[0] = '~';
    @memcpy(scratch[1..][0..tail.len], tail);
    return scratch[0 .. 1 + tail.len];
}

/// Decodes systemd `\xNN` hex escapes into `output`, leaving invalid escapes verbatim.
fn systemd_unescape(text: []const u8, output: []u8) []const u8 {
    assert(output.len > 0);
    var in_index: usize = 0;
    var out_index: usize = 0;
    for (0..text.len) |_| {
        if (in_index >= text.len) break;
        if (out_index == output.len) break;
        if (in_index + 3 < text.len) {
            if (text[in_index] == '\\') {
                if (text[in_index + 1] == 'x') {
                    if (hex_byte(text[in_index + 2 ..][0..2])) |byte| {
                        output[out_index] = byte;
                        out_index += 1;
                        in_index += 4;
                        continue;
                    }
                }
            }
        }
        output[out_index] = text[in_index];
        out_index += 1;
        in_index += 1;
    }
    assert(out_index <= output.len);
    return output[0..out_index];
}

fn hex_byte(digits: *const [2]u8) ?u8 {
    const high = hex_digit(digits[0]) orelse return null;
    const low = hex_digit(digits[1]) orelse return null;
    return (@as(u8, high) << 4) | low;
}

fn hex_digit(character: u8) ?u4 {
    return switch (character) {
        '0'...'9' => @intCast(character - '0'),
        'a'...'f' => @intCast(character - 'a' + 10),
        'A'...'F' => @intCast(character - 'A' + 10),
        else => null,
    };
}

fn utf8_prefix_end(text: []const u8, max_bytes: usize) usize {
    assert(std.unicode.utf8ValidateSlice(text));
    if (text.len <= max_bytes) return text.len;
    var end = max_bytes;
    for (0..4) |_| {
        if (end == 0) break;
        if ((text[end] & 0xC0) != 0x80) break;
        end -= 1;
    }
    assert(end <= max_bytes);
    assert(std.unicode.utf8ValidateSlice(text[0..end]));
    return end;
}

fn utf8_suffix_start(text: []const u8, max_bytes: usize) usize {
    assert(std.unicode.utf8ValidateSlice(text));
    if (text.len <= max_bytes) return 0;
    var start = text.len - max_bytes;
    for (0..4) |_| {
        if (start == text.len) break;
        if ((text[start] & 0xC0) != 0x80) break;
        start += 1;
    }
    assert(text.len - start <= max_bytes);
    assert(std.unicode.utf8ValidateSlice(text[start..]));
    return start;
}

const testing = std.testing;

test command_format {
    // Arguments join with single spaces; trailing NULs strip; empty input produces empty output.
    var buffer: [command_length_max]u8 = undefined;
    try testing.expectEqualStrings("", command_format("", false, &buffer));
    try testing.expectEqualStrings("", command_format("\x00\x00", false, &buffer));
    const joined = command_format("node\x00app.js\x00", false, &buffer);
    try testing.expectEqualStrings("node app.js", joined);

    // 256-byte command line stays intact; 257-byte command line cuts with "…" to 256 bytes.
    const exact: [command_length_max]u8 = @splat('a');
    try testing.expectEqualStrings(&exact, command_format(&exact, false, &buffer));
    const over: [command_length_max + 1]u8 = @splat('b');
    const cut = command_format(&over, false, &buffer);
    try testing.expectEqual(command_length_max, cut.len);
    try testing.expect(std.mem.endsWith(u8, cut, ellipsis));
    try testing.expectEqual(command_length_max - ellipsis.len, std.mem.count(u8, cut, "b"));

    // Multi-byte UTF-8 character across the 253-byte cut boundary is not split.
    var utf8_long: [command_length_max + 4]u8 = @splat('x');
    // Place a 3-byte euro sign starting at byte 252 (spanning 252, 253, 254).
    utf8_long[252] = 0xE2;
    utf8_long[253] = 0x82;
    utf8_long[254] = 0xAC;
    const utf8_cut = command_format(&utf8_long, false, &buffer);
    try testing.expect(std.unicode.utf8ValidateSlice(utf8_cut));
    try testing.expectEqual(252 + ellipsis.len, utf8_cut.len);
    try testing.expect(std.mem.endsWith(u8, utf8_cut, ellipsis));

    // Truncated prefix always ends in "…", even when shorter than the display limit.
    try testing.expectEqualStrings("node…", command_format("node", true, &buffer));
    const truncated_over = command_format(&exact, true, &buffer);
    try testing.expectEqual(command_length_max, truncated_over.len);
    try testing.expect(std.mem.endsWith(u8, truncated_over, ellipsis));

    // Unprintable characters and invalid UTF-8 (newline, 0xFF, U+009B, U+202E, U+2028) become '?'.
    const dirty = "a\nb\xff\xc2\x9b\xe2\x80\xae\xe2\x80\xa8z";
    try testing.expectEqualStrings("a?b?????????z", command_format(dirty, false, &buffer));
}

test directory_format {
    // $HOME shortening handles exact match, subdirectories, invalid $HOME, and prefix collisions.
    var buffer: [directory_length_max]u8 = undefined;
    try testing.expectEqualStrings("", directory_format("", "/home/omar", &buffer));
    try testing.expectEqualStrings("~", directory_format("/home/omar", "/home/omar", &buffer));
    try testing.expectEqualStrings(
        "~/Projects/poomd",
        directory_format("/home/omar/Projects/poomd", "/home/omar", &buffer),
    );
    try testing.expectEqualStrings(
        "~/Projects/poomd",
        directory_format("/home/omar/Projects/poomd", "/home/omar/", &buffer),
    );
    try testing.expectEqualStrings(
        "/home/omar2/work",
        directory_format("/home/omar2/work", "/home/omar", &buffer),
    );
    try testing.expectEqualStrings(
        "/home/omar/work",
        directory_format("/home/omar/work", null, &buffer),
    );
    try testing.expectEqualStrings(
        "/home/omar/work",
        directory_format("/home/omar/work", "", &buffer),
    );
    try testing.expectEqualStrings(
        "/home/omar/work",
        directory_format("/home/omar/work", "relative", &buffer),
    );
    try testing.expectEqualStrings(
        "/home/omar/work",
        directory_format("/home/omar/work", "/", &buffer),
    );
    try testing.expectEqualStrings(
        "/tmp/gone (deleted)",
        directory_format("/tmp/gone (deleted)", "/home/omar", &buffer),
    );

    // Exact 128-byte path stays intact; 129-byte path keeps the end with a leading "…".
    var exact_path: [directory_length_max]u8 = @splat('a');
    exact_path[0] = '/';
    try testing.expectEqualStrings(&exact_path, directory_format(&exact_path, null, &buffer));
    var long_path: [directory_length_max + 1]u8 = @splat('a');
    long_path[0] = '/';
    @memcpy(long_path[directory_length_max - 3 ..][0..4], "/end");
    const cut = directory_format(&long_path, null, &buffer);
    try testing.expectEqual(directory_length_max, cut.len);
    try testing.expect(std.mem.startsWith(u8, cut, ellipsis));
    try testing.expect(std.mem.endsWith(u8, cut, "/end"));

    // Multi-byte UTF-8 character spanning the suffix start is not split.
    var utf8_dir: [directory_length_max + 4]u8 = @splat('y');
    // Suffix starts around index 7 (`132 - 125 = 7`): place 3-byte char at 6, 7, 8.
    utf8_dir[6] = 0xE2;
    utf8_dir[7] = 0x82;
    utf8_dir[8] = 0xAC;
    const utf8_cut = directory_format(&utf8_dir, null, &buffer);
    try testing.expect(std.unicode.utf8ValidateSlice(utf8_cut));
    try testing.expect(std.mem.startsWith(u8, utf8_cut, ellipsis));
    try testing.expect(utf8_cut.len <= directory_length_max);

    // Unprintable characters and invalid UTF-8 become '?'.
    const dirty = "/tmp/a\n\xff\xc2\x9b\xe2\x80\xae\xe2\x80\xa8";
    try testing.expectEqualStrings("/tmp/a??????????", directory_format(dirty, null, &buffer));
}

test application_from_unit {
    // Vectors from the system cgroup table plus unknown form, sanitizing, and 64-byte cap.
    const cases = [_]struct { unit: []const u8, app: []const u8 }{
        .{
            .unit = "app-Alacritty@7a66559f670749e49ab984910d5e7383.service",
            .app = "Alacritty",
        },
        .{
            .unit = "app-dev.zed.Zed@0123456789abcdef0123456789abcdef.service",
            .app = "dev.zed.Zed",
        },
        .{ .unit = "app-org.kde.yakuake-2021.scope", .app = "org.kde.yakuake" },
        .{ .unit = "app-discord-12345.scope", .app = "discord" },
        .{ .unit = "app-tailscale\\x2dsystray@autostart.service", .app = "tailscale-systray" },
        .{ .unit = "app-dbus\\x2d:1.2\\x2dorg.kde.yakuake.slice", .app = "org.kde.yakuake" },
        .{ .unit = "speech-dispatcher.service", .app = "speech-dispatcher" },
        .{ .unit = "plasma-krunner.service", .app = "plasma-krunner" },
        .{ .unit = "probe-poomd-1.scope", .app = "probe-poomd-1" },
        .{ .unit = "custom-unit", .app = "custom-unit" },
        .{
            .unit = "bad\\xc2\\x9b\\xe2\\x80\\xae\\xe2\\x80\\xa8\\x0a\\xff.service",
            .app = "bad??????????",
        },
        .{ .unit = "malformed\\x\\x2\\xzz.service", .app = "malformed\\x\\x2\\xzz" },
        .{ .unit = "app-dbus\\x2d:1.2\\x2d.slice", .app = "dbus-:1.2-" },
    };
    var buffer: [application_length_max]u8 = undefined;
    for (cases) |case| {
        try testing.expectEqualStrings(case.app, application_from_unit(case.unit, &buffer));
    }

    // Long unit name cuts at 64 bytes without splitting a multi-byte UTF-8 character.
    var long_unit: [80]u8 = @splat('q');
    // Place a 3-byte euro sign across bytes 63, 64, 65 so cutting at 64 stops at byte 63.
    long_unit[63] = 0xE2;
    long_unit[64] = 0x82;
    long_unit[65] = 0xAC;
    const cut_unit = application_from_unit(&long_unit, &buffer);
    try testing.expectEqual(63, cut_unit.len);
    try testing.expect(std.unicode.utf8ValidateSlice(cut_unit));

    // Nested cgroup paths extract the first component below the admitted slice.
    const slice = "/user.slice/user-1000.slice/user@1000.service/app.slice/";
    const cgroup = "0::" ++ slice ++ "app-org.kde.yakuake-2021.scope/tab(2110).scope\n";
    const unit = cgroup_unit_extract(cgroup, &.{slice}).?;
    try testing.expectEqualStrings("org.kde.yakuake", application_from_unit(unit, &buffer));
}

test "describe: reads this test process's description, and rejects a mismatched start time" {
    // Reading our own process with stopped = true reads cmdline and cwd; with stopped = false
    // omits cmdline; a made-up start_ticks yields an empty description.
    const pid = linux.getpid();
    const stat = procfs.stat_read(pid).?;
    const identity = process.Identity{ .pid = pid, .start_ticks = stat.start_ticks };
    var buffers: Buffers = undefined;
    const admitted = [_][]const u8{"/"};

    const stopped_desc = describe(identity, .{
        .stopped = true,
        .home = null,
        .cgroups_admitted = &admitted,
    }, &buffers);
    try testing.expect(stopped_desc.command.len > 0);
    try testing.expect(stopped_desc.directory.len > 0);

    const running_desc = describe(identity, .{
        .stopped = false,
        .home = null,
        .cgroups_admitted = &admitted,
    }, &buffers);
    try testing.expectEqualStrings("", running_desc.command);
    try testing.expect(running_desc.directory.len > 0);

    const wrong = process.Identity{ .pid = pid, .start_ticks = stat.start_ticks + 1 };
    const none = describe(wrong, .{
        .stopped = true,
        .home = null,
        .cgroups_admitted = &admitted,
    }, &buffers);
    try testing.expectEqualStrings("", none.command);
    try testing.expectEqualStrings("", none.directory);
    try testing.expectEqualStrings("", none.application);
}
