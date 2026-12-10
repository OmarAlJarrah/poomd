//! Reads small /proc files into static buffers, and parses them. Nothing here allocates.
//!
//! What the kernel reports is input, not code: a malformed or truncated file is an operating
//! error, handled by returning null, never asserted. A read's result points into this module's
//! buffer, and stays valid until the next read.

const std = @import("std");
const assert = std.debug.assert;
const linux = std.os.linux;

/// The kernel keeps a process name in 16 bytes, its terminating zero included.
pub const name_length_max = 15;

pub const Memory = struct {
    ram_bytes_total: u64,
    ram_bytes_available: u64,
    swap_bytes_free: u64,

    /// RAM available plus swap free, saturated since the numbers are the kernel's.
    pub fn free_bytes(memory: Memory) u64 {
        return memory.ram_bytes_available +| memory.swap_bytes_free;
    }
};

/// Fields 2, 3 and 22 of /proc/PID/stat.
pub const Stat = struct {
    /// The kernel's name for the process, as the process set it: up to 15 bytes of anything but
    /// zero, and possibly none. It points into this module's buffer.
    name: []const u8,
    state: u8,
    /// Clock ticks since boot, which tell a reused PID apart.
    start_ticks: u64,
};

/// The lines of /proc/PID/status that poomd reads.
pub const Status = struct {
    /// The real, effective, saved and filesystem user IDs.
    uids: [4]linux.uid_t,
    /// Resident anonymous memory: the heap and the stacks.
    rss_anon_kib: u64,
    /// Resident shared memory: tmpfs files, memfds, and mappings shared between processes.
    rss_shmem_kib: u64,
    /// Anonymous memory swapped out.
    swap_kib: u64,

    /// The memory the process holds and the kernel cannot drop, in RAM or in swap. Its file
    /// pages are left out, resident as they may be: the kernel drops them, or writes them back,
    /// whenever it needs RAM, and a process that maps a large file would look large without
    /// taking any of it. The sum saturates, since the numbers are the kernel's, not poomd's.
    pub fn size_bytes(status: *const Status) u64 {
        return (status.rss_anon_kib +| status.rss_shmem_kib +| status.swap_kib) *| 1024;
    }
};

pub const FileRead = union(enum) {
    ok: []const u8,
    missing,
    failed,
};

/// The most read calls for one small /proc file; procfs answers in one.
const file_reads_max = 64;
/// "/proc/" + the 10 digits of the largest PID + "/cgroup" + the terminating zero.
const path_length_max = "/proc/".len + 10 + "/cgroup".len + 1;

var file_buffer: [8 * 1024]u8 = undefined;
var path_buffer: [path_length_max]u8 = undefined;
/// What this file's buffers take, for main to hold poomd's static memory to its limit.
pub const buffers_bytes = @sizeOf(@TypeOf(file_buffer)) + @sizeOf(@TypeOf(path_buffer));

comptime {
    assert(std.math.maxInt(linux.pid_t) == 2147483647); // 10 digits, as path_length_max assumes.
    assert(file_buffer.len > 4096); // /proc/PID/status is about 1.5 KiB.
}

/// Reads a small file whole into `buffer`; null when it cannot be read, or fills the buffer
/// and so may have been cut short.
pub fn file_read(path: [*:0]const u8, buffer: []u8) ?[]const u8 {
    return switch (file_read_result(path, buffer)) {
        .ok => |text| text,
        .missing, .failed => null,
    };
}

/// Like `file_read`, telling a missing file apart from one that could not be read.
pub fn file_read_result(path: [*:0]const u8, buffer: []u8) FileRead {
    assert(path[0] == '/');
    return file_read_at(linux.AT.FDCWD, path, buffer);
}

/// Opens `/proc/PID` as a directory descriptor, pinning the kernel's `struct pid` so that
/// subsequent reads relative to it cannot cross onto a reused PID.
pub fn directory_open(pid: linux.pid_t) ?linux.fd_t {
    assert(pid > 0);
    const path = std.mem.printSentinel(&path_buffer, "/proc/{d}", .{pid}, 0) catch unreachable;
    assert(path.len < path_buffer.len);
    const opened = linux.open(path, .{
        .ACCMODE = .RDONLY,
        .DIRECTORY = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    }, 0);
    if (linux.errno(opened) != .SUCCESS) return null;
    return @intCast(opened);
}

