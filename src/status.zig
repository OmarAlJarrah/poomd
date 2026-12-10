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

const pid_digits_max = 10;
const count_digits_max = 10;
const state_name_length_max = "stopped".len;
const mode_name_length_max = "watch".len;
const path_length_max = linux.PATH_MAX;

const header_length_max: usize =
    ("State: \n".len + path_length_max) +
    ("poomd is not running, or has not started in this session\n".len + pid_digits_max +
        mode_name_length_max + 32) +
    ("RAM available: 100% ( of )\n".len + 2 * question.size_length_max);
const section_headers_length_max: usize = "Paused:\nQuitting:\nSpared:\n".len +
    "No paused, quitting, or spared processes.\n".len;
const record_line_length_max: usize = "  ".len + process_scan.name_length_max +
    " (PID , , mark ): \n".len + pid_digits_max + 2 * question.size_length_max +
    state_name_length_max;
const hint_text =
    "Paused processes stay paused until poomd starts again, or until you resume one\n" ++
    "with kill -CONT PID, which poomd will treat as a resume.\n";

/// Worst-case formatted standard output and standard error buffer sizes.
pub const output_length_max: usize = header_length_max + section_headers_length_max +
    state_file.records_max * record_line_length_max + hint_text.len;
pub const error_length_max: usize =
    "poomd status: ignored  malformed line(s) in \n".len + count_digits_max + path_length_max;

comptime {
    assert(state_name_length_max >= "running".len);
    assert(state_name_length_max >= "gone".len);
    assert(mode_name_length_max >= "act".len);
    assert(output_length_max <= 64 * 1024);
    assert(error_length_max <= 8 * 1024);
}

/// Reads the state file at `path` using real `/proc` readers and writes status to `outputs`.
pub fn run(path: [:0]const u8, outputs: Outputs) Exit {
    return run_with(path, outputs, Readers.system);
}

/// Runs `status` with injected `/proc` readers for unit testing over planted state files.
pub fn run_with(path: [:0]const u8, outputs: Outputs, readers: Readers) Exit {
    assert(path.len > 0);
    assert(path.len < path_length_max);
    assert(outputs.standard.buffer.len >= output_length_max);
    assert(outputs.error_stream.buffer.len >= error_length_max);

    var safe_path_buffer: [path_length_max]u8 = undefined;
    const safe_path_length = process_scan.text_sanitize(path, &safe_path_buffer);
    const safe_path = safe_path_buffer[0..safe_path_length];

    var records: [state_file.records_max]state_file.Record = undefined;
    const loaded = state_file.load_detailed(path, &records);
    if (loaded.status == .failed) {
        outputs.error_stream.print("poomd status: could not read {s}\n", .{safe_path});
        return .failed;
    }
    if (loaded.malformed > 0) {
        outputs.error_stream.print("poomd status: ignored {d} malformed line(s) in {s}\n", .{
            loaded.malformed, safe_path,
        });
    }

    outputs.standard.print("State: {s}\n", .{safe_path});
    if (loaded.status == .missing) {
        outputs.standard.print("poomd is not running, or has not started in this session\n", .{});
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
        if (offset == bytes.len) return;
        const wrote = linux.write(fd, bytes[offset..].ptr, bytes.len - offset);
        const err = linux.errno(wrote);
        if (err == .INTR) continue;
        if (err != .SUCCESS) return;
        if (wrote == 0) return;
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
            output.print("poomd is running (PID {d}, {s} mode)\n", .{ entry.identity.pid, mode });
            return .running;
        }
        output.print("poomd is not running (last PID {d}, {s} mode)\n", .{
            entry.identity.pid, mode,
        });
        return .not_running;
    }
    output.print("unknown whether poomd runs (no daemon record in state file)\n", .{});
    return .not_running;
}

fn memory_line_write(memory: ?procfs.Memory, output: *Writer) void {
    const reading = memory orelse {
        output.print("RAM available: unknown\n", .{});
        return;
    };
    assert(reading.ram_bytes_total > 0);
    assert(reading.ram_bytes_available <= reading.ram_bytes_total);
    var available_buffer: [question.size_length_max]u8 = undefined;
    var total_buffer: [question.size_length_max]u8 = undefined;
    const available = question.size_format(reading.ram_bytes_available, &available_buffer);
    const total = question.size_format(reading.ram_bytes_total, &total_buffer);
    output.print("RAM available: {d}% ({s} of {s})\n", .{
        question.available_percent(reading), available, total,
    });
}

/// Prints Paused, Quitting, and Spared sections; returns how many paused processes are stopped.
fn sections_write(
    records: []const state_file.Record,
    readers: Readers,
    output: *Writer,
) u32 {
    var paused_stopped: u32 = 0;
    var total_listed: u32 = 0;

    var printed_paused = false;
    for (records) |*record| {
        if (record.* != .paused) continue;
        if (!printed_paused) {
            output.print("Paused:\n", .{});
            printed_paused = true;
        }
        const entry = &record.paused.process;
        const state = readers.process_state(entry.identity);
        if (state == .stopped) paused_stopped += 1;
        process_line_write(entry, state, null, output);
        total_listed += 1;
    }

    var printed_quitting = false;
    for (records) |*record| {
        if (record.* != .quitting) continue;
        if (!printed_quitting) {
            output.print("Quitting:\n", .{});
            printed_quitting = true;
        }
        const entry = &record.quitting.process;
        process_line_write(entry, readers.process_state(entry.identity), null, output);
        total_listed += 1;
    }

    var printed_spared = false;
    for (records) |*record| {
        if (record.* != .spared) continue;
        if (!printed_spared) {
            output.print("Spared:\n", .{});
            printed_spared = true;
        }
        const entry = &record.spared.process;
        const mark = policy.mark_bytes(entry.size_bytes);
        process_line_write(entry, readers.process_state(entry.identity), mark, output);
        total_listed += 1;
    }

    if (total_listed == 0) output.print("No paused, quitting, or spared processes.\n", .{});
    assert(paused_stopped <= total_listed);
    return paused_stopped;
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
        output.print("  {s} (PID {d}, {s}, mark {s}): {s}\n", .{
            entry.name_slice(), entry.identity.pid, size, mark, @tagName(state),
        });
        return;
    }
    output.print("  {s} (PID {d}, {s}): {s}\n", .{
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
            300 => spared_state,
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

    // 6. Unreadable path (a directory) -> exit 1 with stderr error.
    {
        var standard = Writer.init(&output_buffer);
        var error_stream = Writer.init(&error_buffer);
        const outputs = Outputs{ .standard = &standard, .error_stream = &error_stream };
        const code = run_with("/tmp", outputs, FakeProc.readers);
        try testing.expectEqual(Exit.failed, code);
        try testing.expect(std.mem.indexOf(u8, error_stream.slice(), "could not read") != null);
    }
}
