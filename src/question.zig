//! The question poomd asks about a group of paused processes: its text, its choices, and the
//! answers they give.

const std = @import("std");
const assert = std.debug.assert;

const procfs = @import("linux/procfs.zig");
const Process = @import("linux/process_scan.zig").Process;
const name_length_max = @import("linux/process_scan.zig").name_length_max;

pub const Answer = enum { kill, @"resume", monitor };

/// The most members one question asks about, matching the daemon's pause table.
pub const members_max = 16;

/// A button of the question. The notification server reports a press by the button's key,
/// which is the answer's name.
pub const Choice = struct {
    answer: Answer,
    label: [:0]const u8,
};

/// The buttons for a question about one process, in the order of the answers.
pub const choices_single = [_]Choice{
    .{ .answer = .kill, .label = "Kill it" },
    .{ .answer = .@"resume", .label = "Resume" },
    .{ .answer = .monitor, .label = "Open System Monitor" },
};

/// The buttons for a question about a group of more than one process.
pub const choices_group = [_]Choice{
    .{ .answer = .kill, .label = "Kill all" },
    .{ .answer = .@"resume", .label = "Resume all" },
    .{ .answer = .monitor, .label = "Open System Monitor" },
};

pub const Text = struct {
    summary: [:0]const u8,
    body: [:0]const u8,
};

pub const Growth = struct {
    bytes: u64,
    within_ms: u64,
};

/// What the daemon knows of one paused member when asking about its group.
pub const Subject = struct {
    process: Process,
    /// Null for a pause restored after a restart.
    growth: ?Growth,
    /// Whether the process was seen stopped, after which running again means someone resumed it.
    stopped_seen: bool,
};

/// What desktop.zig read of one member from /proc, made safe. An empty slice is unknown.
pub const Description = struct {
    command: []const u8,
    directory: []const u8,
    application: []const u8,

    pub const empty = Description{ .command = "", .directory = "", .application = "" };
};

pub const Buffers = struct {
    summary: [summary_length_max + 1]u8,
    body: [body_length_max + 1]u8,
    name_escaped: [name_escaped_length_max]u8,
};

/// The summary is plain text. The body is markup to a server that says "body-markup", as
/// Plasma does, so the name in it is escaped.
const summary_single_format = "Paused {s}";
const summary_group_format = "Paused {d} {s} processes";
const line_growth_format = "{s} (PID {d}): grew {s} within {d}.{d} s, to {s}.";
const line_restored_format = "{s} (PID {d}): {s}, paused before poomd restarted.";
const line_memory_format = "\n{d}% of RAM ({s}) is available.";
const line_closing_single = "\nIt is paused, and keeps its memory until you choose.";
const line_closing_group = "\nThey are paused, and keep their memory until you choose.";
const mib = 1024 * 1024;
const gib = 1024 * mib;
const pid_digits_max = std.fmt.comptimePrint("{d}", .{std.math.maxInt(std.os.linux.pid_t)}).len;
const count_digits_max = std.fmt.comptimePrint("{d}", .{members_max}).len;
const percent_digits_max = "100".len;

/// The longest formatted size, at the largest u64.
pub const size_length_max = length: {
    const largest = size_gib(std.math.maxInt(u64));
    break :length std.fmt.comptimePrint("{d}.{d} GiB", .{ largest.whole, largest.tenth }).len;
};

/// The longest formatted span in tenths of a second, at the largest u64.
const span_length_max = length: {
    const largest = span_tenths(std.math.maxInt(u64));
    break :length std.fmt.comptimePrint("{d}.{d}", .{ largest.whole, largest.tenth }).len;
};

/// "&amp;", the longest that one byte of a name becomes when escaped.
const entity_length_max = "&amp;".len;
const name_escaped_length_max = name_length_max * entity_length_max;

/// The longest texts: the formats with the longest name, widest PID, largest sizes and span,
/// and the most members in one group.
const summary_single_length_max = summary_single_format.len - "{s}".len + name_length_max;
const summary_group_length_max = summary_group_format.len - "{d}{s}".len +
    count_digits_max + name_length_max;
