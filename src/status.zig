//! Read-only status reporting for `poomd status`: prints whether poomd runs, its mode, RAM
//! available, and every paused, quitting and spared process from the state file.
//!
//! Nothing here locks memory, opens the bus, sends signals, writes files, or allocates.

const std = @import("std");
const assert = std.debug.assert;
const linux = std.os.linux;

const policy = @import("policy.zig");
const process = @import("linux/process.zig");
const process_scan = @import("linux/process_scan.zig");
const procfs = @import("linux/procfs.zig");
const question = @import("question.zig");
const state_file = @import("state_file.zig");

pub const Exit = enum(u8) {
    running = 0,
    failed = 1,
    usage = 2,
    not_running = 3,
};

pub const Readers = struct {
    memory_read: *const fn () ?procfs.Memory,
    process_state: *const fn (identity: process.Identity) process.State,

    pub const system = Readers{
        .memory_read = procfs.memory_read,
        .process_state = process.state_of,
    };
};

pub const Outputs = struct {
    standard: *Writer,
    error_stream: *Writer,
};

/// A fixed-capacity output buffer; nothing allocates.
pub const Writer = struct {
    buffer: []u8,
    length: usize,

    pub fn init(buffer: []u8) Writer {
        assert(buffer.len > 0);
        return .{ .buffer = buffer, .length = 0 };
    }

    pub fn slice(writer: *const Writer) []const u8 {
        assert(writer.length <= writer.buffer.len);
        return writer.buffer[0..writer.length];
    }

    pub fn print(writer: *Writer, comptime format: []const u8, args: anytype) void {
        assert(writer.length <= writer.buffer.len);
        const written = std.fmt.bufPrint(writer.buffer[writer.length..], format, args) catch
            unreachable;
        writer.length += written.len;
        assert(writer.length <= writer.buffer.len);
    }
};

const pid_digits_max = std.fmt.comptimePrint("{d}", .{std.math.maxInt(linux.pid_t)}).len;
const count_digits_max = std.fmt.comptimePrint("{d}", .{std.math.maxInt(u32)}).len;
const percent_digits_max = "100".len;
const state_name_length_max = length: {
    var max: usize = 0;
    for (std.enums.values(process.State)) |state| {
        max = @max(max, @tagName(state).len);
    }
    break :length max;
};
const mode_name_length_max = length: {
    var max: usize = 0;
    for (std.enums.values(state_file.Mode)) |mode| {
        max = @max(max, @tagName(mode).len);
    }
    break :length max;
};
const path_length_max = linux.PATH_MAX - 1;

const state_line_format = "State: {s}\n";
const daemon_running_format = "poomd is running (PID {d}, {s} mode)\n";
const daemon_not_running_format = "poomd is not running (last PID {d}, {s} mode)\n";
const daemon_missing_line = "poomd is not running, or has not started in this session\n";
const daemon_unknown_line = "unknown whether poomd runs (no daemon record in state file)\n";
const memory_line_format = "RAM available: {d}% ({s} of {s})\n";
const memory_unknown_line = "RAM available: unknown\n";
const section_paused_heading = "Paused:\n";
const section_quitting_heading = "Quitting:\n";
const section_spared_heading = "Spared:\n";
const section_empty_line = "No paused, quitting, or spared processes.\n";
const process_line_format = "  {s} (PID {d}, {s}): {s}\n";
const spared_line_format = "  {s} (PID {d}, {s}, mark {s}): {s}\n";
const hint_text =
    "Paused processes stay paused until poomd starts again, or until you resume one\n" ++
    "with kill -CONT PID, which poomd will treat as a resume.\n";
const error_read_format = "poomd status: could not read {s}\n";
const error_malformed_format = "poomd status: ignored {d} malformed line(s) in {s}\n";
const error_extra_format = "poomd status: ignored {d} extra record(s) in {s}\n";

const state_line_length_max: usize = state_line_format.len - "{s}".len + path_length_max;
const daemon_running_length_max: usize = daemon_running_format.len - "{d}{s}".len +
    pid_digits_max + mode_name_length_max;
const daemon_not_running_length_max: usize = daemon_not_running_format.len - "{d}{s}".len +
    pid_digits_max + mode_name_length_max;
