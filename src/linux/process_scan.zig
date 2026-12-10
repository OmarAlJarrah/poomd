//! Lists the processes a filter admits, with their sizes, by reading /proc. Nothing here
//! allocates: the caller passes the table, and the directory buffer is static.

const std = @import("std");
const assert = std.debug.assert;
const linux = std.os.linux;

const procfs = @import("procfs.zig");
const process = @import("process.zig");

pub const name_length_max = procfs.name_length_max;

/// A process as one scan saw it.
pub const Process = struct {
    identity: process.Identity,
    /// The memory it holds and the kernel cannot drop: `procfs.Status.size_bytes`.
    size_bytes: u64,
    name_length: u8,
    name: [name_length_max]u8,

    pub fn name_slice(entry: *const Process) []const u8 {
        assert(entry.name_length <= name_length_max);
        return entry.name[0..entry.name_length];
    }
};

/// Which processes a scan admits.
pub const Filter = struct {
    /// Each of the process's user IDs must be this one: not another user's process, nor a
    /// set-user-ID program the user started.
    uid: linux.uid_t,
    /// Never admitted: the scanning process itself.
    pid_own: linux.pid_t,
    /// A process qualifies only when its cgroup v2 path starts with one of these.
    cgroups_admitted: []const []const u8,
    /// Never admitted, matched against the kernel's name, at most 15 characters.
    names_protected: []const []const u8,
    /// When not empty, the cgroup path must also contain this, so that tests touch nothing else.
    cgroup_required: []const u8,
};

pub const AdmittedOptions = struct {
    /// Whether `Filter.names_protected` is enforced: a scan checks it; a restore ignores it so
    /// a process paused before its name was protected stays poomd's to ask about.
    names: enum { checked, ignored },
};

/// The most getdents64 calls for one scan of /proc.
const directory_reads_max = 4096;
/// The most lines /proc/PID/cgroup has: one a hierarchy, on a hybrid system with every
/// cgroup v1 controller mounted.
const cgroup_lines_max = 32;

var directory_buffer: [32 * 1024]u8 align(8) = undefined;
/// What this file's buffer takes, for main to hold poomd's static memory to its limit.
pub const buffers_bytes = @sizeOf(@TypeOf(directory_buffer));

comptime {
    assert(@sizeOf(Process) <= 48);
    assert(directory_buffer.len >= 2 * @sizeOf(linux.dirent64) + 2 * 256);
}

/// Fills `table` with the processes `filter` admits, running ones only, and returns how many:
/// at most the table's length, which bounds the scan.
pub fn scan(filter: *const Filter, table: []Process) u32 {
    assert(table.len > 0);
    assert(table.len <= std.math.maxInt(u32));
    assert(filter.cgroups_admitted.len > 0);

    const opened = linux.open("/proc", .{
        .ACCMODE = .RDONLY,
        .DIRECTORY = true,
        .CLOEXEC = true,
    }, 0);
    if (linux.errno(opened) != .SUCCESS) return 0;
    const fd: linux.fd_t = @intCast(opened);
    defer _ = linux.close(fd);

    var count: u32 = 0;
    for (0..directory_reads_max) |_| {
        const got = linux.getdents64(fd, &directory_buffer, directory_buffer.len);
        if (linux.errno(got) != .SUCCESS) break;
        if (got == 0) break;
        assert(got <= directory_buffer.len);
        count = entries_scan(filter, directory_buffer[0..got], table, count);
        if (count == table.len) break;
    }
    assert(count <= table.len);
    return count;
}

/// Whether the filter admits the process with this identity, whatever its state: for a process
/// stopped already, which a scan skips. Checking the start time too rejects a reused PID.
pub fn admitted(
    filter: *const Filter,
    identity: process.Identity,
    options: AdmittedOptions,
) bool {
    assert(identity.pid > 0);
    var entry: Process = undefined;
    _ = process_read(filter, identity.pid, &entry, options) orelse return false;
    assert(entry.identity.pid == identity.pid);
    assert(entry.name_length > 0);
    return entry.identity.eql(identity);
}