const summary_length_max = @max(summary_single_length_max, summary_group_length_max);

const line_growth_length_max = line_growth_format.len - "{s}{d}{s}{d}.{d}{s}".len +
    name_escaped_length_max + pid_digits_max + size_length_max + span_length_max + size_length_max;
const line_restored_length_max = line_restored_format.len - "{s}{d}{s}".len +
    name_escaped_length_max + pid_digits_max + size_length_max;
const line_member_length_max: usize = @max(line_growth_length_max, line_restored_length_max);
const line_memory_length_max = line_memory_format.len - "{d}{s}".len +
    percent_digits_max + size_length_max;
const line_closing_length_max: usize = @max(line_closing_single.len, line_closing_group.len);
const body_length_max: usize = members_max * line_member_length_max + (members_max - 1) +
    line_memory_length_max + line_closing_length_max;

comptime {
    // One button for each answer, in the order of the answers, for both single and group menus.
    for ([_][]const Choice{ &choices_single, &choices_group }) |menu| {
        assert(menu.len == std.enums.values(Answer).len);
        for (menu, 0..) |choice, index| assert(@backingInt(choice.answer) == index);
    }
    assert(size_length_max >= "1023 MiB".len);
    assert(span_length_max >= "0.1".len);
    assert(pid_digits_max == 10);
}

/// The answer a button's key gives, or null for another key, such as the server's "default".
pub fn answer_parse(key: []const u8) ?Answer {
    return std.meta.stringToEnum(Answer, key);
}

/// The question's text about `subjects`, written into `buffers`, which hold the longest.
pub fn text_write(subjects: []const Subject, memory: ?procfs.Memory, buffers: *Buffers) Text {
    assert(subjects.len > 0);
    assert(subjects.len <= members_max);
    const name = subjects[0].process.name_slice();
    assert(name.len > 0);
    for (subjects) |*subject| {
        assert(subject.process.identity.pid > 0);
        assert(std.mem.eql(u8, subject.process.name_slice(), name));
    }

    const name_escaped = markup_escape(name, &buffers.name_escaped);
    const summary = if (subjects.len == 1)
        std.mem.printSentinel(&buffers.summary, summary_single_format, .{name}, 0) catch unreachable
    else
        std.mem.printSentinel(&buffers.summary, summary_group_format, .{
            subjects.len, name,
        }, 0) catch unreachable;
    const body = body_write(subjects, name_escaped, memory, &buffers.body);
    assert(summary.len > 0);
    assert(body.len > 0);
    return .{ .summary = summary, .body = body };
}

fn body_write(
    subjects: []const Subject,
    name_escaped: []const u8,
    memory: ?procfs.Memory,
    buffer: *[body_length_max + 1]u8,
) [:0]const u8 {
    assert(subjects.len > 0);
    assert(name_escaped.len > 0);
    assert(name_escaped.len <= name_escaped_length_max);

    var length: usize = 0;
    for (subjects, 0..) |*subject, index| {
        if (index > 0) {
            buffer[length] = '\n';
            length += 1;
        }
        length += member_line_write(subject, name_escaped, buffer[length..]).len;
    }
    if (memory) |reading| {
        var available_buffer: [size_length_max]u8 = undefined;
        const available = size_format(reading.ram_bytes_available, &available_buffer);
        const line = std.fmt.bufPrint(buffer[length..], line_memory_format, .{
            available_percent(reading), available,
        }) catch unreachable;
        length += line.len;
    }
    const closing: []const u8 = if (subjects.len == 1) line_closing_single else line_closing_group;
    assert(length + closing.len <= body_length_max);
    @memcpy(buffer[length..][0..closing.len], closing);
    length += closing.len;
    buffer[length] = 0;
    return buffer[0..length :0];
}