pub const FilePrefix = struct {
    bytes: []const u8,
    /// True when the file filled the buffer and may hold more bytes past it.
    truncated: bool,
};

/// Reads the beginning of `name` inside `directory_fd` into `buffer`, keeping the prefix when the
/// file is longer than `buffer` (for /proc/PID/cmdline). Null when unreadable.
pub fn file_read_prefix_at(
    directory_fd: linux.fd_t,
    name: [*:0]const u8,
    buffer: []u8,
) ?FilePrefix {
    assert(directory_fd >= 0);
    assert(name[0] != '/');
    assert(buffer.len > 0);

    const opened = linux.openat(directory_fd, name, .{
        .ACCMODE = .RDONLY,
        .NOFOLLOW = true,
        .NONBLOCK = true,
        .CLOEXEC = true,
    }, 0);
    if (linux.errno(opened) != .SUCCESS) return null;
    const fd: linux.fd_t = @intCast(opened);
    defer _ = linux.close(fd);

    var length: usize = 0;
    for (0..file_reads_max) |_| {
        if (length == buffer.len) {
            // Probe one more byte to distinguish an exact fit from a longer file.
            var extra: [1]u8 = undefined;
            const probe = linux.read(fd, &extra, 1);
            const probe_errno = linux.errno(probe);
            if (probe_errno == .INTR) continue;
            if (probe_errno != .SUCCESS) return null;
            return .{ .bytes = buffer[0..length], .truncated = probe > 0 };
        }
        const got = linux.read(fd, buffer[length..].ptr, buffer.len - length);
        const read_errno = linux.errno(got);
        if (read_errno == .INTR) continue;
        if (read_errno != .SUCCESS) return null;
        if (got == 0) break;
        assert(got <= buffer.len - length);
        length += got;
    } else return .{ .bytes = buffer[0..length], .truncated = true };

    assert(length < buffer.len);
    return .{ .bytes = buffer[0..length], .truncated = false };
}

/// Reads the symbolic link target of `name` inside `directory_fd` into `buffer` (/proc/PID/cwd).
/// Returns null when unreadable or when the target fills `buffer` and may have been cut short.
pub fn readlink_at(directory_fd: linux.fd_t, name: [*:0]const u8, buffer: []u8) ?[]const u8 {
    assert(directory_fd >= 0);
    assert(name[0] != '/');
    assert(buffer.len > 0);

    const got = linux.readlinkat(directory_fd, name, buffer.ptr, buffer.len);
    if (linux.errno(got) != .SUCCESS) return null;
    if (got == 0) return null;
    if (got >= buffer.len) return null;
    assert(got < buffer.len);
    return buffer[0..got];
}

fn file_read_at(directory_fd: linux.fd_t, name: [*:0]const u8, buffer: []u8) FileRead {
    assert(buffer.len > 0);
    if (directory_fd == linux.AT.FDCWD) {
        assert(name[0] == '/');
    } else {
        assert(directory_fd >= 0);
        assert(name[0] != '/');
    }

    // Neither a symbolic link nor a FIFO in place of a file can redirect the read, or hang it.
    const opened = linux.openat(directory_fd, name, .{
        .ACCMODE = .RDONLY,
        .NOFOLLOW = true,
        .NONBLOCK = true,
        .CLOEXEC = true,
    }, 0);
    const open_errno = linux.errno(opened);
    if (open_errno == .NOENT) return .missing;
    if (open_errno != .SUCCESS) return .failed;
    const fd: linux.fd_t = @intCast(opened);
    defer _ = linux.close(fd);

    var length: usize = 0;
    for (0..file_reads_max) |_| {
        const got = linux.read(fd, buffer[length..].ptr, buffer.len - length);
        const read_errno = linux.errno(got);
        if (read_errno == .INTR) continue;
        if (read_errno != .SUCCESS) return .failed;
        if (got == 0) break;
        assert(got <= buffer.len - length);
        length += got;
        if (length == buffer.len) return .failed;
    } else return .failed;

    assert(length < buffer.len);
    return .{ .ok = buffer[0..length] };
}

pub fn memory_read() ?Memory {
    const text = file_read("/proc/meminfo", &file_buffer) orelse return null;
    const memory = memory_parse(text) orelse return null;
    assert(memory.ram_bytes_total > 0);
    assert(memory.ram_bytes_available <= memory.ram_bytes_total);
    return memory;
}

