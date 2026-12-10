//! Who may be paused, and when: the decisions, as pure functions of what poomd read.

const std = @import("std");
const assert = std.debug.assert;

const procfs = @import("linux/procfs.zig");
const Identity = @import("linux/process.zig").Identity;
const Process = @import("linux/process_scan.zig").Process;
const name_length_max = @import("linux/process_scan.zig").name_length_max;
const name_sanitize = @import("linux/process_scan.zig").name_sanitize;

/// The user manager's slices whose processes qualify: applications and background services.
/// The desktop itself lives in session.slice, which is not here.
pub const slices_admitted = [_][]const u8{ "app.slice", "background.slice" };

/// The system monitor, which the question opens, as the kernel names plasma-systemmonitor in 15
/// characters. desktop.zig holds it to the program it starts.
pub const name_monitor = "plasma-systemmo";

/// Terminals and multiplexers, as the kernel names them in at most 15 characters: pausing one
/// would freeze every session inside it. A server that renames itself is listed by the name it
/// takes ("tmux: server"), and a long name as the kernel cuts it ("gnome-terminal-" for
/// gnome-terminal-server). And the system monitor, which the question opens.
pub const names_protected = [_][]const u8{
    "alacritty",
    "foot",
    "ghostty",
    "gnome-terminal-",
    "kitty",
    "konsole",
    name_monitor,
    "ptyxis",
    "ptyxis-agent",
    "screen",
    "tmux",
    "tmux: client",
    "tmux: server",
    "wezterm-gui",
    "wezterm-mux-ser",
    "yakuake",
    "zellij",
};

comptime {
    // Sanitizing a name at compile time takes a few branches a byte, past the default quota.
    @setEvalBranchQuota(20 * name_length_max * names_protected.len);
    for (names_protected) |name| {
        assert(name.len > 0);
        assert(name.len <= name_length_max);
        // The scan compares a process's name once made safe, so a protected name that
        // `name_sanitize` would change could never match, and would protect nothing.
        var sanitized: [name_length_max]u8 = undefined;
        const length = name_sanitize(name, &sanitized);
        assert(std.mem.eql(u8, sanitized[0..length], name));
    }
    for (slices_admitted) |slice| assert(std.mem.endsWith(u8, slice, ".slice"));
}

pub const Assessment = struct {
    /// RAM available is below the threshold, or will be by the next check at the rate it falls.
    low: bool,
    /// Within twice the threshold, now or by the next check: poomd scans processes, so that it
    /// has history when memory turns low.
    near: bool,
    /// RAM available plus swap free fell at least `fall_bytes_min` from the most it was since
    /// the window started.
    falling: bool,
};

/// Growers that grew at least 1/`growers_alike_divisor` as much as the biggest are paused with
/// it: test workers run side by side grow alike, and are one runaway.
pub const growers_alike_divisor = 2;

const mib_bytes = 1024 * 1024;
const gib_bytes = 1024 * mib_bytes;

/// A process the user resumed, spared until it reaches `mark_bytes(size_bytes_resumed)`.
pub const Spared = struct {
    identity: Identity,
    size_bytes_resumed: u64,
};

/// A process already reported in watch-only mode during the current episode, with its size at
/// the report so later growth can be given back before memory is assessed.
pub const Reported = struct {
    identity: Identity,
    size_bytes_reported: u64,
};

/// What the reported processes took since their report, which watch-only mode gives back to
/// RAM available and to the free bytes before assessing. Processes gone count nothing.
pub fn reported_growth_bytes(options: struct {
    reported: []const Reported,
    processes: []const Process,
}) u64 {
    assert(processes_sorted(options.processes));
    var total: u64 = 0;
    for (options.reported) |*entry| {
        assert(entry.identity.pid > 0);
        const current = process_find(options.processes, entry.identity) orelse continue;
        if (current.size_bytes > entry.size_bytes_reported) {
            total +|= current.size_bytes - entry.size_bytes_reported;
        }
    }
    return total;
}

/// How long Quit waits for a process to exit after SIGTERM before sending SIGKILL.
pub const quit_grace_ms = 5 * std.time.ms_per_s;
/// How long after a quitting process's deadline a restart still honours the user's Quit answer.
pub const quit_restore_window_ms = 60 * std.time.ms_per_s;

comptime {
    assert(quit_grace_ms > 0);
    assert(quit_restore_window_ms >= quit_grace_ms);
}

pub const QuitVerdict = enum { wait, quit, kill_late, kill_growing };