fn member_line_write(
    subject: *const Subject,
    name_escaped: []const u8,
    buffer: []u8,
) []const u8 {
    assert(subject.process.identity.pid > 0);
    assert(buffer.len >= line_member_length_max);

    var size_buffer: [size_length_max]u8 = undefined;
    const size = size_format(subject.process.size_bytes, &size_buffer);
    const line = if (subject.growth) |growth| line: {
        var growth_buffer: [size_length_max]u8 = undefined;
        const grew = size_format(growth.bytes, &growth_buffer);
        const span = span_tenths(growth.within_ms);
        break :line std.fmt.bufPrint(buffer, line_growth_format, .{
            name_escaped, subject.process.identity.pid, grew, span.whole, span.tenth, size,
        }) catch unreachable;
    } else std.fmt.bufPrint(buffer, line_restored_format, .{
        name_escaped, subject.process.identity.pid, size,
    }) catch unreachable;
    assert(line.len <= line_member_length_max);
    return line;
}

/// `text` with the characters that markup reads as its own, '&', '<' and '>', as entities.
fn markup_escape(text: []const u8, buffer: *[name_escaped_length_max]u8) []const u8 {
    assert(text.len <= name_length_max);
    var length: usize = 0;
    for (text) |character| {
        const entity: []const u8 = switch (character) {
            '&' => "&amp;",
            '<' => "&lt;",
            '>' => "&gt;",
            else => {
                buffer[length] = character;
                length += 1;
                continue;
            },
        };
        assert(entity.len <= entity_length_max);
        @memcpy(buffer[length..][0..entity.len], entity);
        length += entity.len;
    }
    assert(length >= text.len);
    assert(length <= name_escaped_length_max);
    return buffer[0..length];
}

/// MiB under 1 GiB, GiB with one decimal from there, rounded down.
pub fn size_format(bytes: u64, buffer: *[size_length_max]u8) []const u8 {
    const formatted = if (bytes < gib)
        std.fmt.bufPrint(buffer, "{d} MiB", .{@divFloor(bytes, mib)}) catch unreachable
    else formatted: {
        const size = size_gib(bytes);
        break :formatted std.fmt.bufPrint(buffer, "{d}.{d} GiB", .{
            size.whole, size.tenth,
        }) catch unreachable;
    };
    assert(formatted.len > 0);
    assert(formatted.len <= size_length_max);
    return formatted;
}

/// Bytes in GiB, rounded down to a tenth.
fn size_gib(bytes: u64) struct { whole: u64, tenth: u64 } {
    // In 128 bits, since ten times the largest u64 overflows it; gib / 10 would not be exact.
    const tenths: u64 = @intCast(@divFloor(@as(u128, bytes) * 10, gib));
    const whole = @divFloor(tenths, 10);
    const tenth = tenths % 10;
    assert(tenth < 10);
    assert(whole * gib <= bytes);
    return .{ .whole = whole, .tenth = tenth };
}

/// Milliseconds in tenths of a second, rounded up and at least 0.1 s so "within" stays true.
fn span_tenths(within_ms: u64) struct { whole: u64, tenth: u64 } {
    const tenths = @max(1, @divFloor(within_ms, 100) + @intFromBool(within_ms % 100 != 0));
    const whole = @divFloor(tenths, 10);
    const tenth = tenths % 10;
    assert(tenth < 10);
    assert(tenths >= 1);
    return .{ .whole = whole, .tenth = tenth };
}

/// Available RAM as a whole percent of total RAM, rounded down.
fn available_percent(memory: procfs.Memory) u32 {
    assert(memory.ram_bytes_total > 0);
    assert(memory.ram_bytes_available <= memory.ram_bytes_total);
    const scaled = @as(u128, memory.ram_bytes_available) * 100;
    const percent: u32 = @intCast(@divFloor(scaled, memory.ram_bytes_total));
    assert(percent <= 100);
    return percent;
}

test answer_parse {
    try std.testing.expectEqual(.kill, answer_parse("kill").?);
    try std.testing.expectEqual(.@"resume", answer_parse("resume").?);
    try std.testing.expectEqual(.monitor, answer_parse("monitor").?);
    // Negative space: the server's default action, another case, and nothing.
    try std.testing.expectEqual(null, answer_parse("default"));
    try std.testing.expectEqual(null, answer_parse("Kill"));
    try std.testing.expectEqual(null, answer_parse(""));
}