const daemon_line_length_max: usize = @max(
    daemon_missing_line.len,
    @max(
        daemon_running_length_max,
        @max(daemon_not_running_length_max, daemon_unknown_line.len),
    ),
);
const memory_line_length_max: usize = @max(
    memory_unknown_line.len,
    memory_line_format.len - "{d}{s}{s}".len + percent_digits_max + 2 * question.size_length_max,
);
const header_length_max: usize = state_line_length_max + daemon_line_length_max +
    memory_line_length_max;
const section_headings_length_max: usize = section_paused_heading.len +
    section_quitting_heading.len + section_spared_heading.len;
const process_line_length_max: usize = process_line_format.len - "{s}{d}{s}{s}".len +
    process_scan.name_length_max + pid_digits_max + question.size_length_max +
    state_name_length_max;
const spared_line_length_max: usize = spared_line_format.len - "{s}{d}{s}{s}{s}".len +
    process_scan.name_length_max + pid_digits_max + 2 * question.size_length_max +
    state_name_length_max;
const record_line_length_max: usize = @max(process_line_length_max, spared_line_length_max);
const sections_length_max: usize = @max(
    section_empty_line.len,
    section_headings_length_max + state_file.records_max * record_line_length_max,
);

/// Worst-case formatted standard output and standard error buffer sizes.
pub const output_length_max: usize = header_length_max + sections_length_max + hint_text.len;
const error_read_length_max: usize = error_read_format.len - "{s}".len + path_length_max;
const error_malformed_length_max: usize = error_malformed_format.len - "{d}{s}".len +
    count_digits_max + path_length_max;
const error_extra_length_max: usize = error_extra_format.len - "{d}{s}".len +
    count_digits_max + path_length_max;
pub const error_length_max: usize = @max(
    error_read_length_max,
    error_malformed_length_max + error_extra_length_max,
);

comptime {
    assert(pid_digits_max == 10);
    assert(count_digits_max == 10);
    assert(state_name_length_max >= "stopped".len);
    assert(state_name_length_max >= "running".len);
    assert(state_name_length_max >= "gone".len);
    assert(mode_name_length_max >= "act".len);
    assert(mode_name_length_max >= "watch".len);
    assert(record_line_length_max >= spared_line_length_max);
    assert(record_line_length_max >= process_line_length_max);
    assert(output_length_max <= 64 * 1024);
    assert(error_length_max <= 16 * 1024); // Fits both malformed and extra warnings at PATH_MAX.
}

/// Reads the state file at `path` using real `/proc` readers and writes status to `outputs`.
pub fn run(path: [:0]const u8, outputs: Outputs) Exit {
    return run_with(path, outputs, Readers.system);
}

/// Runs `status` with injected `/proc` readers for unit testing over planted state files.
pub fn run_with(path: [:0]const u8, outputs: Outputs, readers: Readers) Exit {
    assert(path.len > 0);
    assert(path[0] == '/');
    assert(path.len <= path_length_max);
    assert(outputs.standard.buffer.len >= output_length_max);
    assert(outputs.standard.length == 0);
    assert(outputs.error_stream.buffer.len >= error_length_max);
    assert(outputs.error_stream.length == 0);

    var safe_path_buffer: [path_length_max]u8 = undefined;
    const safe_path_length = process_scan.text_sanitize(path, &safe_path_buffer);
    assert(safe_path_length == path.len);
    const safe_path = safe_path_buffer[0..safe_path_length];

    var records: [state_file.records_max]state_file.Record = undefined;
    const loaded = state_file.load_detailed(path, &records);
    if (loaded.status == .failed) {
        outputs.error_stream.print(error_read_format, .{safe_path});
        return .failed;
    }
    if (loaded.malformed > 0) {
        outputs.error_stream.print(error_malformed_format, .{ loaded.malformed, safe_path });
    }
    if (loaded.extra > 0) {
        outputs.error_stream.print(error_extra_format, .{ loaded.extra, safe_path });
    }

    outputs.standard.print(state_line_format, .{safe_path});
    if (loaded.status == .missing) {
        assert(loaded.malformed == 0);
        assert(loaded.extra == 0);
        outputs.standard.print(daemon_missing_line, .{});
        memory_line_write(readers.memory_read(), outputs.standard);
        return .not_running;
    }

    const slice = records[0..loaded.count];
    const exit_code = daemon_line_write(slice, readers, outputs.standard);
    memory_line_write(readers.memory_read(), outputs.standard);
    const paused_stopped = sections_write(slice, readers, outputs.standard);
    if (exit_code == .not_running) {
        if (paused_stopped > 0) outputs.standard.print(hint_text, .{});
    }
    return exit_code;
}

