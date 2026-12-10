//! The state file: what is paused and what was spared, one record a line, so that a restart
//! neither orphans a paused process nor pauses a spared one again.
//!
//! "daemon PID START MODE" records the running daemon (`act` or `watch`), "paused PID START SIZE
//! NOTIFICATION NAME" records a paused process, "quitting PID START SIZE DEADLINE_MS NAME" records
//! a process in Quit's grace period, and "spared PID START SIZE NAME" records a process the user
//! resumed, with its size at the resume. The name comes last because it may hold spaces.

const std = @import("std");
const assert = std.debug.assert;
const linux = std.os.linux;

const log = @import("log.zig");
const procfs = @import("linux/procfs.zig");
const Identity = @import("linux/process.zig").Identity;
const process_scan = @import("linux/process_scan.zig");
const Process = process_scan.Process;
const name_length_max = process_scan.name_length_max;

pub const Mode = enum { act, watch };

pub const Record = union(enum) {
    /// The daemon that wrote this file, always first when present.
    daemon: struct { identity: Identity, mode: Mode },
    paused: struct { process: Process, notification_id: u32 },
    /// A process sent SIGTERM and SIGCONT, tracked to its monotonic `deadline_ms`.
    quitting: struct { process: Process, deadline_ms: u64 },
    /// Its size is the size at the resume, which sets the doubling mark.
    spared: struct { process: Process },
};

pub const LoadStatus = enum { ok, missing, failed };

pub const LoadResult = struct {
    status: LoadStatus,
    count: u32,
    malformed: u32,
    extra: u32,
};

/// The most records a file holds.
pub const records_max = 128;

const pid_digits_max = std.fmt.comptimePrint("{d}", .{std.math.maxInt(linux.pid_t)}).len;
const u32_digits_max = std.fmt.comptimePrint("{d}", .{std.math.maxInt(u32)}).len;
const u64_digits_max = std.fmt.comptimePrint("{d}", .{std.math.maxInt(u64)}).len;
const mode_length_max = length: {
    var max: usize = 0;
    for (std.enums.values(Mode)) |mode| {
        max = @max(max, @tagName(mode).len);
    }
    break :length max;
};

/// The longest line of each kind: the keyword, the numbers at their widest, the spaces between,
/// the name or mode, and the newline.
const daemon_line_length_max = "daemon".len + pid_digits_max + u64_digits_max + mode_length_max + 4;
const paused_line_length_max = "paused".len + pid_digits_max + 2 * u64_digits_max +
    u32_digits_max + name_length_max + 6;
const quitting_line_length_max = "quitting".len + pid_digits_max + 3 * u64_digits_max +
    name_length_max + 6;
const spared_line_length_max = "spared".len + pid_digits_max + 2 * u64_digits_max +
    name_length_max + 5;
const line_length_max: u32 = @max(
    daemon_line_length_max,
    @max(paused_line_length_max, @max(quitting_line_length_max, spared_line_length_max)),
);
const text_length_max = records_max * line_length_max;

var text_buffer: [text_length_max + 1]u8 = undefined;
/// What this file's buffer takes, for main to hold poomd's static memory to its limit.
pub const buffers_bytes = @sizeOf(@TypeOf(text_buffer));

comptime {
    assert(pid_digits_max == 10);
    assert(u32_digits_max == 10);
    assert(u64_digits_max == 20);
    assert(mode_length_max > 0);
}

/// Writes the records to a new file beside `path`, then renames it over `path`, so that a
/// reader sees the old file or the new one, never a part of one.
pub fn save(path: [:0]const u8, path_new: [:0]const u8, records: []const Record) bool {
    assert(records.len <= records_max);
    assert(std.mem.startsWith(u8, path_new, path)); // Beside it, so the rename is atomic.

    var length: usize = 0;
    for (records) |*record| {
        length += line_encode(record, text_buffer[length..]).len;
    }
    assert(length <= text_length_max);
    if (!file_write(path_new, text_buffer[0..length])) return false;
    if (linux.errno(linux.rename(path_new, path)) != .SUCCESS) {
        new_remove(path_new);
        return false;
    }
    return true;
}

