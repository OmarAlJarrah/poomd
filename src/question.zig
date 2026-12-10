//! The question poomd asks about a group of paused processes: its text, its choices, and the
//! answers they give.

const std = @import("std");
const assert = std.debug.assert;

const process_describe = @import("linux/process_describe.zig");
const procfs = @import("linux/procfs.zig");
const Process = @import("linux/process_scan.zig").Process;
const name_length_max = @import("linux/process_scan.zig").name_length_max;

pub const Answer = enum { quit, @"resume", monitor };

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
    .{ .answer = .quit, .label = "Quit" },
    .{ .answer = .@"resume", .label = "Resume" },
    .{ .answer = .monitor, .label = "Open System Monitor" },
};

/// The buttons for a question about a group of more than one process.
pub const choices_group = [_]Choice{
    .{ .answer = .quit, .label = "Quit all" },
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
    /// Set when the process was paused again after reaching its resume mark.
    size_bytes_resumed: ?u64,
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
    escaped: [escaped_length_max]u8,
};

/// How the members of a group answered with Quit ended.
pub const Outcomes = struct {
    quit: u32,
    killed_late: u32,
    killed_growing: u32,

    pub fn total(outcomes: Outcomes) u32 {
        return outcomes.quit + outcomes.killed_late + outcomes.killed_growing;
    }
};

/// Available RAM whole percent before an answer and after the last member ended.
pub const Change = struct {
    before: u32,
    after: u32,
};

/// An informational notification with no buttons, sent after an answer takes effect or when
/// watch-only mode reports what it would have paused.
pub const Note = union(enum) {
    ended: struct {
        name: []const u8,
        outcomes: Outcomes,
        available_percent: ?Change,
    },
    resumed: struct {
        name: []const u8,
        count: u32,
        mark_bytes_min: u64,
    },
    watched: struct {
        subjects: []const Subject,
        descriptions: []const Description,
        memory: ?procfs.Memory,
    },
};

pub const NoteBuffers = struct {
    summary: [note_summary_length_max + 1]u8,
    body: [note_body_length_max + 1]u8,
    escaped: [escaped_length_max]u8,
};

/// The summary is plain text. The body is markup to a server that says "body-markup", as
/// Plasma does, so every process-supplied text in it is escaped.
const summary_single_format = "Paused {s}";
const summary_group_format = "Paused {d} {s} processes";
const line_growth_format = "{s} (PID {d}): grew {s} within {d}.{d} s, to {s}.";
const line_doubled_format = "{s} (PID {d}): doubled since you resumed it, from {s} to {s} " ++
    "(grew {s} within {d}.{d} s).";
const line_restored_format = "{s} (PID {d}): {s}, paused before poomd restarted.";
const line_command_prefix = "\nCommand: ";
const line_directory_prefix = "\nDirectory: ";
const line_application_prefix = "\nApplication: ";
const line_memory_format = "\n{d}% of RAM ({s}) is available.";
const line_closing_single = "\nIt is paused, and keeps its memory until you choose.";
const line_closing_group = "\nThey are paused, and keep their memory until you choose.";
const mib = 1024 * 1024;
const gib = 1024 * mib;
const pid_digits_max = std.fmt.comptimePrint("{d}", .{std.math.maxInt(std.os.linux.pid_t)}).len;
const count_digits_max = std.fmt.comptimePrint("{d}", .{members_max}).len;
const percent_digits_max = "100".len;

const command_length_max = process_describe.command_length_max;
const directory_length_max = process_describe.directory_length_max;
const application_length_max = process_describe.application_length_max;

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

/// "&amp;", the longest that one byte of process-supplied text becomes when escaped.
const entity_length_max = "&amp;".len;
const name_escaped_length_max = name_length_max * entity_length_max;
const field_length_max: usize = @max(
    name_length_max,
    @max(command_length_max, @max(directory_length_max, application_length_max)),
);
const escaped_length_max: usize = field_length_max * entity_length_max;

/// The longest texts: the formats with the longest name, widest PID, largest sizes and span,
/// the most members in one group, and the longest escaped command, directory, and application.
const summary_single_length_max = summary_single_format.len - "{s}".len + name_length_max;
const summary_group_length_max = summary_group_format.len - "{d}{s}".len +
    count_digits_max + name_length_max;
const summary_length_max = @max(summary_single_length_max, summary_group_length_max);

const line_growth_length_max = line_growth_format.len - "{s}{d}{s}{d}.{d}{s}".len +
    name_escaped_length_max + pid_digits_max + size_length_max + span_length_max + size_length_max;
const line_doubled_length_max: usize = line_doubled_format.len - "{s}{d}{s}{s}{s}{d}.{d}".len +
    name_escaped_length_max + pid_digits_max + 3 * size_length_max + span_length_max;
const line_restored_length_max = line_restored_format.len - "{s}{d}{s}".len +
    name_escaped_length_max + pid_digits_max + size_length_max;
const line_member_length_max: usize = @max(
    line_growth_length_max,
    @max(line_doubled_length_max, line_restored_length_max),
);
const line_command_length_max: usize = line_command_prefix.len +
    command_length_max * entity_length_max;
const line_directory_length_max: usize = line_directory_prefix.len +
    directory_length_max * entity_length_max;
const line_application_length_max: usize = line_application_prefix.len +
    application_length_max * entity_length_max;
const line_memory_length_max = line_memory_format.len - "{d}{s}".len +
    percent_digits_max + size_length_max;