/// Writes `bytes` completely to `fd`, retrying on EINTR; ignores broken pipe or other errors.
pub fn write_fd(fd: linux.fd_t, bytes: []const u8) void {
    assert(fd == linux.STDOUT_FILENO or fd == linux.STDERR_FILENO);
    var offset: usize = 0;
    for (0..bytes.len + 64) |_| {
        assert(offset <= bytes.len);
        if (offset == bytes.len) return;
        const wrote = linux.write(fd, bytes[offset..].ptr, bytes.len - offset);
        const write_errno = linux.errno(wrote);
        if (write_errno == .INTR) continue;
        if (write_errno != .SUCCESS) return;
        if (wrote == 0) return;
        assert(wrote <= bytes.len - offset);
        offset += wrote;
    }
}

fn daemon_line_write(
    records: []const state_file.Record,
    readers: Readers,
    output: *Writer,
) Exit {
    for (records) |*record| {
        if (record.* != .daemon) continue;
        const entry = record.daemon;
        assert(entry.identity.pid > 0);
        const mode = @tagName(entry.mode);
        if (readers.process_state(entry.identity) != .gone) {
            output.print(daemon_running_format, .{ entry.identity.pid, mode });
            return .running;
        }
        output.print(daemon_not_running_format, .{ entry.identity.pid, mode });
        return .not_running;
    }
    output.print(daemon_unknown_line, .{});
    return .not_running;
}

fn memory_line_write(memory: ?procfs.Memory, output: *Writer) void {
    const reading = memory orelse {
        output.print(memory_unknown_line, .{});
        return;
    };
    assert(reading.ram_bytes_total > 0);
    assert(reading.ram_bytes_available <= reading.ram_bytes_total);
    var available_buffer: [question.size_length_max]u8 = undefined;
    var total_buffer: [question.size_length_max]u8 = undefined;
    const available = question.size_format(reading.ram_bytes_available, &available_buffer);
    const total = question.size_format(reading.ram_bytes_total, &total_buffer);
    output.print(memory_line_format, .{
        question.available_percent(reading), available, total,
    });
}

const SectionCounts = struct {
    listed: u32,
    stopped: u32,
};

/// Prints Paused, Quitting, and Spared sections; returns how many paused processes are stopped.
fn sections_write(
    records: []const state_file.Record,
    readers: Readers,
    output: *Writer,
) u32 {
    const paused = section_write(.paused, section_paused_heading, records, readers, output);
    const quitting = section_write(.quitting, section_quitting_heading, records, readers, output);
    const spared = section_write(.spared, section_spared_heading, records, readers, output);
    const total_listed = paused.listed + quitting.listed + spared.listed;
    assert(total_listed <= records.len);
    if (total_listed == 0) output.print(section_empty_line, .{});
    assert(paused.stopped <= total_listed);
    return paused.stopped;
}

fn section_write(
    comptime tag: std.meta.Tag(state_file.Record),
    comptime heading: []const u8,
    records: []const state_file.Record,
    readers: Readers,
    output: *Writer,
) SectionCounts {
    assert(tag != .daemon);
    assert(heading.len > 0);
    var counts = SectionCounts{ .listed = 0, .stopped = 0 };
    for (records) |*record| {
        if (record.* != tag) continue;
        if (counts.listed == 0) output.print(heading, .{});
        const entry = &@field(record.*, @tagName(tag)).process;
        const state = readers.process_state(entry.identity);
        if (state == .stopped) counts.stopped += 1;
        const mark: ?u64 = if (tag == .spared) policy.mark_bytes(entry.size_bytes) else null;
        process_line_write(entry, state, mark, output);
        counts.listed += 1;
    }
    assert(counts.stopped <= counts.listed);
    assert(counts.listed <= records.len);
    return counts;
}

fn process_line_write(
    entry: *const process_scan.Process,
    state: process.State,
    mark_bytes_optional: ?u64,
    output: *Writer,
) void {
    assert(entry.identity.pid > 0);
    assert(entry.name_length > 0);
    var size_buffer: [question.size_length_max]u8 = undefined;
    const size = question.size_format(entry.size_bytes, &size_buffer);
    if (mark_bytes_optional) |mark_bytes| {
        var mark_buffer: [question.size_length_max]u8 = undefined;
        const mark = question.size_format(mark_bytes, &mark_buffer);
        output.print(spared_line_format, .{
            entry.name_slice(), entry.identity.pid, size, mark, @tagName(state),
        });
        return;
    }
    output.print(process_line_format, .{
        entry.name_slice(), entry.identity.pid, size, @tagName(state),
    });
}