/// Removes the new file that a failed save leaves, so that none lies about half written.
fn new_remove(path_new: [:0]const u8) void {
    assert(path_new[0] == '/');
    const removed = linux.errno(linux.unlink(path_new));
    if (removed != .SUCCESS) {
        log.info("could not remove {s} ({s})", .{ path_new, @tagName(removed) });
    }
}

pub const Paths = struct {
    path: [:0]const u8,
    /// Beside `path`: where a file that exists but cannot be read is moved.
    path_unreadable: [:0]const u8,
};

/// Reads the file's records into `records` without logging or modifying the file, reporting
/// whether the file was missing or unreadable and how many malformed or extra lines were skipped.
pub fn load_detailed(path: [:0]const u8, records: []Record) LoadResult {
    assert(path[0] == '/');
    assert(records.len > 0);
    assert(records.len <= records_max);

    const text = switch (procfs.file_read_result(path, &text_buffer)) {
        .ok => |text| text,
        .missing => return .{ .status = .missing, .count = 0, .malformed = 0, .extra = 0 },
        .failed => return .{ .status = .failed, .count = 0, .malformed = 0, .extra = 0 },
    };
    const decoded = records_decode_counted(text, records);
    return .{
        .status = .ok,
        .count = decoded.count,
        .malformed = decoded.malformed,
        .extra = decoded.extra,
    };
}

/// Reads the file's records into `records`; returns how many, 0 when there is no file or it
/// cannot be read. Lines that do not parse are skipped: a person may have edited the file.
///
/// A file that cannot be read is moved aside rather than left where the next save replaces it:
/// it may name processes that a run before this one left paused, which a person can still find
/// there. When it cannot be moved, its directory most likely refuses the save as well.
pub fn load(paths: Paths, records: []Record) u32 {
    assert(records.len > 0);
    assert(records.len <= records_max);
    assert(std.mem.startsWith(u8, paths.path_unreadable, paths.path));
    assert(paths.path_unreadable.len > paths.path.len);

    const result = load_detailed(paths.path, records);
    switch (result.status) {
        .missing => return 0,
        .failed => {
            // The processes it lists as paused stay stopped, and nothing asks about them: a scan
            // skips stopped processes, which may be someone else's. Issue #20 tracks the fix.
            unreadable_set_aside(paths);
            return 0;
        },
        .ok => {
            if (result.malformed > 0) {
                log.info("ignoring {d} malformed lines in {s}", .{
                    result.malformed, paths.path,
                });
            }
            if (result.extra > 0) {
                log.info("ignoring {d} extra records in {s}", .{ result.extra, paths.path });
            }
            return result.count;
        },
    }
}

/// Moves an unreadable file aside. An earlier one there gives way, and the log says so: of the
/// two, the newer names the processes more likely to be paused still.
fn unreadable_set_aside(paths: Paths) void {
    assert(paths.path_unreadable.len > paths.path.len);
    const fd = linux.AT.FDCWD;
    const flags = linux.RENAME{ .NOREPLACE = true, .EXCHANGE = false, .WHITEOUT = false };
    const moved = linux.renameat2(fd, paths.path, fd, paths.path_unreadable, flags);
    var moved_errno = linux.errno(moved);
    if (moved_errno == .SUCCESS) {
        log.info("could not read {s}; moved it to {s}", .{ paths.path, paths.path_unreadable });
        return;
    }
    // EXIST: an earlier file is there, which the newer replaces. INVAL: the file system cannot
    // rename without replacing, so a plain rename is the only one it has. Either way, the error
    // to log is the plain rename's.
    const replacing = moved_errno == .EXIST;
    switch (moved_errno) {
        .EXIST, .INVAL => {
            moved_errno = linux.errno(linux.rename(paths.path, paths.path_unreadable));
            if (moved_errno == .SUCCESS) {
                const replaced: []const u8 = if (replacing) ", replacing an earlier one" else "";
                log.info("could not read {s}; moved it to {s}{s}", .{
                    paths.path, paths.path_unreadable, replaced,
                });
                return;
            }
        },
        else => {},
    }
    assert(moved_errno != .SUCCESS);
    log.info("could not read {s}, nor move it aside ({s}); the next save replaces it", .{
        paths.path, @tagName(moved_errno),
    });
}