/// The stat of `pid`; its name points into this module's buffer.
pub fn stat_read(pid: linux.pid_t) ?Stat {
    const text = pid_file_read(pid, "stat") orelse return null;
    return stat_parse(text);
}

/// The stat inside a `/proc/PID` directory descriptor; its name points into this module's buffer.
pub fn stat_read_at(directory_fd: linux.fd_t) ?Stat {
    const text = directory_file_read(directory_fd, "stat") orelse return null;
    return stat_parse(text);
}

pub fn status_read_at(directory_fd: linux.fd_t) ?Status {
    const text = directory_file_read(directory_fd, "status") orelse return null;
    return status_parse(text);
}

/// The cgroup line of `pid`, pointing into this module's buffer.
pub fn cgroup_read(pid: linux.pid_t) ?[]const u8 {
    return pid_file_read(pid, "cgroup");
}

/// The cgroup line inside a `/proc/PID` directory descriptor, pointing into this module's buffer.
pub fn cgroup_read_at(directory_fd: linux.fd_t) ?[]const u8 {
    return directory_file_read(directory_fd, "cgroup");
}

fn directory_file_read(directory_fd: linux.fd_t, comptime name: [:0]const u8) ?[]const u8 {
    comptime assert(name.len <= "cgroup".len);
    assert(directory_fd >= 0);
    return switch (file_read_at(directory_fd, name, &file_buffer)) {
        .ok => |text| text,
        .missing, .failed => null,
    };
}

fn pid_file_read(pid: linux.pid_t, comptime name: []const u8) ?[]const u8 {
    comptime assert(name.len <= "cgroup".len);
    assert(pid > 0);
    const path = std.mem.printSentinel(&path_buffer, "/proc/{d}/" ++ name, .{pid}, 0) catch
        unreachable;
    assert(path.len < path_buffer.len);
    return file_read(path, &file_buffer);
}

pub fn memory_parse(text: []const u8) ?Memory {
    var ram_bytes_total: ?u64 = null;
    var ram_bytes_available: ?u64 = null;
    var swap_bytes_free: ?u64 = null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    for (0..text.len + 2) |_| {
        const line = lines.next() orelse break;
        if (number_after(line, "MemTotal:")) |kib| {
            ram_bytes_total = std.math.mul(u64, kib, 1024) catch return null;
        }
        if (number_after(line, "MemAvailable:")) |kib| {
            ram_bytes_available = std.math.mul(u64, kib, 1024) catch return null;
        }
        if (number_after(line, "SwapFree:")) |kib| {
            swap_bytes_free = std.math.mul(u64, kib, 1024) catch return null;
        }
    } else unreachable; // splitScalar yields at most text.len + 1 items before null.
    const memory = Memory{
        .ram_bytes_total = ram_bytes_total orelse return null,
        .ram_bytes_available = ram_bytes_available orelse return null,
        .swap_bytes_free = swap_bytes_free orelse return null,
    };
    if (memory.ram_bytes_total == 0) return null;
    if (memory.ram_bytes_available > memory.ram_bytes_total) return null;

    assert(memory.ram_bytes_total > 0);
    assert(memory.ram_bytes_available <= memory.ram_bytes_total);
    return memory;
}

/// The name is not read here: this file escapes a backslash or a newline in it, which can take
/// a name past 15 characters. `stat_parse` reads it as it is.
pub fn status_parse(text: []const u8) ?Status {
    var status = Status{ .uids = @splat(0), .rss_anon_kib = 0, .rss_shmem_kib = 0, .swap_kib = 0 };
    var uids_found = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    for (0..text.len + 2) |_| {
        const line = lines.next() orelse break;
        if (std.mem.startsWith(u8, line, "Uid:")) {
            var words = std.mem.tokenizeAny(u8, line["Uid:".len..], " \t");
            for (&status.uids) |*uid| {
                const word = words.next() orelse return null;
                uid.* = std.fmt.parseInt(linux.uid_t, word, 10) catch return null;
            }
            if (words.next() != null) return null;
            uids_found = true;
        }
        if (number_after(line, "RssAnon:")) |kib| status.rss_anon_kib = kib;
        if (number_after(line, "RssShmem:")) |kib| status.rss_shmem_kib = kib;
        if (number_after(line, "VmSwap:")) |kib| status.swap_kib = kib;
    } else unreachable; // splitScalar yields at most text.len + 1 items before null.
    if (!uids_found) return null;
    assert(status.uids.len == 4);
    return status;
}

