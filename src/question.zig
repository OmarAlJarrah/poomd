//! The question poomd asks about a paused process: its text, its choices, and the answers they
//! give.

const std = @import("std");
const assert = std.debug.assert;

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

pub const Buffers = struct {
    summary: [summary_length_max + 1]u8,
    body: [body_length_max + 1]u8,
    name_escaped: [name_escaped_length_max]u8,
};

/// The summary is plain text. The body is markup to a server that says "body-markup", as
/// Plasma does, so the name in it is escaped.
const summary_format = "Paused {s}";
const body_format = "{s} (PID {d}) was using {d}.{d} GiB and still growing while memory was " ++
    "nearly full. It is paused, and keeps its memory until you choose.";
const gib = 1024 * 1024 * 1024;

/// "&amp;", the longest that one byte of a name becomes when escaped.
const entity_length_max = "&amp;".len;
const name_escaped_length_max = name_length_max * entity_length_max;

/// The longest texts: the formats with the longest name, the widest PID and the largest size.
const summary_length_max = summary_format.len + name_length_max;
const body_length_max = body_format.len + name_escaped_length_max + 10 + 20 + 1;

comptime {
    // One button for each answer, in the order of the answers.
    assert(choices.len == std.enums.values(Answer).len);
    for (choices, 0..) |choice, index| assert(@backingInt(choice.answer) == index);
}

/// The answer a button's key gives, or null for another key, such as the server's "default".
pub fn answer_parse(key: []const u8) ?Answer {
    return std.meta.stringToEnum(Answer, key);
}

/// The question's text about `process`, written into `buffers`, which hold the longest.
pub fn text_write(process: *const Process, buffers: *Buffers) Text {
    assert(process.name_length <= name_length_max);
    assert(process.identity.pid > 0);

    const name = process.name_slice();
    const name_escaped = markup_escape(name, &buffers.name_escaped);
    const size = size_gib(process.size_bytes);
    const summary = std.mem.printSentinel(&buffers.summary, summary_format, .{name}, 0) catch
        unreachable;
    const body = std.mem.printSentinel(&buffers.body, body_format, .{
        name_escaped, process.identity.pid, size.whole, size.tenth,
    }, 0) catch unreachable;
    assert(summary.len > 0);
    assert(body.len > 0);
    return .{ .summary = summary, .body = body };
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

/// Bytes in GiB, rounded down to a tenth.
pub fn size_gib(bytes: u64) struct { whole: u64, tenth: u64 } {
    // In 128 bits, since ten times the largest u64 overflows it; gib / 10 would not be exact.
    const tenths: u64 = @intCast(@divFloor(@as(u128, bytes) * 10, gib));
    const whole = @divFloor(tenths, 10);
    const tenth = tenths % 10;
    assert(tenth < 10);
    assert(whole * gib <= bytes);
    return .{ .whole = whole, .tenth = tenth };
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

test text_write {
    // The longest name, PID and size still fit the buffers.
    var process = Process{
        .identity = .{ .pid = std.math.maxInt(i32), .start_ticks = 1 },
        .size_bytes = std.math.maxInt(u64),
        .name_length = name_length_max,
        .name = "fifteen_letters".*,
    };
    var buffers: Buffers = undefined;
    const text = text_write(&process, &buffers);
    try std.testing.expectEqualStrings("Paused fifteen_letters", text.summary);
    try std.testing.expect(std.mem.startsWith(u8, text.body, "fifteen_letters (PID 2147483647)"));

    process.size_bytes = gib + gib / 2;
    const body = text_write(&process, &buffers).body;
    try std.testing.expect(std.mem.indexOf(u8, body, "1.5 GiB") != null);

    // Markup in a name is shown, not read: escaped in the body, as it is in the summary. The
    // longest escaped name still fits.
    const markup = "<b>&x</b>";
    process.name_length = markup.len;
    @memcpy(process.name[0..markup.len], markup);
    const marked = text_write(&process, &buffers);
    try std.testing.expectEqualStrings("Paused <b>&x</b>", marked.summary);
    const escaped = "&lt;b&gt;&amp;x&lt;/b&gt; (PID";
    try std.testing.expect(std.mem.startsWith(u8, marked.body, escaped));
    process.name = "&&&&&&&&&&&&&&&".*;
    process.name_length = name_length_max;
    const longest = text_write(&process, &buffers).body;
    try std.testing.expectEqual(name_length_max, std.mem.count(u8, longest, "&amp;"));
}

test size_gib {
    try std.testing.expectEqual(0, size_gib(0).whole);
    try std.testing.expectEqual(1, size_gib(gib + gib / 2).whole);
    try std.testing.expectEqual(5, size_gib(gib + gib / 2).tenth);
    try std.testing.expectEqual(9, size_gib(gib - 1).tenth); // Rounds down, never up to 1.0.
}