/// Copies `raw` into `output` as valid, printable UTF-8, replacing each byte that is not with
/// '?'. When `raw` is longer than `output`, it stops at a UTF-8 character boundary.
pub fn text_sanitize(raw: []const u8, output: []u8) u32 {
    assert(output.len <= std.math.maxInt(u32));
    const limit = @min(raw.len, output.len);
    var index: usize = 0;
    for (0..limit) |_| {
        if (index >= limit) break;
        const length = std.unicode.utf8ByteSequenceLength(raw[index]) catch 1;
        if (length > 1) {
            if (index + length <= raw.len) {
                const sequence = raw[index..][0..length];
                if (std.unicode.utf8Decode(sequence)) |codepoint| {
                    if (index + length > output.len) break;
                    if (codepoint_printable(codepoint)) {
                        @memcpy(output[index..][0..length], sequence);
                    } else {
                        @memset(output[index..][0..length], '?');
                    }
                    index += length;
                    continue;
                } else |_| {}
            }
        }
        const byte = raw[index];
        output[index] = if (std.ascii.isPrint(byte)) byte else '?';
        index += 1;
    }
    assert(index <= limit);
    assert(std.unicode.utf8ValidateSlice(output[0..index]));
    return @intCast(index);
}

/// The kernel's name for a process, made safe to show and to record: a byte that is not part of
/// valid, printable UTF-8 becomes '?', which keeps the length, and no name at all becomes "?".
/// The kernel keeps 15 bytes of a name, which may cut a character in two; and a process may name
/// itself anything, a newline, control character or markup included.
pub fn name_sanitize(raw: []const u8, name: *[name_length_max]u8) u8 {
    assert(raw.len <= name_length_max);
    if (raw.len == 0) {
        name[0] = '?';
        return 1;
    }
    const length = text_sanitize(raw, name);
    assert(length == raw.len);
    return @intCast(length);
}

/// Whether a multibyte Unicode codepoint is safe to print in a notification and the journal. It
/// rejects the noncharacters, and every codepoint above ASCII that Unicode 16.0 counts as a
/// control (Cc), a format character (Cf) or a line or paragraph separator (Zl, Zp): C1 controls
/// such as 8-bit CSI, bidirectional controls, and characters that print as nothing. Those ranges
/// come from the Unicode version that Python's unicodedata holds:
/// `python3 -c 'import unicodedata as u; print([hex(c) for c in range(128, 0x110000)
/// if u.category(chr(c)) in ("Cc", "Cf", "Zl", "Zp")])'`.
///
/// It rejects as well every codepoint that Unicode 17.0 counts as default-ignorable, which prints
/// as nothing whatever its category: variation selectors, Hangul fillers, the combining grapheme
/// joiner, and the codepoints kept for more of them. Those ranges come from Perl's tables, as
/// start and end-plus-one pairs: `perl -MUnicode::UCD=prop_invlist -e 'printf "%X ", $_ for
/// prop_invlist("Default_Ignorable_Code_Point")'`.
fn codepoint_printable(codepoint: u21) bool {
    assert(codepoint >= 0x80);
    assert(codepoint <= 0x10FFFF);
    return switch (codepoint) {
        0x0080...0x009F => false, // C1 controls (NEL, CSI, ...).
        0x00AD => false, // Soft hyphen.
        0x034F => false, // Combining grapheme joiner.
        0x0600...0x0605 => false, // Arabic number signs.
        0x061C => false, // Arabic letter mark.
        0x06DD => false, // Arabic end of ayah.
        0x070F => false, // Syriac abbreviation mark.
        0x0890...0x0891 => false, // Arabic pound and piastre marks above.
        0x08E2 => false, // Arabic disputed end of ayah.
        0x115F...0x1160 => false, // Hangul choseong and jungseong fillers.
        0x17B4...0x17B5 => false, // Khmer inherent vowels.
        0x180B...0x180F => false, // Mongolian free variation selectors and vowel separator.
        0x200B...0x200F => false, // Zero-width spaces and joiners, directional marks.
        0x2028...0x202E => false, // Line and paragraph separators, bidirectional embeddings.
        // Word joiner, invisible operators, bidirectional isolates, deprecated format characters;
        // 0x2065 is unassigned.
        0x2060...0x206F => false,
        0x3164 => false, // Hangul filler.
        0xFDD0...0xFDEF => false, // Noncharacters.
        0xFE00...0xFE0F => false, // Variation selectors.
        0xFEFF => false, // Byte order mark, or zero-width no-break space.
        0xFFA0 => false, // Halfwidth Hangul filler.
        0xFFF0...0xFFF8 => false, // Unassigned, kept default-ignorable.
        0xFFF9...0xFFFB => false, // Interlinear annotation.
        0x110BD, 0x110CD => false, // Kaithi number signs.
        0x13430...0x1343F => false, // Egyptian hieroglyph format controls.
        0x1BCA0...0x1BCA3 => false, // Shorthand format controls.
        0x1D173...0x1D17A => false, // Musical symbol beams, ties, slurs and phrases.
        // Tags, the variation selectors supplement, and the rest kept default-ignorable.
        0xE0000...0xE0FFF => false,
        else => (codepoint & 0xFFFE) != 0xFFFE, // The noncharacters that end each plane.
    };
}