const line_closing_length_max: usize = @max(line_closing_single.len, line_closing_group.len);
const body_length_max: usize = members_max * line_member_length_max + (members_max - 1) +
    line_command_length_max + line_directory_length_max + line_application_length_max +
    line_memory_length_max + line_closing_length_max;

const note_ended_single_quit_summary = "{s} quit";
const note_ended_single_late_summary = "{s} was killed after 5 s";
const note_ended_single_growing_summary = "{s} was killed while growing";
const note_ended_group_summary = "{d} {s} processes ended";
const note_resumed_single_summary = "Resumed {s}";
const note_resumed_group_summary = "Resumed {d} {s} processes";
const note_watched_single_summary = "poomd would have paused {s}";
const note_watched_group_summary = "poomd would have paused {d} {s} processes";
const note_watched_closing = "\nWatch-only mode: nothing was paused.";

const note_ended_single_quit_body = "{s} quit.";
const note_ended_single_late_body = "{s} did not quit within 5 s and was killed.";
const note_ended_single_growing_body = "{s} kept growing while quitting and was killed.";
const note_ended_group_prefix = "{d} {s} processes ended: ";
const note_clause_quit = "{d} quit";
const note_clause_late_one = "1 was killed after 5 s";
const note_clause_late_many = "{d} were killed after 5 s";
const note_clause_growing_one = "1 was killed while growing";
const note_clause_growing_many = "{d} were killed while growing";
const note_ram_change_format = "\nRAM available went from {d}% to {d}%.";
const note_resumed_single_body = "Resumed {s}. poomd asks again if it grows past {s}.";
const note_resumed_group_body =
    "Resumed {d} {s} processes. poomd asks again if one grows past {s}.";

const note_watched_summary_max: usize = note_watched_group_summary.len - "{d}{s}".len +
    count_digits_max + name_length_max;
const note_summary_length_max: usize = @max(
    note_watched_summary_max,
    @max(
        note_ended_single_growing_summary.len - "{s}".len + name_length_max,
        @max(
            note_ended_group_summary.len - "{d}{s}".len + count_digits_max + name_length_max,
            note_resumed_group_summary.len - "{d}{s}".len + count_digits_max + name_length_max,
        ),
    ),
);
const note_ram_change_length_max: usize = note_ram_change_format.len - "{d}{d}".len +
    2 * percent_digits_max;
const note_ended_single_body_max: usize = note_ended_single_growing_body.len - "{s}".len +
    name_escaped_length_max + note_ram_change_length_max;
const note_ended_group_body_max: usize = note_ended_group_prefix.len - "{d}{s}".len +
    count_digits_max + name_escaped_length_max +
    (note_clause_quit.len - "{d}".len + count_digits_max) + ", ".len +
    (note_clause_late_many.len - "{d}".len + count_digits_max) + ", ".len +
    (note_clause_growing_many.len - "{d}".len + count_digits_max) + ".".len +
    note_ram_change_length_max;
const note_resumed_body_max: usize = note_resumed_group_body.len - "{d}{s}{s}".len +
    count_digits_max + name_escaped_length_max + size_length_max;
const note_watched_body_max: usize = members_max * line_member_length_max + (members_max - 1) +
    line_directory_length_max + line_application_length_max + line_memory_length_max +
    note_watched_closing.len;
const note_body_length_max: usize = @max(
    note_watched_body_max,
    @max(note_ended_single_body_max, @max(note_ended_group_body_max, note_resumed_body_max)),
);

comptime {
    // One button for each answer, in the order of the answers, for both single and group menus.
    for ([_][]const Choice{ &choices_single, &choices_group }) |menu| {
        assert(menu.len == std.enums.values(Answer).len);
        for (menu, 0..) |choice, index| assert(@backingInt(choice.answer) == index);
    }
    assert(size_length_max >= "1023 MiB".len);
    assert(span_length_max >= "0.1".len);
    assert(pid_digits_max == 10);
    assert(note_ended_single_growing_summary.len >= note_ended_single_late_summary.len);
    assert(note_ended_single_late_summary.len >= note_ended_single_quit_summary.len);
    assert(note_resumed_group_summary.len >= note_resumed_single_summary.len);
    assert(note_watched_group_summary.len >= note_watched_single_summary.len);
    assert(note_ended_single_growing_body.len >= note_ended_single_late_body.len);
    assert(note_ended_single_late_body.len >= note_ended_single_quit_body.len);
    assert(note_clause_late_many.len - "{d}".len + count_digits_max >= note_clause_late_one.len);
    assert(
        note_clause_growing_many.len - "{d}".len + count_digits_max >=
            note_clause_growing_one.len,
    );
    assert(note_resumed_group_body.len >= note_resumed_single_body.len);
}

/// The answer a button's key gives, or null for another key, such as the server's "default".
pub fn answer_parse(key: []const u8) ?Answer {
    return std.meta.stringToEnum(Answer, key);
}

/// The question's text about `subjects` and their `descriptions`, into `buffers`.
pub fn text_write(
    subjects: []const Subject,
    descriptions: []const Description,
    memory: ?procfs.Memory,
    buffers: *Buffers,
) Text {
    assert(subjects.len > 0);
    assert(subjects.len <= members_max);
    assert(descriptions.len == subjects.len);
    const name = subjects[0].process.name_slice();
    assert(name.len > 0);
    for (subjects, descriptions) |*subject, *description| {
        assert(subject.process.identity.pid > 0);
        assert(std.mem.eql(u8, subject.process.name_slice(), name));
        assert(description.command.len <= command_length_max);
        assert(description.directory.len <= directory_length_max);
        assert(description.application.len <= application_length_max);
    }

    const summary = if (subjects.len == 1)
        std.mem.printSentinel(&buffers.summary, summary_single_format, .{name}, 0) catch unreachable
    else
        std.mem.printSentinel(&buffers.summary, summary_group_format, .{
            subjects.len, name,
        }, 0) catch unreachable;
    const body = body_write(subjects, descriptions, memory, buffers);
    assert(summary.len > 0);
    assert(body.len > 0);
    return .{ .summary = summary, .body = body };
}