pub const QuitCheck = struct {
    size_bytes_start: u64,
    /// Null when the process is gone (a zombie included).
    size_bytes_now: ?u64,
    now_ms: u64,
    deadline_ms: u64,
    growth_bytes_min: u64,
};

/// Decides what to do with a quitting process on one check: gone means it quit, growth past the
/// threshold kills it at once, passing its deadline kills it, and otherwise it waits.
pub fn quit_verdict(check: QuitCheck) QuitVerdict {
    assert(check.growth_bytes_min > 0);
    const size_now = check.size_bytes_now orelse return .quit;
    if (size_now >= check.size_bytes_start) {
        if (size_now - check.size_bytes_start >= check.growth_bytes_min) return .kill_growing;
    }
    if (check.now_ms >= check.deadline_ms) return .kill_late;
    return .wait;
}

/// The size from which a spared process may be paused again: the larger of twice its size at
/// the resume and that size plus 1 GiB, saturating.
pub fn mark_bytes(size_bytes_resumed: u64) u64 {
    const doubled = size_bytes_resumed +| size_bytes_resumed;
    const plus_gib = size_bytes_resumed +| gib_bytes;
    const mark = @max(doubled, plus_gib);
    assert(mark >= size_bytes_resumed);
    assert(mark >= gib_bytes);
    return mark;
}

/// RAM available at the next check, `interval_ms` away, if it keeps falling at the rate it fell
/// since the last check, `elapsed_ms` ago. When it did not fall, it stays as it is.
pub fn available_project(options: struct {
    available_bytes: u64,
    available_bytes_last: u64,
    elapsed_ms: u64,
    interval_ms: u32,
}) u64 {
    assert(options.interval_ms > 0);
    const available_bytes = options.available_bytes;
    if (available_bytes == 0) return 0;
    if (options.available_bytes_last <= available_bytes) return available_bytes;
    if (options.elapsed_ms == 0) return available_bytes; // No time between them: no rate.

    // Wide, since the numbers are the kernel's: the product of a fall and an interval.
    const fall_bytes: u128 = options.available_bytes_last - available_bytes;
    const fall_bytes_next = fall_bytes * options.interval_ms / options.elapsed_ms;
    const available_bytes_next = available_bytes -| std.math.lossyCast(u64, fall_bytes_next);
    assert(available_bytes_next < available_bytes or fall_bytes_next == 0);
    return available_bytes_next;
}

pub fn memory_assess(options: struct {
    ram_bytes_total: u64,
    /// RAM available now (with reported growth given back in watch-only mode, capped at total).
    available_bytes: u64,
    /// RAM available at the next check: `available_project`'s.
    available_bytes_next: u64,
    /// RAM available plus swap free (with reported growth given back in watch-only mode).
    free_bytes: u64,
    /// The most RAM available plus swap free since the window started; null without one.
    free_bytes_peak: ?u64,
    available_percent_low: u32,
    fall_bytes_min: u64,
}) Assessment {
    assert(options.ram_bytes_total > 0);
    assert(options.available_bytes <= options.ram_bytes_total);
    assert(options.available_bytes_next <= options.available_bytes);
    assert(options.available_percent_low > 0);
    assert(options.available_percent_low < 100);

    // Wide, since the numbers are the kernel's: up to 198 times total RAM. The next check's
    // available RAM is the lower: it equals now's when memory does not fall.
    const available_scaled = @as(u128, options.available_bytes_next) * 100;
    const threshold_scaled = @as(u128, options.ram_bytes_total) * options.available_percent_low;
    const free_bytes = options.free_bytes;
    var free_bytes_fallen = false;
    if (options.free_bytes_peak) |peak| {
        // The peak is the most seen before this check: memory may have risen above it since,
        // which is no fall.
        if (peak >= free_bytes) free_bytes_fallen = peak - free_bytes >= options.fall_bytes_min;
    }
    const assessment = Assessment{
        .low = available_scaled < threshold_scaled,
        .near = available_scaled < threshold_scaled * 2,
        .falling = free_bytes_fallen,
    };
    if (assessment.low) assert(assessment.near);
    return assessment;
}