const testing = std.testing;
const gib = 1024 * 1024 * 1024;

const FakeProc = struct {
    var memory: ?procfs.Memory = .{
        .ram_bytes_total = 32 * gib,
        .ram_bytes_available = 16 * gib,
        .swap_bytes_free = 0,
    };
    var daemon_alive: bool = true;
    var daemon_start_ticks: u64 = 100;
    var paused_state: process.State = .stopped;
    var quitting_state: process.State = .running;
    var spared_state: process.State = .running;

    fn memory_read() ?procfs.Memory {
        return memory;
    }

    fn process_state(identity: process.Identity) process.State {
        return switch (identity.pid) {
            10 => if (daemon_alive and identity.start_ticks == daemon_start_ticks)
                .running
            else
                .gone,
            100 => paused_state,
            200 => quitting_state,
            300, std.math.maxInt(linux.pid_t) => spared_state,
            else => .gone,
        };
    }

    const readers = Readers{ .memory_read = memory_read, .process_state = process_state };
};

fn test_file_write(path: [:0]const u8, content: []const u8) void {
    const fd_raw = linux.open(path, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .TRUNC = true,
        .CLOEXEC = true,
    }, 0o600);
    assert(linux.errno(fd_raw) == .SUCCESS);
    const fd: linux.fd_t = @intCast(fd_raw);
    defer _ = linux.close(fd);
    const wrote = linux.write(fd, content.ptr, content.len);
    assert(linux.errno(wrote) == .SUCCESS);
    assert(wrote == content.len);
}