fn records_decode_counted(
    text: []const u8,
    records: []Record,
) struct { count: u32, malformed: u32, extra: u32 } {
    assert(records.len > 0);
    assert(records.len <= records_max);
    assert(text.len <= std.math.maxInt(u32));

    var lines = std.mem.splitScalar(u8, text, '\n');
    var count: u32 = 0;
    // Counted and logged once: a damaged file may hold thousands of malformed lines.
    var malformed: u32 = 0;
    var extra: u32 = 0;
    var daemon_seen = false;
    for (0..text.len + 2) |_| {
        const line = lines.next() orelse break;
        if (line.len == 0) continue;
        const record = line_decode(line) orelse {
            malformed += 1;
            continue;
        };
        if (record == .daemon) {
            if (daemon_seen) {
                malformed += 1;
                continue;
            }
            daemon_seen = true;
        }
        if (count == records.len) {
            extra += 1;
            continue;
        }
        records[count] = record;
        count += 1;
    } else unreachable; // splitScalar yields at most text.len + 1 items before null.
    assert(count <= records.len);
    assert(count + malformed + extra <= text.len);
    if (extra > 0) assert(count == records.len);
    return .{ .count = count, .malformed = malformed, .extra = extra };
}

pub fn line_encode(record: *const Record, buffer: []u8) []const u8 {
    assert(buffer.len >= line_length_max);
    const line = switch (record.*) {
        .daemon => |entry| line: {
            assert(entry.identity.pid > 0);
            break :line std.fmt.bufPrint(buffer, "daemon {d} {d} {s}\n", .{
                entry.identity.pid,
                entry.identity.start_ticks,
                @tagName(entry.mode),
            }) catch unreachable;
        },
        .paused => |paused| line: {
            const process = &paused.process;
            assert(process.identity.pid > 0);
            assert(process.name_length > 0);
            assert(std.mem.indexOfScalar(u8, process.name_slice(), '\n') == null);
            break :line std.fmt.bufPrint(buffer, "paused {d} {d} {d} {d} {s}\n", .{
                process.identity.pid,
                process.identity.start_ticks,
                process.size_bytes,
                paused.notification_id,
                process.name_slice(),
            }) catch unreachable;
        },
        .quitting => |quitting| line: {
            const process = &quitting.process;
            assert(process.identity.pid > 0);
            assert(process.name_length > 0);
            assert(std.mem.indexOfScalar(u8, process.name_slice(), '\n') == null);
            break :line std.fmt.bufPrint(buffer, "quitting {d} {d} {d} {d} {s}\n", .{
                process.identity.pid,
                process.identity.start_ticks,
                process.size_bytes,
                quitting.deadline_ms,
                process.name_slice(),
            }) catch unreachable;
        },
        .spared => |spared| line: {
            const process = &spared.process;
            assert(process.identity.pid > 0);
            assert(process.name_length > 0);
            assert(std.mem.indexOfScalar(u8, process.name_slice(), '\n') == null);
            break :line std.fmt.bufPrint(buffer, "spared {d} {d} {d} {s}\n", .{
                process.identity.pid,
                process.identity.start_ticks,
                process.size_bytes,
                process.name_slice(),
            }) catch unreachable;
        },
    };
    assert(line.len <= line_length_max);
    return line;
}