/// Fills `sizes_bytes_start` for the `current` scan: each process's size when the window
/// started, carried over from the `previous` scan, or its size now when this scan is the first
/// to see it. Both scans are sorted by PID, so one merged walk finds each process's previous
/// entry.
pub fn sizes_carry(options: struct {
    current: []const Process,
    previous: []const Process,
    previous_sizes_bytes_start: []const u64,
    sizes_bytes_start: []u64,
}) void {
    assert(options.current.len == options.sizes_bytes_start.len);
    assert(options.previous.len == options.previous_sizes_bytes_start.len);
    assert(processes_sorted(options.current));
    assert(processes_sorted(options.previous));

    var previous_index: usize = 0;
    for (options.current, options.sizes_bytes_start) |*entry, *size_bytes_start| {
        for (options.previous[previous_index..]) |*candidate| {
            if (candidate.identity.pid >= entry.identity.pid) break;
            previous_index += 1;
        }
        size_bytes_start.* = entry.size_bytes;
        if (previous_index == options.previous.len) continue;
        const before = &options.previous[previous_index];
        if (!before.identity.eql(entry.identity)) continue; // A reused PID: a new process.
        size_bytes_start.* = options.previous_sizes_bytes_start[previous_index];
    }
    assert(previous_index <= options.previous.len);
}

pub const GrowerSearch = struct {
    /// A scan, sorted by PID.
    processes: []const Process,
    /// Each process's size when the window started: `sizes_carry`'s.
    sizes_bytes_start: []const u64,
    /// Processes resumed by the user, skipped while below their marks.
    spared: []const Spared,
    /// Processes already paused, quitting, or reported: never chosen.
    excluded: []const Identity,
    growth_bytes_min: u64,
};

/// The processes to pause, into `growers` as indexes into `processes`, biggest first, and how
/// many: the one that grew the most since the window started, by at least `growth_bytes_min`,
/// and every other that grew at least half as much, as many as `growers` holds. Processes
/// spared below their marks or excluded are never chosen: the greedy choice among the rest.
pub fn growers_find(search: GrowerSearch, growers: []u32) u32 {
    assert(growers.len > 0);
    assert(search.growth_bytes_min > 0);
    assert(search.processes.len == search.sizes_bytes_start.len);

    var growth_bytes_min = search.growth_bytes_min;
    var count: u32 = 0;
    for (growers) |*grower| {
        grower.* = grower_biggest(search, growers[0..count], growth_bytes_min) orelse break;
        if (count == 0) {
            const growth_bytes_first = growth_bytes_of(search, grower.*);
            growth_bytes_min = @max(growth_bytes_min, growth_bytes_first / growers_alike_divisor);
        }
        count += 1;
    }
    assert(count <= growers.len);
    for (growers[0..count]) |grower| assert(growth_bytes_of(search, grower) >= growth_bytes_min);
    return count;
}

/// The process that grew the most since the window started, by at least `growth_bytes_min`,
/// among those not `chosen` already, spared below their marks, or excluded.
fn grower_biggest(search: GrowerSearch, chosen: []const u32, growth_bytes_min: u64) ?u32 {
    assert(growth_bytes_min > 0);
    var grower: ?u32 = null;
    var grower_growth_bytes: u64 = 0;
    for (search.processes, search.sizes_bytes_start, 0..) |*entry, size_bytes_start, index| {
        const growth_bytes = entry.size_bytes -| size_bytes_start;
        if (growth_bytes < growth_bytes_min) continue;
        if (growth_bytes <= grower_growth_bytes) continue;
        if (std.mem.indexOfScalar(u32, chosen, @intCast(index)) != null) continue;
        if (spared_below_mark(search.spared, entry.identity, entry.size_bytes)) continue;
        if (identities_contain(search.excluded, entry.identity)) continue;
        grower = @intCast(index);
        grower_growth_bytes = growth_bytes;
    }
    if (grower == null) assert(grower_growth_bytes == 0);
    return grower;
}

/// Whether `identity` is spared and has not yet reached its mark. A saturated mark at the top
/// of u64 spares the process at every size.
pub fn spared_below_mark(spared: []const Spared, identity: Identity, size_bytes: u64) bool {
    assert(identity.pid > 0);
    for (spared) |entry| {
        if (!entry.identity.eql(identity)) continue;
        const mark = mark_bytes(entry.size_bytes_resumed);
        if (mark == std.math.maxInt(u64)) return true;
        return size_bytes < mark;
    }
    return false;
}

/// Splits the growers of one check into groups of one name each, keeping the biggest first.
pub fn groups_split(
    processes: []const Process,
    growers: []const u32,
    group_of_grower: []u32,
) u32 {
    assert(group_of_grower.len >= growers.len);

    var group_count: u32 = 0;
    for (growers, 0..) |grower, index| {
        assert(grower < processes.len);
        const name = processes[grower].name_slice();
        var group_found: ?u32 = null;
        for (growers[0..index], 0..) |earlier, earlier_index| {
            if (std.mem.eql(u8, processes[earlier].name_slice(), name)) {
                group_found = group_of_grower[earlier_index];
                break;
            }
        }
        if (group_found) |group| {
            group_of_grower[index] = group;
        } else {
            group_of_grower[index] = group_count;
            group_count += 1;
        }
    }
    assert(group_count <= growers.len);
    for (group_of_grower[0..growers.len]) |group| assert(group < group_count);
    return group_count;
}