test "run_with: covers running, not running, missing file, no daemon, gone, and malformed" {
    // Plants state files under /tmp and checks output, stderr warnings, and exit codes across
    // running, stopped, missing, legacy, reused PID, unreadable path, escapes, and bad lines.
    var path_buffer: [128]u8 = undefined;
    const pid = linux.getpid();
    const path = std.mem.printSentinel(
        &path_buffer,
        "/tmp/poomd-status-test-{d}.state",
        .{pid},
        0,
    ) catch unreachable;
    defer _ = linux.unlink(path);

    var output_buffer: [output_length_max]u8 = undefined;
    var error_buffer: [error_length_max]u8 = undefined;

    // 1. Missing state file -> exit 3 with clear message.
    _ = linux.unlink(path);
    {
        var standard = Writer.init(&output_buffer);
        var error_stream = Writer.init(&error_buffer);
        const outputs = Outputs{ .standard = &standard, .error_stream = &error_stream };
        const code = run_with(path, outputs, FakeProc.readers);
        try testing.expectEqual(Exit.not_running, code);
        try testing.expectEqualStrings("", error_stream.slice());
        try testing.expect(
            std.mem.indexOf(u8, standard.slice(), "not started in this session") != null,
        );
        try testing.expect(std.mem.indexOf(u8, standard.slice(), "RAM available: 50%") != null);
    }

    // 2. Running daemon (watch mode) with paused, quitting, spared, escapes, and bad line.
    FakeProc.daemon_alive = true;
    FakeProc.daemon_start_ticks = 100;
    FakeProc.paused_state = .stopped;
    FakeProc.quitting_state = .running;
    FakeProc.spared_state = .gone;
    test_file_write(path, "daemon 10 100 watch\n" ++
        "paused 100 1000 2147483648 7 bad\x1bname\n" ++
        "quitting 200 2000 1073741824 55000 worker\n" ++
        "spared 300 3000 2147483648 cargo\n" ++
        "garbage line\n");
    {
        var standard = Writer.init(&output_buffer);
        var error_stream = Writer.init(&error_buffer);
        const outputs = Outputs{ .standard = &standard, .error_stream = &error_stream };
        const code = run_with(path, outputs, FakeProc.readers);
        try testing.expectEqual(Exit.running, code);
        try testing.expect(
            std.mem.indexOf(u8, error_stream.slice(), "ignored 1 malformed line") != null,
        );
        try testing.expect(
            std.mem.indexOf(u8, standard.slice(), "poomd is running (PID 10, watch mode)") != null,
        );
        try testing.expect(
            std.mem.indexOf(u8, standard.slice(), "bad?name (PID 100, 2.0 GiB): stopped") != null,
        );
        try testing.expect(std.mem.indexOfScalar(u8, standard.slice(), 0x1b) == null);
        try testing.expect(
            std.mem.indexOf(u8, standard.slice(), "worker (PID 200, 1.0 GiB): running") != null,
        );
        const spared_expected = "cargo (PID 300, 2.0 GiB, mark 4.0 GiB): gone";
        try testing.expect(std.mem.indexOf(u8, standard.slice(), spared_expected) != null);
        try testing.expect(std.mem.indexOf(u8, standard.slice(), "kill -CONT") == null);
    }

    // 3. Reused daemon PID (start_ticks differs) with a stopped paused process -> exit 3 + hint.
    FakeProc.daemon_start_ticks = 999; // PID 10 now has another start time.
    {
        var standard = Writer.init(&output_buffer);
        var error_stream = Writer.init(&error_buffer);
        const outputs = Outputs{ .standard = &standard, .error_stream = &error_stream };
        const code = run_with(path, outputs, FakeProc.readers);
        try testing.expectEqual(Exit.not_running, code);
        try testing.expect(std.mem.indexOf(u8, standard.slice(), "poomd is not running") != null);
        try testing.expect(std.mem.indexOf(u8, standard.slice(), "kill -CONT PID") != null);
    }

    // 4. Legacy state file without a daemon record -> "unknown whether poomd runs", exit 3.
    test_file_write(path, "paused 100 1000 1073741824 0 node\n");
    {
        var standard = Writer.init(&output_buffer);
        var error_stream = Writer.init(&error_buffer);
        const outputs = Outputs{ .standard = &standard, .error_stream = &error_stream };
        const code = run_with(path, outputs, FakeProc.readers);
        try testing.expectEqual(Exit.not_running, code);
        try testing.expect(
            std.mem.indexOf(u8, standard.slice(), "unknown whether poomd runs") != null,
        );
        try testing.expect(std.mem.indexOf(u8, standard.slice(), "kill -CONT PID") != null);
    }

    // 5. Running daemon with no process records and unreadable meminfo -> exit 0, empty note.
    FakeProc.daemon_start_ticks = 100;
    FakeProc.memory = null;
    defer FakeProc.memory = .{
        .ram_bytes_total = 32 * gib,
        .ram_bytes_available = 16 * gib,
        .swap_bytes_free = 0,
    };
    test_file_write(path, "daemon 10 100 act\n");
    {
        var standard = Writer.init(&output_buffer);
        var error_stream = Writer.init(&error_buffer);
        const outputs = Outputs{ .standard = &standard, .error_stream = &error_stream };
        const code = run_with(path, outputs, FakeProc.readers);
        try testing.expectEqual(Exit.running, code);
        try testing.expect(std.mem.indexOf(u8, standard.slice(), "RAM available: unknown") != null);
        try testing.expect(
            std.mem.indexOf(u8, standard.slice(), "No paused, quitting, or spared") != null,
        );
    }

    // 6. Unreadable path (a directory) -> exit 1 with stderr error, left untouched on disk.
    {
        var unreadable_buffer: [128]u8 = undefined;
        const unreadable_path = std.mem.printSentinel(
            &unreadable_buffer,
            "/tmp/poomd-status-dir-{d}.state",
            .{pid},
            0,
        ) catch unreachable;
        var moved_buffer: [160]u8 = undefined;
        const moved_path = std.mem.printSentinel(
            &moved_buffer,
            "{s}.unreadable",
            .{unreadable_path},
            0,
        ) catch unreachable;
        assert(linux.errno(linux.mkdir(unreadable_path, 0o700)) == .SUCCESS);
        defer _ = linux.rmdir(unreadable_path);

        var standard = Writer.init(&output_buffer);
        var error_stream = Writer.init(&error_buffer);
        const outputs = Outputs{ .standard = &standard, .error_stream = &error_stream };
        const code = run_with(unreadable_path, outputs, FakeProc.readers);
        try testing.expectEqual(Exit.failed, code);
        try testing.expect(std.mem.indexOf(u8, error_stream.slice(), "could not read") != null);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.access(unreadable_path, 0)));
        try testing.expectEqual(linux.E.NOENT, linux.errno(linux.access(moved_path, 0)));
    }
}