fn body_write(
    subjects: []const Subject,
    descriptions: []const Description,
    memory: ?procfs.Memory,
    buffers: *Buffers,
) [:0]const u8 {
    assert(subjects.len > 0);
    assert(descriptions.len == subjects.len);
    const closing: []const u8 = if (subjects.len == 1)
        line_closing_single
    else
        line_closing_group;
    return subjects_body_write(.{
        .subjects = subjects,
        .descriptions = descriptions,
        .memory = memory,
        .closing = closing,
        .escaped_buffer = &buffers.escaped,
        .output = &buffers.body,
    });
}

const SubjectsBody = struct {
    subjects: []const Subject,
    descriptions: []const Description,
    memory: ?procfs.Memory,
    closing: []const u8,
    escaped_buffer: *[escaped_length_max]u8,
    output: []u8,
};

fn subjects_body_write(options: SubjectsBody) [:0]const u8 {
    assert(options.subjects.len > 0);
    assert(options.subjects.len <= members_max);
    assert(options.descriptions.len == options.subjects.len);
    assert(options.output.len > options.closing.len);

    const name_escaped = markup_escape(
        options.subjects[0].process.name_slice(),
        options.escaped_buffer,
    );
    var length: usize = 0;
    for (options.subjects, 0..) |*subject, index| {
        if (index > 0) {
            options.output[length] = '\n';
            length += 1;
        }
        length += member_line_write(subject, name_escaped, options.output[length..]).len;
    }
    length += description_lines_write(
        options.descriptions,
        options.escaped_buffer,
        options.output[length..],
    );
    if (options.memory) |reading| {
        var available_buffer: [size_length_max]u8 = undefined;
        const available = size_format(reading.ram_bytes_available, &available_buffer);
        const line = std.fmt.bufPrint(options.output[length..], line_memory_format, .{
            available_percent(reading), available,
        }) catch unreachable;
        length += line.len;
    }
    length += slice_append(options.output[length .. options.output.len - 1], options.closing);
    assert(length < options.output.len);
    options.output[length] = 0;
    return options.output[0..length :0];
}

/// Appends the biggest grower's command line, and the shared working directory and application
/// when every member agrees on them, each escaped as markup.
fn description_lines_write(
    descriptions: []const Description,
    escaped_buffer: *[escaped_length_max]u8,
    output: []u8,
) usize {
    assert(descriptions.len > 0);
    var length: usize = 0;
    if (descriptions[0].command.len > 0) {
        length += labeled_line_write(.{
            .prefix = line_command_prefix,
            .value = descriptions[0].command,
            .escaped_buffer = escaped_buffer,
            .output = output[length..],
        });
    }
    if (shared_field(descriptions, .directory, directory_length_max)) |directory| {
        length += labeled_line_write(.{
            .prefix = line_directory_prefix,
            .value = directory,
            .escaped_buffer = escaped_buffer,
            .output = output[length..],
        });
    }
    if (shared_field(descriptions, .application, application_length_max)) |application| {
        length += labeled_line_write(.{
            .prefix = line_application_prefix,
            .value = application,
            .escaped_buffer = escaped_buffer,
            .output = output[length..],
        });
    }
    assert(length <= output.len);
    return length;
}

const LabeledLine = struct {
    prefix: []const u8,
    value: []const u8,
    escaped_buffer: *[escaped_length_max]u8,
    output: []u8,
};

fn labeled_line_write(options: LabeledLine) usize {
    assert(options.value.len > 0);
    const escaped = markup_escape(options.value, options.escaped_buffer);
    const total = options.prefix.len + escaped.len;
    assert(total <= options.output.len);
    @memcpy(options.output[0..options.prefix.len], options.prefix);
    @memcpy(options.output[options.prefix.len..][0..escaped.len], escaped);
    return total;
}

fn shared_field(
    descriptions: []const Description,
    comptime field: enum { directory, application },
    comptime length_max: usize,
) ?[]const u8 {
    assert(descriptions.len > 0);
    const name = @tagName(field);
    const first = @field(descriptions[0], name);
    if (first.len == 0) return null;
    for (descriptions[1..]) |*description| {
        if (!std.mem.eql(u8, @field(description.*, name), first)) return null;
    }
    assert(first.len <= length_max);
    return first;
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
        if (subject.size_bytes_resumed) |resumed_bytes| {
            var resumed_buffer: [size_length_max]u8 = undefined;
            const resumed = size_format(resumed_bytes, &resumed_buffer);
            break :line std.fmt.bufPrint(buffer, line_doubled_format, .{
                name_escaped,
                subject.process.identity.pid,
                resumed,
                size,
                grew,
                span.whole,
                span.tenth,
            }) catch unreachable;
        }
        break :line std.fmt.bufPrint(buffer, line_growth_format, .{
            name_escaped, subject.process.identity.pid, grew, span.whole, span.tenth, size,
        }) catch unreachable;
    } else line: {
        assert(subject.size_bytes_resumed == null);
        break :line std.fmt.bufPrint(buffer, line_restored_format, .{
            name_escaped, subject.process.identity.pid, size,
        }) catch unreachable;
    };
    assert(line.len <= line_member_length_max);
    return line;
}