fn growth_bytes_of(search: GrowerSearch, index: u32) u64 {
    return search.processes[index].size_bytes -| search.sizes_bytes_start[index];
}

pub fn processes_sorted(processes: []const Process) bool {
    if (processes.len < 2) return true;
    for (processes[0 .. processes.len - 1], processes[1..]) |before, after| {
        if (before.identity.pid >= after.identity.pid) return false;
    }
    return true;
}

/// For sorting a scan by PID. It asserts nothing about its arguments: from 1024 elements up,
/// std.mem.sort compares an element with itself.
pub fn process_less(_: void, a: Process, b: Process) bool {
    return a.identity.pid < b.identity.pid;
}

pub fn identities_contain(identities: []const Identity, identity: Identity) bool {
    assert(identity.pid > 0);
    for (identities) |candidate| {
        if (candidate.eql(identity)) return true;
    }
    return false;
}

/// Binary search for `identity` in `processes` sorted by PID; null if absent or PID was reused.
fn process_find(processes: []const Process, identity: Identity) ?*const Process {
    assert(identity.pid > 0);
    var low: usize = 0;
    var high: usize = processes.len;
    for (0..64) |_| {
        if (low >= high) return null;
        const middle = low + (high - low) / 2;
        const candidate = &processes[middle];
        if (candidate.identity.pid < identity.pid) {
            low = middle + 1;
        } else if (candidate.identity.pid > identity.pid) {
            high = middle;
        } else {
            if (candidate.identity.eql(identity)) return candidate;
            return null;
        }
    }
    unreachable;
}

const testing = std.testing;
const mib = 1024 * 1024;
const gib = 1024 * mib;

fn process_test(pid: i32, start_ticks: u64, size_bytes: u64) Process {
    return process_named_test(pid, start_ticks, size_bytes, "test");
}

fn process_named_test(pid: i32, start_ticks: u64, size_bytes: u64, name: []const u8) Process {
    assert(pid > 0);
    assert(name.len <= name_length_max);
    var entry = Process{
        .identity = .{ .pid = pid, .start_ticks = start_ticks },
        .size_bytes = size_bytes,
        .name_length = @intCast(name.len),
        .name = @splat(0),
    };
    @memcpy(entry.name[0..name.len], name);
    return entry;
}

test groups_split {
    // Growers of the same name share a group in biggest-first order; different names separate.
    const processes = [_]Process{
        process_named_test(1, 1, 1 * gib, "node"),
        process_named_test(2, 1, 2 * gib, "cc1plus"),
        process_named_test(3, 1, 3 * gib, "node"),
        process_named_test(4, 1, 4 * gib, "python3"),
        process_named_test(5, 1, 5 * gib, "cc1plus"),
    };
    const growers = [_]u32{ 4, 2, 1, 3, 0 };
    var groups: [5]u32 = undefined;
    try testing.expectEqual(3, groups_split(&processes, &growers, &groups));
    try testing.expectEqualSlices(u32, &.{ 0, 1, 0, 2, 1 }, &groups);

    // Empty growers yields zero groups; a single grower yields one group.
    try testing.expectEqual(0, groups_split(&processes, &.{}, &groups));
    try testing.expectEqual(1, groups_split(&processes, &.{2}, groups[0..1]));
    try testing.expectEqual(0, groups[0]);
}

test quit_verdict {
    // Gone quits; growing by growth_bytes_min kills immediately; reaching the deadline kills
    // late; staying below growth and before the deadline waits.
    const start = 1 * gib;
    const min_growth = 32 * mib;
    const deadline = 5000;
    try testing.expectEqual(.quit, quit_verdict(.{
        .size_bytes_start = start,
        .size_bytes_now = null,
        .now_ms = 1000,
        .deadline_ms = deadline,
        .growth_bytes_min = min_growth,
    }));
    try testing.expectEqual(.wait, quit_verdict(.{
        .size_bytes_start = start,
        .size_bytes_now = start + min_growth - 1,
        .now_ms = deadline - 1,
        .deadline_ms = deadline,
        .growth_bytes_min = min_growth,
    }));
    try testing.expectEqual(.kill_late, quit_verdict(.{
        .size_bytes_start = start,
        .size_bytes_now = start + min_growth - 1,
        .now_ms = deadline,
        .deadline_ms = deadline,
        .growth_bytes_min = min_growth,
    }));
    try testing.expectEqual(.kill_late, quit_verdict(.{
        .size_bytes_start = start,
        .size_bytes_now = start,
        .now_ms = deadline + 1,
        .deadline_ms = deadline,
        .growth_bytes_min = min_growth,
    }));
    try testing.expectEqual(.kill_growing, quit_verdict(.{
        .size_bytes_start = start,
        .size_bytes_now = start + min_growth,
        .now_ms = 1000,
        .deadline_ms = deadline,
        .growth_bytes_min = min_growth,
    }));
    // Shrinking before deadline waits without underflow.
    try testing.expectEqual(.wait, quit_verdict(.{
        .size_bytes_start = start,
        .size_bytes_now = 0,
        .now_ms = 1000,
        .deadline_ms = deadline,
        .growth_bytes_min = min_growth,
    }));
}

