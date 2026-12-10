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
        // The kernel's count is input: more than the buffer holds ends the scan, as a failure.
        if (got > directory_buffer.len) break;
        count = entries_scan(filter, directory_buffer[0..got], table, count);
        if (count == table.len) break;
    }
    assert(count <= table.len);
    return count;
}

/// Whether the filter admits the process with this identity, whatever its state: for a process
/// stopped already, which a scan skips. Checking the start time too rejects a reused PID.
pub fn admitted(filter: *const Filter, identity: process.Identity) bool {
    assert(identity.pid > 0);
    var entry: Process = undefined;
    _ = process_read(filter, identity.pid, &entry) orelse return false;
    assert(entry.identity.pid == identity.pid);
    assert(entry.name_length > 0);
    return entry.identity.eql(identity);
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
    var index: usize = 0;
    for (0..raw.len) |_| {
        if (index == raw.len) break;
        const length = std.unicode.utf8ByteSequenceLength(raw[index]) catch 1;
        if (length > 1 and index + length <= raw.len) {
            const sequence = raw[index..][0..length];
            if (std.unicode.utf8Decode(sequence)) |codepoint| {
                if (name_sanitize_codepoint_printable(codepoint)) {
                    @memcpy(name[index..][0..length], sequence);
                } else {
                    @memset(name[index..][0..length], '?');
                }
                index += length;
                continue;
            } else |_| {}
        }
        const byte = raw[index];
        name[index] = if (std.ascii.isPrint(byte)) byte else '?';
        index += 1;
    }
    assert(index == raw.len);
    // Spaces and marks alone would show as no name at all.
    if (name_sanitize_blank(name[0..raw.len])) @memset(name[0..raw.len], '?');
    return @intCast(raw.len);
}

/// Whether a name of valid UTF-8 has only characters that print as space, or as nothing of their
/// own: the marks of `name_marks`, which draw on the character before them. Spaces and marks
/// among others stay, as in "Web Content", or in an "e" followed by its accent.
fn name_sanitize_blank(name: []const u8) bool {
    assert(name.len > 0);
    assert(name.len <= name_length_max);
    var iterator = std.unicode.Utf8View.initUnchecked(name).iterator();
    for (0..name.len) |_| {
        const codepoint = iterator.nextCodepoint() orelse return true;
        switch (codepoint) {
            // Space, no-break spaces, the spaces of set widths, braille blank, ideographic space.
            ' ', 0x00A0, 0x2000...0x200A, 0x202F, 0x205F, 0x2800, 0x3000 => {},
            else => if (!name_sanitize_codepoint_mark(codepoint)) return false,
        }
    }
    // A character takes a byte at least, so the name's length bounds them.
    assert(iterator.nextCodepoint() == null);
    return true;
}

/// Whether a codepoint is one of `name_marks`. The ranges are sorted, so the search ends at the
/// first that starts past it.
fn name_sanitize_codepoint_mark(codepoint: u21) bool {
    assert(codepoint <= 0x10FFFF);
    if (codepoint < name_marks[0][0]) return false;
    for (name_marks) |range| {
        if (codepoint < range[0]) return false;
        if (codepoint <= range[1]) return true;
    }
    return false;
}