fn process_test(name: []const u8, pid: i32, size_bytes: u64) Process {
    assert(name.len <= name_length_max);
    var entry = Process{
        .identity = .{ .pid = pid, .start_ticks = 1 },
        .size_bytes = size_bytes,
        .name_length = @intCast(name.len),
        .name = @splat(0),
    };
    @memcpy(entry.name[0..name.len], name);
    return entry;
}

test text_write {
    // A fresh single pause states its growth, window span, size, and current available RAM.
    const memory = procfs.Memory{
        .ram_bytes_total = 32 * gib,
        .ram_bytes_available = 3 * gib - 1,
        .swap_bytes_free = 0,
    };
    const growth_bytes = 1 * gib + (8 * gib + 9) / 10;
    const size_bytes = 4 * gib + (1 * gib + 9) / 10;
    var subject = Subject{
        .process = process_test("node", 4242, size_bytes),
        .growth = .{ .bytes = growth_bytes, .within_ms = 6500 },
        .stopped_seen = false,
    };
    var buffers: Buffers = undefined;
    const text = text_write(&.{subject}, memory, &buffers);
    try std.testing.expectEqualStrings("Paused node", text.summary);
    const expected =
        "node (PID 4242): grew 1.8 GiB within 6.5 s, to 4.1 GiB.\n" ++
        "9% of RAM (2.9 GiB) is available.\n" ++
        "It is paused, and keeps its memory until you choose.";
    try std.testing.expectEqualStrings(expected, text.body);

    // Small growth stays in MiB, spans under 0.1 s clamp to 0.1 s, and partial tenths round up.
    const span_cases = [_]struct { within_ms: u64, expected: []const u8 }{
        .{ .within_ms = 0, .expected = "grew 32 MiB within 0.1 s, to 64 MiB." },
        .{ .within_ms = 1, .expected = "grew 32 MiB within 0.1 s, to 64 MiB." },
        .{ .within_ms = 99, .expected = "grew 32 MiB within 0.1 s, to 64 MiB." },
        .{ .within_ms = 100, .expected = "grew 32 MiB within 0.1 s, to 64 MiB." },
        .{ .within_ms = 101, .expected = "grew 32 MiB within 0.2 s, to 64 MiB." },
    };
    subject.process.size_bytes = 64 * mib;
    for (span_cases) |case| {
        subject.growth = .{ .bytes = 32 * mib, .within_ms = case.within_ms };
        const body = text_write(&.{subject}, memory, &buffers).body;
        try std.testing.expect(std.mem.indexOf(u8, body, case.expected) != null);
        try std.testing.expect(std.mem.indexOf(u8, body, "0.0 s") == null);
        try std.testing.expect(std.mem.indexOf(u8, body, "0.0 GiB") == null);
    }

    // Restored pauses omit growth and state they were paused before poomd restarted.
    subject.process.size_bytes = size_bytes;
    subject.growth = null;
    const restored = text_write(&.{subject}, memory, &buffers).body;
    try std.testing.expect(std.mem.startsWith(
        u8,
        restored,
        "node (PID 4242): 4.1 GiB, paused before poomd restarted.\n",
    ));
    try std.testing.expect(std.mem.indexOf(u8, restored, "grew") == null);

    // Missing meminfo omits the RAM line.
    const no_memory = text_write(&.{subject}, null, &buffers).body;
    try std.testing.expect(std.mem.indexOf(u8, no_memory, "% of RAM") == null);
    try std.testing.expectEqualStrings(
        "node (PID 4242): 4.1 GiB, paused before poomd restarted.\n" ++
            "It is paused, and keeps its memory until you choose.",
        no_memory,
    );

    // Markup in a name is escaped in the body, not the summary.
    subject = .{
        .process = process_test("<b>&x</b>", 7, 1 * gib),
        .growth = null,
        .stopped_seen = true,
    };
    const marked = text_write(&.{subject}, null, &buffers);
    try std.testing.expectEqualStrings("Paused <b>&x</b>", marked.summary);
    const escaped_prefix = "&lt;b&gt;&amp;x&lt;/b&gt; (PID 7)";
    try std.testing.expect(std.mem.startsWith(u8, marked.body, escaped_prefix));
}