/// A line back into its record; null when it is malformed. The name is made safe as a scan
/// makes it, since a person may have edited the file.
pub fn line_decode(line: []const u8) ?Record {
    var fields = std.mem.splitScalar(u8, line, ' ');
    const keyword = fields.next() orelse return null;
    const pid = number_parse(linux.pid_t, fields.next()) orelse return null;
    if (pid <= 0) return null;
    const identity = Identity{
        .pid = pid,
        .start_ticks = number_parse(u64, fields.next()) orelse return null,
    };
    if (std.mem.eql(u8, keyword, "daemon")) {
        const mode = std.meta.stringToEnum(Mode, fields.rest()) orelse return null;
        return .{ .daemon = .{ .identity = identity, .mode = mode } };
    }
    if (std.mem.eql(u8, keyword, "spared")) {
        const size_bytes = number_parse(u64, fields.next()) orelse return null;
        const process = process_decode(identity, size_bytes, fields.rest()) orelse return null;
        return .{ .spared = .{ .process = process } };
    }
    if (std.mem.eql(u8, keyword, "quitting")) {
        const size_bytes = number_parse(u64, fields.next()) orelse return null;
        const deadline_ms = number_parse(u64, fields.next()) orelse return null;
        const process = process_decode(identity, size_bytes, fields.rest()) orelse return null;
        return .{ .quitting = .{ .process = process, .deadline_ms = deadline_ms } };
    }
    if (!std.mem.eql(u8, keyword, "paused")) return null;

    const size_bytes = number_parse(u64, fields.next()) orelse return null;
    const notification_id = number_parse(u32, fields.next()) orelse return null;
    const process = process_decode(identity, size_bytes, fields.rest()) orelse return null;
    return .{ .paused = .{ .process = process, .notification_id = notification_id } };
}

fn process_decode(identity: Identity, size_bytes: u64, name: []const u8) ?Process {
    assert(identity.pid > 0);
    if (name.len == 0) return null;
    if (name.len > name_length_max) return null;
    var process = Process{
        .identity = identity,
        .size_bytes = size_bytes,
        .name_length = 0,
        .name = undefined,
    };
    process.name_length = process_scan.name_sanitize(name, &process.name);
    assert(process.name_length == name.len);
    assert(process.name_length > 0);
    return process;
}

fn number_parse(comptime Number: type, field: ?[]const u8) ?Number {
    const text = field orelse return null;
    if (text.len == 0) return null;
    for (text) |character| {
        if (!std.ascii.isDigit(character)) return null;
    }
    return std.fmt.parseInt(Number, text, 10) catch null;
}

fn file_write(path: [:0]const u8, bytes: []const u8) bool {
    assert(path[0] == '/');
    assert(bytes.len <= text_length_max);

    // A symbolic link in place of the file fails the open rather than redirect the write, and a
    // FIFO fails it rather than hang poomd until something reads.
    const opened = linux.open(path, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .TRUNC = true,
        .NOFOLLOW = true,
        .NONBLOCK = true,
        .CLOEXEC = true,
    }, 0o600);
    if (linux.errno(opened) != .SUCCESS) return false;
    const fd: linux.fd_t = @intCast(opened);
    var closed = false;
    defer if (!closed) {
        _ = linux.close(fd);
    };

    // Whether every byte went out decides, not how the loop ended: the last pass may be the one
    // that writes the last bytes.
    var written: usize = 0;
    for (0..bytes.len + 64) |_| {
        if (written == bytes.len) break;
        const got = linux.write(fd, bytes[written..].ptr, bytes.len - written);
        const write_errno = linux.errno(got);
        if (write_errno == .INTR) continue;
        if (write_errno != .SUCCESS) break;
        if (got == 0) break;
        assert(got <= bytes.len - written);
        written += got;
    }
    assert(written <= bytes.len);
    if (written < bytes.len) {
        new_remove(path);
        return false;
    }
    closed = true;
    if (linux.errno(linux.close(fd)) != .SUCCESS) {
        new_remove(path);
        return false;
    }
    return true;
}

const testing = std.testing;

fn process_test(name: []const u8) Process {
    assert(name.len <= name_length_max);
    var process = Process{
        .identity = .{ .pid = 4242, .start_ticks = 987654 },
        .size_bytes = 73014444032,
        .name_length = @intCast(name.len),
        .name = undefined,
    };
    @memcpy(process.name[0..name.len], name);
    return process;
}