test mark_bytes {
    // At 0 the mark is 1 GiB; under 1 GiB it adds 1 GiB; from 1 GiB it doubles; near max u64
    // it saturates.
    try testing.expectEqual(1 * gib, mark_bytes(0));
    try testing.expectEqual(1 * gib + 512 * mib, mark_bytes(512 * mib));
    try testing.expectEqual(2 * gib, mark_bytes(1 * gib));
    try testing.expectEqual(6 * gib, mark_bytes(3 * gib));
    try testing.expectEqual(std.math.maxInt(u64), mark_bytes(std.math.maxInt(u64) - 1));
    try testing.expectEqual(std.math.maxInt(u64), mark_bytes(std.math.maxInt(u64)));
}

test growers_find {
    // The largest process grew a little and the runaway grew most: greedy takes the runaway,
    // alone, since the other grew less than half as much.
    const processes = [_]Process{
        process_test(1, 10, 4040 * mib),
        process_test(2, 20, 1100 * mib),
        process_test(3, 30, 60 * mib),
    };
    const sizes_bytes_start = [_]u64{ 4000 * mib, 100 * mib, 50 * mib };
    const search = GrowerSearch{
        .processes = &processes,
        .sizes_bytes_start = &sizes_bytes_start,
        .spared = &.{},
        .excluded = &.{},
        .growth_bytes_min = 32 * mib,
    };
    var growers: [4]u32 = undefined;
    try testing.expectEqual(1, growers_find(search, &growers));
    try testing.expectEqual(1, growers[0]);

    // A spared process below its mark is skipped; once at its mark it is chosen again; a
    // saturated mark is never chosen again; an excluded process is always skipped.
    var spared_below = search;
    spared_below.spared = &.{.{
        .identity = .{ .pid = 2, .start_ticks = 20 },
        .size_bytes_resumed = 100 * mib, // Mark is 1124 MiB, above 1100 MiB.
    }};
    try testing.expectEqual(1, growers_find(spared_below, &growers));
    try testing.expectEqual(0, growers[0]);

    var spared_at_mark = search;
    spared_at_mark.spared = &.{.{
        .identity = .{ .pid = 2, .start_ticks = 20 },
        .size_bytes_resumed = 76 * mib, // Mark is 1100 MiB, equal to current size.
    }};
    try testing.expectEqual(1, growers_find(spared_at_mark, &growers));
    try testing.expectEqual(1, growers[0]);

    var saturated_procs = [_]Process{process_test(2, 20, std.math.maxInt(u64))};
    const saturated_starts = [_]u64{0};
    const saturated_search = GrowerSearch{
        .processes = &saturated_procs,
        .sizes_bytes_start = &saturated_starts,
        .spared = &.{.{
            .identity = .{ .pid = 2, .start_ticks = 20 },
            .size_bytes_resumed = std.math.maxInt(u64) - 10,
        }},
        .excluded = &.{},
        .growth_bytes_min = 32 * mib,
    };
    try testing.expectEqual(0, growers_find(saturated_search, &growers));

    var excluded = search;
    excluded.excluded = &.{.{ .pid = 2, .start_ticks = 20 }};
    try testing.expectEqual(1, growers_find(excluded, &growers));
    try testing.expectEqual(0, growers[0]);

    // Growth under the minimum, and shrinking, do not count.
    var small = search;
    small.growth_bytes_min = 2000 * mib;
    try testing.expectEqual(0, growers_find(small, &growers));
    var shrunk = search;
    shrunk.processes = &.{process_test(1, 10, 1 * mib)};
    shrunk.sizes_bytes_start = &.{4000 * mib};
    try testing.expectEqual(0, growers_find(shrunk, &growers));
}

