//! The question poomd asks about a paused process: its text, its choices, and the answers they
//! give.

const std = @import("std");
const assert = std.debug.assert;

const procfs = @import("linux/procfs.zig");
const Process = @import("linux/process_scan.zig").Process;
const name_length_max = @import("linux/process_scan.zig").name_length_max;

pub const Answer = enum { kill, @"resume", monitor };

/// A button of the question. The notification server reports a press by the button's key,
/// which is the answer's name.
pub const Choice = struct {
    answer: Answer,
    label: [:0]const u8,
};

pub const choices = [_]Choice{
    .{ .answer = .kill, .label = "Kill it" },
    .{ .answer = .@"resume", .label = "Resume" },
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

/// What the daemon knows of a paused process when asking about it.
pub const Subject = struct {
    process: Process,
    /// Null for a pause restored after a restart.
    growth: ?Growth,
};

pub const Buffers = struct {
    summary: [summary_length_max + 1]u8,
    body: [body_length_max + 1]u8,
    name_escaped: [name_escaped_length_max]u8,
};

/// The summary is plain text. The body is markup to a server that says "body-markup", as
/// Plasma does, so the name in it is escaped.
const summary_format = "Paused {s}";
const line_growth_format = "{s} (PID {d}): grew {s} within {d}.{d} s, to {s}.";
const line_restored_format = "{s} (PID {d}): {s}, paused before poomd restarted.";
const line_memory_format = "\n{d}% of RAM ({s}) is available.";
const line_closing = "\nIt is paused, and keeps its memory until you choose.";
const mib = 1024 * 1024;
const gib = 1024 * mib;
const pid_digits_max = std.fmt.comptimePrint("{d}", .{std.math.maxInt(std.os.linux.pid_t)}).len;
const percent_digits_max = "100".len;

/// The longest formatted size, at the largest u64.
pub const size_length_max = length: {
    const largest = size_gib(std.math.maxInt(u64));
    break :length std.fmt.comptimePrint("{d}.{d} GiB", .{ largest.whole, largest.tenth }).len;
};

/// The longest formatted span in tenths of a second, at the largest u64.
const span_length_max = length: {
    const largest = text_write_span_tenths(std.math.maxInt(u64));
    break :length std.fmt.comptimePrint("{d}.{d}", .{ largest.whole, largest.tenth }).len;
};

/// "&amp;", the longest that one byte of a name becomes when escaped.
const entity_length_max = "&amp;".len;
const name_escaped_length_max = name_length_max * entity_length_max;

/// The longest texts: the formats with the longest name, widest PID, largest sizes and span.
const summary_length_max = summary_format.len - "{s}".len + name_length_max;
const line_growth_length_max = line_growth_format.len - "{s}{d}{s}{d}.{d}{s}".len +
    name_escaped_length_max + pid_digits_max + size_length_max + span_length_max + size_length_max;
const line_restored_length_max = line_restored_format.len - "{s}{d}{s}".len +
    name_escaped_length_max + pid_digits_max + size_length_max;
const line_memory_length_max = line_memory_format.len - "{d}{s}".len +
    percent_digits_max + size_length_max;
const body_length_max = @max(line_growth_length_max, line_restored_length_max) +
    line_memory_length_max + line_closing.len;

comptime {
    // One button for each answer, in the order of the answers.
    assert(choices.len == std.enums.values(Answer).len);
    for (choices, 0..) |choice, index| assert(@backingInt(choice.answer) == index);
    assert(size_length_max >= "1023 MiB".len);
    assert(pid_digits_max == 10);
}

/// The answer a button's key gives, or null for another key, such as the server's "default".
pub fn answer_parse(key: []const u8) ?Answer {
    return std.meta.stringToEnum(Answer, key);
}

/// The question's text about `subject`, written into `buffers`, which hold the longest.
pub fn text_write(subject: *const Subject, memory: ?procfs.Memory, buffers: *Buffers) Text {
    assert(subject.process.name_length > 0);
    assert(subject.process.name_length <= name_length_max);
    assert(subject.process.identity.pid > 0);
    if (subject.growth) |growth| {
        assert(growth.bytes > 0);
        assert(growth.bytes <= subject.process.size_bytes);
    }

    const name = subject.process.name_slice();
    const name_escaped = markup_escape(name, &buffers.name_escaped);
    const summary = std.mem.printSentinel(&buffers.summary, summary_format, .{name}, 0) catch
        unreachable;
    const body = text_write_body(subject, name_escaped, memory, &buffers.body);
    assert(summary.len > 0);
    assert(body.len > 0);
    return .{ .summary = summary, .body = body };
}

fn text_write_body(
    subject: *const Subject,
    name_escaped: []const u8,
    memory: ?procfs.Memory,
    buffer: *[body_length_max + 1]u8,
) [:0]const u8 {
    assert(subject.process.identity.pid > 0);
    assert(name_escaped.len > 0);
    assert(name_escaped.len <= name_escaped_length_max);
    if (subject.growth) |growth| {
        assert(growth.bytes > 0);
        assert(growth.bytes <= subject.process.size_bytes);
    }

    var size_buffer: [size_length_max]u8 = undefined;
    const size = size_format(subject.process.size_bytes, &size_buffer);
    const first = if (subject.growth) |growth| line: {
        var growth_buffer: [size_length_max]u8 = undefined;
        const grew = size_format(growth.bytes, &growth_buffer);
        const span = text_write_span_tenths(growth.within_ms);
        break :line std.fmt.bufPrint(buffer, line_growth_format, .{
            name_escaped, subject.process.identity.pid, grew, span.whole, span.tenth, size,
        }) catch unreachable;
    } else std.fmt.bufPrint(buffer, line_restored_format, .{
        name_escaped, subject.process.identity.pid, size,
    }) catch unreachable;
    var length = first.len;
    if (memory) |reading| {
        var available_buffer: [size_length_max]u8 = undefined;
        const available = size_format(reading.ram_bytes_available, &available_buffer);
        const line = std.fmt.bufPrint(buffer[length..], line_memory_format, .{
            text_write_available_percent(reading), available,
        }) catch unreachable;
        length += line.len;
    }
    assert(length + line_closing.len <= body_length_max);
    @memcpy(buffer[length..][0..line_closing.len], line_closing);
    length += line_closing.len;
    buffer[length] = 0;
    return buffer[0..length :0];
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

/// Bytes in GiB, from 1 GiB up, rounded down to a tenth.
fn size_gib(bytes: u64) struct { whole: u64, tenth: u64 } {
    assert(bytes >= gib);
    // In 128 bits, since ten times the largest u64 overflows it; gib / 10 would not be exact.
    const tenths: u64 = @intCast(@divFloor(@as(u128, bytes) * 10, gib));
    const whole = @divFloor(tenths, 10);
    const tenth = tenths % 10;
    assert(whole >= 1);
    assert(tenth < 10);
    assert(whole * gib <= bytes);
    return .{ .whole = whole, .tenth = tenth };
}

/// Milliseconds in tenths of a second, rounded up and at least 0.1 s so "within" stays true.
fn text_write_span_tenths(within_ms: u64) struct { whole: u64, tenth: u64 } {
    const tenths = @max(1, @divFloor(within_ms, 100) + @intFromBool(within_ms % 100 != 0));
    const whole = @divFloor(tenths, 10);
    const tenth = tenths % 10;
    assert(tenth < 10);
    assert(tenths >= 1);
    assert(@as(u128, tenths) * 100 >= within_ms);
    if (within_ms > 0) assert(@as(u128, tenths - 1) * 100 < within_ms);
    return .{ .whole = whole, .tenth = tenth };
}

/// Available RAM as a whole percent of total RAM, rounded down.
fn text_write_available_percent(memory: procfs.Memory) u32 {
    assert(memory.ram_bytes_total > 0);
    assert(memory.ram_bytes_available <= memory.ram_bytes_total);
    const scaled = @as(u128, memory.ram_bytes_available) * 100;
    const percent: u32 = @intCast(@divFloor(scaled, memory.ram_bytes_total));
    assert(percent <= 100);
    assert(@as(u128, percent) * memory.ram_bytes_total <= scaled);
    assert(@as(u128, percent + 1) * memory.ram_bytes_total > scaled);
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
    // A fresh pause states its growth, window span, size, and current available RAM.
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
    };
    var buffers: Buffers = undefined;
    const text = text_write(&subject, memory, &buffers);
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
        .{ .within_ms = 999, .expected = "grew 32 MiB within 1.0 s, to 64 MiB." },
        .{ .within_ms = 1000, .expected = "grew 32 MiB within 1.0 s, to 64 MiB." },
        .{ .within_ms = 1001, .expected = "grew 32 MiB within 1.1 s, to 64 MiB." },
    };
    subject.process.size_bytes = 64 * mib;
    for (span_cases) |case| {
        subject.growth = .{ .bytes = 32 * mib, .within_ms = case.within_ms };
        const body = text_write(&subject, memory, &buffers).body;
        try std.testing.expect(std.mem.indexOf(u8, body, case.expected) != null);
        try std.testing.expect(std.mem.indexOf(u8, body, "0.0 s") == null);
        try std.testing.expect(std.mem.indexOf(u8, body, "0.0 GiB") == null);
    }

    // Restored pauses omit growth and state they were paused before poomd restarted.
    subject.process.size_bytes = size_bytes;
    subject.growth = null;
    const restored = text_write(&subject, memory, &buffers).body;
    try std.testing.expect(std.mem.startsWith(
        u8,
        restored,
        "node (PID 4242): 4.1 GiB, paused before poomd restarted.\n",
    ));
    try std.testing.expect(std.mem.indexOf(u8, restored, "grew") == null);

    // Missing meminfo omits the RAM line.
    const no_memory = text_write(&subject, null, &buffers).body;
    try std.testing.expect(std.mem.indexOf(u8, no_memory, "% of RAM") == null);
    try std.testing.expectEqualStrings(
        "node (PID 4242): 4.1 GiB, paused before poomd restarted.\n" ++
            "It is paused, and keeps its memory until you choose.",
        no_memory,
    );

    // Markup in a name is escaped in the body, not the summary; worst-case lengths fit.
    subject = .{
        .process = process_test("<b>&x</b>", 7, 1 * gib),
        .growth = null,
    };
    const marked = text_write(&subject, null, &buffers);
    try std.testing.expectEqualStrings("Paused <b>&x</b>", marked.summary);
    const escaped_prefix = "&lt;b&gt;&amp;x&lt;/b&gt; (PID 7)";
    try std.testing.expect(std.mem.startsWith(u8, marked.body, escaped_prefix));

    const max_u64 = std.math.maxInt(u64);
    const max_memory = procfs.Memory{
        .ram_bytes_total = max_u64,
        .ram_bytes_available = max_u64,
        .swap_bytes_free = 0,
    };
    subject = .{
        .process = process_test("&&&&&&&&&&&&&&&", std.math.maxInt(i32), max_u64),
        .growth = .{ .bytes = max_u64, .within_ms = max_u64 },
    };
    const longest = text_write(&subject, max_memory, &buffers);
    try std.testing.expectEqualStrings("Paused &&&&&&&&&&&&&&&", longest.summary);
    try std.testing.expectEqual(name_length_max, std.mem.count(u8, longest.body, "&amp;"));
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
    try std.testing.expectEqual(summary_length_max, longest.summary.len);
    try std.testing.expectEqual(body_length_max, longest.body.len);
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

test text_write_available_percent {
    // Available RAM rounds down to a whole percent across threshold and u64 boundaries.
    const max_u64 = std.math.maxInt(u64);
    const total_100 = 100 * gib;
    const cases = [_]struct { total: u64, available: u64, expected: u32 }{
        .{ .total = total_100, .available = 0, .expected = 0 },
        .{ .total = total_100, .available = 1, .expected = 0 },
        .{ .total = total_100, .available = gib - 1, .expected = 0 },
        .{ .total = total_100, .available = gib, .expected = 1 },
        .{ .total = total_100, .available = 15 * gib - 1, .expected = 14 },
        .{ .total = total_100, .available = 15 * gib, .expected = 15 },
        .{ .total = total_100, .available = total_100 - 1, .expected = 99 },
        .{ .total = total_100, .available = total_100, .expected = 100 },
        .{ .total = max_u64, .available = max_u64 - 1, .expected = 99 },
        .{ .total = max_u64, .available = max_u64, .expected = 100 },
    };
    for (cases) |case| {
        const memory = procfs.Memory{
            .ram_bytes_total = case.total,
            .ram_bytes_available = case.available,
            .swap_bytes_free = 0,
        };
        try std.testing.expectEqual(case.expected, text_write_available_percent(memory));
    }
}

test text_write_span_tenths {
    // Spans round up to tenths of a second, clamp at 0.1 s, and handle u64 max.
    const cases = [_]struct { within_ms: u64, whole: u64, tenth: u64 }{
        .{ .within_ms = 0, .whole = 0, .tenth = 1 },
        .{ .within_ms = 1, .whole = 0, .tenth = 1 },
        .{ .within_ms = 99, .whole = 0, .tenth = 1 },
        .{ .within_ms = 100, .whole = 0, .tenth = 1 },
        .{ .within_ms = 101, .whole = 0, .tenth = 2 },
        .{ .within_ms = 999, .whole = 1, .tenth = 0 },
        .{ .within_ms = 1000, .whole = 1, .tenth = 0 },
        .{ .within_ms = 1001, .whole = 1, .tenth = 1 },
        .{ .within_ms = std.math.maxInt(u64), .whole = 18446744073709551, .tenth = 7 },
    };
    for (cases) |case| {
        const span = text_write_span_tenths(case.within_ms);
        try std.testing.expectEqual(case.whole, span.whole);
        try std.testing.expectEqual(case.tenth, span.tenth);
    }
}