/// The nonspacing and enclosing marks (Mn, Me) of Unicode 16.0, as first and last codepoints. A
/// mark has no width of its own and draws on the character before it, so that marks alone show
/// as nothing, or as part of the text before the name. The ranges come from Python's
/// unicodedata, as the printable ranges do, with consecutive codepoints joined:
/// `python3 -c 'import unicodedata as u; print([hex(c) for c in range(128, 0x110000)
/// if u.category(chr(c)) in ("Mn", "Me")])'`.
const name_marks = [_][2]u21{
    .{ 0x0300, 0x036F },   .{ 0x0483, 0x0489 },   .{ 0x0591, 0x05BD },   .{ 0x05BF, 0x05BF },
    .{ 0x05C1, 0x05C2 },   .{ 0x05C4, 0x05C5 },   .{ 0x05C7, 0x05C7 },   .{ 0x0610, 0x061A },
    .{ 0x064B, 0x065F },   .{ 0x0670, 0x0670 },   .{ 0x06D6, 0x06DC },   .{ 0x06DF, 0x06E4 },
    .{ 0x06E7, 0x06E8 },   .{ 0x06EA, 0x06ED },   .{ 0x0711, 0x0711 },   .{ 0x0730, 0x074A },
    .{ 0x07A6, 0x07B0 },   .{ 0x07EB, 0x07F3 },   .{ 0x07FD, 0x07FD },   .{ 0x0816, 0x0819 },
    .{ 0x081B, 0x0823 },   .{ 0x0825, 0x0827 },   .{ 0x0829, 0x082D },   .{ 0x0859, 0x085B },
    .{ 0x0897, 0x089F },   .{ 0x08CA, 0x08E1 },   .{ 0x08E3, 0x0902 },   .{ 0x093A, 0x093A },
    .{ 0x093C, 0x093C },   .{ 0x0941, 0x0948 },   .{ 0x094D, 0x094D },   .{ 0x0951, 0x0957 },
    .{ 0x0962, 0x0963 },   .{ 0x0981, 0x0981 },   .{ 0x09BC, 0x09BC },   .{ 0x09C1, 0x09C4 },
    .{ 0x09CD, 0x09CD },   .{ 0x09E2, 0x09E3 },   .{ 0x09FE, 0x09FE },   .{ 0x0A01, 0x0A02 },
    .{ 0x0A3C, 0x0A3C },   .{ 0x0A41, 0x0A42 },   .{ 0x0A47, 0x0A48 },   .{ 0x0A4B, 0x0A4D },
    .{ 0x0A51, 0x0A51 },   .{ 0x0A70, 0x0A71 },   .{ 0x0A75, 0x0A75 },   .{ 0x0A81, 0x0A82 },
    .{ 0x0ABC, 0x0ABC },   .{ 0x0AC1, 0x0AC5 },   .{ 0x0AC7, 0x0AC8 },   .{ 0x0ACD, 0x0ACD },
    .{ 0x0AE2, 0x0AE3 },   .{ 0x0AFA, 0x0AFF },   .{ 0x0B01, 0x0B01 },   .{ 0x0B3C, 0x0B3C },
    .{ 0x0B3F, 0x0B3F },   .{ 0x0B41, 0x0B44 },   .{ 0x0B4D, 0x0B4D },   .{ 0x0B55, 0x0B56 },
    .{ 0x0B62, 0x0B63 },   .{ 0x0B82, 0x0B82 },   .{ 0x0BC0, 0x0BC0 },   .{ 0x0BCD, 0x0BCD },
    .{ 0x0C00, 0x0C00 },   .{ 0x0C04, 0x0C04 },   .{ 0x0C3C, 0x0C3C },   .{ 0x0C3E, 0x0C40 },
    .{ 0x0C46, 0x0C48 },   .{ 0x0C4A, 0x0C4D },   .{ 0x0C55, 0x0C56 },   .{ 0x0C62, 0x0C63 },
    .{ 0x0C81, 0x0C81 },   .{ 0x0CBC, 0x0CBC },   .{ 0x0CBF, 0x0CBF },   .{ 0x0CC6, 0x0CC6 },
    .{ 0x0CCC, 0x0CCD },   .{ 0x0CE2, 0x0CE3 },   .{ 0x0D00, 0x0D01 },   .{ 0x0D3B, 0x0D3C },
    .{ 0x0D41, 0x0D44 },   .{ 0x0D4D, 0x0D4D },   .{ 0x0D62, 0x0D63 },   .{ 0x0D81, 0x0D81 },
    .{ 0x0DCA, 0x0DCA },   .{ 0x0DD2, 0x0DD4 },   .{ 0x0DD6, 0x0DD6 },   .{ 0x0E31, 0x0E31 },
    .{ 0x0E34, 0x0E3A },   .{ 0x0E47, 0x0E4E },   .{ 0x0EB1, 0x0EB1 },   .{ 0x0EB4, 0x0EBC },
    .{ 0x0EC8, 0x0ECE },   .{ 0x0F18, 0x0F19 },   .{ 0x0F35, 0x0F35 },   .{ 0x0F37, 0x0F37 },
    .{ 0x0F39, 0x0F39 },   .{ 0x0F71, 0x0F7E },   .{ 0x0F80, 0x0F84 },   .{ 0x0F86, 0x0F87 },
    .{ 0x0F8D, 0x0F97 },   .{ 0x0F99, 0x0FBC },   .{ 0x0FC6, 0x0FC6 },   .{ 0x102D, 0x1030 },
    .{ 0x1032, 0x1037 },   .{ 0x1039, 0x103A },   .{ 0x103D, 0x103E },   .{ 0x1058, 0x1059 },
    .{ 0x105E, 0x1060 },   .{ 0x1071, 0x1074 },   .{ 0x1082, 0x1082 },   .{ 0x1085, 0x1086 },
    .{ 0x108D, 0x108D },   .{ 0x109D, 0x109D },   .{ 0x135D, 0x135F },   .{ 0x1712, 0x1714 },
    .{ 0x1732, 0x1733 },   .{ 0x1752, 0x1753 },   .{ 0x1772, 0x1773 },   .{ 0x17B4, 0x17B5 },
    .{ 0x17B7, 0x17BD },   .{ 0x17C6, 0x17C6 },   .{ 0x17C9, 0x17D3 },   .{ 0x17DD, 0x17DD },
    .{ 0x180B, 0x180D },   .{ 0x180F, 0x180F },   .{ 0x1885, 0x1886 },   .{ 0x18A9, 0x18A9 },
    .{ 0x1920, 0x1922 },   .{ 0x1927, 0x1928 },   .{ 0x1932, 0x1932 },   .{ 0x1939, 0x193B },
    .{ 0x1A17, 0x1A18 },   .{ 0x1A1B, 0x1A1B },   .{ 0x1A56, 0x1A56 },   .{ 0x1A58, 0x1A5E },
    .{ 0x1A60, 0x1A60 },   .{ 0x1A62, 0x1A62 },   .{ 0x1A65, 0x1A6C },   .{ 0x1A73, 0x1A7C },
    .{ 0x1A7F, 0x1A7F },   .{ 0x1AB0, 0x1ACE },   .{ 0x1B00, 0x1B03 },   .{ 0x1B34, 0x1B34 },
    .{ 0x1B36, 0x1B3A },   .{ 0x1B3C, 0x1B3C },   .{ 0x1B42, 0x1B42 },   .{ 0x1B6B, 0x1B73 },
    .{ 0x1B80, 0x1B81 },   .{ 0x1BA2, 0x1BA5 },   .{ 0x1BA8, 0x1BA9 },   .{ 0x1BAB, 0x1BAD },
    .{ 0x1BE6, 0x1BE6 },   .{ 0x1BE8, 0x1BE9 },   .{ 0x1BED, 0x1BED },   .{ 0x1BEF, 0x1BF1 },
    .{ 0x1C2C, 0x1C33 },   .{ 0x1C36, 0x1C37 },   .{ 0x1CD0, 0x1CD2 },   .{ 0x1CD4, 0x1CE0 },
    .{ 0x1CE2, 0x1CE8 },   .{ 0x1CED, 0x1CED },   .{ 0x1CF4, 0x1CF4 },   .{ 0x1CF8, 0x1CF9 },
    .{ 0x1DC0, 0x1DFF },   .{ 0x20D0, 0x20F0 },   .{ 0x2CEF, 0x2CF1 },   .{ 0x2D7F, 0x2D7F },
    .{ 0x2DE0, 0x2DFF },   .{ 0x302A, 0x302D },   .{ 0x3099, 0x309A },   .{ 0xA66F, 0xA672 },
    .{ 0xA674, 0xA67D },   .{ 0xA69E, 0xA69F },   .{ 0xA6F0, 0xA6F1 },   .{ 0xA802, 0xA802 },
    .{ 0xA806, 0xA806 },   .{ 0xA80B, 0xA80B },   .{ 0xA825, 0xA826 },   .{ 0xA82C, 0xA82C },
    .{ 0xA8C4, 0xA8C5 },   .{ 0xA8E0, 0xA8F1 },   .{ 0xA8FF, 0xA8FF },   .{ 0xA926, 0xA92D },
    .{ 0xA947, 0xA951 },   .{ 0xA980, 0xA982 },   .{ 0xA9B3, 0xA9B3 },   .{ 0xA9B6, 0xA9B9 },
    .{ 0xA9BC, 0xA9BD },   .{ 0xA9E5, 0xA9E5 },   .{ 0xAA29, 0xAA2E },   .{ 0xAA31, 0xAA32 },
    .{ 0xAA35, 0xAA36 },   .{ 0xAA43, 0xAA43 },   .{ 0xAA4C, 0xAA4C },   .{ 0xAA7C, 0xAA7C },
    .{ 0xAAB0, 0xAAB0 },   .{ 0xAAB2, 0xAAB4 },   .{ 0xAAB7, 0xAAB8 },   .{ 0xAABE, 0xAABF },
    .{ 0xAAC1, 0xAAC1 },   .{ 0xAAEC, 0xAAED },   .{ 0xAAF6, 0xAAF6 },   .{ 0xABE5, 0xABE5 },
    .{ 0xABE8, 0xABE8 },   .{ 0xABED, 0xABED },   .{ 0xFB1E, 0xFB1E },   .{ 0xFE00, 0xFE0F },
    .{ 0xFE20, 0xFE2F },   .{ 0x101FD, 0x101FD }, .{ 0x102E0, 0x102E0 }, .{ 0x10376, 0x1037A },
    .{ 0x10A01, 0x10A03 }, .{ 0x10A05, 0x10A06 }, .{ 0x10A0C, 0x10A0F }, .{ 0x10A38, 0x10A3A },
    .{ 0x10A3F, 0x10A3F }, .{ 0x10AE5, 0x10AE6 }, .{ 0x10D24, 0x10D27 }, .{ 0x10D69, 0x10D6D },
    .{ 0x10EAB, 0x10EAC }, .{ 0x10EFC, 0x10EFF }, .{ 0x10F46, 0x10F50 }, .{ 0x10F82, 0x10F85 },
    .{ 0x11001, 0x11001 }, .{ 0x11038, 0x11046 }, .{ 0x11070, 0x11070 }, .{ 0x11073, 0x11074 },
    .{ 0x1107F, 0x11081 }, .{ 0x110B3, 0x110B6 }, .{ 0x110B9, 0x110BA }, .{ 0x110C2, 0x110C2 },
    .{ 0x11100, 0x11102 }, .{ 0x11127, 0x1112B }, .{ 0x1112D, 0x11134 }, .{ 0x11173, 0x11173 },
    .{ 0x11180, 0x11181 }, .{ 0x111B6, 0x111BE }, .{ 0x111C9, 0x111CC }, .{ 0x111CF, 0x111CF },
    .{ 0x1122F, 0x11231 }, .{ 0x11234, 0x11234 }, .{ 0x11236, 0x11237 }, .{ 0x1123E, 0x1123E },
    .{ 0x11241, 0x11241 }, .{ 0x112DF, 0x112DF }, .{ 0x112E3, 0x112EA }, .{ 0x11300, 0x11301 },
    .{ 0x1133B, 0x1133C }, .{ 0x11340, 0x11340 }, .{ 0x11366, 0x1136C }, .{ 0x11370, 0x11374 },
    .{ 0x113BB, 0x113C0 }, .{ 0x113CE, 0x113CE }, .{ 0x113D0, 0x113D0 }, .{ 0x113D2, 0x113D2 },
    .{ 0x113E1, 0x113E2 }, .{ 0x11438, 0x1143F }, .{ 0x11442, 0x11444 }, .{ 0x11446, 0x11446 },
    .{ 0x1145E, 0x1145E }, .{ 0x114B3, 0x114B8 }, .{ 0x114BA, 0x114BA }, .{ 0x114BF, 0x114C0 },
    .{ 0x114C2, 0x114C3 }, .{ 0x115B2, 0x115B5 }, .{ 0x115BC, 0x115BD }, .{ 0x115BF, 0x115C0 },
    .{ 0x115DC, 0x115DD }, .{ 0x11633, 0x1163A }, .{ 0x1163D, 0x1163D }, .{ 0x1163F, 0x11640 },
    .{ 0x116AB, 0x116AB }, .{ 0x116AD, 0x116AD }, .{ 0x116B0, 0x116B5 }, .{ 0x116B7, 0x116B7 },
    .{ 0x1171D, 0x1171D }, .{ 0x1171F, 0x1171F }, .{ 0x11722, 0x11725 }, .{ 0x11727, 0x1172B },
    .{ 0x1182F, 0x11837 }, .{ 0x11839, 0x1183A }, .{ 0x1193B, 0x1193C }, .{ 0x1193E, 0x1193E },
    .{ 0x11943, 0x11943 }, .{ 0x119D4, 0x119D7 }, .{ 0x119DA, 0x119DB }, .{ 0x119E0, 0x119E0 },
    .{ 0x11A01, 0x11A0A }, .{ 0x11A33, 0x11A38 }, .{ 0x11A3B, 0x11A3E }, .{ 0x11A47, 0x11A47 },
    .{ 0x11A51, 0x11A56 }, .{ 0x11A59, 0x11A5B }, .{ 0x11A8A, 0x11A96 }, .{ 0x11A98, 0x11A99 },
    .{ 0x11C30, 0x11C36 }, .{ 0x11C38, 0x11C3D }, .{ 0x11C3F, 0x11C3F }, .{ 0x11C92, 0x11CA7 },
    .{ 0x11CAA, 0x11CB0 }, .{ 0x11CB2, 0x11CB3 }, .{ 0x11CB5, 0x11CB6 }, .{ 0x11D31, 0x11D36 },
    .{ 0x11D3A, 0x11D3A }, .{ 0x11D3C, 0x11D3D }, .{ 0x11D3F, 0x11D45 }, .{ 0x11D47, 0x11D47 },
    .{ 0x11D90, 0x11D91 }, .{ 0x11D95, 0x11D95 }, .{ 0x11D97, 0x11D97 }, .{ 0x11EF3, 0x11EF4 },
    .{ 0x11F00, 0x11F01 }, .{ 0x11F36, 0x11F3A }, .{ 0x11F40, 0x11F40 }, .{ 0x11F42, 0x11F42 },
    .{ 0x11F5A, 0x11F5A }, .{ 0x13440, 0x13440 }, .{ 0x13447, 0x13455 }, .{ 0x1611E, 0x16129 },
    .{ 0x1612D, 0x1612F }, .{ 0x16AF0, 0x16AF4 }, .{ 0x16B30, 0x16B36 }, .{ 0x16F4F, 0x16F4F },
    .{ 0x16F8F, 0x16F92 }, .{ 0x16FE4, 0x16FE4 }, .{ 0x1BC9D, 0x1BC9E }, .{ 0x1CF00, 0x1CF2D },
    .{ 0x1CF30, 0x1CF46 }, .{ 0x1D167, 0x1D169 }, .{ 0x1D17B, 0x1D182 }, .{ 0x1D185, 0x1D18B },
    .{ 0x1D1AA, 0x1D1AD }, .{ 0x1D242, 0x1D244 }, .{ 0x1DA00, 0x1DA36 }, .{ 0x1DA3B, 0x1DA6C },
    .{ 0x1DA75, 0x1DA75 }, .{ 0x1DA84, 0x1DA84 }, .{ 0x1DA9B, 0x1DA9F }, .{ 0x1DAA1, 0x1DAAF },
    .{ 0x1E000, 0x1E006 }, .{ 0x1E008, 0x1E018 }, .{ 0x1E01B, 0x1E021 }, .{ 0x1E023, 0x1E024 },
    .{ 0x1E026, 0x1E02A }, .{ 0x1E08F, 0x1E08F }, .{ 0x1E130, 0x1E136 }, .{ 0x1E2AE, 0x1E2AE },
    .{ 0x1E2EC, 0x1E2EF }, .{ 0x1E4EC, 0x1E4EF }, .{ 0x1E5EE, 0x1E5EF }, .{ 0x1E8D0, 0x1E8D6 },
    .{ 0x1E944, 0x1E94A }, .{ 0xE0100, 0xE01EF },
};