test "growers_find: growers alike come together, biggest first, as many as there is room for" {
    // Growth of 500, 1000, 499 and 800 MiB: the three that grew at least half as much as the
    // biggest, in order of growth; 499 MiB is just under half. With room for two, the biggest
    // two.
    const processes = [_]Process{
        process_test(1, 1, 600 * mib),
        process_test(2, 1, 1100 * mib),
        process_test(3, 1, 599 * mib),
        process_test(4, 1, 900 * mib),
    };
    const search = GrowerSearch{
        .processes = &processes,
        .sizes_bytes_start = &.{ 100 * mib, 100 * mib, 100 * mib, 100 * mib },
        .spared = &.{},
        .excluded = &.{},
        .growth_bytes_min = 32 * mib,
    };
    var growers: [4]u32 = undefined;
    try testing.expectEqual(3, growers_find(search, &growers));
    try testing.expectEqualSlices(u32, &.{ 1, 3, 0 }, growers[0..3]);
    try testing.expectEqual(2, growers_find(search, growers[0..2]));
    try testing.expectEqualSlices(u32, &.{ 1, 3 }, growers[0..2]);
}

test "growers_find: matches a brute-force search on random tables" {
    // Random sizes, spared processes with marks, excluded processes and room, checked against
    // the simplest search: every eligible process's growth, sorted, and cut at half the biggest.
    var prng = std.Random.DefaultPrng.init(0x900d);
    const random = prng.random();
    var processes: [64]Process = undefined;
    var sizes_bytes_start: [64]u64 = undefined;
    for (0..1000) |_| {
        for (&processes, &sizes_bytes_start, 1..) |*entry, *size_bytes_start, pid| {
            size_bytes_start.* = random.intRangeAtMost(u64, 0, 2000) * mib;
            const size_bytes = random.intRangeAtMost(u64, 0, 3000) * mib;
            entry.* = process_test(@intCast(pid), 1, size_bytes);
        }
        const spared = [_]Spared{.{
            .identity = .{ .pid = random.intRangeAtMost(i32, 1, 64), .start_ticks = 1 },
            .size_bytes_resumed = random.intRangeAtMost(u64, 0, 2000) * mib,
        }};
        const excluded = [_]Identity{.{
            .pid = random.intRangeAtMost(i32, 1, 64),
            .start_ticks = 1,
        }};
        const search = GrowerSearch{
            .processes = &processes,
            .sizes_bytes_start = &sizes_bytes_start,
            .spared = &spared,
            .excluded = &excluded,
            .growth_bytes_min = 32 * mib,
        };
        var growers: [8]u32 = undefined;
        const room = random.intRangeAtMost(usize, 1, growers.len);
        const count = growers_find(search, growers[0..room]);

        var expected: [64]u64 = undefined;
        const expected_count = growths_brute_force(search, &expected);
        try testing.expectEqual(@min(expected_count, room), count);
        for (growers[0..count], expected[0..count]) |grower, growth_bytes| {
            try testing.expectEqual(growth_bytes, growth_bytes_of(search, grower));
        }
    }
}

/// The growth of every process `growers_find` should take, biggest first, into `growths`.
fn growths_brute_force(search: GrowerSearch, growths: []u64) usize {
    var count: usize = 0;
    for (search.processes, search.sizes_bytes_start) |*entry, size_bytes_start| {
        // Compute spared eligibility directly rather than calling `spared_below_mark`.
        var spared = false;
        for (search.spared) |candidate| {
            if (!candidate.identity.eql(entry.identity)) continue;
            const mark = @max(
                candidate.size_bytes_resumed +| candidate.size_bytes_resumed,
                candidate.size_bytes_resumed +| gib,
            );
            if (mark == std.math.maxInt(u64) or entry.size_bytes < mark) spared = true;
        }
        if (spared) continue;
        if (identities_contain(search.excluded, entry.identity)) continue;
        const growth_bytes = entry.size_bytes -| size_bytes_start;
        if (growth_bytes < search.growth_bytes_min) continue;
        growths[count] = growth_bytes;
        count += 1;
    }
    std.mem.sort(u64, growths[0..count], {}, std.sort.desc(u64));
    if (count == 0) return 0;
    const growth_bytes_min = growths[0] / growers_alike_divisor;
    var alike_count: usize = 0;
    for (growths[0..count]) |growth_bytes| {
        if (growth_bytes < growth_bytes_min) break;
        alike_count += 1;
    }
    return alike_count;
}