test "run_with: not_running when daemon PID is dead and when paused processes are not stopped" {
    // Plants state files with a dead daemon PID (matching start ticks) and checks both a stopped
    // paused process (hint printed) and running/gone paused processes (hint omitted).
    var path_buffer: [128]u8 = undefined;
    const pid = linux.getpid();
    const path = std.mem.printSentinel(
        &path_buffer,
        "/tmp/poomd-status-dead-test-{d}.state",
        .{pid},
        0,
    ) catch unreachable;
    defer _ = linux.unlink(path);

    FakeProc.daemon_alive = false;
    FakeProc.daemon_start_ticks = 100;
    FakeProc.paused_state = .stopped;
    defer {
        FakeProc.daemon_alive = true;
        FakeProc.paused_state = .stopped;
    }

    var output_buffer: [output_length_max]u8 = undefined;
    var error_buffer: [error_length_max]u8 = undefined;

    test_file_write(path, "daemon 10 100 act\npaused 100 1000 1073741824 1 app\n");
    {
        var standard = Writer.init(&output_buffer);
        var error_stream = Writer.init(&error_buffer);
        const code = run_with(path, .{
            .standard = &standard,
            .error_stream = &error_stream,
        }, FakeProc.readers);
        try testing.expectEqual(Exit.not_running, code);
        try testing.expect(
            std.mem.indexOf(u8, standard.slice(), "poomd is not running (last PID 10, act mode)") !=
                null,
        );
        try testing.expect(std.mem.indexOf(u8, standard.slice(), "kill -CONT PID") != null);
    }

    // When paused records are running or gone (paused_stopped == 0), omit the resume hint.
    FakeProc.paused_state = .running;
    test_file_write(path, "daemon 10 100 act\n" ++
        "paused 100 1000 1073741824 1 app\n" ++
        "paused 101 1001 1073741824 2 other\n");
    {
        var standard = Writer.init(&output_buffer);
        var error_stream = Writer.init(&error_buffer);
        const code = run_with(path, .{
            .standard = &standard,
            .error_stream = &error_stream,
        }, FakeProc.readers);
        try testing.expectEqual(Exit.not_running, code);
        try testing.expect(
            std.mem.indexOf(u8, standard.slice(), "poomd is not running (last PID 10, act mode)") !=
                null,
        );
        try testing.expect(
            std.mem.indexOf(u8, standard.slice(), "app (PID 100, 1.0 GiB): running") != null,
        );
        try testing.expect(
            std.mem.indexOf(u8, standard.slice(), "other (PID 101, 1.0 GiB): gone") != null,
        );
        try testing.expect(std.mem.indexOf(u8, standard.slice(), "kill -CONT") == null);
    }
}