/// The note's text for an answer outcome, resume mark, or watch-only report, into `buffers`.
pub fn note_write(note: *const Note, buffers: *NoteBuffers) Text {
    const text = switch (note.*) {
        .ended => |ended| note_ended_write(
            ended.name,
            ended.outcomes,
            ended.available_percent,
            buffers,
        ),
        .resumed => |resumed| note_resumed_write(
            resumed.name,
            resumed.count,
            resumed.mark_bytes_min,
            buffers,
        ),
        .watched => |watched| note_watched_write(
            watched.subjects,
            watched.descriptions,
            watched.memory,
            buffers,
        ),
    };
    assert(text.summary.len > 0);
    assert(text.body.len > 0);
    return text;
}

fn note_ended_write(
    name: []const u8,
    outcomes: Outcomes,
    percent_change: ?Change,
    buffers: *NoteBuffers,
) Text {
    const total = outcomes.total();
    assert(name.len > 0);
    assert(name.len <= name_length_max);
    assert(total > 0);
    assert(total <= members_max);

    const name_escaped = markup_escape(name, &buffers.escaped);
    var summary: [:0]const u8 = undefined;
    var length: usize = 0;
    if (total == 1) {
        const single = note_ended_single_write(.{
            .name = name,
            .name_escaped = name_escaped,
            .outcomes = outcomes,
            .buffers = buffers,
        });
        summary = single.summary;
        length = single.body_length;
    } else {
        summary = std.mem.printSentinel(
            &buffers.summary,
            note_ended_group_summary,
            .{ total, name },
            0,
        ) catch unreachable;
        length = note_ended_group_body_write(name_escaped, outcomes, &buffers.body);
    }
    if (percent_change) |change| {
        assert(change.before <= 100);
        assert(change.after <= 100);
        const tail = std.fmt.bufPrint(
            buffers.body[length..],
            note_ram_change_format,
            .{ change.before, change.after },
        ) catch unreachable;
        length += tail.len;
    }
    assert(length <= note_body_length_max);
    buffers.body[length] = 0;
    return .{ .summary = summary, .body = buffers.body[0..length :0] };
}

const EndedSingle = struct {
    name: []const u8,
    name_escaped: []const u8,
    outcomes: Outcomes,
    buffers: *NoteBuffers,
};

fn note_ended_single_write(
    options: EndedSingle,
) struct { summary: [:0]const u8, body_length: usize } {
    assert(options.outcomes.total() == 1);
    if (options.outcomes.quit == 1) {
        const summary = std.mem.printSentinel(
            &options.buffers.summary,
            note_ended_single_quit_summary,
            .{options.name},
            0,
        ) catch unreachable;
        const body = std.fmt.bufPrint(
            &options.buffers.body,
            note_ended_single_quit_body,
            .{options.name_escaped},
        ) catch unreachable;
        return .{ .summary = summary, .body_length = body.len };
    }
    if (options.outcomes.killed_late == 1) {
        const summary = std.mem.printSentinel(
            &options.buffers.summary,
            note_ended_single_late_summary,
            .{options.name},
            0,
        ) catch unreachable;
        const body = std.fmt.bufPrint(
            &options.buffers.body,
            note_ended_single_late_body,
            .{options.name_escaped},
        ) catch unreachable;
        return .{ .summary = summary, .body_length = body.len };
    }
    assert(options.outcomes.killed_growing == 1);
    const summary = std.mem.printSentinel(
        &options.buffers.summary,
        note_ended_single_growing_summary,
        .{options.name},
        0,
    ) catch unreachable;
    const body = std.fmt.bufPrint(
        &options.buffers.body,
        note_ended_single_growing_body,
        .{options.name_escaped},
    ) catch unreachable;
    return .{ .summary = summary, .body_length = body.len };
}

fn note_ended_group_body_write(
    name_escaped: []const u8,
    outcomes: Outcomes,
    buffer: []u8,
) usize {
    const total = outcomes.total();
    assert(total > 1);
    assert(total <= members_max);
    var length = (std.fmt.bufPrint(
        buffer,
        note_ended_group_prefix,
        .{ total, name_escaped },
    ) catch unreachable).len;
    var clauses: u32 = 0;
    if (outcomes.quit > 0) {
        length += (std.fmt.bufPrint(
            buffer[length..],
            note_clause_quit,
            .{outcomes.quit},
        ) catch unreachable).len;
        clauses += 1;
    }
    if (outcomes.killed_late > 0) {
        if (clauses > 0) length += slice_append(buffer[length..], ", ");
        if (outcomes.killed_late == 1) {
            length += slice_append(buffer[length..], note_clause_late_one);
        } else {
            length += (std.fmt.bufPrint(
                buffer[length..],
                note_clause_late_many,
                .{outcomes.killed_late},
            ) catch unreachable).len;
        }
        clauses += 1;
    }
    if (outcomes.killed_growing > 0) {
        if (clauses > 0) length += slice_append(buffer[length..], ", ");
        if (outcomes.killed_growing == 1) {
            length += slice_append(buffer[length..], note_clause_growing_one);
        } else {
            length += (std.fmt.bufPrint(
                buffer[length..],
                note_clause_growing_many,
                .{outcomes.killed_growing},
            ) catch unreachable).len;
        }
        clauses += 1;
    }
    assert(clauses > 0);
    length += slice_append(buffer[length..], ".");
    return length;
}