test "text_write: a group lists every member and fits the largest possible group" {
    // Three workers of one name produce a plural summary, one line each, and plural closing text.
    const memory = procfs.Memory{
        .ram_bytes_total = 32 * gib,
        .ram_bytes_available = 2 * gib,
        .swap_bytes_free = 0,
    };
    const group = [_]Subject{
        .{
            .process = process_test("node", 101, 2 * gib),
            .growth = .{ .bytes = 1 * gib, .within_ms = 500 },
            .stopped_seen = false,
        },
        .{
            .process = process_test("node", 102, 1 * gib),
            .growth = .{ .bytes = 512 * mib, .within_ms = 500 },
            .stopped_seen = false,
        },
    };
    var buffers: Buffers = undefined;
    const text = text_write(&group, memory, &buffers);
    try std.testing.expectEqualStrings("Paused 2 node processes", text.summary);
    const expected =
        "node (PID 101): grew 1.0 GiB within 0.5 s, to 2.0 GiB.\n" ++
        "node (PID 102): grew 512 MiB within 0.5 s, to 1.0 GiB.\n" ++
        "6% of RAM (2.0 GiB) is available.\n" ++
        "They are paused, and keep their memory until you choose.";
    try std.testing.expectEqualStrings(expected, text.body);

    // Worst-case full group of `members_max` entries with longest escaped names and max numbers.
    const max_u64 = std.math.maxInt(u64);
    const max_memory = procfs.Memory{
        .ram_bytes_total = max_u64,
        .ram_bytes_available = max_u64,
        .swap_bytes_free = 0,
    };
    var full: [members_max]Subject = undefined;
    for (&full) |*entry| {
        entry.* = .{
            .process = process_test("&&&&&&&&&&&&&&&", std.math.maxInt(i32), max_u64),
            .growth = .{ .bytes = max_u64, .within_ms = max_u64 },
            .stopped_seen = true,
        };
    }
    const longest = text_write(&full, max_memory, &buffers);
    try std.testing.expectEqualStrings("Paused 16 &&&&&&&&&&&&&&& processes", longest.summary);
    try std.testing.expectEqual(
        members_max * name_length_max,
        std.mem.count(u8, longest.body, "&amp;"),
    );
    try std.testing.expect(std.mem.indexOf(
        u8,
        longest.body,
        "100% of RAM (17179869183.9 GiB) is available.",
    ) != null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        longest.body,
        "within 18446744073709551.7 s",
    ) != null);
}

test size_format {
    // Under 1 GiB rounds down to whole MiB; from 1 GiB, to tenths of a GiB, up to u64 max.
    const cases = [_]struct { bytes: u64, expected: []const u8 }{
        .{ .bytes = 0, .expected = "0 MiB" },
        .{ .bytes = 1, .expected = "0 MiB" },
        .{ .bytes = mib - 1, .expected = "0 MiB" },
        .{ .bytes = mib, .expected = "1 MiB" },
        .{ .bytes = 32 * mib, .expected = "32 MiB" },
        .{ .bytes = gib - 1, .expected = "1023 MiB" },
        .{ .bytes = gib, .expected = "1.0 GiB" },
        .{ .bytes = gib + gib / 2, .expected = "1.5 GiB" },
        .{ .bytes = 2 * gib - 1, .expected = "1.9 GiB" },
        .{ .bytes = std.math.maxInt(u64), .expected = "17179869183.9 GiB" },
    };
    var buffer: [size_length_max]u8 = undefined;
    for (cases) |case| {
        try std.testing.expectEqualStrings(case.expected, size_format(case.bytes, &buffer));
    }
}