/// Reads the processes named by one getdents64 batch into `table` after its first `count`
/// entries; returns the new count.
fn entries_scan(filter: *const Filter, entries: []const u8, table: []Process, count: u32) u32 {
    assert(count <= table.len);
    const name_offset = @offsetOf(linux.dirent64, "name");

    var count_new = count;
    var offset: usize = 0;
    for (0..entries.len) |_| {
        if (offset + name_offset >= entries.len) break;
        const record: *align(1) const linux.dirent64 = @ptrCast(&entries[offset]);
        if (record.reclen <= name_offset) return count_new; // Corrupt: it would not advance.
        if (offset + record.reclen > entries.len) return count_new;
        const name_bytes = entries[offset + name_offset .. offset + record.reclen];
        const name = std.mem.sliceTo(name_bytes, 0);
        offset += record.reclen;

        if (name.len == 0) continue;
        if (!std.ascii.isDigit(name[0])) continue;
        const pid = std.fmt.parseInt(linux.pid_t, name, 10) catch continue;
        if (pid <= 0) continue;
        if (pid == filter.pid_own) continue;
        if (count_new == table.len) return count_new;
        // Only running processes: one stopped already, traced or exiting is no candidate.
        const state = process_read(filter, pid, &table[count_new], .{ .names = .checked }) orelse
            continue;
        if (state == .running) count_new += 1;
    }
    assert(count_new >= count);
    assert(count_new <= table.len);
    return count_new;
}

/// Fills `entry` and returns the process's state when `filter` admits `pid`, by its cgroup, its
/// user and, when `options.names` is `.checked`, its name; null when it does not, or cannot be
/// read. After the cheap cgroup pre-check, all three files are read relative to one `/proc/PID`
/// directory descriptor so a reused PID cannot pair one process's cgroup or size with another's
/// identity.
fn process_read(
    filter: *const Filter,
    pid: linux.pid_t,
    entry: *Process,
    options: AdmittedOptions,
) ?process.State {
    assert(pid > 0);
    if (pid == filter.pid_own) return null;

    // Cheapest first: most processes on the system fail the cgroup.
    const cgroup_fast = procfs.cgroup_read(pid) orelse return null;
    if (!cgroup_admitted(filter, cgroup_fast)) return null;

    const directory_fd = procfs.directory_open(pid) orelse return null;
    defer _ = linux.close(directory_fd);
    const cgroup = procfs.cgroup_read_at(directory_fd) orelse return null;
    if (!cgroup_admitted(filter, cgroup)) return null;
    const status = procfs.status_read_at(directory_fd) orelse return null;
    for (status.uids) |uid| {
        if (uid != filter.uid) return null;
    }
    // The name points into procfs's buffer, which the next read reuses: it is copied at once.
    const stat = procfs.stat_read_at(directory_fd) orelse return null;
    entry.* = .{
        .identity = .{ .pid = pid, .start_ticks = stat.start_ticks },
        .size_bytes = status.size_bytes(),
        .name_length = 0,
        .name = undefined,
    };
    entry.name_length = name_sanitize(stat.name, &entry.name);
    switch (options.names) {
        .checked => if (name_protected(filter, entry.name_slice())) return null,
        .ignored => {},
    }

    assert(entry.identity.pid == pid);
    assert(entry.name_length > 0);
    return process.state_from_letter(stat.state);
}