fn note_resumed_write(
    name: []const u8,
    count: u32,
    mark_bytes_min: u64,
    buffers: *NoteBuffers,
) Text {
    assert(name.len > 0);
    assert(name.len <= name_length_max);
    assert(count > 0);
    assert(count <= members_max);

    const name_escaped = markup_escape(name, &buffers.escaped);
    var mark_buffer: [size_length_max]u8 = undefined;
    const mark = size_format(mark_bytes_min, &mark_buffer);
    if (count == 1) {
        const summary = std.mem.printSentinel(
            &buffers.summary,
            note_resumed_single_summary,
            .{name},
            0,
        ) catch unreachable;
        const body = std.mem.printSentinel(
            &buffers.body,
            note_resumed_single_body,
            .{ name_escaped, mark },
            0,
        ) catch unreachable;
        return .{ .summary = summary, .body = body };
    }
    const summary = std.mem.printSentinel(
        &buffers.summary,
        note_resumed_group_summary,
        .{ count, name },
        0,
    ) catch unreachable;
    const body = std.mem.printSentinel(
        &buffers.body,
        note_resumed_group_body,
        .{ count, name_escaped, mark },
        0,
    ) catch unreachable;
    return .{ .summary = summary, .body = body };
}

fn note_watched_write(
    subjects: []const Subject,
    descriptions: []const Description,
    memory: ?procfs.Memory,
    buffers: *NoteBuffers,
) Text {
    assert(subjects.len > 0);
    assert(subjects.len <= members_max);
    assert(descriptions.len == subjects.len);
    const name = subjects[0].process.name_slice();
    assert(name.len > 0);
    for (subjects, descriptions) |*subject, *description| {
        assert(subject.process.identity.pid > 0);
        assert(std.mem.eql(u8, subject.process.name_slice(), name));
        assert(subject.growth != null);
        // Running processes are never read via /proc/PID/cmdline in watch-only mode.
        assert(description.command.len == 0);
        assert(description.directory.len <= directory_length_max);
        assert(description.application.len <= application_length_max);
    }

    const summary = if (subjects.len == 1)
        std.mem.printSentinel(
            &buffers.summary,
            note_watched_single_summary,
            .{name},
            0,
        ) catch unreachable
    else
        std.mem.printSentinel(
            &buffers.summary,
            note_watched_group_summary,
            .{ subjects.len, name },
            0,
        ) catch unreachable;

    const body = subjects_body_write(.{
        .subjects = subjects,
        .descriptions = descriptions,
        .memory = memory,
        .closing = note_watched_closing,
        .escaped_buffer = &buffers.escaped,
        .output = &buffers.body,
    });
    assert(body.len <= note_body_length_max);
    return .{ .summary = summary, .body = body };
}

fn slice_append(output: []u8, text: []const u8) usize {
    assert(text.len <= output.len);
    @memcpy(output[0..text.len], text);
    return text.len;
}