test "line_encode and line_decode: what is written reads back the same" {
    const records = [_]Record{
        .{ .daemon = .{ .identity = .{ .pid = 42, .start_ticks = 999 }, .mode = .act } },
        .{ .daemon = .{ .identity = .{ .pid = 43, .start_ticks = 1000 }, .mode = .watch } },
        .{ .paused = .{ .process = process_test("Isolated Web Co"), .notification_id = 17 } },
        .{ .quitting = .{ .process = process_test("Isolated Web Co"), .deadline_ms = 55_000 } },
        .{ .spared = .{ .process = process_test("Isolated Web Co") } },
    };
    var buffer: [line_length_max]u8 = undefined;
    for (&records) |*record| {
        const line = line_encode(record, &buffer);
        try testing.expect(std.mem.endsWith(u8, line, "\n"));
        const decoded = line_decode(line[0 .. line.len - 1]).?;
        switch (record.*) {
            .daemon => |entry| {
                try testing.expectEqual(entry.identity, decoded.daemon.identity);
                try testing.expectEqual(entry.mode, decoded.daemon.mode);
            },
            .paused => |paused| {
                const process = decoded.paused.process;
                try testing.expectEqual(paused.process.identity, process.identity);
                try testing.expectEqual(paused.process.size_bytes, process.size_bytes);
                try testing.expectEqual(17, decoded.paused.notification_id);
                try testing.expectEqualStrings("Isolated Web Co", process.name_slice());
            },
            .quitting => |quitting| {
                const process = decoded.quitting.process;
                try testing.expectEqual(quitting.process.identity, process.identity);
                try testing.expectEqual(quitting.process.size_bytes, process.size_bytes);
                try testing.expectEqual(55_000, decoded.quitting.deadline_ms);
                try testing.expectEqualStrings("Isolated Web Co", process.name_slice());
            },
            .spared => |spared| {
                const process = decoded.spared.process;
                try testing.expectEqual(spared.process.identity, process.identity);
                try testing.expectEqual(spared.process.size_bytes, process.size_bytes);
                try testing.expectEqualStrings("Isolated Web Co", process.name_slice());
            },
        }
    }
}

test "line_decode: a name that is not valid, printable UTF-8 is made safe" {
    // A person may edit the file: an invalid byte, a C1 control and a bidirectional override in
    // a recorded name each become '?', byte for byte, as a scan makes them.
    const decoded = line_decode("paused 1 2 3 4 a\xffb").?;
    try testing.expectEqualStrings("a?b", decoded.paused.process.name_slice());
    const control = line_decode("paused 1 2 3 4 a\xc2\x9b\xe2\x80\xae").?;
    try testing.expectEqualStrings("a?????", control.paused.process.name_slice());
    const spared_dirty = line_decode("spared 1 2 3 a\xffb").?;
    try testing.expectEqualStrings("a?b", spared_dirty.spared.process.name_slice());
}

test "line_decode: malformed lines and legacy spared lines are refused" {
    const malformed = [_][]const u8{
        "",
        "paused",
        "paused x 2 3 4 name",
        "paused 0 2 3 4 name",
        "paused -5 2 3 4 name",
        "paused +5 2 3 4 name",
        "paused 1 2 3 4",
        "paused 1 2 3 4 sixteen_letters_",
        "paused 1 2 3 99999999999 name",
        "paused 1  3 4 name",
        "spared 1",
        "spared 1 2", // Legacy format without size and name is rejected.
        "spared 1 2 3",
        "spared 1 2 3 sixteen_letters_",
        "quitting 1 2 3",
        "quitting 1 2 3 4",
        "quitting 1 2 3 x name",
        "daemon 1 2",
        "daemon 0 2 act",
        "daemon 1 2 other",
        "daemon 1 2 act extra",
        "resumed 1 2",
    };
    for (malformed) |line| try testing.expectEqual(null, line_decode(line));
}