/// The cgroup v2 path in `cgroup_file`, the "0::" line of /proc/PID/cgroup, or null when none.
/// It is the file's only line where cgroup v2 alone is mounted, and one of several on a hybrid
/// system.
fn cgroup_v2_path(cgroup_file: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, cgroup_file, '\n');
    for (0..cgroup_lines_max) |_| {
        const line = lines.next() orelse return null;
        if (std.mem.startsWith(u8, line, "0::")) return line["0::".len..];
    }
    return null;
}

/// Whether the cgroup v2 path in `cgroup_file`, the "0::" line of /proc/PID/cgroup, is admitted.
fn cgroup_admitted(filter: *const Filter, cgroup_file: []const u8) bool {
    assert(filter.cgroups_admitted.len > 0);
    const path = cgroup_v2_path(cgroup_file) orelse return false;
    if (filter.cgroup_required.len > 0) {
        if (std.mem.indexOf(u8, path, filter.cgroup_required) == null) return false;
    }
    for (filter.cgroups_admitted) |prefix| {
        assert(prefix[0] == '/');
        if (std.mem.startsWith(u8, path, prefix)) return true;
    }
    return false;
}

fn name_protected(filter: *const Filter, name: []const u8) bool {
    assert(name.len <= name_length_max);
    for (filter.names_protected) |protected| {
        assert(protected.len > 0);
        assert(protected.len <= name_length_max);
        if (std.mem.eql(u8, name, protected)) return true;
    }
    return false;
}

test cgroup_admitted {
    // A required part, as a test sets it, and an admitted slice, matched on the "0::" line.
    const app_slice = "/user.slice/user-1000.slice/user@1000.service/app.slice/";
    const filter = Filter{
        .uid = 1000,
        .pid_own = 1,
        .cgroups_admitted = &.{app_slice},
        .names_protected = &.{},
        .cgroup_required = "probe",
    };
    try std.testing.expect(cgroup_admitted(&filter, "0::" ++ app_slice ++ "probe-1.scope\n"));
    const hybrid = "12:pids:/user.slice\n1:name=systemd:/x\n0::" ++ app_slice ++ "probe.scope\n";
    try std.testing.expect(cgroup_admitted(&filter, hybrid));

    // Negative space: outside the required cgroup, outside the admitted ones, the admitted path
    // nested deeper inside another slice, and a file without a cgroup v2 line.
    try std.testing.expect(!cgroup_admitted(&filter, "0::" ++ app_slice ++ "firefox.scope\n"));
    const session = "0::/user.slice/user-1000.slice/user@1000.service/session.slice/probe\n";
    try std.testing.expect(!cgroup_admitted(&filter, session));
    const nested = "0::/user.slice/user-1000.slice/user@1000.service/session.slice/x" ++
        app_slice ++ "probe\n";
    try std.testing.expect(!cgroup_admitted(&filter, nested));
    try std.testing.expect(!cgroup_admitted(&filter, "1:name=systemd:" ++ app_slice ++ "probe\n"));
}