test "sizes_carry: matches a brute-force search on random tables" {
    // Random tables, where PIDs come and go and start times change, checked against the
    // simplest search: every current process against every previous one.
    var prng = std.Random.DefaultPrng.init(0xca77);
    const random = prng.random();
    var previous: [64]Process = undefined;
    var previous_sizes_bytes_start: [64]u64 = undefined;
    var current: [64]Process = undefined;
    var sizes_bytes_start: [64]u64 = undefined;
    for (0..1000) |_| {
        var previous_count: usize = 0;
        var current_count: usize = 0;
        for (1..65) |pid| {
            if (random.boolean()) {
                previous[previous_count] = process_test(@intCast(pid), 1, 0);
                previous_sizes_bytes_start[previous_count] = random.int(u32);
                previous_count += 1;
            }
            if (random.boolean()) {
                const start_ticks = random.intRangeAtMost(u64, 1, 2);
                const size_bytes = random.int(u32);
                current[current_count] = process_test(@intCast(pid), start_ticks, size_bytes);
                current_count += 1;
            }
        }
        sizes_carry(.{
            .current = current[0..current_count],
            .previous = previous[0..previous_count],
            .previous_sizes_bytes_start = previous_sizes_bytes_start[0..previous_count],
            .sizes_bytes_start = sizes_bytes_start[0..current_count],
        });
        for (current[0..current_count], sizes_bytes_start[0..current_count]) |*entry, carried| {
            var expected = entry.size_bytes; // First seen: its growth starts now.
            for (previous[0..previous_count], previous_sizes_bytes_start[0..previous_count]) |
                before,
                size_bytes_start,
            | {
                if (before.identity.eql(entry.identity)) expected = size_bytes_start;
            }
            try testing.expectEqual(expected, carried);
        }
    }
}

var processes_many: [4096]Process = undefined;

test "process_less: sorts a full scan table, whose sort compares an element with itself" {
    // In reverse order, so that the sort has work to do, at the size of poomd's table.
    for (&processes_many, 0..) |*entry, index| {
        entry.* = process_test(@intCast(processes_many.len - index), 1, 1 * mib);
    }
    std.mem.sort(Process, &processes_many, {}, process_less);
    try testing.expect(processes_sorted(&processes_many));
}

test available_project {
    // 1 GiB fell in the last interval: 1 GiB less by the next. A check that came late, after
    // two intervals, halves the rate.
    try testing.expectEqual(5 * gib, project_test(6 * gib, 7 * gib, 500));
    try testing.expectEqual(5 * gib + 512 * mib, project_test(6 * gib, 7 * gib, 1000));

    // Negative space: memory that rose, stayed, or already hit zero stays as it is; a fall
    // faster than what is left ends at none; two checks in the same millisecond have no rate.
    try testing.expectEqual(6 * gib, project_test(6 * gib, 5 * gib, 500));
    try testing.expectEqual(6 * gib, project_test(6 * gib, 6 * gib, 500));
    try testing.expectEqual(0, project_test(0, 100 * mib, 500));
    try testing.expectEqual(0, project_test(6 * gib, 20 * gib, 500));
    try testing.expectEqual(6 * gib, project_test(6 * gib, 7 * gib, 0));
}

fn project_test(available_bytes: u64, available_bytes_last: u64, elapsed_ms: u64) u64 {
    return available_project(.{
        .available_bytes = available_bytes,
        .available_bytes_last = available_bytes_last,
        .elapsed_ms = elapsed_ms,
        .interval_ms = 500,
    });
}