/// The name in field 2 may hold spaces and parentheses, so it runs from the first '(', which
/// follows the PID, to the last ')', and the other fields are counted from there.
pub fn stat_parse(text: []const u8) ?Stat {
    const name_start = (std.mem.indexOfScalar(u8, text, '(') orelse return null) + 1;
    const name_end = std.mem.lastIndexOfScalar(u8, text, ')') orelse return null;
    if (name_end < name_start) return null;
    const name = text[name_start..name_end];
    if (name.len > name_length_max) return null;
    assert(name_end < text.len);

    var fields = std.mem.tokenizeAny(u8, text[name_end + 1 ..], " \n");
    const state_field = fields.next() orelse return null;
    if (state_field.len != 1) return null;
    // The state was field 0 after the name; field 22 of /proc/PID/stat is index 19 here.
    for (1..20) |field_index| {
        const field = fields.next() orelse return null;
        if (field_index == 19) {
            const start_ticks = std.fmt.parseInt(u64, field, 10) catch return null;
            return .{ .name = name, .state = state_field[0], .start_ticks = start_ticks };
        }
    }
    unreachable; // The loop reaches 19 or returns early.
}

/// The first number after `key` when `line` starts with it, else null.
fn number_after(line: []const u8, key: []const u8) ?u64 {
    assert(key.len > 1);
    assert(key[key.len - 1] == ':');

    if (!std.mem.startsWith(u8, line, key)) return null;
    var words = std.mem.tokenizeAny(u8, line[key.len..], " \t");
    const word = words.next() orelse return null;
    return std.fmt.parseInt(u64, word, 10) catch null;
}

test memory_parse {
    const text =
        \\MemTotal:       32262688 kB
        \\MemFree:         1000000 kB
        \\MemAvailable:   27749516 kB
        \\SwapTotal:      65816568 kB
        \\SwapFree:       64963652 kB
        \\
    ;
    const memory = memory_parse(text).?;
    try std.testing.expectEqual(32262688 * 1024, memory.ram_bytes_total);
    try std.testing.expectEqual(27749516 * 1024, memory.ram_bytes_available);
    try std.testing.expectEqual(64963652 * 1024, memory.swap_bytes_free);

    // Negative space: empty, blank, missing fields, duplicate keys masquerading as all three,
    // overflowing KiB counts, and more available than total are refused.
    try std.testing.expectEqual(null, memory_parse(""));
    try std.testing.expectEqual(null, memory_parse("\n\n"));
    try std.testing.expectEqual(null, memory_parse("MemTotal: 5 kB\n"));
    const duplicate = "MemTotal: 5 kB\nMemTotal: 5 kB\nMemTotal: 5 kB\n";
    try std.testing.expectEqual(null, memory_parse(duplicate));
    const overflow = "MemTotal: 18014398509481984 kB\nMemAvailable: 1 kB\nSwapFree: 0 kB\n";
    try std.testing.expectEqual(null, memory_parse(overflow));
    const inconsistent = "MemTotal: 5 kB\nMemAvailable: 6 kB\nSwapFree: 1 kB\n";
    try std.testing.expectEqual(null, memory_parse(inconsistent));
}

test status_parse {
    // A process that maps a 9 GiB file: its file pages are resident, but the kernel drops them
    // whenever it needs RAM, so its size is its anonymous and shared memory, and its swap.
    const text = "Name:\tIsolated Web Co\nUmask:\t0022\nState:\tS (sleeping)\n" ++
        "Uid:\t1000\t1000\t0\t1000\nVmRSS:\t 9438345 kB\nRssAnon:\t   12000 kB\n" ++
        "RssFile:\t 9437000 kB\nRssShmem:\t     345 kB\nVmSwap:\t     678 kB\n";
    const status = status_parse(text).?;
    try std.testing.expectEqual([4]u32{ 1000, 1000, 0, 1000 }, status.uids);
    try std.testing.expectEqual((12000 + 345 + 678) * 1024, status.size_bytes());

    // A process without memory of its own, as a zombie, has no such lines: its size is none.
    try std.testing.expectEqual(0, status_parse("Uid:\t1\t1\t1\t1\n").?.size_bytes());

    // Negative space: empty, blank, no Uid line, fewer or more than four IDs, and non-numeric.
    try std.testing.expectEqual(null, status_parse(""));
    try std.testing.expectEqual(null, status_parse("\n\n"));
    try std.testing.expectEqual(null, status_parse("Name:\tx\nState:\tR (running)\n"));
    try std.testing.expectEqual(null, status_parse("Uid:\t1000\t1000\t1000\n"));
    try std.testing.expectEqual(null, status_parse("Uid:\t1000\t1000\t1000\t1000\t1000\n"));
    try std.testing.expectEqual(null, status_parse("Uid:\t1000\t1000\tx\t1000\n"));
}