test name_sanitize {
    // Names that are fine stay as they are; the rest keep their length, with '?' for each byte
    // that is not valid, printable UTF-8.
    const cases = [_]struct { raw: []const u8, name: []const u8 }{
        .{ .raw = "Isolated Web Co", .name = "Isolated Web Co" },
        .{ .raw = "\xd0\xbf\xd0\xb0", .name = "\xd0\xbf\xd0\xb0" }, // Two Cyrillic letters.
        .{ .raw = "\xd0\xbf\xd0", .name = "\xd0\xbf?" }, // The kernel cut the second in two.
        .{ .raw = "a\xc2\x9bb", .name = "a??b" }, // C1 control: 8-bit CSI.
        .{ .raw = "a\xc2\x85b", .name = "a??b" }, // C1 control: NEL.
        .{ .raw = "a\xe2\x80\xa8b", .name = "a???b" }, // Unicode line separator.
        .{ .raw = "a\xe2\x80\xaeb", .name = "a???b" }, // Right-to-left override.
        .{ .raw = "\xef\xbb\xbfa", .name = "???a" }, // Byte order mark.
        .{ .raw = "\xd8\x80\xdc\x8f", .name = "????" }, // Arabic number sign, Syriac mark.
        .{ .raw = "\xe1\xa0\x8e\xe2\x81\xaa", .name = "??????" }, // Mongolian, deprecated.
        .{ .raw = "\xe2\x81\xaf\xe2\x81\xb0", .name = "???\xe2\x81\xb0" }, // Last, then not.
        .{ .raw = "\xef\xbf\xb9\xef\xbf\xbc", .name = "???\xef\xbf\xbc" }, // Annotation, then not.
        .{ .raw = "\xf3\xa0\x80\x81\xf3\xa0\x81\xbf", .name = "????????" }, // Tags.
        .{ .raw = "\xf0\x9d\x85\xba\xf0\x9d\x85\xbb", .name = "????\xf0\x9d\x85\xbb" }, // Beam.
        .{ .raw = "\xf0\x93\x90\xb0\xf0\x91\x82\xbd", .name = "????????" }, // Hieroglyph, Kaithi.
        // Default-ignorable: five Hangul fillers, a name that would print as nothing.
        .{
            .raw = "\xe3\x85\xa4\xe3\x85\xa4\xe3\x85\xa4\xe3\x85\xa4\xe3\x85\xa4",
            .name = "???????????????",
        },
        .{ .raw = "\xcd\x8f\xef\xb8\x8f", .name = "?????" }, // Grapheme joiner, selector 16.
        .{ .raw = "\xe1\x85\x9f\xef\xbe\xa0", .name = "??????" }, // Choseong, halfwidth fillers.
        .{ .raw = "\xe1\x9e\xb3\xe1\x9e\xb4", .name = "\xe1\x9e\xb3???" }, // Khmer: not, then.
        .{ .raw = "\xe1\xa0\x8b\xe1\xa0\x90", .name = "???\xe1\xa0\x90" }, // Selector, digit.
        .{ .raw = "\xef\xbf\xb0\xf3\xa0\x84\x80", .name = "???????" }, // Kept, selector 17.
        .{ .raw = "a\nb\x7f", .name = "a?b?" },
        .{ .raw = "\xff\xfe", .name = "??" },
        .{ .raw = "", .name = "?" },
    };
    for (cases) |case| {
        var name: [name_length_max]u8 = undefined;
        const length = name_sanitize(case.raw, &name);
        try std.testing.expectEqualStrings(case.name, name[0..length]);
        try std.testing.expect(std.unicode.utf8ValidateSlice(name[0..length]));
    }
}

test text_sanitize {
    // Empty input, strings longer than a process name, control/bidi bytes, and clean truncation at
    // multi-byte UTF-8 boundaries when the output buffer is shorter than the input.
    var buffer: [32]u8 = undefined;
    try std.testing.expectEqual(0, text_sanitize("", &buffer));
    try std.testing.expectEqual(0, text_sanitize("abc", buffer[0..0]));

    const long_len = text_sanitize("firefox\x1b[31m-developer-edition", &buffer);
    try std.testing.expectEqualStrings("firefox?[31m-developer-edition", buffer[0..long_len]);

    // A complete 2-byte Cyrillic letter or 4-byte emoji that would cross `output.len` stops cleanly
    // before it, leaving valid UTF-8 without trailing '?' bytes.
    const cut_two = text_sanitize("a\xd0\xbf", buffer[0..2]);
    try std.testing.expectEqualStrings("a", buffer[0..cut_two]);
    try std.testing.expect(std.unicode.utf8ValidateSlice(buffer[0..cut_two]));

    const cut_four = text_sanitize("a\xf0\x9f\x98\x80", buffer[0..3]);
    try std.testing.expectEqualStrings("a", buffer[0..cut_four]);
    try std.testing.expect(std.unicode.utf8ValidateSlice(buffer[0..cut_four]));

    const cut_first = text_sanitize("\xd0\xbf", buffer[0..1]);
    try std.testing.expectEqual(0, cut_first);

    // An unprintable multi-byte sequence crossing `output.len` stops cleanly too.
    const cut_rlo = text_sanitize("a\xe2\x80\xae", buffer[0..3]);
    try std.testing.expectEqualStrings("a", buffer[0..cut_rlo]);

    // An invalid sequence at the boundary still replaces its invalid lead byte with '?'.
    const cut_invalid = text_sanitize("a\xd0x", buffer[0..2]);
    try std.testing.expectEqualStrings("a?", buffer[0..cut_invalid]);
    try std.testing.expect(std.unicode.utf8ValidateSlice(buffer[0..cut_invalid]));
}