test memory_assess {
    const total = 32 * gib;
    const plenty = procfs.Memory{
        .ram_bytes_total = total,
        .ram_bytes_available = 20 * gib,
        .swap_bytes_free = 30 * gib,
    };
    const calm = assess_test(plenty, 20 * gib, null);
    try testing.expect(!calm.low);
    try testing.expect(!calm.near);
    try testing.expect(!calm.falling); // No window: nothing to fall from.

    // 4 GiB available of 32 is 12.5%, below 15%; free fell 1 GiB from the window's peak.
    const short = procfs.Memory{
        .ram_bytes_total = total,
        .ram_bytes_available = 4 * gib,
        .swap_bytes_free = 30 * gib,
    };
    const falling = assess_test(short, 4 * gib, 35 * gib);
    try testing.expect(falling.low);
    try testing.expect(falling.near);
    try testing.expect(falling.falling);

    // Negative space: a fall one byte short of the minimum is no fall, and a rise is none.
    try testing.expect(!assess_test(short, 4 * gib, 34 * gib + 64 * mib - 1).falling);
    try testing.expect(!assess_test(short, 4 * gib, 33 * gib).falling);

    // 8 GiB of 32 is 25%: near, under twice the threshold, but not low, unless the next check
    // finds it under 15% at the rate it falls.
    const nearly = procfs.Memory{
        .ram_bytes_total = total,
        .ram_bytes_available = 8 * gib,
        .swap_bytes_free = 0,
    };
    try testing.expect(assess_test(nearly, 8 * gib, null).near);
    try testing.expect(!assess_test(nearly, 8 * gib, null).low);
    try testing.expect(assess_test(nearly, 4 * gib, null).low);

    // 20 GiB is far from low, but not when the next check would find 9 GiB.
    try testing.expect(assess_test(plenty, 9 * gib, null).near);
    try testing.expect(!assess_test(plenty, 9 * gib, null).low);

    // Kernel-sized numbers at the top of u64 neither overflow nor misread a non-fall as a fall.
    const huge = procfs.Memory{
        .ram_bytes_total = std.math.maxInt(u64),
        .ram_bytes_available = std.math.maxInt(u64),
        .swap_bytes_free = std.math.maxInt(u64),
    };
    const huge_calm = assess_test(huge, std.math.maxInt(u64), std.math.maxInt(u64));
    try testing.expect(!huge_calm.low);
    try testing.expect(!huge_calm.near);
    try testing.expect(!huge_calm.falling);
    const huge_low = procfs.Memory{
        .ram_bytes_total = std.math.maxInt(u64),
        .ram_bytes_available = 0,
        .swap_bytes_free = std.math.maxInt(u64) - 64 * mib,
    };
    try testing.expect(assess_test(huge_low, 0, std.math.maxInt(u64)).falling);
    try testing.expect(!assess_test(huge_low, 0, std.math.maxInt(u64) - 1).falling);
}

fn assess_test(memory: procfs.Memory, available_bytes_next: u64, free_bytes_peak: ?u64) Assessment {
    return memory_assess(.{
        .ram_bytes_total = memory.ram_bytes_total,
        .available_bytes = memory.ram_bytes_available,
        .available_bytes_next = available_bytes_next,
        .free_bytes = memory.free_bytes(),
        .free_bytes_peak = free_bytes_peak,
        .available_percent_low = 15,
        .fall_bytes_min = 64 * mib,
    });
}

test reported_growth_bytes {
    // Sums positive growth of live reported processes; skips shrunk, gone, and reused PIDs, and
    // saturates on u64 overflow.
    const processes = [_]Process{
        process_test(10, 100, 3 * gib), // Grew by 1 GiB.
        process_test(20, 200, 500 * mib), // Shrunk from 1 GiB.
        process_test(30, 999, 5 * gib), // Reused PID (start_ticks 999 != 300).
        process_test(40, 400, 2 * gib + 256 * mib), // Grew by 256 MiB.
    };
    const reported = [_]Reported{
        .{ .identity = .{ .pid = 10, .start_ticks = 100 }, .size_bytes_reported = 2 * gib },
        .{ .identity = .{ .pid = 20, .start_ticks = 200 }, .size_bytes_reported = 1 * gib },
        .{ .identity = .{ .pid = 30, .start_ticks = 300 }, .size_bytes_reported = 1 * gib },
        .{ .identity = .{ .pid = 40, .start_ticks = 400 }, .size_bytes_reported = 2 * gib },
        .{ .identity = .{ .pid = 50, .start_ticks = 500 }, .size_bytes_reported = 1 * gib },
    };
    try testing.expectEqual(
        1 * gib + 256 * mib,
        reported_growth_bytes(.{ .reported = &reported, .processes = &processes }),
    );
    try testing.expectEqual(
        0,
        reported_growth_bytes(.{ .reported = &.{}, .processes = &processes }),
    );
    try testing.expectEqual(
        0,
        reported_growth_bytes(.{ .reported = &reported, .processes = &.{} }),
    );

    // Saturates cleanly when two reported growths exceed u64 max.
    const huge_processes = [_]Process{
        process_test(1, 1, std.math.maxInt(u64) - 10),
        process_test(2, 2, std.math.maxInt(u64) - 10),
    };
    const huge_reported = [_]Reported{
        .{ .identity = .{ .pid = 1, .start_ticks = 1 }, .size_bytes_reported = 0 },
        .{ .identity = .{ .pid = 2, .start_ticks = 2 }, .size_bytes_reported = 0 },
    };
    try testing.expectEqual(
        std.math.maxInt(u64),
        reported_growth_bytes(.{ .reported = &huge_reported, .processes = &huge_processes }),
    );
}