test "run_with: reports extra records and fits nested PATH_MAX - 1 path with 128 max records" {
    // Creates a nested directory tree reaching path_length_max (PATH_MAX - 1), writes 128
    // max-length spared records plus a malformed line and extra records, and verifies exact
    // output_length_max and error_length_max bounds via Writer as well as run_with.
    var path_buffer: [path_length_max + 1]u8 = undefined;
    var dir_ends: [24]usize = undefined;
    var dir_count: usize = 0;

    const base = std.fmt.bufPrint(&path_buffer, "/tmp/poomd-max-{d}", .{linux.getpid()}) catch
        unreachable;
    var length: usize = base.len;
    path_buffer[length] = 0;
    assert(linux.errno(linux.mkdir(@ptrCast(&path_buffer), 0o700)) == .SUCCESS);
    dir_ends[dir_count] = length;
    dir_count += 1;
    defer {
        for (0..dir_ends.len) |_| {
            if (dir_count == 0) break;
            dir_count -= 1;
            path_buffer[dir_ends[dir_count]] = 0;
            _ = linux.rmdir(@ptrCast(&path_buffer));
        }
    }

    for (0..dir_ends.len - 1) |_| {
        const remaining = path_length_max - length;
        if (remaining <= 256) break;
        const segment_length = @min(241, remaining - 2);
        path_buffer[length] = '/';
        @memset(path_buffer[length + 1 ..][0 .. segment_length - 1], 'a');
        length += segment_length;
        path_buffer[length] = 0;
        assert(linux.errno(linux.mkdir(@ptrCast(&path_buffer), 0o700)) == .SUCCESS);
        dir_ends[dir_count] = length;
        dir_count += 1;
    }
    const leaf_remaining = path_length_max - length;
    assert(leaf_remaining >= 2);
    assert(leaf_remaining <= 256);
    path_buffer[length] = '/';
    @memset(path_buffer[length + 1 ..][0 .. leaf_remaining - 1], 's');
    length += leaf_remaining;
    assert(length == path_length_max);
    path_buffer[length] = 0;
    const path: [:0]const u8 = path_buffer[0..length :0];
    defer _ = linux.unlink(path);

    var file_buffer: [12 * 1024]u8 = undefined;
    var file_length: usize = 0;
    const spared_line = std.fmt.comptimePrint(
        "spared {d} {d} {d} fifteen_letters\n",
        .{ std.math.maxInt(linux.pid_t), std.math.maxInt(u64), std.math.maxInt(u64) },
    );
    for (0..state_file.records_max + 2) |_| {
        @memcpy(file_buffer[file_length..][0..spared_line.len], spared_line);
        file_length += spared_line.len;
    }
    const malformed_line = "bad line\n";
    @memcpy(file_buffer[file_length..][0..malformed_line.len], malformed_line);
    file_length += malformed_line.len;
    test_file_write(path, file_buffer[0..file_length]);

    FakeProc.spared_state = .stopped;
    FakeProc.memory = .{
        .ram_bytes_total = std.math.maxInt(u64),
        .ram_bytes_available = std.math.maxInt(u64),
        .swap_bytes_free = 0,
    };
    defer {
        FakeProc.spared_state = .running;
        FakeProc.memory = .{
            .ram_bytes_total = 32 * gib,
            .ram_bytes_available = 16 * gib,
            .swap_bytes_free = 0,
        };
    }

    var output_buffer: [output_length_max]u8 = undefined;
    var error_buffer: [error_length_max]u8 = undefined;
    var standard = Writer.init(&output_buffer);
    var error_stream = Writer.init(&error_buffer);
    const code = run_with(path, .{
        .standard = &standard,
        .error_stream = &error_stream,
    }, FakeProc.readers);
    try testing.expectEqual(Exit.not_running, code);
    const malformed_needle = "poomd status: ignored 1 malformed line(s) in ";
    try testing.expect(std.mem.indexOf(u8, error_stream.slice(), malformed_needle) != null);
    const extra_needle = "poomd status: ignored 2 extra record(s) in ";
    try testing.expect(std.mem.indexOf(u8, error_stream.slice(), extra_needle) != null);
    try testing.expect(std.mem.indexOf(u8, standard.slice(), daemon_unknown_line) != null);
    try testing.expect(std.mem.indexOf(u8, standard.slice(), "RAM available: 100% (") != null);
    try testing.expectEqual(
        state_file.records_max,
        std.mem.count(u8, standard.slice(), "fifteen_letters (PID 2147483647, "),
    );

    // Direct worst-case Writer check against exact output_length_max and error_length_max.
    var max_path: [path_length_max]u8 = @splat('p');
    max_path[0] = '/';
    var max_size_buffer: [question.size_length_max]u8 = undefined;
    const max_size = question.size_format(std.math.maxInt(u64), &max_size_buffer);

    var worst_standard = Writer.init(&output_buffer);
    worst_standard.print(state_line_format, .{&max_path});
    worst_standard.print(daemon_unknown_line, .{});
    worst_standard.print(memory_line_format, .{ 100, max_size, max_size });
    worst_standard.print(section_paused_heading, .{});
    worst_standard.print(section_quitting_heading, .{});
    worst_standard.print(section_spared_heading, .{});
    for (0..state_file.records_max) |_| {
        worst_standard.print(spared_line_format, .{
            "fifteen_letters",
            std.math.maxInt(linux.pid_t),
            max_size,
            max_size,
            "stopped",
        });
    }
    worst_standard.print(hint_text, .{});
    try testing.expectEqual(output_length_max, worst_standard.slice().len);

    var worst_error = Writer.init(&error_buffer);
    worst_error.print(error_malformed_format, .{ std.math.maxInt(u32), &max_path });
    worst_error.print(error_extra_format, .{ std.math.maxInt(u32), &max_path });
    try testing.expectEqual(error_length_max, worst_error.slice().len);

    var read_error = Writer.init(&error_buffer);
    read_error.print(error_read_format, .{&max_path});
    try testing.expect(read_error.slice().len <= error_length_max);
}