test "records_decode_counted: empty, blank and malformed lines do not hide valid records" {
    // Empty and all-newline files decode to zero records without exhausting the line loop.
    var records: [4]Record = undefined;
    inline for (.{ "", "\n", "\n\n" }) |empty| {
        const decoded = records_decode_counted(empty, &records);
        try testing.expectEqual(0, decoded.count);
        try testing.expectEqual(0, decoded.malformed);
        try testing.expectEqual(0, decoded.extra);
    }

    // More blank and malformed lines than records_max, followed by a valid paused record: the
    // record must still be read and the malformed count reported.
    const blanks: [records_max + 2]u8 = @splat('\n');
    const text = blanks ++ "garbage\nbad line\n" ++ "paused 42 100 200 7 app\n";
    const decoded = records_decode_counted(text, &records);
    try testing.expectEqual(1, decoded.count);
    try testing.expectEqual(2, decoded.malformed);
    try testing.expectEqual(0, decoded.extra);
    try testing.expectEqual(42, records[0].paused.process.identity.pid);
    try testing.expectEqualStrings("app", records[0].paused.process.name_slice());
}

test "records_decode_counted: duplicate daemon line is malformed and keeps the first" {
    // Feeds two daemon lines before and after table capacity, verifying the second counts as
    // malformed rather than extra and never replaces the first.
    var records: [2]Record = undefined;
    const text =
        "daemon 10 100 act\n" ++
        "paused 42 200 300 1 app\n" ++
        "daemon 20 200 watch\n";
    const decoded = records_decode_counted(text, &records);
    try testing.expectEqual(2, decoded.count);
    try testing.expectEqual(1, decoded.malformed);
    try testing.expectEqual(0, decoded.extra);
    try testing.expectEqual(10, records[0].daemon.identity.pid);
    try testing.expectEqual(100, records[0].daemon.identity.start_ticks);
    try testing.expectEqual(Mode.act, records[0].daemon.mode);
    try testing.expectEqual(42, records[1].paused.process.identity.pid);

    var single: [1]Record = undefined;
    const capped = records_decode_counted(
        "daemon 10 100 act\ndaemon 20 200 watch\nspared 30 300 1024 app\n",
        &single,
    );
    try testing.expectEqual(1, capped.count);
    try testing.expectEqual(1, capped.malformed);
    try testing.expectEqual(1, capped.extra);
    try testing.expectEqual(10, single[0].daemon.identity.pid);
}

test "records_decode_counted: extra records past capacity are counted" {
    // Feeds more valid records than the destination slice holds and verifies the excess count.
    var records: [2]Record = undefined;
    const text =
        "daemon 10 100 act\n" ++
        "spared 20 200 1024 first\n" ++
        "quitting 30 300 2048 999 second\n" ++
        "paused 40 400 4096 1 third\n";
    const decoded = records_decode_counted(text, &records);
    try testing.expectEqual(2, decoded.count);
    try testing.expectEqual(0, decoded.malformed);
    try testing.expectEqual(2, decoded.extra);
    try testing.expectEqual(10, records[0].daemon.identity.pid);
    try testing.expectEqual(20, records[1].spared.process.identity.pid);
}

test "line_encode: the longest lines fit, at the widest numbers" {
    var process = process_test("fifteen_letters");
    process.identity = .{ .pid = std.math.maxInt(i32), .start_ticks = std.math.maxInt(u64) };
    process.size_bytes = std.math.maxInt(u64);
    const daemon = Record{ .daemon = .{ .identity = process.identity, .mode = .watch } };
    const paused = Record{ .paused = .{
        .process = process,
        .notification_id = std.math.maxInt(u32),
    } };
    const quitting = Record{ .quitting = .{
        .process = process,
        .deadline_ms = std.math.maxInt(u64),
    } };
    const spared = Record{ .spared = .{ .process = process } };
    var buffer: [line_length_max]u8 = undefined;
    try testing.expect(line_encode(&daemon, &buffer).len <= daemon_line_length_max);
    try testing.expect(line_encode(&paused, &buffer).len <= paused_line_length_max);
    try testing.expect(line_encode(&quitting, &buffer).len <= quitting_line_length_max);
    try testing.expect(line_encode(&spared, &buffer).len <= spared_line_length_max);
}