var test_scan_table: [4096]Process = undefined;

test "scan and admitted: find this test's own process, and reject a mismatched start time" {
    // The test process is in some cgroup, of this user: admit its v2 cgroup, find the process
    // among the rest, and verify that `admitted` checks start_ticks as well as PID.
    const pid = linux.getpid();
    const cgroup_file = procfs.cgroup_read(pid).?;
    const cgroup_path = cgroup_v2_path(cgroup_file).?;
    var cgroup_buffer: [linux.PATH_MAX]u8 = undefined;
    const cgroup = cgroup_buffer[0..cgroup_path.len];
    @memcpy(cgroup, cgroup_path);
    const filter = Filter{
        .uid = linux.getuid(),
        .pid_own = if (pid == 1) 2 else 1, // Not this process, so that the scan may admit it.
        .cgroups_admitted = &.{cgroup},
        .names_protected = &.{},
        .cgroup_required = "",
    };
    const count = scan(&filter, &test_scan_table);
    var identity_found: ?process.Identity = null;
    for (test_scan_table[0..count]) |entry| {
        if (entry.identity.pid == pid) identity_found = entry.identity;
    }
    const identity = identity_found.?;
    try std.testing.expect(admitted(&filter, identity, .{ .names = .checked }));
    try std.testing.expect(admitted(&filter, identity, .{ .names = .ignored }));
    const reused = process.Identity{ .pid = pid, .start_ticks = identity.start_ticks + 1 };
    try std.testing.expect(!admitted(&filter, reused, .{ .names = .checked }));
    try std.testing.expect(!admitted(&filter, reused, .{ .names = .ignored }));
}

test "scan and admitted: a protected name is skipped by scan, admitted when names are ignored" {
    // Protect this test process's own sanitized kernel name: `scan` and `admitted(.checked)` must
    // skip it, while `admitted(.ignored)` still admits it and enforces start_ticks, uid, pid_own
    // and cgroup.
    const pid = linux.getpid();
    const cgroup_file = procfs.cgroup_read(pid).?;
    const cgroup_path = cgroup_v2_path(cgroup_file).?;
    var cgroup_buffer: [linux.PATH_MAX]u8 = undefined;
    const cgroup = cgroup_buffer[0..cgroup_path.len];
    @memcpy(cgroup, cgroup_path);

    const stat = procfs.stat_read(pid).?;
    var name_buffer: [name_length_max]u8 = undefined;
    const name_length = name_sanitize(stat.name, &name_buffer);
    const name_own = name_buffer[0..name_length];
    const identity = process.Identity{ .pid = pid, .start_ticks = stat.start_ticks };

    const filter = Filter{
        .uid = linux.getuid(),
        .pid_own = if (pid == 1) 2 else 1,
        .cgroups_admitted = &.{cgroup},
        .names_protected = &.{name_own},
        .cgroup_required = "",
    };
    const count = scan(&filter, &test_scan_table);
    for (test_scan_table[0..count]) |entry| {
        try std.testing.expect(entry.identity.pid != pid);
    }
    try std.testing.expect(!admitted(&filter, identity, .{ .names = .checked }));
    try std.testing.expect(admitted(&filter, identity, .{ .names = .ignored }));

    const reused = process.Identity{ .pid = pid, .start_ticks = identity.start_ticks + 1 };
    try std.testing.expect(!admitted(&filter, reused, .{ .names = .ignored }));

    var filter_own = filter;
    filter_own.pid_own = pid;
    try std.testing.expect(!admitted(&filter_own, identity, .{ .names = .ignored }));

    var filter_uid = filter;
    filter_uid.uid = linux.getuid() +% 1;
    try std.testing.expect(!admitted(&filter_uid, identity, .{ .names = .ignored }));

    var filter_cgroup = filter;
    filter_cgroup.cgroup_required = "cgroup-that-does-not-match-poomd-test";
    try std.testing.expect(!admitted(&filter_cgroup, identity, .{ .names = .ignored }));
}