test stat_parse {
    // A name with a space and a ')' must not shift the fields.
    const text = "4242 (odd) name) T 1 4242 4242 0 -1 4194560 100 0 0 0 1 2 0 0 20 0 1 0 " ++
        "987654 1000 10";
    const stat = stat_parse(text).?;
    try std.testing.expectEqualStrings("odd) name", stat.name);
    try std.testing.expectEqual('T', stat.state);
    try std.testing.expectEqual(987654, stat.start_ticks);

    // The name as the process set it: a backslash and a newline stay one byte each, where
    // /proc/PID/status would escape them, and an empty name is a name.
    const raw = "7 (fifteen_chars\\\n) S 1 7 7 0 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 5 0 0";
    try std.testing.expectEqualStrings("fifteen_chars\\\n", stat_parse(raw).?.name);
    const empty = "7 () S 1 7 7 0 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 5 0 0";
    try std.testing.expectEqualStrings("", stat_parse(empty).?.name);

    // A file ending with a newline right after field 22 parses too.
    const minimal = "7 (n) S 1 7 7 0 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 42\n";
    try std.testing.expectEqual(42, stat_parse(minimal).?.start_ticks);

    // Negative space: too few fields, no name at all, a state of more than one letter, and a
    // name longer than the kernel keeps.
    try std.testing.expectEqual(null, stat_parse("4242 (short) S 1"));
    try std.testing.expectEqual(null, stat_parse("4242 no name"));
    const long_state = "1 (n) SS 1 1 1 0 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 5 0 0";
    try std.testing.expectEqual(null, stat_parse(long_state));
    const long_name = "1 (sixteen_letters_) S 1 1 1 0 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 5 0 0";
    try std.testing.expectEqual(null, stat_parse(long_name));
}

test "directory_open: reads cgroup, status and stat from this test's pinned /proc directory" {
    // Opens this test process's /proc/PID directory descriptor and reads all three files through
    // openat, verifying the pinned read path works end to end.
    const directory_fd = directory_open(linux.getpid()).?;
    defer _ = linux.close(directory_fd);
    try std.testing.expect(cgroup_read_at(directory_fd) != null);
    try std.testing.expect(status_read_at(directory_fd) != null);
    try std.testing.expect(stat_read_at(directory_fd) != null);

    // Prefix read distinguishes an exact-fit buffer from a truncated one; readlink_at reads cwd.
    var full_buffer: [4096]u8 = undefined;
    const full = file_read_prefix_at(directory_fd, "cmdline", &full_buffer).?;
    try std.testing.expect(full.bytes.len > 1);
    try std.testing.expect(!full.truncated);
    var exact_buffer: [4096]u8 = undefined;
    const exact = file_read_prefix_at(directory_fd, "cmdline", exact_buffer[0..full.bytes.len]).?;
    try std.testing.expectEqualSlices(u8, full.bytes, exact.bytes);
    try std.testing.expect(!exact.truncated);
    var short_buffer: [4096]u8 = undefined;
    const short = file_read_prefix_at(
        directory_fd,
        "cmdline",
        short_buffer[0 .. full.bytes.len - 1],
    ).?;
    try std.testing.expectEqualSlices(u8, full.bytes[0 .. full.bytes.len - 1], short.bytes);
    try std.testing.expect(short.truncated);

    var cwd_buffer: [linux.PATH_MAX]u8 = undefined;
    const cwd = readlink_at(directory_fd, "cwd", &cwd_buffer).?;
    try std.testing.expect(cwd.len > 0);
    try std.testing.expectEqual('/', cwd[0]);
}