/// `text` with the characters that markup reads as its own, '&', '<' and '>', as entities.
fn markup_escape(text: []const u8, buffer: []u8) []const u8 {
    assert(text.len <= field_length_max);
    assert(buffer.len >= text.len * entity_length_max);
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
    assert(length <= buffer.len);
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
pub fn available_percent(memory: procfs.Memory) u32 {
    assert(memory.ram_bytes_total > 0);
    assert(memory.ram_bytes_available <= memory.ram_bytes_total);
    const scaled = @as(u128, memory.ram_bytes_available) * 100;
    const percent: u32 = @intCast(@divFloor(scaled, memory.ram_bytes_total));
    assert(percent <= 100);
    return percent;
}

test answer_parse {
    try std.testing.expectEqual(.quit, answer_parse("quit").?);
    try std.testing.expectEqual(.@"resume", answer_parse("resume").?);
    try std.testing.expectEqual(.monitor, answer_parse("monitor").?);
    // Negative space: the old key, the server's default action, another case, and nothing.
    try std.testing.expectEqual(null, answer_parse("kill"));
    try std.testing.expectEqual(null, answer_parse("default"));
    try std.testing.expectEqual(null, answer_parse("Quit"));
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
    // A fresh single pause states its growth, window span, size, description, and available RAM.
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
        .size_bytes_resumed = null,
        .stopped_seen = true,
    };
    const full_description = Description{
        .command = "node worker.js",
        .directory = "~/Projects/app",
        .application = "Alacritty",
    };
    var buffers: Buffers = undefined;
    const text = text_write(&.{subject}, &.{full_description}, memory, &buffers);
    try std.testing.expectEqualStrings("Paused node", text.summary);
    const expected =
        "node (PID 4242): grew 1.8 GiB within 6.5 s, to 4.1 GiB.\n" ++
        "Command: node worker.js\n" ++
        "Directory: ~/Projects/app\n" ++
        "Application: Alacritty\n" ++
        "9% of RAM (2.9 GiB) is available.\n" ++
        "It is paused, and keeps its memory until you choose.";
    try std.testing.expectEqualStrings(expected, text.body);

    // Each description line is omitted alone when its fact is unknown.
    const no_cmd = Description{ .command = "", .directory = "~/app", .application = "Zed" };
    const body_no_cmd = text_write(&.{subject}, &.{no_cmd}, null, &buffers).body;
    try std.testing.expect(std.mem.indexOf(u8, body_no_cmd, "Command:") == null);
    try std.testing.expect(std.mem.indexOf(u8, body_no_cmd, "\nDirectory: ~/app") != null);
    try std.testing.expect(std.mem.indexOf(u8, body_no_cmd, "\nApplication: Zed") != null);

    const no_dir = Description{ .command = "node", .directory = "", .application = "Zed" };
    const body_no_dir = text_write(&.{subject}, &.{no_dir}, null, &buffers).body;
    try std.testing.expect(std.mem.indexOf(u8, body_no_dir, "\nCommand: node") != null);
    try std.testing.expect(std.mem.indexOf(u8, body_no_dir, "Directory:") == null);
    try std.testing.expect(std.mem.indexOf(u8, body_no_dir, "\nApplication: Zed") != null);

    const no_app = Description{ .command = "node", .directory = "~/app", .application = "" };
    const body_no_app = text_write(&.{subject}, &.{no_app}, null, &buffers).body;
    try std.testing.expect(std.mem.indexOf(u8, body_no_app, "\nCommand: node") != null);
    try std.testing.expect(std.mem.indexOf(u8, body_no_app, "\nDirectory: ~/app") != null);
    try std.testing.expect(std.mem.indexOf(u8, body_no_app, "Application:") == null);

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
        const body = text_write(&.{subject}, &.{.empty}, memory, &buffers).body;
        try std.testing.expect(std.mem.indexOf(u8, body, case.expected) != null);
        try std.testing.expect(std.mem.indexOf(u8, body, "0.0 s") == null);
        try std.testing.expect(std.mem.indexOf(u8, body, "0.0 GiB") == null);
    }

    // Restored pauses omit growth; missing meminfo omits the RAM line.
    subject.process.size_bytes = size_bytes;
    subject.growth = null;
    const no_memory = text_write(&.{subject}, &.{.empty}, null, &buffers).body;
    try std.testing.expectEqualStrings(
        "node (PID 4242): 4.1 GiB, paused before poomd restarted.\n" ++
            "It is paused, and keeps its memory until you choose.",
        no_memory,
    );

    // A process paused again after being resumed says it doubled since the resume.
    subject = .{
        .process = process_test("node", 4242, size_bytes),
        .growth = .{ .bytes = growth_bytes, .within_ms = 6500 },
        .size_bytes_resumed = 2 * gib,
        .stopped_seen = true,
    };
    const doubled = text_write(&.{subject}, &.{.empty}, null, &buffers).body;
    try std.testing.expect(std.mem.startsWith(
        u8,
        doubled,
        "node (PID 4242): doubled since you resumed it, from 2.0 GiB to 4.1 GiB " ++
            "(grew 1.8 GiB within 6.5 s).\n",
    ));

    // Markup in name, command, directory and application is escaped in the body.
    subject = .{
        .process = process_test("<b>&x</b>", 7, 1 * gib),
        .growth = null,
        .size_bytes_resumed = null,
        .stopped_seen = true,
    };
    const markup_desc = Description{
        .command = "run <a&b>",
        .directory = "~/dir<&>",
        .application = "<app&>",
    };
    const marked = text_write(&.{subject}, &.{markup_desc}, null, &buffers);
    try std.testing.expectEqualStrings("Paused <b>&x</b>", marked.summary);
    const cmd_escaped = "\nCommand: run &lt;a&amp;b&gt;";
    const dir_escaped = "\nDirectory: ~/dir&lt;&amp;&gt;";
    const app_escaped = "\nApplication: &lt;app&amp;&gt;";
    try std.testing.expect(std.mem.indexOf(u8, marked.body, cmd_escaped) != null);
    try std.testing.expect(std.mem.indexOf(u8, marked.body, dir_escaped) != null);
    try std.testing.expect(std.mem.indexOf(u8, marked.body, app_escaped) != null);
}