comptime {
    // A few branches a range, for each of them.
    @setEvalBranchQuota(4 * name_marks.len);
    // ASCII holds no mark, so that the lookup returns at once for an ASCII name.
    assert(name_marks[0][0] > 0x7F);
    assert(name_marks[name_marks.len - 1][1] <= 0x10FFFF);
    for (name_marks, 0..) |range, index| {
        assert(range[0] <= range[1]);
        // Sorted and apart, which the lookup's early end needs; joined, no two ranges touch.
        if (index > 0) assert(name_marks[index - 1][1] + 1 < range[0]);
    }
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
fn name_sanitize_codepoint_printable(codepoint: u21) bool {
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
        const state = process_read(filter, pid, &table[count_new]) orelse continue;
        if (state == .running) count_new += 1;
    }
    assert(count_new >= count);
    assert(count_new <= table.len);
    return count_new;
}

/// Fills `entry` and returns the process's state when `filter` admits `pid`, by its cgroup, its
/// user and its name; null when it does not, or cannot be read. After the cheap cgroup pre-check,
/// all three files are read relative to one `/proc/PID` directory descriptor so a reused PID
/// cannot pair one process's cgroup or size with another's identity.
fn process_read(filter: *const Filter, pid: linux.pid_t, entry: *Process) ?process.State {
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
    if (name_protected(filter, entry.name_slice())) return null;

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
    // that is not valid, printable UTF-8, or for every byte of a name of spaces and marks alone.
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
        // Spaces alone print as nothing, of any width; among other characters, they stay.
        .{ .raw = "               ", .name = "???????????????" },
        .{
            .raw = "\xe3\x80\x80\xe3\x80\x80\xe3\x80\x80\xe3\x80\x80\xe3\x80\x80",
            .name = "???????????????",
        },
        .{ .raw = "\xe2\xa0\x80\xc2\xa0 ", .name = "??????" }, // Braille blank, no-break space.
        .{ .raw = " \xc2\xa0x", .name = " \xc2\xa0x" },
        // Marks alone print as nothing of their own, after a space too; after a letter, they stay.
        // Seven combining acute accents.
        .{
            .raw = "\xcc\x81\xcc\x81\xcc\x81\xcc\x81\xcc\x81\xcc\x81\xcc\x81",
            .name = "??????????????",
        },
        // Three combining enclosing circles.
        .{ .raw = "\xe2\x83\x9d\xe2\x83\x9d\xe2\x83\x9d", .name = "?????????" },
        .{ .raw = " \xcc\x80\xcd\xaf", .name = "?????" }, // The first range's ends.
        .{ .raw = "\xf0\x9e\xa5\x8a\xf0\x9e\x8b\xac", .name = "????????" }, // Adlam, Wancho.
        .{ .raw = "e\xcc\x81", .name = "e\xcc\x81" }, // An "e" with its accent.
        .{ .raw = "\xcc\x81a", .name = "\xcc\x81a" }, // A mark, then a letter.
        .{ .raw = "\xcb\xbf\xcc\x80", .name = "\xcb\xbf\xcc\x80" }, // Before the first range.
        .{ .raw = "\xcc\x80\xcd\xb0", .name = "\xcc\x80\xcd\xb0" }, // After it: heta.
        // Adlam's nukta, a mark, then its nasalization mark, a modifier letter, which shows.
        .{
            .raw = "\xf0\x9e\xa5\x8a\xf0\x9e\xa5\x8b",
            .name = "\xf0\x9e\xa5\x8a\xf0\x9e\xa5\x8b",
        },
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
    try std.testing.expect(admitted(&filter, identity));
    const reused = process.Identity{ .pid = pid, .start_ticks = identity.start_ticks + 1 };
    try std.testing.expect(!admitted(&filter, reused));
}