test "text_write: a group shares matching facts and fits the largest possible group" {
    // Group uses the biggest grower's command line, shows directory/application only when shared.
    const memory = procfs.Memory{
        .ram_bytes_total = 32 * gib,
        .ram_bytes_available = 2 * gib,
        .swap_bytes_free = 0,
    };
    const group = [_]Subject{
        .{
            .process = process_test("node", 101, 2 * gib),
            .growth = .{ .bytes = 1 * gib, .within_ms = 500 },
            .size_bytes_resumed = null,
            .stopped_seen = true,
        },
        .{
            .process = process_test("node", 102, 1 * gib),
            .growth = .{ .bytes = 512 * mib, .within_ms = 500 },
            .size_bytes_resumed = null,
            .stopped_seen = true,
        },
    };
    const descriptions = [_]Description{
        .{ .command = "node big.js", .directory = "~/repo", .application = "Alacritty" },
        .{ .command = "node small.js", .directory = "~/other", .application = "Alacritty" },
    };
    var buffers: Buffers = undefined;
    const text = text_write(&group, &descriptions, memory, &buffers);
    try std.testing.expectEqualStrings("Paused 2 node processes", text.summary);
    const expected =
        "node (PID 101): grew 1.0 GiB within 0.5 s, to 2.0 GiB.\n" ++
        "node (PID 102): grew 512 MiB within 0.5 s, to 1.0 GiB.\n" ++
        "Command: node big.js\n" ++
        "Application: Alacritty\n" ++
        "6% of RAM (2.0 GiB) is available.\n" ++
        "They are paused, and keep their memory until you choose.";
    try std.testing.expectEqualStrings(expected, text.body);

    // Shared directory with differing applications keeps only directory; empty member omits both.
    const shared_dir_only = [_]Description{
        .{ .command = "node big.js", .directory = "~/repo", .application = "Alacritty" },
        .{ .command = "node small.js", .directory = "~/repo", .application = "Zed" },
    };
    const body_dir = text_write(&group, &shared_dir_only, null, &buffers).body;
    try std.testing.expect(std.mem.indexOf(u8, body_dir, "\nDirectory: ~/repo") != null);
    try std.testing.expect(std.mem.indexOf(u8, body_dir, "Application:") == null);

    const one_empty = [_]Description{
        .{ .command = "", .directory = "~/repo", .application = "Alacritty" },
        .empty,
    };
    const body_empty = text_write(&group, &one_empty, null, &buffers).body;
    try std.testing.expect(std.mem.indexOf(u8, body_empty, "Command:") == null);
    try std.testing.expect(std.mem.indexOf(u8, body_empty, "Directory:") == null);
    try std.testing.expect(std.mem.indexOf(u8, body_empty, "Application:") == null);

    // Worst-case full group with max-length escaped command, directory, application, and numbers.
    const max_u64 = std.math.maxInt(u64);
    const max_memory = procfs.Memory{
        .ram_bytes_total = max_u64,
        .ram_bytes_available = max_u64,
        .swap_bytes_free = 0,
    };
    const max_cmd: [command_length_max]u8 = @splat('&');
    const max_dir: [directory_length_max]u8 = @splat('&');
    const max_app: [application_length_max]u8 = @splat('&');
    var full: [members_max]Subject = undefined;
    var full_desc: [members_max]Description = undefined;
    for (&full, &full_desc) |*entry, *desc| {
        entry.* = .{
            .process = process_test("&&&&&&&&&&&&&&&", std.math.maxInt(i32), max_u64),
            .growth = .{ .bytes = max_u64, .within_ms = max_u64 },
            .size_bytes_resumed = max_u64,
            .stopped_seen = true,
        };
        desc.* = .{ .command = &max_cmd, .directory = &max_dir, .application = &max_app };
    }
    const longest = text_write(&full, &full_desc, max_memory, &buffers);
    try std.testing.expectEqualStrings("Paused 16 &&&&&&&&&&&&&&& processes", longest.summary);
    const expected_amps = members_max * name_length_max +
        command_length_max + directory_length_max + application_length_max;
    try std.testing.expectEqual(expected_amps, std.mem.count(u8, longest.body, "&amp;"));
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

test note_write {
    // Outcome notes cover single and grouped endings across all outcome combinations, with and
    // without RAM readings, and resume notes state the smallest doubling mark.
    var buffers: NoteBuffers = undefined;

    const single_quit = note_write(&.{ .ended = .{
        .name = "node",
        .outcomes = .{ .quit = 1, .killed_late = 0, .killed_growing = 0 },
        .available_percent = .{ .before = 6, .after = 30 },
    } }, &buffers);
    try std.testing.expectEqualStrings("node quit", single_quit.summary);
    try std.testing.expectEqualStrings(
        "node quit.\nRAM available went from 6% to 30%.",
        single_quit.body,
    );

    const single_late = note_write(&.{ .ended = .{
        .name = "node",
        .outcomes = .{ .quit = 0, .killed_late = 1, .killed_growing = 0 },
        .available_percent = null,
    } }, &buffers);
    try std.testing.expectEqualStrings("node was killed after 5 s", single_late.summary);
    try std.testing.expectEqualStrings(
        "node did not quit within 5 s and was killed.",
        single_late.body,
    );

    const single_growing = note_write(&.{ .ended = .{
        .name = "node",
        .outcomes = .{ .quit = 0, .killed_late = 0, .killed_growing = 1 },
        .available_percent = .{ .before = 10, .after = 25 },
    } }, &buffers);
    try std.testing.expectEqualStrings("node was killed while growing", single_growing.summary);
    try std.testing.expectEqualStrings(
        "node kept growing while quitting and was killed.\nRAM available went from 10% to 25%.",
        single_growing.body,
    );

    const group_mixed = note_write(&.{ .ended = .{
        .name = "node",
        .outcomes = .{ .quit = 2, .killed_late = 1, .killed_growing = 0 },
        .available_percent = .{ .before = 6, .after = 30 },
    } }, &buffers);
    try std.testing.expectEqualStrings("3 node processes ended", group_mixed.summary);
    try std.testing.expectEqualStrings(
        "3 node processes ended: 2 quit, 1 was killed after 5 s.\n" ++
            "RAM available went from 6% to 30%.",
        group_mixed.body,
    );

    const group_all_kinds = note_write(&.{ .ended = .{
        .name = "worker",
        .outcomes = .{ .quit = 1, .killed_late = 2, .killed_growing = 3 },
        .available_percent = null,
    } }, &buffers);
    try std.testing.expectEqualStrings("6 worker processes ended", group_all_kinds.summary);
    try std.testing.expectEqualStrings(
        "6 worker processes ended: 1 quit, 2 were killed after 5 s, 3 were killed while growing.",
        group_all_kinds.body,
    );

    const group_killed_only = note_write(&.{ .ended = .{
        .name = "worker",
        .outcomes = .{ .quit = 0, .killed_late = 1, .killed_growing = 1 },
        .available_percent = null,
    } }, &buffers);
    try std.testing.expectEqualStrings(
        "2 worker processes ended: 1 was killed after 5 s, 1 was killed while growing.",
        group_killed_only.body,
    );

    // Resume notes state the mark for one process or the smallest mark for a group.
    const mark_bytes_8_2 = 8 * gib + (2 * gib + 9) / 10;
    const resumed_one = note_write(&.{ .resumed = .{
        .name = "node",
        .count = 1,
        .mark_bytes_min = mark_bytes_8_2,
    } }, &buffers);
    try std.testing.expectEqualStrings("Resumed node", resumed_one.summary);
    try std.testing.expectEqualStrings(
        "Resumed node. poomd asks again if it grows past 8.2 GiB.",
        resumed_one.body,
    );

    const resumed_group = note_write(&.{ .resumed = .{
        .name = "<b>&x</b>",
        .count = 3,
        .mark_bytes_min = 4 * gib,
    } }, &buffers);
    try std.testing.expectEqualStrings("Resumed 3 <b>&x</b> processes", resumed_group.summary);
    try std.testing.expectEqualStrings(
        "Resumed 3 &lt;b&gt;&amp;x&lt;/b&gt; processes. " ++
            "poomd asks again if one grows past 4.0 GiB.",
        resumed_group.body,
    );

    // Worst-case lengths with maximum escaping, counts, percents, and saturated mark fit.
    const longest_ended = note_write(&.{ .ended = .{
        .name = "&&&&&&&&&&&&&&&",
        .outcomes = .{ .quit = 10, .killed_late = 3, .killed_growing = 3 },
        .available_percent = .{ .before = 100, .after = 100 },
    } }, &buffers);
    try std.testing.expectEqualStrings("16 &&&&&&&&&&&&&&& processes ended", longest_ended.summary);
    try std.testing.expectEqual(name_length_max, std.mem.count(u8, longest_ended.body, "&amp;"));

    const longest_resumed = note_write(&.{ .resumed = .{
        .name = "&&&&&&&&&&&&&&&",
        .count = members_max,
        .mark_bytes_min = std.math.maxInt(u64),
    } }, &buffers);
    try std.testing.expectEqualStrings(
        "Resumed 16 &&&&&&&&&&&&&&& processes",
        longest_resumed.summary,
    );
    try std.testing.expectEqual(name_length_max, std.mem.count(u8, longest_resumed.body, "&amp;"));

    // Watch-only notes report single and grouped growers with directory, application, and RAM,
    // without a command line, and fit a worst-case 16-member group.
    const watch_memory = procfs.Memory{
        .ram_bytes_total = 32 * gib,
        .ram_bytes_available = 4 * gib,
        .swap_bytes_free = 0,
    };
    const watch_subjects = [_]Subject{
        .{
            .process = process_test("node", 101, 2 * gib),
            .growth = .{ .bytes = 1 * gib, .within_ms = 500 },
            .size_bytes_resumed = null,
            .stopped_seen = false,
        },
        .{
            .process = process_test("node", 102, 1 * gib),
            .growth = .{ .bytes = 512 * mib, .within_ms = 500 },
            .size_bytes_resumed = null,
            .stopped_seen = false,
        },
    };
    const watch_descriptions = [_]Description{
        .{ .command = "", .directory = "~/repo", .application = "Alacritty" },
        .{ .command = "", .directory = "~/repo", .application = "Alacritty" },
    };
    const watched_one = note_write(&.{ .watched = .{
        .subjects = watch_subjects[0..1],
        .descriptions = watch_descriptions[0..1],
        .memory = watch_memory,
    } }, &buffers);
    try std.testing.expectEqualStrings("poomd would have paused node", watched_one.summary);
    try std.testing.expectEqualStrings(
        "node (PID 101): grew 1.0 GiB within 0.5 s, to 2.0 GiB.\n" ++
            "Directory: ~/repo\n" ++
            "Application: Alacritty\n" ++
            "12% of RAM (4.0 GiB) is available.\n" ++
            "Watch-only mode: nothing was paused.",
        watched_one.body,
    );

    const watched_group = note_write(&.{ .watched = .{
        .subjects = &watch_subjects,
        .descriptions = &watch_descriptions,
        .memory = null,
    } }, &buffers);
    try std.testing.expectEqualStrings(
        "poomd would have paused 2 node processes",
        watched_group.summary,
    );
    try std.testing.expect(std.mem.indexOf(u8, watched_group.body, "Command:") == null);
    try std.testing.expect(std.mem.indexOf(u8, watched_group.body, "Directory: ~/repo") != null);

    const max_u64 = std.math.maxInt(u64);
    const max_directory: [directory_length_max]u8 = @splat('&');
    const max_application: [application_length_max]u8 = @splat('&');
    var full_watch: [members_max]Subject = undefined;
    var full_watch_descriptions: [members_max]Description = undefined;
    for (&full_watch, &full_watch_descriptions) |*entry, *description| {
        entry.* = .{
            .process = process_test("&&&&&&&&&&&&&&&", std.math.maxInt(i32), max_u64),
            .growth = .{ .bytes = max_u64, .within_ms = max_u64 },
            .size_bytes_resumed = max_u64,
            .stopped_seen = false,
        };
        description.* = .{
            .command = "",
            .directory = &max_directory,
            .application = &max_application,
        };
    }
    const longest_watched = note_write(&.{ .watched = .{
        .subjects = &full_watch,
        .descriptions = &full_watch_descriptions,
        .memory = .{
            .ram_bytes_total = max_u64,
            .ram_bytes_available = max_u64,
            .swap_bytes_free = 0,
        },
    } }, &buffers);
    try std.testing.expectEqualStrings(
        "poomd would have paused 16 &&&&&&&&&&&&&&& processes",
        longest_watched.summary,
    );
    try std.testing.expect(std.mem.indexOf(u8, longest_watched.body, "Command:") == null);
    const expected_watch_amps = members_max * name_length_max +
        directory_length_max + application_length_max;
    try std.testing.expectEqual(
        expected_watch_amps,
        std.mem.count(u8, longest_watched.body, "&amp;"),
    );
}
