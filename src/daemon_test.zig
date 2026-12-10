//! The daemon against a simulated system: each test plays one scenario tick by tick, and checks
//! what the daemon did to the processes and the notifications.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;

const BoundedArrayType = @import("stdx/bounded_array.zig").BoundedArrayType;
const Config = @import("config.zig").Config;
const config_default = @import("config.zig").default;
const DaemonType = @import("daemon.zig").DaemonType;
const EffectsType = @import("daemon.zig").EffectsType;
const Event = @import("event.zig").Event;
const policy = @import("policy.zig");
const process = @import("linux/process.zig");
const procfs = @import("linux/procfs.zig");
const Process = @import("linux/process_scan.zig").Process;
const question = @import("question.zig");
const state_file = @import("state_file.zig");

const mib = 1024 * 1024;
const gib = 1024 * mib;

/// 15% of the simulated 32 GiB is 4.8 GiB: 6 GiB available is near low, 4 GiB is low.
const available_near_bytes = 6 * gib;
const available_low_bytes = 4 * gib;

const pauses_max = 4;

const Daemon = DaemonType(Simulation, Simulation.effects, .{
    .processes_max = 8,
    .pauses_max = pauses_max,
    .spared_max = 4,
});

const config_test: Config = config: {
    var config = config_default;
    config.pauses_per_episode_max = 2;
    break :config config;
};

const Simulation = struct {
    memory: procfs.Memory,
    memory_unreadable: bool,
    processes: BoundedArrayType(Simulated, 8),
    /// Whether a stop stays on its way, the process still running, until `stops_deliver`.
    stops_delayed: bool,
    /// Whether every signal fails, though the processes are there.
    signals_fail: bool,
    /// When nonzero, signals to this PID fail while other processes still succeed.
    signal_fail_pid: i32,
    /// When nonzero, reading this PID's state while running flips it to stopped afterwards.
    stop_after_running_pid: i32,
    /// When set, signals of this kind fail while other signals succeed.
    signal_fail_kind: ?process.Signal,
    scans_count: u32,
    request_last: u64,
    closes: BoundedArrayType(u32, 16),
    signals: BoundedArrayType(Signaled, 64),
    questions: BoundedArrayType(QuestionSent, 16),
    notes: BoundedArrayType(NoteSent, 16),

    const Simulated = struct {
        process: Process,
        state: process.State,
        admitted: bool,
        stop_pending: bool,
        /// Whether SIGTERM was delivered while stopped and awaits SIGCONT.
        term_pending: bool,
        /// When true, the process keeps running after SIGTERM + SIGCONT instead of exiting at once.
        term_ignored: bool,
        /// When true, SIGKILL leaves the process alive until the test clears it (like D-state).
        kill_delayed: bool,
    };

    const Signaled = struct { pid: i32, signal: process.Signal };
    const QuestionSent = struct {
        subjects: BoundedArrayType(question.Subject, pauses_max),
        memory: ?procfs.Memory,
        replaces_id: u32,
    };
    const NoteSent = struct {
        kind: enum { ended, resumed, watched },
        name: [15]u8,
        name_length: u8,
        outcomes: question.Outcomes,
        available_percent: ?question.Change,
        resumed_count: u32,
        mark_bytes_min: u64,
        watched_pids: BoundedArrayType(i32, pauses_max),
        watched_memory: ?procfs.Memory,

        fn name_slice(note: *const NoteSent) []const u8 {
            return note.name[0..note.name_length];
        }
    };

    const effects = EffectsType(Simulation){
        .memory_read = memory_read,
        .processes_scan = processes_scan,
        .process_state = process_state,
        .process_size = process_size,
        .process_admitted = process_admitted,
        .process_signal = process_signal,
        .question_send = question_send,
        .question_close = question_close,
        .note_send = note_send,
        .monitor_open = monitor_open,
    };

    const empty = Simulation{
        .memory = .{ .ram_bytes_total = 32 * gib, .ram_bytes_available = 0, .swap_bytes_free = 0 },
        .memory_unreadable = false,
        .processes = .empty,
        .stops_delayed = false,
        .signals_fail = false,
        .signal_fail_pid = 0,
        .stop_after_running_pid = 0,
        .signal_fail_kind = null,
        .scans_count = 0,
        .request_last = 0,
        .closes = .empty,
        .signals = .empty,
        .questions = .empty,
        .notes = .empty,
    };

    fn process_add(simulation: *Simulation, pid: i32, size_bytes: u64) void {
        simulation.process_add_named(pid, size_bytes, "test");
    }

    fn process_add_named(
        simulation: *Simulation,
        pid: i32,
        size_bytes: u64,
        name: []const u8,
    ) void {
        assert(pid > 0);
        assert(name.len > 0);
        var entry = Process{
            .identity = .{ .pid = pid, .start_ticks = 1000 + @as(u64, @intCast(pid)) },
            .size_bytes = size_bytes,
            .name_length = @intCast(name.len),
            .name = @splat(0),
        };
        @memcpy(entry.name[0..name.len], name);
        simulation.processes.push(.{
            .process = entry,
            .state = .running,
            .admitted = true,
            .stop_pending = false,
            .term_pending = false,
            .term_ignored = false,
            .kill_delayed = false,
        });
    }

    fn get(simulation: *Simulation, pid: i32) *Simulated {
        for (simulation.processes.slice_mutable()) |*simulated| {
            if (simulated.process.identity.pid == pid) return simulated;
        }
        unreachable; // The scenario added it.
    }

    fn identity_of(simulation: *Simulation, pid: i32) process.Identity {
        return simulation.get(pid).process.identity;
    }

    fn grow(simulation: *Simulation, pid: i32, growth_bytes: u64) void {
        simulation.get(pid).process.size_bytes += growth_bytes;
    }

    fn available_set(simulation: *Simulation, available_bytes: u64) void {
        assert(available_bytes <= simulation.memory.ram_bytes_total);
        simulation.memory.ram_bytes_available = available_bytes;
    }

    fn stops_deliver(simulation: *Simulation) void {
        for (simulation.processes.slice_mutable()) |*simulated| {
            if (simulated.stop_pending) simulated.state = .stopped;
            simulated.stop_pending = false;
        }
    }

    /// A SIGCONT that arrives before a pending stop took effect, and cancels it.
    fn stop_cancel(simulation: *Simulation, pid: i32) void {
        const simulated = simulation.get(pid);
        assert(simulated.stop_pending);
        simulated.stop_pending = false;
        simulated.state = .running;
    }

    fn signaled_count(simulation: *const Simulation, pid: i32, signal: process.Signal) u32 {
        var count: u32 = 0;
        for (simulation.signals.slice()) |signaled| {
            if (signaled.pid != pid) continue;
            if (signaled.signal == signal) count += 1;
        }
        return count;
    }

    fn closed(simulation: *const Simulation, notification_id: u32) bool {
        return std.mem.indexOfScalar(u32, simulation.closes.slice(), notification_id) != null;
    }

    fn find(simulation: *Simulation, identity: process.Identity) ?*Simulated {
        for (simulation.processes.slice_mutable()) |*simulated| {
            if (simulated.process.identity.eql(identity)) return simulated;
        }
        return null;
    }

    fn memory_read(simulation: *Simulation) ?procfs.Memory {
        if (simulation.memory_unreadable) return null;
        return simulation.memory;
    }

    /// Like the real scan: running processes that qualify, never stopped ones.
    fn processes_scan(simulation: *Simulation, table: []Process) u32 {
        simulation.scans_count += 1;
        var count: u32 = 0;
        for (simulation.processes.slice()) |simulated| {
            if (simulated.state != .running) continue;
            if (!simulated.admitted) continue;
            table[count] = simulated.process;
            count += 1;
        }
        return count;
    }

    fn process_state(simulation: *Simulation, identity: process.Identity) process.State {
        const simulated = simulation.find(identity) orelse return .gone;
        const state = simulated.state;
        if (state == .running) {
            if (identity.pid == simulation.stop_after_running_pid) simulated.state = .stopped;
        }
        return state;
    }

    fn process_size(simulation: *Simulation, identity: process.Identity) ?u64 {
        const simulated = simulation.find(identity) orelse return null;
        if (simulated.state == .gone) return null;
        return simulated.process.size_bytes;
    }

    fn process_admitted(simulation: *Simulation, identity: process.Identity) bool {
        const simulated = simulation.find(identity) orelse return false;
        return simulated.admitted;
    }

    fn process_signal(
        simulation: *Simulation,
        identity: process.Identity,
        signal: process.Signal,
    ) bool {
        const simulated = simulation.find(identity) orelse return false;
        if (simulated.state == .gone) return false;
        if (simulation.signals_fail) return false;
        if (identity.pid == simulation.signal_fail_pid) return false;
        if (simulation.signal_fail_kind) |kind| {
            if (kind == signal) return false;
        }
        simulation.signals.push(.{ .pid = identity.pid, .signal = signal });
        switch (signal) {
            .stop => if (simulation.stops_delayed) {
                simulated.stop_pending = true;
            } else {
                simulated.state = .stopped;
            },
            .terminate => if (simulated.state == .stopped) {
                simulated.term_pending = true;
            } else if (!simulated.term_ignored) {
                simulated.state = .gone;
            },
            .@"resume" => if (simulated.term_pending) {
                simulated.term_pending = false;
                simulated.state = if (simulated.term_ignored) .running else .gone;
            } else {
                simulated.state = .running;
            },
            .kill => if (!simulated.kill_delayed) {
                simulated.state = .gone;
            },
        }
        return true;
    }

    fn question_send(
        simulation: *Simulation,
        subjects: []const question.Subject,
        memory: ?procfs.Memory,
        replaces_id: u32,
    ) ?u64 {
        assert(subjects.len > 0);
        var buffers: question.Buffers = undefined;
        var descriptions: [pauses_max]question.Description = undefined;
        for (descriptions[0..subjects.len]) |*desc| desc.* = .empty;
        const text = question.text_write(subjects, descriptions[0..subjects.len], memory, &buffers);
        assert(text.summary.len > 0);
        assert(text.body.len > 0);
        var recorded = BoundedArrayType(question.Subject, pauses_max).empty;
        for (subjects) |subject| recorded.push(subject);
        simulation.questions.push(.{
            .subjects = recorded,
            .memory = memory,
            .replaces_id = replaces_id,
        });
        simulation.request_last += 1;
        return simulation.request_last;
    }

    fn question_close(simulation: *Simulation, notification_id: u32) void {
        simulation.closes.push(notification_id);
    }

    fn note_send(simulation: *Simulation, note: *const question.Note) void {
        var described = note.*;
        var descriptions: [pauses_max]question.Description = undefined;
        if (note.* == .watched) {
            assert(note.watched.descriptions.len == 0);
            for (descriptions[0..note.watched.subjects.len]) |*description| description.* = .empty;
            described.watched.descriptions = descriptions[0..note.watched.subjects.len];
        }
        var buffers: question.NoteBuffers = undefined;
        const text = question.note_write(&described, &buffers);
        assert(text.summary.len > 0);
        assert(text.body.len > 0);
        var recorded = NoteSent{
            .kind = undefined,
            .name = @splat(0),
            .name_length = 0,
            .outcomes = .{ .quit = 0, .killed_late = 0, .killed_growing = 0 },
            .available_percent = null,
            .resumed_count = 0,
            .mark_bytes_min = 0,
            .watched_pids = .empty,
            .watched_memory = null,
        };
        switch (note.*) {
            .ended => |ended| {
                recorded.kind = .ended;
                recorded.name_length = @intCast(ended.name.len);
                @memcpy(recorded.name[0..ended.name.len], ended.name);
                recorded.outcomes = ended.outcomes;
                recorded.available_percent = ended.available_percent;
            },
            .resumed => |resumed| {
                recorded.kind = .resumed;
                recorded.name_length = @intCast(resumed.name.len);
                @memcpy(recorded.name[0..resumed.name.len], resumed.name);
                recorded.resumed_count = resumed.count;
                recorded.mark_bytes_min = resumed.mark_bytes_min;
            },
            .watched => |watched| {
                assert(watched.subjects.len > 0);
                recorded.kind = .watched;
                const first_name = watched.subjects[0].process.name_slice();
                recorded.name_length = @intCast(first_name.len);
                @memcpy(recorded.name[0..first_name.len], first_name);
                for (watched.subjects) |*subject| {
                    assert(!subject.stopped_seen);
                    recorded.watched_pids.push(subject.process.identity.pid);
                }
                recorded.watched_memory = watched.memory;
            },
        }
        simulation.notes.push(recorded);
    }

    fn monitor_open(_: *Simulation) void {}
};

/// The start of most scenarios: memory near low, then low and falling while process 100 grows
/// by 1 GiB, which pauses it and asks about it with request 1.
fn scenario_pause(simulation: *Simulation, daemon: *Daemon) !void {
    simulation.process_add(50, 2 * gib); // Large, but steady.
    simulation.process_add(100, 1 * gib);
    daemon.init(simulation, &config_test);

    simulation.available_set(available_near_bytes);
    daemon.tick(&.{}, 0);
    try testing.expectEqual(0, daemon.pauses_count());

    simulation.grow(100, 1 * gib);
    simulation.available_set(available_low_bytes);
    daemon.tick(&.{}, 500);
    try testing.expectEqual(1, daemon.pauses_count());
    // Twice when the stop is still on its way: the pause sends it, and its first tend again.
    const stops_expected: u32 = if (simulation.stops_delayed) 2 else 1;
    try testing.expectEqual(stops_expected, simulation.signaled_count(100, .stop));
    try testing.expectEqual(0, simulation.signaled_count(50, .stop));
    try testing.expectEqual(1, simulation.request_last);
}

fn tick_with(daemon: *Daemon, event: Event, now_ms: u64) void {
    daemon.tick(&.{event}, now_ms);
}

/// The server that has the name answers question `request`: with a notification's ID, or with
/// null for an error.
fn reply_from_owner(request: u64, notification_id: ?u32) Event {
    return .{ .notify_reply = .{
        .request = request,
        .notification_id = notification_id,
        .from_owner = true,
    } };
}

/// A server that has left the name answers question `request`, or the bus answers for it.
fn reply_from_other(request: u64, notification_id: ?u32) Event {
    return .{ .notify_reply = .{
        .request = request,
        .notification_id = notification_id,
        .from_owner = false,
    } };
}

test "quit sends SIGTERM then SIGCONT, and the process that exits has quit" {
    // Process 100 is paused, asked about, and answered with Quit. SIGTERM arrives before SIGCONT,
    // the quitting record is written while it runs, and once gone an outcome note is sent.
    var simulation = Simulation.empty;
    var daemon: Daemon = undefined;
    try scenario_pause(&simulation, &daemon);
    simulation.get(100).term_ignored = true; // Stay alive for one tick to inspect quitting state.

    // The notification's ID goes into the state file, so that a restart can close it.
    daemon.state_dirty = false;
    tick_with(&daemon, reply_from_owner(1, 7), 1000);
    try testing.expectEqual(7, daemon.groups.get(0).notification_id);
    try testing.expect(daemon.state_dirty);
    tick_with(&daemon, .{ .action = .{ .notification_id = 7, .answer = .quit } }, 1500);
    try testing.expectEqual(0, daemon.pauses_count());
    try testing.expectEqual(1, daemon.quitting.count);
    try testing.expect(simulation.closed(7));
    try testing.expectEqual(0, simulation.notes.count);
    // Signals recorded for PID 100: stop, then terminate, then resume in exact order.
    try testing.expectEqual(3, simulation.signals.count);
    try testing.expectEqual(.stop, simulation.signals.get(0).signal);
    try testing.expectEqual(.terminate, simulation.signals.get(1).signal);
    try testing.expectEqual(.@"resume", simulation.signals.get(2).signal);
    var written: [Daemon.records_max]state_file.Record = undefined;
    try testing.expectEqual(1, daemon.records_write(&written));
    try testing.expectEqual(1500 + 5000, written[0].quitting.deadline_ms);

    // Process exits before the deadline: recorded as quit, state cleared, outcome note sent.
    simulation.get(100).state = .gone;
    simulation.available_set(16 * gib);
    daemon.tick(&.{}, 2000);
    try testing.expectEqual(0, daemon.quitting.count);
    try testing.expectEqual(0, daemon.endings.count);
    try testing.expectEqual(1, simulation.notes.count);
    const note = simulation.notes.get(0);
    try testing.expectEqual(.ended, note.kind);
    try testing.expectEqual(1, note.outcomes.quit);
    try testing.expectEqual(12, note.available_percent.?.before); // 4 GiB / 32 GiB = 12%.
    try testing.expectEqual(50, note.available_percent.?.after); // 16 GiB / 32 GiB = 50%.
}

test "resume spares the process until it doubles" {
    // Process 100 is paused at 2 GiB and resumed: its mark is 4 GiB. Growing to 3.9 GiB while
    // memory is low and falling leaves it alone; reaching 4.0 GiB pauses it again and says so.
    var simulation = Simulation.empty;
    var daemon: Daemon = undefined;
    try scenario_pause(&simulation, &daemon);

    tick_with(&daemon, reply_from_owner(1, 7), 1000);
    tick_with(&daemon, .{ .action = .{ .notification_id = 7, .answer = .@"resume" } }, 1500);
    try testing.expectEqual(1, simulation.signaled_count(100, .@"resume"));
    try testing.expectEqual(0, daemon.pauses_count());
    try testing.expectEqual(1, daemon.spared.count);
    try testing.expectEqual(2 * gib, daemon.spared.get(0).size_bytes);

    simulation.grow(100, 2 * gib - 100 * mib); // 3.9 GiB, still below its 4 GiB mark.
    simulation.available_set(available_low_bytes - 1 * gib);
    daemon.tick(&.{}, 2000);
    try testing.expectEqual(1, simulation.signaled_count(100, .stop));
    try testing.expectEqual(0, daemon.pauses_count());

    simulation.grow(100, 100 * mib); // Reaches 4.0 GiB mark while memory is low and falling.
    simulation.available_set(available_low_bytes - 2 * gib);
    daemon.tick(&.{}, 2500);
    try testing.expectEqual(2, simulation.signaled_count(100, .stop));
    try testing.expectEqual(1, daemon.pauses_count());
    try testing.expectEqual(0, daemon.spared.count);
    try testing.expectEqual(2, simulation.questions.count);
    const second_resumed = simulation.questions.get(1).subjects.get(0).size_bytes_resumed.?;
    try testing.expectEqual(2 * gib, second_resumed);
}

test "a process resumed elsewhere is spared, and its notification closed" {
    var simulation = Simulation.empty;
    var daemon: Daemon = undefined;
    try scenario_pause(&simulation, &daemon);
    tick_with(&daemon, reply_from_owner(1, 7), 1000);

    simulation.get(100).state = .running; // Someone sent SIGCONT.
    daemon.tick(&.{}, 1500);
    try testing.expectEqual(0, daemon.pauses_count());
    try testing.expectEqual(1, daemon.spared.count);
    try testing.expect(simulation.closed(7));
}

test "a stop still on its way is not taken for a resume" {
    var simulation = Simulation.empty;
    simulation.stops_delayed = true;
    var daemon: Daemon = undefined;
    try scenario_pause(&simulation, &daemon);

    // Still running, but never seen stopped: the stop has not arrived yet.
    daemon.tick(&.{}, 1000);
    try testing.expectEqual(1, daemon.pauses_count());
    try testing.expectEqual(0, daemon.spared.count);

    simulation.stops_deliver();
    daemon.tick(&.{}, 1500);
    try testing.expect(daemon.groups.get(0).members.get(0).stopped_seen);
    try testing.expectEqual(0, daemon.spared.count);
}

test "a stop that a SIGCONT cancelled before it took effect is sent again" {
    var simulation = Simulation.empty;
    simulation.stops_delayed = true;
    var daemon: Daemon = undefined;
    try scenario_pause(&simulation, &daemon);

    // Something resumed the process before poomd saw it stopped: the pause holds, and poomd
    // stops it again, rather than leave it running behind a notification that says paused.
    simulation.stop_cancel(100);
    daemon.tick(&.{}, 1000);
    try testing.expectEqual(3, simulation.signaled_count(100, .stop));
    simulation.stops_deliver();
    daemon.tick(&.{}, 1500);
    try testing.expectEqual(.stopped, simulation.get(100).state);
    try testing.expect(daemon.groups.get(0).members.get(0).stopped_seen);
    try testing.expectEqual(0, daemon.spared.count);
}

test "an answer whose signal fails keeps the process paused, and asks again later" {
    var simulation = Simulation.empty;
    var daemon: Daemon = undefined;
    try scenario_pause(&simulation, &daemon);
    tick_with(&daemon, reply_from_owner(1, 7), 1000);

    // Neither answer can be carried out: the process stays stopped, and stays poomd's to ask
    // about, its notification taken off the screen.
    simulation.signals_fail = true;
    tick_with(&daemon, .{ .action = .{ .notification_id = 7, .answer = .@"resume" } }, 1500);
    try testing.expectEqual(1, daemon.pauses_count());
    try testing.expectEqual(0, daemon.spared.count);
    try testing.expect(simulation.closed(7));
    try testing.expectEqual(.stopped, simulation.get(100).state);

    // Asked again after the repeat interval, and the quit goes through this time.
    simulation.signals_fail = false;
    daemon.tick(&.{}, 1500 + config_test.notification_repeat_ms);
    try testing.expectEqual(2, simulation.request_last);
    tick_with(&daemon, reply_from_owner(2, 8), 40_000);
    tick_with(&daemon, .{ .action = .{ .notification_id = 8, .answer = .quit } }, 40_500);
    try testing.expectEqual(1, simulation.signaled_count(100, .terminate));
    try testing.expectEqual(1, simulation.signaled_count(100, .@"resume"));
    try testing.expectEqual(0, daemon.pauses_count());
    try testing.expectEqual(0, daemon.quitting.count);
}

const server_stopped = Event{ .server_change = .{ .owner_left = true } };
const server_started = Event{ .server_change = .{ .owner_left = false } };
const server_replaced = Event{ .server_change = .{ .owner_left = true } };

test "a server change takes the question off the screen, and asks it once more at once" {
    // The server stops, then starts again through the call that asks once more, as D-Bus
    // activation does: the reply to that call is the question on screen, not one to close.
    var simulation = Simulation.empty;
    var daemon: Daemon = undefined;
    try scenario_pause(&simulation, &daemon);
    tick_with(&daemon, reply_from_owner(1, 7), 1000);

    daemon.state_dirty = false;
    tick_with(&daemon, server_stopped, 1500);
    try testing.expect(daemon.state_dirty); // Notification 7 is no longer recorded.
    try testing.expectEqual(2, simulation.request_last);
    try testing.expectEqual(0, daemon.groups.get(0).notification_id);

    // The server that the call started: the call stays on its way, and nothing is recorded.
    daemon.state_dirty = false;
    tick_with(&daemon, server_started, 2000);
    try testing.expect(!daemon.state_dirty);
    try testing.expectEqual(2, simulation.request_last);
    try testing.expectEqual(2, daemon.groups.get(0).request);

    tick_with(&daemon, reply_from_owner(2, 8), 2500);
    try testing.expectEqual(8, daemon.groups.get(0).notification_id);
    try testing.expect(!simulation.closed(8));
    try testing.expectEqual(2, simulation.request_last);
}

test "a question on its way when the server stops is asked again at once" {
    // The server leaves with question 1 unanswered: it is asked again without waiting for the
    // error that the bus answers it with, which then changes nothing.
    var simulation = Simulation.empty;
    var daemon: Daemon = undefined;
    try scenario_pause(&simulation, &daemon);

    tick_with(&daemon, server_stopped, 1000);
    try testing.expectEqual(2, simulation.request_last);
    tick_with(&daemon, reply_from_other(1, null), 1000);
    try testing.expectEqual(2, daemon.groups.get(0).request);

    tick_with(&daemon, server_started, 3000);
    tick_with(&daemon, reply_from_owner(2, 8), 3500);
    try testing.expectEqual(8, daemon.groups.get(0).notification_id);
    try testing.expectEqual(2, simulation.request_last);
}

test "a replaced server's late answer is ignored, and the new server is asked" {
    // A server replaces the one that question 1 went to, which stays on the bus and answers late
    // with notification 6. The new server gives the second question the same ID: only its button
    // answers, and the old server's 6 is neither recorded nor closed.
    var simulation = Simulation.empty;
    var daemon: Daemon = undefined;
    try scenario_pause(&simulation, &daemon);

    tick_with(&daemon, server_replaced, 1000);
    try testing.expectEqual(2, simulation.request_last);
    tick_with(&daemon, reply_from_other(1, 6), 1500);
    try testing.expectEqual(0, daemon.groups.get(0).notification_id);
    try testing.expect(!simulation.closed(6));

    tick_with(&daemon, reply_from_owner(2, 6), 2000);
    try testing.expectEqual(6, daemon.groups.get(0).notification_id);
    tick_with(&daemon, .{ .action = .{ .notification_id = 6, .answer = .quit } }, 2500);
    try testing.expectEqual(1, simulation.signaled_count(100, .terminate));
    try testing.expectEqual(1, simulation.signaled_count(100, .@"resume"));
}

test "a question sent as the name changed hands is closed when the new server shows it" {
    // Question 1 leaves after a server replaced the one that had the name, and before poomd
    // reads the change, so it reaches the new server. The change asks question 2; the new
    // server's reply to 1 is closed, and only 2 stays on screen.
    var simulation = Simulation.empty;
    var daemon: Daemon = undefined;
    try scenario_pause(&simulation, &daemon);

    tick_with(&daemon, server_replaced, 1000);
    try testing.expectEqual(2, simulation.request_last);
    tick_with(&daemon, reply_from_owner(1, 8), 1500);
    try testing.expect(simulation.closed(8));
    try testing.expectEqual(0, daemon.groups.get(0).notification_id);

    tick_with(&daemon, reply_from_owner(2, 9), 2000);
    try testing.expectEqual(9, daemon.groups.get(0).notification_id);
    try testing.expect(!simulation.closed(9));
    try testing.expectEqual(2, simulation.request_last);
}

test "an answer from a server without the name is neither recorded nor closed" {
    // A reply that names a notification of another server than the name's owner, with no
    // change of owner read before it: the question is asked again after the repeat interval,
    // not at once, so that a wrong view of the owner cannot flood the screen.
    var simulation = Simulation.empty;
    var daemon: Daemon = undefined;
    try scenario_pause(&simulation, &daemon);

    tick_with(&daemon, reply_from_other(1, 6), 1000);
    try testing.expectEqual(0, daemon.groups.get(0).notification_id);
    try testing.expectEqual(0, daemon.groups.get(0).request);
    try testing.expect(!simulation.closed(6));
    daemon.tick(&.{}, 1000 + config_test.notification_repeat_ms - 1);
    try testing.expectEqual(1, simulation.request_last);
    daemon.tick(&.{}, 1000 + config_test.notification_repeat_ms);
    try testing.expectEqual(2, simulation.request_last);
}

test "a notification closed unanswered is asked again after the repeat interval" {
    var simulation = Simulation.empty;
    var daemon: Daemon = undefined;
    try scenario_pause(&simulation, &daemon);
    tick_with(&daemon, reply_from_owner(1, 7), 1000);

    tick_with(&daemon, .{ .closed = .{ .notification_id = 7 } }, 1500);
    daemon.tick(&.{}, 1500 + config_test.notification_repeat_ms - 1);
    try testing.expectEqual(1, simulation.request_last);
    daemon.tick(&.{}, 1500 + config_test.notification_repeat_ms);
    try testing.expectEqual(2, simulation.request_last);
}

test "a reply about a pause that ended closes its notification" {
    var simulation = Simulation.empty;
    var daemon: Daemon = undefined;
    try scenario_pause(&simulation, &daemon);

    simulation.get(100).state = .gone; // Killed by someone else while the question was on its way.
    daemon.tick(&.{}, 1000);
    try testing.expectEqual(0, daemon.pauses_count());
    tick_with(&daemon, reply_from_owner(1, 7), 1500);
    try testing.expect(simulation.closed(7));
}

test "no more pauses than an episode allows, until memory recovers" {
    var simulation = Simulation.empty;
    var daemon: Daemon = undefined;
    for ([_]i32{ 100, 101, 102 }) |pid| simulation.process_add(pid, 1 * gib);
    daemon.init(&simulation, &config_test);
    simulation.available_set(available_near_bytes);
    daemon.tick(&.{}, 0);

    // Each tick, another process grows while memory falls: two pauses, then no third.
    for ([_]i32{ 100, 101, 102 }, 1..) |pid, step| {
        simulation.grow(pid, 1 * gib);
        simulation.available_set(available_low_bytes - (step - 1) * gib);
        daemon.tick(&.{}, step * 500);
    }
    try testing.expectEqual(config_test.pauses_per_episode_max, daemon.pauses_count());
    try testing.expectEqual(0, simulation.signaled_count(102, .stop));

    // Memory recovers, then runs low again: a new episode, which may pause again.
    simulation.available_set(20 * gib);
    daemon.tick(&.{}, 2000);
    simulation.available_set(available_near_bytes);
    daemon.tick(&.{}, 2500);
    simulation.grow(102, 1 * gib);
    simulation.available_set(available_low_bytes);
    daemon.tick(&.{}, 3000);
    try testing.expectEqual(1, simulation.signaled_count(102, .stop));
}

test "restore adopts the stopped processes it admits, spares running ones, drops the rest" {
    var simulation = Simulation.empty;
    for ([_]i32{ 50, 100, 101, 102 }) |pid| simulation.process_add(pid, 1 * gib);
    simulation.get(100).state = .stopped;
    simulation.get(101).state = .stopped;
    simulation.get(101).admitted = false; // Outside the filter: never touched.
    var daemon: Daemon = undefined;
    daemon.init(&simulation, &config_test);

    const gone = process.Identity{ .pid = 999, .start_ticks = 1 };
    var gone_process = simulation.get(100).process;
    gone_process.identity = gone;
    const records = [_]state_file.Record{
        .{ .daemon = .{ .identity = .{ .pid = 42, .start_ticks = 7 }, .mode = .act } },
        .{ .paused = .{ .process = simulation.get(100).process, .notification_id = 9 } },
        .{ .paused = .{ .process = simulation.get(100).process, .notification_id = 0 } },
        .{ .paused = .{ .process = simulation.get(101).process, .notification_id = 0 } },
        .{ .paused = .{ .process = simulation.get(102).process, .notification_id = 0 } },
        .{ .paused = .{ .process = gone_process, .notification_id = 12 } },
        .{ .spared = .{ .process = simulation.get(50).process } },
        .{ .spared = .{ .process = gone_process } },
    };
    daemon.restore(&records, 0);
    try testing.expect(simulation.closed(9)); // The previous run's notification.
    try testing.expect(simulation.closed(12)); // Closed even though the paused process exited.
    try testing.expectEqual(1, daemon.pauses_count());
    const restored_identity = daemon.groups.get(0).members.get(0).process.identity;
    try testing.expect(restored_identity.eql(simulation.identity_of(100)));
    try testing.expectEqual(2, daemon.spared.count); // 102, which runs, and 50.

    // The adopted pause is asked about at once, without growth, and what was restored is saved.
    simulation.available_set(20 * gib);
    daemon.tick(&.{}, 0);
    try testing.expectEqual(1, simulation.request_last);
    try testing.expectEqual(1, simulation.questions.count);
    try testing.expectEqual(null, simulation.questions.get(0).subjects.get(0).growth);
    try testing.expectEqual(20 * gib, simulation.questions.get(0).memory.?.ram_bytes_available);
    var written: [Daemon.records_max]state_file.Record = undefined;
    try testing.expectEqual(3, daemon.records_write(&written));
}

test "restore: a process listed both paused and spared is paused, and a quit answer ends it" {
    // An edited file may list the spared line first; the pause still wins, since the process is
    // stopped, and a spared one that the filter does not admit is dropped.
    var simulation = Simulation.empty;
    for ([_]i32{ 100, 101 }) |pid| simulation.process_add(pid, 1 * gib);
    simulation.get(100).state = .stopped;
    simulation.get(101).admitted = false;
    var daemon: Daemon = undefined;
    daemon.init(&simulation, &config_test);
    const records = [_]state_file.Record{
        .{ .spared = .{ .process = simulation.get(100).process } },
        .{ .paused = .{ .process = simulation.get(100).process, .notification_id = 0 } },
        .{ .spared = .{ .process = simulation.get(101).process } },
    };
    daemon.restore(&records, 0);
    try testing.expectEqual(1, daemon.pauses_count());
    try testing.expectEqual(0, daemon.spared.count);

    simulation.available_set(20 * gib);
    daemon.tick(&.{}, 0);
    tick_with(&daemon, reply_from_owner(1, 7), 500);
    tick_with(&daemon, .{ .action = .{ .notification_id = 7, .answer = .quit } }, 1000);
    try testing.expectEqual(1, simulation.signaled_count(100, .terminate));
    try testing.expectEqual(1, simulation.signaled_count(100, .@"resume"));
    try testing.expectEqual(0, daemon.pauses_count());
    try testing.expectEqual(0, daemon.quitting.count);
}

test "restore: duplicate paused records cannot place one process in both pauses and spared" {
    // If a duplicate paused record first sees the process running (sparing it) and then stopped,
    // the second record must not also add it to pauses, which would violate the disjoint invariant.
    var simulation = Simulation.empty;
    simulation.process_add(100, 1 * gib);
    simulation.stop_after_running_pid = 100;
    var daemon: Daemon = undefined;
    daemon.init(&simulation, &config_test);
    const records = [_]state_file.Record{
        .{ .paused = .{ .process = simulation.get(100).process, .notification_id = 0 } },
        .{ .paused = .{ .process = simulation.get(100).process, .notification_id = 0 } },
    };
    daemon.restore(&records, 0);
    try testing.expectEqual(0, daemon.pauses_count());
    try testing.expectEqual(1, daemon.spared.count);
}

test "a runaway too fast for the near band is paused one interval ahead of memory turning low" {
    // 6 GiB an interval, 12 GiB/s: memory goes from far to under twice the threshold in one
    // interval, and from there to nothing in the next. Looking one interval ahead at the rate
    // it falls, poomd scans from the first fall and pauses at the second, with 8 GiB left.
    var simulation = Simulation.empty;
    simulation.process_add(50, 2 * gib);
    simulation.process_add(100, 1 * gib);
    var daemon: Daemon = undefined;
    daemon.init(&simulation, &config_test);

    simulation.available_set(20 * gib);
    daemon.tick(&.{}, 0);
    simulation.grow(100, 6 * gib);
    simulation.available_set(14 * gib);
    daemon.tick(&.{}, 500);
    try testing.expectEqual(0, daemon.pauses_count());
    simulation.grow(100, 6 * gib);
    simulation.available_set(8 * gib);
    daemon.tick(&.{}, 1000);
    try testing.expectEqual(1, daemon.pauses_count());
    try testing.expectEqual(1, simulation.signaled_count(100, .stop));
    try testing.expectEqual(0, simulation.signaled_count(50, .stop));
}

test "a slow leak is paused once it adds up within the window" {
    // 8 MiB an interval, while memory falls 16 MiB an interval: too little for any one
    // interval, but past both minimums within the window, after four intervals.
    var simulation = Simulation.empty;
    simulation.process_add(50, 2 * gib);
    simulation.process_add(100, 1 * gib);
    var daemon: Daemon = undefined;
    daemon.init(&simulation, &config_test);

    var available_bytes: u64 = available_low_bytes;
    simulation.available_set(available_bytes);
    daemon.tick(&.{}, 0);
    for (1..5) |step| {
        try testing.expectEqual(0, daemon.pauses_count());
        simulation.grow(100, 8 * mib);
        available_bytes -= 16 * mib;
        simulation.available_set(available_bytes);
        daemon.tick(&.{}, step * 500);
    }
    try testing.expectEqual(1, daemon.pauses_count());
    try testing.expectEqual(1, simulation.signaled_count(100, .stop));
    try testing.expectEqual(0, simulation.signaled_count(50, .stop));
}

test "a leak slower than the window can tell from noise is left alone" {
    // 1 MiB an interval, memory falling 2 MiB an interval: 40 MiB a window, under the 64 MiB
    // that make a fall. The window starts afresh every 10 s, so the fall never adds up.
    var simulation = Simulation.empty;
    simulation.process_add(100, 1 * gib);
    var daemon: Daemon = undefined;
    daemon.init(&simulation, &config_test);

    var available_bytes: u64 = available_low_bytes;
    for (0..120) |step| {
        simulation.available_set(available_bytes);
        daemon.tick(&.{}, step * 500);
        simulation.grow(100, 1 * mib);
        available_bytes -= 2 * mib;
    }
    try testing.expectEqual(0, daemon.pauses_count());
}

test "growers alike are paused together, in one question" {
    // Test workers of one name side by side: three grow by 1, 0.8 and 0.6 GiB in the same
    // interval, and form one group asked about in one question, biggest grower first.
    var simulation = Simulation.empty;
    for ([_]i32{ 50, 100, 101, 102, 103 }) |pid| simulation.process_add_named(pid, 1 * gib, "node");
    var config = config_test;
    config.pauses_per_episode_max = 4;
    var daemon: Daemon = undefined;
    daemon.init(&simulation, &config);

    simulation.available_set(available_near_bytes);
    daemon.tick(&.{}, 0);
    simulation.grow(100, 1 * gib);
    simulation.grow(101, 800 * mib);
    simulation.grow(102, 600 * mib);
    simulation.grow(103, 200 * mib);
    simulation.available_set(available_low_bytes);
    daemon.tick(&.{}, 500);
    try testing.expectEqual(1, daemon.groups.count);
    try testing.expectEqual(3, daemon.pauses_count());
    for ([_]i32{ 100, 101, 102 }) |pid| {
        try testing.expectEqual(1, simulation.signaled_count(pid, .stop));
    }
    try testing.expectEqual(0, simulation.signaled_count(103, .stop));
    try testing.expectEqual(0, simulation.signaled_count(50, .stop));
    try testing.expectEqual(1, simulation.request_last);
    try testing.expectEqual(1, simulation.questions.count);
    const sent = simulation.questions.get(0);
    try testing.expectEqual(0, sent.replaces_id);
    try testing.expectEqual(3, sent.subjects.count);
    try testing.expectEqual(100, sent.subjects.get(0).process.identity.pid);
    try testing.expectEqual(101, sent.subjects.get(1).process.identity.pid);
    try testing.expectEqual(102, sent.subjects.get(2).process.identity.pid);
}

test "growers alike are paused together only as far as the episode allows" {
    // Two pauses an episode: of three growers alike, the two biggest.
    var simulation = Simulation.empty;
    for ([_]i32{ 100, 101, 102 }) |pid| simulation.process_add(pid, 1 * gib);
    var daemon: Daemon = undefined;
    daemon.init(&simulation, &config_test);

    simulation.available_set(available_near_bytes);
    daemon.tick(&.{}, 0);
    simulation.grow(100, 900 * mib);
    simulation.grow(101, 1 * gib);
    simulation.grow(102, 800 * mib);
    simulation.available_set(available_low_bytes);
    daemon.tick(&.{}, 500);
    try testing.expectEqual(1, daemon.groups.count);
    try testing.expectEqual(2, daemon.pauses_count());
    try testing.expectEqual(1, simulation.signaled_count(101, .stop));
    try testing.expectEqual(1, simulation.signaled_count(100, .stop));
    try testing.expectEqual(0, simulation.signaled_count(102, .stop));
}

test "after a pause, the fall it stopped is not pinned on a bystander" {
    // The runaway took 2 GiB, and a bystander 40 MiB, too little beside it to be paused with
    // it. Once the runaway is paused, memory holds: the window starts afresh, and the bystander
    // is not paused for the fall the runaway caused.
    var simulation = Simulation.empty;
    for ([_]i32{ 100, 101 }) |pid| simulation.process_add(pid, 1 * gib);
    var daemon: Daemon = undefined;
    daemon.init(&simulation, &config_test);

    simulation.available_set(available_near_bytes);
    daemon.tick(&.{}, 0);
    simulation.grow(100, 2 * gib);
    simulation.grow(101, 40 * mib);
    simulation.available_set(available_low_bytes);
    daemon.tick(&.{}, 500);
    try testing.expectEqual(1, daemon.pauses_count());
    daemon.tick(&.{}, 1000);
    daemon.tick(&.{}, 1500);
    try testing.expectEqual(1, daemon.pauses_count());
    try testing.expectEqual(0, simulation.signaled_count(101, .stop));
}

test "a question states the growth and the span the daemon measured" {
    // Process 100 grows across two checks in a 6.5 s window; process 200 appears partway through
    // with the same name and grows at least half as much. One grouped question carries each
    // member's measured growth and the window's span, plus the check's available RAM.
    var simulation = Simulation.empty;
    simulation.process_add(50, 2 * gib);
    simulation.process_add(100, 1 * gib);
    var daemon: Daemon = undefined;
    daemon.init(&simulation, &config_test);

    const window_start_ms = 10_000;
    simulation.available_set(available_near_bytes);
    daemon.tick(&.{}, window_start_ms);
    simulation.grow(100, 400 * mib);
    simulation.process_add(200, 100 * mib);
    daemon.tick(&.{}, window_start_ms + 2500);
    try testing.expectEqual(0, daemon.pauses_count());

    simulation.grow(100, 1400 * mib);
    simulation.grow(200, 1000 * mib);
    simulation.available_set(available_low_bytes);
    daemon.tick(&.{}, window_start_ms + 6500);
    try testing.expectEqual(1, simulation.questions.count);
    const sent = simulation.questions.get(0);
    try testing.expectEqual(available_low_bytes, sent.memory.?.ram_bytes_available);
    try testing.expectEqual(2, sent.subjects.count);

    const first = sent.subjects.get(0);
    try testing.expectEqual(100, first.process.identity.pid);
    try testing.expectEqual(1 * gib + 1800 * mib, first.process.size_bytes);
    try testing.expectEqual(
        question.Growth{ .bytes = 1800 * mib, .within_ms = 6500 },
        first.growth.?,
    );
    const second = sent.subjects.get(1);
    try testing.expectEqual(200, second.process.identity.pid);
    try testing.expectEqual(1100 * mib, second.process.size_bytes);
    try testing.expectEqual(
        question.Growth{ .bytes = 1000 * mib, .within_ms = 6500 },
        second.growth.?,
    );
}

test "a repeated question carries its own check's memory reading, or none when unreadable" {
    // A repeat after the notification closes uses the repeat check's available RAM while keeping
    // the original growth; when /proc/meminfo cannot be read, the repeat carries no reading.
    var simulation = Simulation.empty;
    var daemon: Daemon = undefined;
    try scenario_pause(&simulation, &daemon);
    try testing.expectEqual(1, simulation.questions.count);
    const first_growth = simulation.questions.get(0).subjects.get(0).growth.?;
    const first_available = simulation.questions.get(0).memory.?.ram_bytes_available;
    try testing.expectEqual(available_low_bytes, first_available);

    const repeat_ms = config_test.notification_repeat_ms;
    tick_with(
        &daemon,
        .{ .notify_reply = .{ .request = 1, .notification_id = 7, .from_owner = true } },
        1000,
    );
    tick_with(&daemon, .{ .closed = .{ .notification_id = 7 } }, 1000);
    simulation.available_set(10 * gib);
    daemon.tick(&.{}, 1000 + repeat_ms);
    try testing.expectEqual(2, simulation.questions.count);
    try testing.expectEqual(first_growth, simulation.questions.get(1).subjects.get(0).growth.?);
    try testing.expectEqual(10 * gib, simulation.questions.get(1).memory.?.ram_bytes_available);

    const closed_at = 1000 + repeat_ms + 500;
    tick_with(
        &daemon,
        .{ .notify_reply = .{ .request = 2, .notification_id = 8, .from_owner = true } },
        closed_at,
    );
    tick_with(&daemon, .{ .closed = .{ .notification_id = 8 } }, closed_at);
    simulation.memory_unreadable = true;
    daemon.tick(&.{}, closed_at + repeat_ms);
    try testing.expectEqual(3, simulation.questions.count);
    try testing.expectEqual(first_growth, simulation.questions.get(2).subjects.get(0).growth.?);
    try testing.expectEqual(null, simulation.questions.get(2).memory);
}

test "growers of different names in one check get a question each" {
    // Two node workers and one cc1plus process grow alike: two groups, two questions.
    var simulation = Simulation.empty;
    simulation.process_add_named(100, 1 * gib, "node");
    simulation.process_add_named(101, 1 * gib, "cc1plus");
    simulation.process_add_named(102, 1 * gib, "node");
    var config = config_test;
    config.pauses_per_episode_max = 4;
    var daemon: Daemon = undefined;
    daemon.init(&simulation, &config);

    simulation.available_set(available_near_bytes);
    daemon.tick(&.{}, 0);
    simulation.grow(100, 1 * gib);
    simulation.grow(101, 900 * mib);
    simulation.grow(102, 800 * mib);
    simulation.available_set(available_low_bytes);
    daemon.tick(&.{}, 500);
    try testing.expectEqual(2, daemon.groups.count);
    try testing.expectEqual(3, daemon.pauses_count());
    try testing.expectEqual(2, simulation.questions.count);
    var saw_node = false;
    var saw_cc1plus = false;
    for (simulation.questions.slice()) |sent| {
        const first_name = sent.subjects.slice()[0].process.name_slice();
        if (std.mem.eql(u8, first_name, "node")) {
            saw_node = true;
            try testing.expectEqual(2, sent.subjects.count);
        } else if (std.mem.eql(u8, first_name, "cc1plus")) {
            saw_cc1plus = true;
            try testing.expectEqual(1, sent.subjects.count);
        }
    }
    try testing.expect(saw_node);
    try testing.expect(saw_cc1plus);
}

test "an answer to a group acts on every member still paused" {
    // Both quit and resume apply to every member in the group and close its notification.
    inline for (.{ question.Answer.quit, question.Answer.@"resume" }) |answer| {
        var simulation = Simulation.empty;
        for ([_]i32{ 100, 101, 102 }) |pid| simulation.process_add_named(pid, 1 * gib, "node");
        var config = config_test;
        config.pauses_per_episode_max = 4;
        var daemon: Daemon = undefined;
        daemon.init(&simulation, &config);

        simulation.available_set(available_near_bytes);
        daemon.tick(&.{}, 0);
        for ([_]i32{ 100, 101, 102 }) |pid| simulation.grow(pid, 1 * gib);
        simulation.available_set(available_low_bytes);
        daemon.tick(&.{}, 500);
        tick_with(&daemon, reply_from_owner(1, 7), 1000);
        tick_with(&daemon, .{ .action = .{ .notification_id = 7, .answer = answer } }, 1500);

        for ([_]i32{ 100, 101, 102 }) |pid| {
            if (answer == .quit) {
                try testing.expectEqual(1, simulation.signaled_count(pid, .terminate));
            }
            try testing.expectEqual(1, simulation.signaled_count(pid, .@"resume"));
        }
        try testing.expectEqual(0, daemon.pauses_count());
        try testing.expect(simulation.closed(7));
        const spared_expected: u32 = if (answer == .@"resume") 3 else 0;
        try testing.expectEqual(spared_expected, daemon.spared.count);
    }
}

test "a member that is gone rewrites the group's question in place" {
    // Three members paused under ID 7; one exits, so the next question replaces ID 7 with two
    // members, and the returned ID 9 becomes the group's stored ID.
    var simulation = Simulation.empty;
    for ([_]i32{ 100, 101, 102 }) |pid| simulation.process_add_named(pid, 1 * gib, "node");
    var config = config_test;
    config.pauses_per_episode_max = 4;
    var daemon: Daemon = undefined;
    daemon.init(&simulation, &config);

    simulation.available_set(available_near_bytes);
    daemon.tick(&.{}, 0);
    simulation.grow(100, 1 * gib);
    simulation.grow(101, 800 * mib);
    simulation.grow(102, 600 * mib);
    simulation.available_set(available_low_bytes);
    daemon.tick(&.{}, 500);
    tick_with(&daemon, reply_from_owner(1, 7), 1000);

    simulation.get(101).state = .gone;
    daemon.tick(&.{}, 1500);
    try testing.expectEqual(2, simulation.questions.count);
    const rewrite = simulation.questions.get(1);
    try testing.expectEqual(7, rewrite.replaces_id);
    try testing.expectEqual(2, rewrite.subjects.count);
    try testing.expectEqual(100, rewrite.subjects.get(0).process.identity.pid);
    try testing.expectEqual(102, rewrite.subjects.get(1).process.identity.pid);

    tick_with(&daemon, reply_from_owner(2, 9), 2000);
    try testing.expectEqual(9, daemon.groups.get(0).notification_id);
}

test "a group is never joined by a later grower of the same name" {
    // Two node workers grow in separate checks of the same episode: two groups, two questions.
    var simulation = Simulation.empty;
    simulation.process_add_named(100, 1 * gib, "node");
    simulation.process_add_named(101, 1 * gib, "node");
    var daemon: Daemon = undefined;
    daemon.init(&simulation, &config_test);

    simulation.available_set(available_near_bytes);
    daemon.tick(&.{}, 0);
    simulation.grow(100, 1 * gib);
    simulation.available_set(available_low_bytes);
    daemon.tick(&.{}, 500);
    try testing.expectEqual(1, daemon.groups.count);
    try testing.expectEqual(1, simulation.questions.count);

    simulation.grow(101, 1 * gib);
    simulation.available_set(available_low_bytes - 1 * gib);
    daemon.tick(&.{}, 1000);
    try testing.expectEqual(2, daemon.groups.count);
    try testing.expectEqual(2, simulation.questions.count);
    try testing.expectEqual(1, daemon.groups.get(0).members.count);
    try testing.expectEqual(1, daemon.groups.get(1).members.count);
}

test "partial and total SIGSTOP failure form a group from what stopped, or none" {
    // When one worker's SIGSTOP fails, the rest still form one group; when all fail, none forms.
    var simulation = Simulation.empty;
    simulation.process_add_named(100, 1 * gib, "node");
    simulation.process_add_named(101, 1 * gib, "node");
    simulation.signal_fail_pid = 100;
    var daemon: Daemon = undefined;
    daemon.init(&simulation, &config_test);

    simulation.available_set(available_near_bytes);
    daemon.tick(&.{}, 0);
    simulation.grow(100, 1 * gib);
    simulation.grow(101, 900 * mib);
    simulation.available_set(available_low_bytes);
    daemon.tick(&.{}, 500);
    try testing.expectEqual(1, daemon.groups.count);
    try testing.expectEqual(1, daemon.pauses_count());
    try testing.expectEqual(101, daemon.groups.get(0).members.get(0).process.identity.pid);

    var simulation_all = Simulation.empty;
    simulation_all.process_add_named(100, 1 * gib, "node");
    simulation_all.signals_fail = true;
    var daemon_all: Daemon = undefined;
    daemon_all.init(&simulation_all, &config_test);
    simulation_all.available_set(available_near_bytes);
    daemon_all.tick(&.{}, 0);
    simulation_all.grow(100, 1 * gib);
    simulation_all.available_set(available_low_bytes);
    daemon_all.tick(&.{}, 500);
    try testing.expectEqual(0, daemon_all.groups.count);
    try testing.expectEqual(0, simulation_all.questions.count);
}

test "an answer while a rewrite is in flight acts, and the rewrite's reply closes itself" {
    // Member 101 exits -> rewrite request 2 goes out for ID 7. Before reply 2 arrives, the user
    // presses quit on ID 7: remaining member 100 quits, and reply 2 closes its notification.
    var simulation = Simulation.empty;
    simulation.process_add_named(100, 1 * gib, "node");
    simulation.process_add_named(101, 1 * gib, "node");
    var daemon: Daemon = undefined;
    daemon.init(&simulation, &config_test);

    simulation.available_set(available_near_bytes);
    daemon.tick(&.{}, 0);
    simulation.grow(100, 1 * gib);
    simulation.grow(101, 900 * mib);
    simulation.available_set(available_low_bytes);
    daemon.tick(&.{}, 500);
    tick_with(&daemon, reply_from_owner(1, 7), 1000);

    simulation.get(101).state = .gone;
    daemon.tick(&.{}, 1500);
    try testing.expectEqual(2, daemon.groups.get(0).request);

    tick_with(&daemon, .{ .action = .{ .notification_id = 7, .answer = .quit } }, 2000);
    try testing.expectEqual(1, simulation.signaled_count(100, .terminate));
    try testing.expectEqual(1, simulation.signaled_count(100, .@"resume"));
    try testing.expectEqual(0, daemon.groups.count);
    tick_with(&daemon, reply_from_owner(2, 9), 2500);
    try testing.expect(simulation.closed(9));
}

test "NotificationClosed for a replaced notification handles reply-after-close and repeat" {
    // If the server sends NotificationClosed for ID 7 while rewrite request 2 is in flight, the
    // reply still becomes the active question; a later close asks again after the repeat interval.
    var simulation = Simulation.empty;
    simulation.process_add_named(100, 1 * gib, "node");
    simulation.process_add_named(101, 1 * gib, "node");
    var daemon: Daemon = undefined;
    daemon.init(&simulation, &config_test);

    simulation.available_set(available_near_bytes);
    daemon.tick(&.{}, 0);
    simulation.grow(100, 1 * gib);
    simulation.grow(101, 900 * mib);
    simulation.available_set(available_low_bytes);
    daemon.tick(&.{}, 500);
    tick_with(&daemon, reply_from_owner(1, 7), 1000);

    simulation.get(101).state = .gone;
    daemon.tick(&.{}, 1500);
    tick_with(&daemon, .{ .closed = .{ .notification_id = 7 } }, 1600);
    try testing.expectEqual(0, daemon.groups.get(0).notification_id);
    try testing.expectEqual(2, daemon.groups.get(0).request);

    tick_with(&daemon, reply_from_owner(2, 9), 1700);
    try testing.expectEqual(9, daemon.groups.get(0).notification_id);

    tick_with(&daemon, .{ .closed = .{ .notification_id = 9 } }, 2000);
    daemon.tick(&.{}, 2000 + config_test.notification_repeat_ms);
    try testing.expectEqual(3, simulation.request_last);
}

test "automatic answer applies to every member of a group and sends a note" {
    var simulation = Simulation.empty;
    simulation.process_add_named(100, 1 * gib, "node");
    simulation.process_add_named(101, 1 * gib, "node");
    var config = config_test;
    config.answer_automatic = .quit;
    var daemon: Daemon = undefined;
    daemon.init(&simulation, &config);

    simulation.available_set(available_near_bytes);
    daemon.tick(&.{}, 0);
    simulation.grow(100, 1 * gib);
    simulation.grow(101, 900 * mib);
    simulation.available_set(available_low_bytes);
    daemon.tick(&.{}, 500);
    try testing.expectEqual(1, simulation.signaled_count(100, .terminate));
    try testing.expectEqual(1, simulation.signaled_count(101, .terminate));
    try testing.expectEqual(1, simulation.signaled_count(100, .@"resume"));
    try testing.expectEqual(1, simulation.signaled_count(101, .@"resume"));
    try testing.expectEqual(0, daemon.groups.count);
    try testing.expectEqual(0, daemon.quitting.count);
    try testing.expectEqual(0, simulation.questions.count);
    try testing.expectEqual(1, simulation.notes.count);
    try testing.expectEqual(2, simulation.notes.get(0).outcomes.quit);
}

test "restore groups same-name records sharing a non-zero ID and keeps ID 0 separate" {
    // Two node records with ID 7 form one group (closing 7 once); a python record with ID 7 and
    // two node records with ID 0 each form a group of their own, stopping at pauses_max.
    var simulation = Simulation.empty;
    simulation.process_add_named(100, 1 * gib, "node");
    simulation.process_add_named(101, 1 * gib, "node");
    simulation.process_add_named(102, 1 * gib, "python3");
    simulation.process_add_named(103, 1 * gib, "node");
    simulation.process_add_named(104, 1 * gib, "node");
    for ([_]i32{ 100, 101, 102, 103, 104 }) |pid| simulation.get(pid).state = .stopped;
    var daemon: Daemon = undefined;
    daemon.init(&simulation, &config_test);

    const records = [_]state_file.Record{
        .{ .paused = .{ .process = simulation.get(100).process, .notification_id = 7 } },
        .{ .paused = .{ .process = simulation.get(101).process, .notification_id = 7 } },
        .{ .paused = .{ .process = simulation.get(102).process, .notification_id = 7 } },
        .{ .paused = .{ .process = simulation.get(103).process, .notification_id = 0 } },
        .{ .paused = .{ .process = simulation.get(104).process, .notification_id = 0 } },
    };
    daemon.restore(&records, 0);
    try testing.expectEqual(1, simulation.closes.count); // ID 7 closed once.
    try testing.expect(simulation.closed(7));
    try testing.expectEqual(3, daemon.groups.count);
    try testing.expectEqual(pauses_max, daemon.pauses_count());
    try testing.expectEqual(2, daemon.groups.get(0).members.count);
    try testing.expectEqual(1, daemon.groups.get(1).members.count);
    try testing.expectEqual(1, daemon.groups.get(2).members.count);

    // Two same-name records with ID 0 do not merge into one group.
    var simulation_zero = Simulation.empty;
    simulation_zero.process_add_named(100, 1 * gib, "node");
    simulation_zero.process_add_named(101, 1 * gib, "node");
    simulation_zero.get(100).state = .stopped;
    simulation_zero.get(101).state = .stopped;
    var daemon_zero: Daemon = undefined;
    daemon_zero.init(&simulation_zero, &config_test);
    daemon_zero.restore(&.{
        .{ .paused = .{ .process = simulation_zero.get(100).process, .notification_id = 0 } },
        .{ .paused = .{ .process = simulation_zero.get(101).process, .notification_id = 0 } },
    }, 0);
    try testing.expectEqual(2, daemon_zero.groups.count);
    try testing.expectEqual(1, daemon_zero.groups.get(0).members.count);
    try testing.expectEqual(1, daemon_zero.groups.get(1).members.count);
}

test "member exit and close during an in-flight rewrite still trigger a fresh rewrite" {
    // Members [100, 101, 102] are shown under ID 7. 102 exits -> rewrite request 2 ([100, 101]).
    // Before reply 2 arrives, 101 exits too and the server sends NotificationClosed(7). Once
    // reply 2 installs ID 9, the stale flag must still hold and trigger rewrite request 3 ([100]).
    var simulation = Simulation.empty;
    for ([_]i32{ 100, 101, 102 }) |pid| simulation.process_add_named(pid, 1 * gib, "node");
    var config = config_test;
    config.pauses_per_episode_max = pauses_max;
    var daemon: Daemon = undefined;
    daemon.init(&simulation, &config);

    simulation.available_set(available_near_bytes);
    daemon.tick(&.{}, 0);
    simulation.grow(100, 1 * gib);
    simulation.grow(101, 800 * mib);
    simulation.grow(102, 600 * mib);
    simulation.available_set(available_low_bytes);
    daemon.tick(&.{}, 500);
    tick_with(&daemon, reply_from_owner(1, 7), 1000);

    simulation.get(102).state = .gone;
    daemon.tick(&.{}, 1500);
    try testing.expectEqual(2, simulation.questions.count);
    try testing.expectEqual(2, simulation.questions.get(1).subjects.count);

    simulation.get(101).state = .gone;
    daemon.tick(&.{}, 1600);
    tick_with(&daemon, .{ .closed = .{ .notification_id = 7 } }, 1700);
    tick_with(&daemon, reply_from_owner(2, 9), 1800);
    try testing.expectEqual(3, simulation.questions.count);
    const final_rewrite = simulation.questions.get(2);
    try testing.expectEqual(9, final_rewrite.replaces_id);
    try testing.expectEqual(1, final_rewrite.subjects.count);
    try testing.expectEqual(100, final_rewrite.subjects.get(0).process.identity.pid);
}

test "a full pause table partway through a multi-group check keeps the biggest growers first" {
    // Two processes already paused (2 of 4 slots taken). Three new growers appear across two
    // names: node (+1.0 GiB), cc1plus (+0.9 GiB), node (+0.8 GiB). Only two slots remain, so
    // node (+1.0) and cc1plus (+0.9) must be paused, not the smaller node (+0.8).
    var simulation = Simulation.empty;
    for ([_]i32{ 10, 11 }) |pid| {
        simulation.process_add_named(pid, 1 * gib, "old");
        simulation.get(pid).state = .stopped;
    }
    simulation.process_add_named(100, 1 * gib, "node");
    simulation.process_add_named(101, 1 * gib, "cc1plus");
    simulation.process_add_named(102, 1 * gib, "node");
    var config = config_test;
    config.pauses_per_episode_max = pauses_max;
    var daemon: Daemon = undefined;
    daemon.init(&simulation, &config);
    daemon.restore(&.{
        .{ .paused = .{ .process = simulation.get(10).process, .notification_id = 0 } },
        .{ .paused = .{ .process = simulation.get(11).process, .notification_id = 0 } },
    }, 0);
    try testing.expectEqual(2, daemon.pauses_count());

    simulation.available_set(available_near_bytes);
    daemon.tick(&.{}, 0);
    simulation.grow(100, 1 * gib);
    simulation.grow(101, 900 * mib);
    simulation.grow(102, 800 * mib);
    simulation.available_set(available_low_bytes);
    daemon.tick(&.{}, 500);
    try testing.expectEqual(pauses_max, daemon.pauses_count());
    try testing.expectEqual(1, simulation.signaled_count(100, .stop));
    try testing.expectEqual(1, simulation.signaled_count(101, .stop));
    try testing.expectEqual(0, simulation.signaled_count(102, .stop));
}

test "partial signal failure on a group keeps only the unsignaled member paused and re-asks" {
    // Two node workers are paused under ID 7; resuming succeeds for 101 (sparing it) and fails
    // for 100. 100 stays paused in the group, ID 7 closes, and 100 is asked about again later.
    var simulation = Simulation.empty;
    simulation.process_add_named(100, 1 * gib, "node");
    simulation.process_add_named(101, 1 * gib, "node");
    var daemon: Daemon = undefined;
    daemon.init(&simulation, &config_test);

    simulation.available_set(available_near_bytes);
    daemon.tick(&.{}, 0);
    simulation.grow(100, 1 * gib);
    simulation.grow(101, 900 * mib);
    simulation.available_set(available_low_bytes);
    daemon.tick(&.{}, 500);
    tick_with(&daemon, reply_from_owner(1, 7), 1000);

    simulation.signal_fail_pid = 100;
    tick_with(&daemon, .{ .action = .{ .notification_id = 7, .answer = .@"resume" } }, 1500);
    try testing.expectEqual(1, simulation.signaled_count(101, .@"resume"));
    try testing.expectEqual(0, simulation.signaled_count(100, .@"resume"));
    try testing.expectEqual(1, daemon.spared.count);
    try testing.expectEqual(1, daemon.pauses_count());
    try testing.expectEqual(100, daemon.groups.get(0).members.get(0).process.identity.pid);
    try testing.expect(simulation.closed(7));

    simulation.signal_fail_pid = 0;
    daemon.tick(&.{}, 1500 + config_test.notification_repeat_ms);
    try testing.expectEqual(2, simulation.questions.count);
    try testing.expectEqual(1, simulation.questions.get(1).subjects.count);
    try testing.expectEqual(100, simulation.questions.get(1).subjects.get(0).process.identity.pid);
}

test "a question written before the stop took effect is rewritten once stopped" {
    // With delayed stops, the first question goes out with stopped_seen false so there is no
    // delay; once every member is seen stopped, it rewrites in place once, with no third send.
    var simulation = Simulation.empty;
    simulation.stops_delayed = true;
    simulation.process_add_named(100, 1 * gib, "node");
    simulation.process_add_named(101, 1 * gib, "node");
    var daemon: Daemon = undefined;
    daemon.init(&simulation, &config_test);

    simulation.available_set(available_near_bytes);
    daemon.tick(&.{}, 0);
    simulation.grow(100, 1 * gib);
    simulation.grow(101, 900 * mib);
    simulation.available_set(available_low_bytes);
    daemon.tick(&.{}, 500);
    try testing.expectEqual(1, simulation.questions.count);
    try testing.expectEqual(0, simulation.questions.get(0).replaces_id);
    try testing.expect(!simulation.questions.get(0).subjects.get(0).stopped_seen);
    try testing.expect(!simulation.questions.get(0).subjects.get(1).stopped_seen);

    tick_with(&daemon, reply_from_owner(1, 7), 1000);
    // Only member 100 stops first: still waiting for 101 before rewriting.
    simulation.get(100).state = .stopped;
    simulation.get(100).stop_pending = false;
    daemon.tick(&.{}, 1500);
    try testing.expectEqual(1, simulation.questions.count);

    // Once all members are seen stopped, rewrite in place once with replaces_id 7.
    simulation.stops_deliver();
    daemon.tick(&.{}, 2000);
    try testing.expectEqual(2, simulation.questions.count);
    const rewrite = simulation.questions.get(1);
    try testing.expectEqual(7, rewrite.replaces_id);
    try testing.expect(rewrite.subjects.get(0).stopped_seen);
    try testing.expect(rewrite.subjects.get(1).stopped_seen);

    // After the rewrite reply arrives, subsequent ticks must not send a third question.
    tick_with(&daemon, reply_from_owner(2, 7), 2500);
    daemon.tick(&.{}, 3000);
    try testing.expectEqual(2, simulation.questions.count);
}

test "a member never seen stopped never triggers a rewrite" {
    // A process stuck in uninterruptible sleep stays running from /proc's view: the initial
    // question stays as is, with no rewrite.
    var simulation = Simulation.empty;
    simulation.stops_delayed = true;
    var daemon: Daemon = undefined;
    try scenario_pause(&simulation, &daemon);
    tick_with(&daemon, reply_from_owner(1, 7), 1000);
    daemon.tick(&.{}, 1500);
    daemon.tick(&.{}, 2000);
    try testing.expectEqual(1, simulation.questions.count);
}

test "resuming a process again sets a new mark from its new size" {
    // Resumed at 2 GiB -> paused again at 4 GiB -> resumed again sets mark to 8 GiB: 7.9 GiB is
    // spared, 8.0 GiB pauses a third time with size_bytes_resumed = 4 GiB.
    var simulation = Simulation.empty;
    var config = config_test;
    config.pauses_per_episode_max = pauses_max;
    simulation.process_add(50, 2 * gib);
    simulation.process_add(100, 1 * gib);
    var daemon: Daemon = undefined;
    daemon.init(&simulation, &config);

    simulation.available_set(available_near_bytes);
    daemon.tick(&.{}, 0);
    simulation.grow(100, 1 * gib);
    simulation.available_set(available_low_bytes);
    daemon.tick(&.{}, 500);
    tick_with(&daemon, reply_from_owner(1, 7), 1000);
    tick_with(&daemon, .{ .action = .{ .notification_id = 7, .answer = .@"resume" } }, 1500);

    simulation.grow(100, 2 * gib); // 4 GiB: pauses second time.
    simulation.available_set(available_low_bytes - 500 * mib);
    daemon.tick(&.{}, 2000);
    try testing.expectEqual(2, simulation.signaled_count(100, .stop));
    tick_with(&daemon, reply_from_owner(2, 8), 2500);
    tick_with(&daemon, .{ .action = .{ .notification_id = 8, .answer = .@"resume" } }, 3000);
    try testing.expectEqual(4 * gib, daemon.spared.get(0).size_bytes);

    simulation.grow(100, 4 * gib - 100 * mib); // 7.9 GiB, below 8 GiB mark.
    simulation.available_set(available_low_bytes - 1 * gib);
    daemon.tick(&.{}, 3500);
    try testing.expectEqual(2, simulation.signaled_count(100, .stop));

    simulation.grow(100, 100 * mib); // 8.0 GiB: pauses third time.
    simulation.available_set(available_low_bytes - 1500 * mib);
    daemon.tick(&.{}, 4000);
    try testing.expectEqual(3, simulation.signaled_count(100, .stop));
    const third_resumed = simulation.questions.get(2).subjects.get(0).size_bytes_resumed.?;
    try testing.expectEqual(4 * gib, third_resumed);
}

test "a process resumed elsewhere is spared at its pause size until it doubles" {
    var simulation = Simulation.empty;
    var daemon: Daemon = undefined;
    try scenario_pause(&simulation, &daemon);
    tick_with(&daemon, reply_from_owner(1, 7), 1000);

    simulation.get(100).state = .running; // External SIGCONT.
    daemon.tick(&.{}, 1500);
    try testing.expectEqual(1, daemon.spared.count);
    try testing.expectEqual(2 * gib, daemon.spared.get(0).size_bytes);

    simulation.grow(100, 2 * gib); // Doubles to 4 GiB while memory is low and falling.
    simulation.available_set(available_low_bytes - 1 * gib);
    daemon.tick(&.{}, 2000);
    try testing.expectEqual(2, simulation.signaled_count(100, .stop));
}

test "a spared process that shrinks keeps its original mark, and ignores non-low memory" {
    // Resumed at 2 GiB (mark 4 GiB), shrinks to 1 GiB, then grows to 3 GiB (still below 4 GiB
    // mark -> not paused). Growing to 5 GiB while memory is not low also does nothing.
    var simulation = Simulation.empty;
    var daemon: Daemon = undefined;
    try scenario_pause(&simulation, &daemon);
    tick_with(&daemon, reply_from_owner(1, 7), 1000);
    tick_with(&daemon, .{ .action = .{ .notification_id = 7, .answer = .@"resume" } }, 1500);

    simulation.get(100).process.size_bytes = 1 * gib;
    daemon.tick(&.{}, 2000);
    simulation.grow(100, 2 * gib); // 3 GiB, still under 4 GiB mark.
    simulation.available_set(available_low_bytes - 1 * gib);
    daemon.tick(&.{}, 2500);
    try testing.expectEqual(1, simulation.signaled_count(100, .stop));

    simulation.available_set(20 * gib); // Memory recovers (not low).
    simulation.grow(100, 2 * gib); // 5 GiB, past mark, but memory is plentiful.
    daemon.tick(&.{}, 3000);
    try testing.expectEqual(1, simulation.signaled_count(100, .stop));
    try testing.expectEqual(0, daemon.pauses_count());
}

test "a reused PID does not inherit the old process's spared mark" {
    var simulation = Simulation.empty;
    var daemon: Daemon = undefined;
    try scenario_pause(&simulation, &daemon);
    tick_with(&daemon, reply_from_owner(1, 7), 1000);
    tick_with(&daemon, .{ .action = .{ .notification_id = 7, .answer = .@"resume" } }, 1500);

    // Replace PID 100 with a new start_ticks at 500 MiB, then grow it by 200 MiB (well under the
    // old 4 GiB mark): it must be paused as a brand new process.
    simulation.get(100).process.identity.start_ticks += 99;
    simulation.get(100).process.size_bytes = 500 * mib;
    daemon.tick(&.{}, 2000);
    simulation.grow(100, 200 * mib);
    simulation.available_set(available_low_bytes - 1 * gib);
    daemon.tick(&.{}, 2500);
    try testing.expectEqual(2, simulation.signaled_count(100, .stop));
    try testing.expectEqual(null, simulation.questions.get(1).subjects.get(0).size_bytes_resumed);
}

test "a full spared table evicts the oldest entry and a restored mark stays enforced" {
    // Restoring 4 spared processes fills spared_max (4): PID 10 is spared at 2 GiB (mark 4 GiB),
    // so growing to 3 GiB does not pause it. Sparing a 5th process evicts PID 10, making it
    // eligible again below 4 GiB.
    var simulation = Simulation.empty;
    for ([_]i32{ 10, 11, 12, 13, 14 }) |pid| simulation.process_add(pid, 2 * gib);
    simulation.get(14).state = .stopped;
    var daemon: Daemon = undefined;
    daemon.init(&simulation, &config_test);
    daemon.restore(&.{
        .{ .spared = .{ .process = simulation.get(10).process } },
        .{ .spared = .{ .process = simulation.get(11).process } },
        .{ .spared = .{ .process = simulation.get(12).process } },
        .{ .spared = .{ .process = simulation.get(13).process } },
        .{ .paused = .{ .process = simulation.get(14).process, .notification_id = 0 } },
    }, 0);
    try testing.expectEqual(4, daemon.spared.count);

    simulation.available_set(available_near_bytes);
    daemon.tick(&.{}, 0);
    // PID 10 grows to 3 GiB while memory is low and falling: restored 4 GiB mark spares it.
    simulation.grow(10, 1 * gib);
    simulation.available_set(available_low_bytes);
    daemon.tick(&.{}, 500);
    try testing.expectEqual(0, simulation.signaled_count(10, .stop));

    // Resuming PID 14 spares it and evicts PID 10 (the oldest spared record).
    tick_with(&daemon, reply_from_owner(1, 7), 1000);
    tick_with(&daemon, .{ .action = .{ .notification_id = 7, .answer = .@"resume" } }, 1500);
    try testing.expectEqual(4, daemon.spared.count);

    simulation.grow(10, 500 * mib); // 3.5 GiB, still under old 4 GiB mark, now eligible.
    simulation.available_set(available_low_bytes - 500 * mib);
    daemon.tick(&.{}, 2000);
    try testing.expectEqual(1, simulation.signaled_count(10, .stop));
    try testing.expectEqual(null, simulation.questions.get(1).subjects.get(0).size_bytes_resumed);
}

test "a process that does not quit is killed at the deadline" {
    // Process 100 ignores SIGTERM: it stays quitting at deadline - 1 ms, is sent SIGKILL at the
    // deadline (keeping the note deferred until the next tick observes exit and freed RAM), and
    // triggers one outcome note with killed_late = 1 and post-kill available percent.
    var simulation = Simulation.empty;
    var daemon: Daemon = undefined;
    try scenario_pause(&simulation, &daemon);
    simulation.get(100).term_ignored = true;

    tick_with(&daemon, reply_from_owner(1, 7), 1000);
    tick_with(&daemon, .{ .action = .{ .notification_id = 7, .answer = .quit } }, 1500);
    try testing.expectEqual(1, daemon.quitting.count);

    daemon.tick(&.{}, 6499); // 1 ms before the 5 s deadline.
    try testing.expectEqual(0, simulation.signaled_count(100, .kill));
    try testing.expectEqual(1, daemon.quitting.count);
    try testing.expectEqual(0, simulation.notes.count);

    daemon.tick(&.{}, 6500); // Reaches the deadline; SIGKILL sent while memory is still pre-kill.
    try testing.expectEqual(1, simulation.signaled_count(100, .kill));
    try testing.expectEqual(.gone, simulation.get(100).state);
    try testing.expectEqual(1, daemon.quitting.count);
    try testing.expectEqual(0, simulation.notes.count);
    var written: [Daemon.records_max]state_file.Record = undefined;
    try testing.expectEqual(1, daemon.records_write(&written));

    // Next tick reads freed RAM and sees the process gone: removes entry and sends the note.
    simulation.available_set(16 * gib);
    daemon.tick(&.{}, 7000);
    try testing.expectEqual(1, simulation.signaled_count(100, .kill));
    try testing.expectEqual(0, daemon.quitting.count);
    try testing.expectEqual(1, simulation.notes.count);
    try testing.expectEqual(1, simulation.notes.get(0).outcomes.killed_late);
    try testing.expectEqual(12, simulation.notes.get(0).available_percent.?.before);
    try testing.expectEqual(50, simulation.notes.get(0).available_percent.?.after);
}

test "a process that grows while quitting is killed at once" {
    // Growing by growth_bytes_min - 1 waits; one more byte reaches the threshold and sends SIGKILL
    // before the deadline, without re-pausing the quitting process, and sends the note once gone.
    var simulation = Simulation.empty;
    var daemon: Daemon = undefined;
    try scenario_pause(&simulation, &daemon);
    simulation.get(100).term_ignored = true;

    tick_with(&daemon, reply_from_owner(1, 7), 1000);
    tick_with(&daemon, .{ .action = .{ .notification_id = 7, .answer = .quit } }, 1500);

    simulation.grow(100, config_test.growth_bytes_min - 1);
    daemon.tick(&.{}, 2000);
    try testing.expectEqual(0, simulation.signaled_count(100, .kill));
    try testing.expectEqual(1, simulation.signaled_count(100, .stop)); // Never re-paused.
    try testing.expectEqual(1, daemon.quitting.count);

    simulation.grow(100, 1);
    simulation.available_set(available_low_bytes - 100 * mib);
    daemon.tick(&.{}, 2500);
    try testing.expectEqual(1, simulation.signaled_count(100, .kill));
    try testing.expectEqual(1, simulation.signaled_count(100, .stop));
    try testing.expectEqual(.gone, simulation.get(100).state);
    try testing.expectEqual(1, daemon.quitting.count);
    try testing.expectEqual(0, simulation.notes.count);

    simulation.available_set(16 * gib);
    daemon.tick(&.{}, 3000);
    try testing.expectEqual(1, simulation.signaled_count(100, .kill));
    try testing.expectEqual(0, daemon.quitting.count);
    try testing.expectEqual(1, simulation.notes.count);
    try testing.expectEqual(1, simulation.notes.get(0).outcomes.killed_growing);
    try testing.expectEqual(12, simulation.notes.get(0).available_percent.?.before);
    try testing.expectEqual(50, simulation.notes.get(0).available_percent.?.after);
}

test "a process still exiting after SIGKILL is not killed twice, and its note waits" {
    // A process stuck in D-state stays alive for an extra tick after SIGKILL: poomd neither
    // re-sends SIGKILL nor sends the outcome note until it observes the process gone.
    var simulation = Simulation.empty;
    var daemon: Daemon = undefined;
    try scenario_pause(&simulation, &daemon);
    simulation.get(100).term_ignored = true;
    simulation.get(100).kill_delayed = true;

    tick_with(&daemon, reply_from_owner(1, 7), 1000);
    tick_with(&daemon, .{ .action = .{ .notification_id = 7, .answer = .quit } }, 1500);
    daemon.tick(&.{}, 6500); // Reaches deadline: sends SIGKILL once.
    try testing.expectEqual(1, simulation.signaled_count(100, .kill));
    try testing.expectEqual(1, daemon.quitting.count);
    try testing.expectEqual(0, simulation.notes.count);

    // Extra tick while still exiting: no second SIGKILL, not re-paused, no note yet.
    daemon.tick(&.{}, 7000);
    try testing.expectEqual(1, simulation.signaled_count(100, .kill));
    try testing.expectEqual(1, simulation.signaled_count(100, .stop));
    try testing.expectEqual(1, daemon.quitting.count);
    try testing.expectEqual(0, simulation.notes.count);

    // Process exits and memory frees: entry removed and outcome note sent with freed RAM.
    simulation.get(100).state = .gone;
    simulation.available_set(16 * gib);
    daemon.tick(&.{}, 7500);
    try testing.expectEqual(1, simulation.signaled_count(100, .kill));
    try testing.expectEqual(0, daemon.quitting.count);
    try testing.expectEqual(1, simulation.notes.count);
    try testing.expectEqual(1, simulation.notes.get(0).outcomes.killed_late);
    try testing.expectEqual(12, simulation.notes.get(0).available_percent.?.before);
    try testing.expectEqual(50, simulation.notes.get(0).available_percent.?.after);
}

test "quit signal failures handle gone, retry, and failed SIGCONT" {
    // SIGTERM failing on a live process keeps it paused; failing on a gone process removes it
    // without a note; SIGTERM succeeding with SIGCONT failing still tracks to the deadline.
    var simulation = Simulation.empty;
    var daemon: Daemon = undefined;
    try scenario_pause(&simulation, &daemon);
    simulation.get(100).term_ignored = true;
    tick_with(&daemon, reply_from_owner(1, 7), 1000);

    // SIGTERM fails while process is still stopped: stays paused, asked again later.
    simulation.signal_fail_kind = .terminate;
    tick_with(&daemon, .{ .action = .{ .notification_id = 7, .answer = .quit } }, 1500);
    try testing.expectEqual(1, daemon.pauses_count());
    try testing.expectEqual(0, daemon.quitting.count);
    try testing.expectEqual(0, simulation.notes.count);

    // Next attempt: SIGTERM succeeds, SIGCONT fails: still tracked and killed at deadline.
    simulation.signal_fail_kind = .@"resume";
    daemon.tick(&.{}, 1500 + config_test.notification_repeat_ms);
    tick_with(&daemon, reply_from_owner(2, 8), 40_000);
    tick_with(&daemon, .{ .action = .{ .notification_id = 8, .answer = .quit } }, 40_500);
    try testing.expectEqual(0, daemon.pauses_count());
    try testing.expectEqual(1, daemon.quitting.count);
    try testing.expectEqual(1, simulation.signaled_count(100, .terminate));
    try testing.expectEqual(0, simulation.signaled_count(100, .@"resume"));

    simulation.signal_fail_kind = null;
    daemon.tick(&.{}, 45_500);
    try testing.expectEqual(1, simulation.signaled_count(100, .kill));
    try testing.expectEqual(1, daemon.quitting.count);
    try testing.expectEqual(0, simulation.notes.count);
    daemon.tick(&.{}, 46_000);
    try testing.expectEqual(0, daemon.quitting.count);
    try testing.expectEqual(1, simulation.notes.count);
    try testing.expectEqual(1, simulation.notes.get(0).outcomes.killed_late);

    // SIGTERM failing because the process exited before the answer arrived sends no note.
    var sim_gone = Simulation.empty;
    var daemon_gone: Daemon = undefined;
    try scenario_pause(&sim_gone, &daemon_gone);
    tick_with(&daemon_gone, reply_from_owner(1, 7), 1000);
    sim_gone.get(100).state = .gone;
    tick_with(&daemon_gone, .{ .action = .{ .notification_id = 7, .answer = .quit } }, 1500);
    try testing.expectEqual(0, daemon_gone.pauses_count());
    try testing.expectEqual(0, daemon_gone.quitting.count);
    try testing.expectEqual(0, sim_gone.notes.count);
}

test "a full quitting table sends SIGKILL at once" {
    // Four processes fill the quitting table (pauses_max = 4); answering Quit for a fifth paused
    // process sends SIGKILL immediately instead of waiting for a slot.
    var simulation = Simulation.empty;
    for ([_]i32{ 10, 11, 12, 13, 14 }) |pid| {
        simulation.process_add_named(pid, 1 * gib, "worker");
        simulation.get(pid).term_ignored = true;
    }
    simulation.get(14).state = .stopped;
    var daemon: Daemon = undefined;
    daemon.init(&simulation, &config_test);
    daemon.restore(&.{
        .{ .quitting = .{ .process = simulation.get(10).process, .deadline_ms = 10_000 } },
        .{ .quitting = .{ .process = simulation.get(11).process, .deadline_ms = 10_000 } },
        .{ .quitting = .{ .process = simulation.get(12).process, .deadline_ms = 10_000 } },
        .{ .quitting = .{ .process = simulation.get(13).process, .deadline_ms = 10_000 } },
        .{ .paused = .{ .process = simulation.get(14).process, .notification_id = 0 } },
    }, 1000);
    try testing.expectEqual(pauses_max, daemon.quitting.count);
    try testing.expectEqual(1, daemon.pauses_count());

    simulation.available_set(20 * gib);
    daemon.tick(&.{}, 1000);
    tick_with(&daemon, reply_from_owner(1, 7), 1500);
    tick_with(&daemon, .{ .action = .{ .notification_id = 7, .answer = .quit } }, 2000);
    try testing.expectEqual(1, simulation.signaled_count(14, .kill));
    try testing.expectEqual(0, simulation.signaled_count(14, .terminate));
    try testing.expectEqual(0, daemon.pauses_count());
    try testing.expectEqual(pauses_max, daemon.quitting.count);
}

test "restore handles quitting deadlines across all three ranges without notes" {
    // Deadlines ahead are tracked (ending without a note); deadlines up to 60 s past kill at once;
    // deadlines more than 60 s past are dropped untouched and unspared.
    var simulation = Simulation.empty;
    for ([_]i32{ 10, 11, 12, 13, 14 }) |pid| {
        simulation.process_add_named(pid, 1 * gib, "node");
        simulation.get(pid).term_ignored = true;
    }
    simulation.get(14).admitted = false;
    var daemon: Daemon = undefined;
    daemon.init(&simulation, &config_test);

    const now_ms: u64 = 100_000;
    daemon.restore(&.{
        .{ .quitting = .{ .process = simulation.get(10).process, .deadline_ms = now_ms + 2000 } },
        .{ .quitting = .{ .process = simulation.get(11).process, .deadline_ms = now_ms - 60_000 } },
        .{ .quitting = .{ .process = simulation.get(12).process, .deadline_ms = now_ms - 60_001 } },
        .{ .quitting = .{ .process = simulation.get(13).process, .deadline_ms = now_ms } },
        .{ .quitting = .{ .process = simulation.get(14).process, .deadline_ms = now_ms } },
        .{ .spared = .{ .process = simulation.get(10).process } }, // Quitting wins over spared.
    }, now_ms);

    try testing.expectEqual(1, daemon.quitting.count); // Only PID 10 (ahead).
    try testing.expectEqual(0, daemon.spared.count);
    try testing.expectEqual(1, simulation.signaled_count(11, .kill)); // Exactly 60 s past.
    try testing.expectEqual(0, simulation.signaled_count(12, .kill)); // 60 001 ms past: untouched.
    try testing.expectEqual(.running, simulation.get(12).state);
    try testing.expectEqual(1, simulation.signaled_count(13, .kill)); // Deadline reached now.
    try testing.expectEqual(0, simulation.signaled_count(14, .kill)); // Unadmitted: untouched.

    // PID 10 hits its restored deadline and is killed without sending a note.
    simulation.available_set(20 * gib);
    daemon.tick(&.{}, now_ms + 2000);
    try testing.expectEqual(1, simulation.signaled_count(10, .kill));
    try testing.expectEqual(1, daemon.quitting.count);
    daemon.tick(&.{}, now_ms + 2500);
    try testing.expectEqual(0, daemon.quitting.count);
    try testing.expectEqual(0, simulation.notes.count);
}

test "restore: paused now running and quitting for the same identity leaves spared empty" {
    // Pass 1 spares a paused-now-running process, so Pass 2 must remove it across all three
    // quitting deadline ranges: tracked, killed within 60 s, and stale-dropped past 60 s.
    var simulation = Simulation.empty;
    for ([_]i32{ 10, 11, 12 }) |pid| simulation.process_add_named(pid, 1 * gib, "node");
    var daemon: Daemon = undefined;
    daemon.init(&simulation, &config_test);

    const now_ms: u64 = 100_000;
    daemon.restore(&.{
        .{ .paused = .{ .process = simulation.get(10).process, .notification_id = 0 } },
        .{ .paused = .{ .process = simulation.get(11).process, .notification_id = 0 } },
        .{ .paused = .{ .process = simulation.get(12).process, .notification_id = 0 } },
        .{ .quitting = .{ .process = simulation.get(10).process, .deadline_ms = now_ms + 2000 } },
        .{ .quitting = .{ .process = simulation.get(11).process, .deadline_ms = now_ms } },
        .{ .quitting = .{ .process = simulation.get(12).process, .deadline_ms = now_ms - 60_001 } },
    }, now_ms);

    try testing.expectEqual(0, daemon.spared.count);
    try testing.expectEqual(1, daemon.quitting.count);
    try testing.expectEqual(10, daemon.quitting.get(0).process.identity.pid);
    try testing.expectEqual(1, simulation.signaled_count(11, .kill));
    try testing.expectEqual(0, simulation.signaled_count(12, .kill));
    try testing.expectEqual(.running, simulation.get(12).state);
}

test "restore handles failed SIGKILL on full quitting table and expired restore window" {
    // When SIGKILL fails on restore (either because quitting is full or within the 60 s window),
    // poomd keeps the quitting table bounded, clears any stale spared mark, and does not crash.
    var simulation = Simulation.empty;
    for ([_]i32{ 10, 11, 12, 13, 14, 15 }) |pid| simulation.process_add_named(pid, 1 * gib, "node");
    simulation.signal_fail_kind = .kill;
    var daemon: Daemon = undefined;
    daemon.init(&simulation, &config_test);

    const now_ms: u64 = 100_000;
    daemon.restore(&.{
        .{ .paused = .{ .process = simulation.get(14).process, .notification_id = 0 } },
        .{ .paused = .{ .process = simulation.get(15).process, .notification_id = 0 } },
        .{ .quitting = .{ .process = simulation.get(10).process, .deadline_ms = now_ms + 2000 } },
        .{ .quitting = .{ .process = simulation.get(11).process, .deadline_ms = now_ms + 2000 } },
        .{ .quitting = .{ .process = simulation.get(12).process, .deadline_ms = now_ms + 2000 } },
        .{ .quitting = .{ .process = simulation.get(13).process, .deadline_ms = now_ms + 2000 } },
        .{ .quitting = .{ .process = simulation.get(14).process, .deadline_ms = now_ms + 2000 } },
        .{ .quitting = .{ .process = simulation.get(15).process, .deadline_ms = now_ms - 1000 } },
    }, now_ms);

    try testing.expectEqual(pauses_max, daemon.quitting.count);
    try testing.expectEqual(0, daemon.spared.count);
    try testing.expectEqual(0, simulation.signaled_count(14, .kill));
    try testing.expectEqual(0, simulation.signaled_count(15, .kill));
    try testing.expectEqual(.running, simulation.get(14).state);
    try testing.expectEqual(.running, simulation.get(15).state);
}

test "after a group quits, one note states the outcome and the readings" {
    // Three node processes paused together: 100 quits cleanly, 101 grows while quitting and is
    // killed immediately, 102 hits the 5 s deadline. One note reports all three outcomes with
    // before/after RAM percents; unreadable meminfo omits percents.
    var simulation = Simulation.empty;
    for ([_]i32{ 100, 101, 102 }) |pid| {
        simulation.process_add_named(pid, 1 * gib, "node");
        simulation.get(pid).term_ignored = true;
    }
    var config = config_test;
    config.pauses_per_episode_max = 4;
    var daemon: Daemon = undefined;
    daemon.init(&simulation, &config);

    simulation.available_set(available_near_bytes);
    daemon.tick(&.{}, 0);
    for ([_]i32{ 100, 101, 102 }) |pid| simulation.grow(pid, 1 * gib);
    simulation.available_set(available_low_bytes); // 4 GiB / 32 GiB = 12%.
    daemon.tick(&.{}, 500);
    tick_with(&daemon, reply_from_owner(1, 7), 1000);
    tick_with(&daemon, .{ .action = .{ .notification_id = 7, .answer = .quit } }, 1500);
    try testing.expectEqual(3, daemon.quitting.count);
    try testing.expectEqual(0, simulation.notes.count);

    // 100 exits cleanly; 101 grows by 32 MiB and gets SIGKILL; 102 still waits.
    simulation.get(100).state = .gone;
    simulation.grow(101, config.growth_bytes_min);
    daemon.tick(&.{}, 2000);
    try testing.expectEqual(2, daemon.quitting.count);
    try testing.expectEqual(0, simulation.notes.count);

    // 101 has now exited; 102 still waits before its deadline.
    daemon.tick(&.{}, 2500);
    try testing.expectEqual(1, daemon.quitting.count);
    try testing.expectEqual(0, simulation.notes.count);

    // 102 hits the 5 s deadline while RAM is still low; note waits until exit frees RAM.
    daemon.tick(&.{}, 6500);
    try testing.expectEqual(1, simulation.signaled_count(102, .kill));
    try testing.expectEqual(1, daemon.quitting.count);
    try testing.expectEqual(0, simulation.notes.count);

    // Next tick reads post-kill RAM (16 GiB, 50%) and sees 102 gone: sends the single note.
    simulation.available_set(16 * gib);
    daemon.tick(&.{}, 7000);
    try testing.expectEqual(0, daemon.quitting.count);
    try testing.expectEqual(0, daemon.endings.count);
    try testing.expectEqual(1, simulation.notes.count);
    const note = simulation.notes.get(0);
    try testing.expectEqual(.ended, note.kind);
    try testing.expectEqualStrings("node", note.name_slice());
    try testing.expectEqual(1, note.outcomes.quit);
    try testing.expectEqual(1, note.outcomes.killed_growing);
    try testing.expectEqual(1, note.outcomes.killed_late);
    try testing.expectEqual(12, note.available_percent.?.before);
    try testing.expectEqual(50, note.available_percent.?.after);

    // When /proc/meminfo cannot be read when the last member ends, percents are omitted.
    var sim_no_mem = Simulation.empty;
    var daemon_no_mem: Daemon = undefined;
    try scenario_pause(&sim_no_mem, &daemon_no_mem);
    tick_with(&daemon_no_mem, reply_from_owner(1, 7), 1000);
    sim_no_mem.memory_unreadable = true;
    tick_with(&daemon_no_mem, .{ .action = .{ .notification_id = 7, .answer = .quit } }, 1500);
    try testing.expectEqual(1, sim_no_mem.notes.count);
    try testing.expectEqual(null, sim_no_mem.notes.get(0).available_percent);
}

test "after resume, a note states the mark" {
    // Resuming a group of two node processes at 2 GiB (mark 4 GiB) and 4 GiB (mark 8 GiB) sends
    // one note naming the smallest mark (4 GiB).
    var simulation = Simulation.empty;
    simulation.process_add_named(100, 3 * gib, "node");
    simulation.process_add_named(101, 1 * gib, "node");
    var daemon: Daemon = undefined;
    daemon.init(&simulation, &config_test);

    simulation.available_set(available_near_bytes);
    daemon.tick(&.{}, 0);
    simulation.grow(100, 1 * gib); // 4 GiB -> mark 8 GiB.
    simulation.grow(101, 1 * gib); // 2 GiB -> mark 4 GiB.
    simulation.available_set(available_low_bytes);
    daemon.tick(&.{}, 500);
    tick_with(&daemon, reply_from_owner(1, 7), 1000);
    tick_with(&daemon, .{ .action = .{ .notification_id = 7, .answer = .@"resume" } }, 1500);

    try testing.expectEqual(1, simulation.notes.count);
    const note = simulation.notes.get(0);
    try testing.expectEqual(.resumed, note.kind);
    try testing.expectEqualStrings("node", note.name_slice());
    try testing.expectEqual(2, note.resumed_count);
    try testing.expectEqual(4 * gib, note.mark_bytes_min);
}

test "monitor, external actions, gone members, and full endings handle notes" {
    // Open System Monitor sends no note; external resume and kill send no note; a member already
    // gone before Quit is not counted in the note; a full endings table skips the extra note.
    var simulation = Simulation.empty;
    simulation.process_add_named(100, 1 * gib, "node");
    simulation.process_add_named(101, 1 * gib, "node");
    var daemon: Daemon = undefined;
    daemon.init(&simulation, &config_test);

    simulation.available_set(available_near_bytes);
    daemon.tick(&.{}, 0);
    simulation.grow(100, 1 * gib);
    simulation.grow(101, 1 * gib);
    simulation.available_set(available_low_bytes);
    daemon.tick(&.{}, 500);
    tick_with(&daemon, reply_from_owner(1, 7), 1000);

    // Open System Monitor sends no note.
    tick_with(&daemon, .{ .action = .{ .notification_id = 7, .answer = .monitor } }, 1500);
    try testing.expectEqual(0, simulation.notes.count);

    // Re-asked; member 101 exits before Quit arrives, so the note counts only member 100.
    daemon.tick(&.{}, 1500 + config_test.notification_repeat_ms);
    tick_with(&daemon, reply_from_owner(2, 8), 40_000);
    simulation.get(101).state = .gone;
    tick_with(&daemon, .{ .action = .{ .notification_id = 8, .answer = .quit } }, 40_500);
    try testing.expectEqual(1, simulation.notes.count);
    try testing.expectEqual(1, simulation.notes.get(0).outcomes.quit);

    // External resume and external kill send no notes.
    var sim_ext = Simulation.empty;
    sim_ext.process_add_named(200, 1 * gib, "a");
    sim_ext.process_add_named(201, 1 * gib, "b");
    var daemon_ext: Daemon = undefined;
    daemon_ext.init(&sim_ext, &config_test);
    sim_ext.available_set(available_near_bytes);
    daemon_ext.tick(&.{}, 0);
    sim_ext.grow(200, 1 * gib);
    sim_ext.grow(201, 1 * gib);
    sim_ext.available_set(available_low_bytes);
    daemon_ext.tick(&.{}, 500);
    sim_ext.get(200).state = .running; // External SIGCONT.
    sim_ext.get(201).state = .gone; // External SIGKILL.
    daemon_ext.tick(&.{}, 1000);
    try testing.expectEqual(0, daemon_ext.pauses_count());
    try testing.expectEqual(0, sim_ext.notes.count);

    // Full endings table skips the note for an extra group without losing quit tracking.
    var sim_full = Simulation.empty;
    for ([_]i32{ 10, 11, 12, 13, 14 }) |pid| {
        const names = [_][]const u8{ "a", "b", "c", "d", "e" };
        sim_full.process_add_named(pid, 1 * gib, names[@intCast(pid - 10)]);
        sim_full.get(pid).state = .stopped;
        sim_full.get(pid).term_ignored = true;
    }
    var daemon_full: Daemon = undefined;
    daemon_full.init(&sim_full, &config_test);
    daemon_full.restore(&.{
        .{ .paused = .{ .process = sim_full.get(10).process, .notification_id = 0 } },
        .{ .paused = .{ .process = sim_full.get(11).process, .notification_id = 0 } },
        .{ .paused = .{ .process = sim_full.get(12).process, .notification_id = 0 } },
        .{ .paused = .{ .process = sim_full.get(13).process, .notification_id = 0 } },
    }, 0);
    sim_full.available_set(20 * gib);
    daemon_full.tick(&.{}, 0);
    for ([_]u32{ 1, 2, 3, 4 }) |id| {
        const reply_ms: u64 = @as(u64, id) * 40;
        tick_with(
            &daemon_full,
            reply_from_owner(id, id),
            reply_ms,
        );
        tick_with(
            &daemon_full,
            .{ .action = .{ .notification_id = id, .answer = .quit } },
            reply_ms + 20,
        );
    }
    try testing.expectEqual(pauses_max, daemon_full.endings.count);
    // Keep all 4 endings occupied while freeing one quitting slot, then quit PID 14: endings is
    // full (note skipped), yet PID 14 is tracked and killed at its deadline.
    daemon_full.quitting.get(0).ending_key = 0; // Simulate a multi-member ending still open.
    _ = daemon_full.quitting.swap_remove(0);
    sim_full.get(14).state = .running;
    sim_full.available_set(available_near_bytes);
    daemon_full.tick(&.{}, 300);
    sim_full.grow(14, 1 * gib);
    sim_full.available_set(available_low_bytes);
    daemon_full.tick(&.{}, 800);
    const req = sim_full.request_last;
    tick_with(&daemon_full, reply_from_owner(req, 99), 900);
    tick_with(&daemon_full, .{ .action = .{ .notification_id = 99, .answer = .quit } }, 1000);
    try testing.expectEqual(pauses_max, daemon_full.endings.count);
    try testing.expectEqual(pauses_max, daemon_full.quitting.count);
    daemon_full.tick(&.{}, 6000);
    try testing.expectEqual(1, sim_full.signaled_count(14, .kill));
    try testing.expectEqual(0, sim_full.notes.count);
    daemon_full.tick(&.{}, 6500);
    try testing.expectEqual(0, daemon_full.quitting.count);
    try testing.expectEqual(3, sim_full.notes.count); // Only the 3 completed endings with keys.
}

test "watch-only reports the runaway and signals nothing" {
    // Under watch-only mode, a growing runaway produces one watched note with raw RAM reading and
    // zero process_signal calls.
    var simulation = Simulation.empty;
    simulation.process_add_named(50, 2 * gib, "steady");
    simulation.process_add_named(100, 1 * gib, "node");
    var config = config_test;
    config.watch_only = true;
    var daemon: Daemon = undefined;
    daemon.init(&simulation, &config);

    simulation.available_set(available_near_bytes);
    daemon.tick(&.{}, 0);
    simulation.grow(100, 1 * gib);
    simulation.available_set(available_low_bytes);
    daemon.tick(&.{}, 500);

    try testing.expectEqual(0, simulation.signals.count);
    try testing.expectEqual(0, daemon.pauses_count());
    try testing.expectEqual(0, simulation.questions.count);
    try testing.expectEqual(1, simulation.notes.count);
    const note = simulation.notes.get(0);
    try testing.expectEqual(.watched, note.kind);
    try testing.expectEqualStrings("node", note.name_slice());
    try testing.expectEqualSlices(i32, &.{100}, note.watched_pids.slice());
    try testing.expectEqual(available_low_bytes, note.watched_memory.?.ram_bytes_available);
}

test "watch-only does not report a bystander while the reported runaway keeps growing" {
    // After reporting PID 100, PID 100 keeps growing by 1 GiB/tick while bystander PID 200 grows
    // slightly (40 MiB). Because PID 100's growth is given back before assessing, memory is not
    // falling enough to falsely report PID 200, and PID 100 is not reported a second time.
    var simulation = Simulation.empty;
    simulation.process_add_named(100, 1 * gib, "runaway");
    simulation.process_add_named(200, 1 * gib, "bystander");
    var config = config_test;
    config.watch_only = true;
    var daemon: Daemon = undefined;
    daemon.init(&simulation, &config);

    simulation.available_set(available_near_bytes);
    daemon.tick(&.{}, 0);
    simulation.grow(100, 1 * gib);
    simulation.available_set(available_low_bytes);
    daemon.tick(&.{}, 500);
    try testing.expectEqual(1, simulation.notes.count);

    // Runaway takes another 1 GiB; bystander takes only 40 MiB (< 64 MiB fall_bytes_min).
    simulation.grow(100, 1 * gib);
    simulation.grow(200, 40 * mib);
    simulation.available_set(available_low_bytes - 1 * gib - 40 * mib);
    daemon.tick(&.{}, 1000);
    try testing.expectEqual(1, simulation.notes.count);
    try testing.expectEqual(0, simulation.signals.count);

    // Runaway takes another 1 GiB while bystander stays flat: still no second report.
    simulation.grow(100, 1 * gib);
    simulation.available_set(available_low_bytes - 2 * gib - 40 * mib);
    daemon.tick(&.{}, 1500);
    try testing.expectEqual(1, simulation.notes.count);
    try testing.expectEqual(0, simulation.signals.count);
}

test "watch-only honours episode limit, restored pauses, gone reported, and early recovery" {
    // Episode cap stops after pauses_per_episode_max (2) reports; restored pauses still adopt and
    // accept test answers; a gone reported process stops contributing give-back; fast recovery
    // with given-back growth clears the reported list.
    var simulation = Simulation.empty;
    for ([_]i32{ 100, 101, 102 }) |pid| simulation.process_add_named(pid, 1 * gib, "worker");
    var config = config_test;
    config.watch_only = true;
    config.pauses_per_episode_max = 2;
    var daemon: Daemon = undefined;
    daemon.init(&simulation, &config);

    simulation.available_set(available_near_bytes);
    daemon.tick(&.{}, 0);
    simulation.grow(100, 1 * gib);
    simulation.available_set(available_low_bytes);
    daemon.tick(&.{}, 500);
    simulation.grow(101, 1 * gib);
    simulation.available_set(available_low_bytes - 1 * gib);
    daemon.tick(&.{}, 1000);
    simulation.grow(102, 1 * gib);
    simulation.available_set(available_low_bytes - 2 * gib);
    daemon.tick(&.{}, 1500);
    try testing.expectEqual(2, daemon.reported.count);
    try testing.expectEqual(2, simulation.notes.count); // PID 102 skipped by episode cap.
    try testing.expectEqual(0, simulation.signals.count);

    // Restored paused process is still adopted and answered (including POOMD_TEST_ANSWER) while
    // new growers remain watch-only.
    var simulation_restore = Simulation.empty;
    simulation_restore.process_add_named(10, 1 * gib, "old");
    simulation_restore.get(10).state = .stopped;
    simulation_restore.process_add_named(20, 1 * gib, "new");
    var config_restore = config_test;
    config_restore.watch_only = true;
    config_restore.answer_automatic = .quit;
    var daemon_restore: Daemon = undefined;
    daemon_restore.init(&simulation_restore, &config_restore);
    daemon_restore.restore(&.{
        .{ .paused = .{ .process = simulation_restore.get(10).process, .notification_id = 0 } },
    }, 0);
    simulation_restore.available_set(available_near_bytes);
    daemon_restore.tick(&.{}, 0);
    try testing.expectEqual(1, simulation_restore.signaled_count(10, .terminate));
    try testing.expectEqual(1, simulation_restore.signaled_count(10, .@"resume"));
    simulation_restore.grow(20, 1 * gib);
    simulation_restore.available_set(available_low_bytes);
    daemon_restore.tick(&.{}, 500);
    try testing.expectEqual(0, simulation_restore.signaled_count(20, .stop));
    try testing.expectEqual(2, simulation_restore.notes.count); // 1 ended note + 1 watched note.
    try testing.expectEqual(.watched, simulation_restore.notes.get(1).kind);

    // Fast runaway reported one interval ahead of low: with its subsequent growth given back,
    // available stays above low on the next tick, ending the episode and clearing reported.
    var simulation_fast = Simulation.empty;
    simulation_fast.process_add_named(100, 1 * gib, "fast");
    var daemon_fast: Daemon = undefined;
    daemon_fast.init(&simulation_fast, &config);
    simulation_fast.available_set(20 * gib);
    daemon_fast.tick(&.{}, 0);
    simulation_fast.available_set(14 * gib); // Projected 8 GiB -> near, starts window.
    daemon_fast.tick(&.{}, 500);
    simulation_fast.grow(100, 6 * gib);
    simulation_fast.available_set(8 * gib); // Projected 2 GiB -> low + falling, reports 100.
    daemon_fast.tick(&.{}, 1000);
    try testing.expectEqual(1, daemon_fast.reported.count);
    // Runaway grows another 6 GiB (real available drops to 2 GiB), but giving back 6 GiB keeps
    // effective available steady at 8 GiB (above 4.8 GiB low) -> episode ends, reported clears.
    simulation_fast.grow(100, 6 * gib);
    simulation_fast.available_set(2 * gib);
    daemon_fast.tick(&.{}, 1500);
    try testing.expectEqual(0, daemon_fast.reported.count);
    try testing.expectEqual(0, daemon_fast.episode_pause_count);

    // Gone reported process no longer contributes to give-back: another grower is then caught.
    var simulation_gone = Simulation.empty;
    simulation_gone.process_add_named(100, 1 * gib, "first");
    simulation_gone.process_add_named(101, 1 * gib, "second");
    var daemon_gone: Daemon = undefined;
    daemon_gone.init(&simulation_gone, &config);
    simulation_gone.available_set(available_near_bytes);
    daemon_gone.tick(&.{}, 0);
    simulation_gone.grow(100, 1 * gib);
    simulation_gone.available_set(available_low_bytes);
    daemon_gone.tick(&.{}, 500);
    try testing.expectEqual(1, daemon_gone.reported.count);
    // PID 100 exits (no give-back for its earlier growth) while PID 101 takes 1 GiB.
    simulation_gone.get(100).state = .gone;
    simulation_gone.grow(101, 1 * gib);
    simulation_gone.available_set(available_low_bytes - 1 * gib);
    daemon_gone.tick(&.{}, 1000);
    try testing.expectEqual(2, simulation_gone.notes.count);
    try testing.expectEqualSlices(i32, &.{101}, simulation_gone.notes.get(1).watched_pids.slice());
}

test "watch-only reading_last stores effective available RAM and projects from it" {
    // When given_back_bytes > 0 holds effective available RAM flat across a tick while raw RAM
    // falls steeply, reading_last keeps the effective value so a moderate fall on the next check
    // projects downward rather than seeing a rise from raw RAM.
    var simulation = Simulation.empty;
    simulation.process_add_named(100, 1 * gib, "runaway");
    simulation.process_add_named(101, 1 * gib, "second");
    var config = config_test;
    config.watch_only = true;
    var daemon: Daemon = undefined;
    daemon.init(&simulation, &config);

    simulation.available_set(available_near_bytes);
    daemon.tick(&.{}, 0);
    simulation.grow(100, 1 * gib);
    simulation.available_set(available_low_bytes);
    daemon.tick(&.{}, 500);
    try testing.expectEqual(1, simulation.notes.count);

    // Runaway takes 3 GiB and raw RAM drops steeply to 1 GiB, holding effective flat at 4 GiB.
    simulation.grow(100, 3 * gib);
    simulation.available_set(1 * gib);
    daemon.tick(&.{}, 1000);
    try testing.expectEqual(1, daemon.reported.count);
    try testing.expectEqual(4 * gib, daemon.reading_last.?.available_bytes);

    // Next check: PID 101 falls moderately (100 MiB); projection uses 4 GiB, not raw 1 GiB.
    const projected = policy.available_project(.{
        .available_bytes = 4 * gib - 100 * mib,
        .available_bytes_last = daemon.reading_last.?.available_bytes,
        .elapsed_ms = 500,
        .interval_ms = config.interval_ms,
    });
    try testing.expectEqual(4 * gib - 200 * mib, projected);

    // End-to-end check: when effective RAM (6 GiB, projected below 4.8 GiB) differs from raw
    // RAM (2 GiB), a 1 GiB drop on the next check must still project below 4.8 GiB and report 101.
    var simulation_tick = Simulation.empty;
    simulation_tick.process_add_named(100, 1 * gib, "runaway");
    simulation_tick.process_add_named(101, 1 * gib, "second");
    var daemon_tick: Daemon = undefined;
    daemon_tick.init(&simulation_tick, &config);
    simulation_tick.available_set(15 * gib);
    daemon_tick.tick(&.{}, 0);
    simulation_tick.available_set(11 * gib); // Projected 7 GiB < 9.6 GiB: near, starts window.
    daemon_tick.tick(&.{}, 500);
    simulation_tick.grow(100, 3 * gib + 512 * mib);
    simulation_tick.available_set(7 * gib + 512 * mib); // Projected 4 GiB < 4.8 GiB: reports 100.
    daemon_tick.tick(&.{}, 1000);
    try testing.expectEqual(1, simulation_tick.notes.count);

    // Runaway takes 4 GiB; raw falls to 2 GiB, effective falls to 6 GiB (projected 4.5 GiB).
    simulation_tick.grow(100, 4 * gib);
    simulation_tick.available_set(2 * gib);
    daemon_tick.tick(&.{}, 1500);
    try testing.expectEqual(1, daemon_tick.reported.count);

    // PID 101 takes 1 GiB (raw 1 GiB, effective 5 GiB): projects 4 GiB < 4.8 GiB and reports 101.
    simulation_tick.grow(101, 1 * gib);
    simulation_tick.available_set(1 * gib);
    daemon_tick.tick(&.{}, 2000);
    try testing.expectEqual(2, simulation_tick.notes.count);
    try testing.expectEqualSlices(i32, &.{101}, simulation_tick.notes.get(1).watched_pids.slice());
}

test "watch-only caps effective available RAM at total, logs raw RAM, and scans once" {
    // When another process frees RAM so available + given_back_bytes > total RAM, the total-RAM
    // cap avoids tripping memory_assess assertions and ends the episode cleanly.
    var simulation_cap = Simulation.empty;
    simulation_cap.process_add_named(100, 1 * gib, "runaway");
    var config = config_test;
    config.watch_only = true;
    var daemon_cap: Daemon = undefined;
    daemon_cap.init(&simulation_cap, &config);
    simulation_cap.available_set(available_near_bytes);
    daemon_cap.tick(&.{}, 0);
    simulation_cap.grow(100, 1 * gib);
    simulation_cap.available_set(available_low_bytes);
    daemon_cap.tick(&.{}, 500);
    try testing.expectEqual(1, daemon_cap.reported.count);

    // Raw RAM jumps to 30 GiB while reported runaway grew 4 GiB (34 GiB > 32 GiB total).
    simulation_cap.grow(100, 4 * gib);
    simulation_cap.available_set(30 * gib);
    daemon_cap.tick(&.{}, 1000);
    try testing.expectEqual(0, daemon_cap.reported.count);
    try testing.expectEqual(0, daemon_cap.episode_pause_count);
    try testing.expectEqual(null, daemon_cap.window);

    // When a second runaway triggers a note while given_back_bytes > 0, the note carries the raw
    // memory reading (strictly below effective available RAM) and the tick scans only once.
    var simulation = Simulation.empty;
    simulation.process_add_named(100, 1 * gib, "first");
    simulation.process_add_named(101, 1 * gib, "second");
    var daemon: Daemon = undefined;
    daemon.init(&simulation, &config);
    simulation.available_set(available_near_bytes);
    daemon.tick(&.{}, 0);
    simulation.grow(100, 1 * gib);
    simulation.available_set(available_low_bytes);
    daemon.tick(&.{}, 500);
    try testing.expectEqual(1, simulation.notes.count);

    simulation.grow(100, 1 * gib); // given_back_bytes = 1 GiB.
    simulation.grow(101, 1 * gib);
    simulation.available_set(2 * gib); // Effective available = 3 GiB (< 4.8 GiB, near = true).
    const scans_before = simulation.scans_count;
    daemon.tick(&.{}, 1000);
    try testing.expectEqual(scans_before + 1, simulation.scans_count);
    try testing.expectEqual(2, simulation.notes.count);
    const note = simulation.notes.get(1);
    try testing.expectEqualSlices(i32, &.{101}, note.watched_pids.slice());
    try testing.expectEqual(2 * gib, note.watched_memory.?.ram_bytes_available);
}

const ParityScenario = enum {
    single_runaway_with_bystander,
    slow_leak,
    workers_same_name,
    consecutive_same_name_workers,
    workers_different_names,
    episode_cap_and_recovery,
    mid_window_worker_arrival,
    fast_runaway_ahead_of_low,
    resumed_process_doubles,
    sub_threshold_leak_none,
};

const ParityRunner = struct {
    simulation: Simulation,
    daemon: Daemon,
    watch_only: bool,
    now_ms: u64,

    fn init(runner: *ParityRunner, watch_only: bool, pauses_per_episode_max: u32) void {
        runner.* = .{
            .simulation = Simulation.empty,
            .daemon = undefined,
            .watch_only = watch_only,
            .now_ms = 0,
        };
        var config = config_test;
        config.watch_only = watch_only;
        config.pauses_per_episode_max = pauses_per_episode_max;
        runner.daemon.init(&runner.simulation, &config);
    }

    fn add(runner: *ParityRunner, pid: i32, size_bytes: u64, name: []const u8) void {
        runner.simulation.process_add_named(pid, size_bytes, name);
    }

    /// Grows `pid` and lowers available RAM only while the process is running: in act mode a
    /// paused process stops allocating, whereas in watch-only mode it keeps running and draining.
    fn allocate(runner: *ParityRunner, pid: i32, delta_bytes: u64) void {
        if (runner.simulation.get(pid).state != .running) return;
        runner.simulation.grow(pid, delta_bytes);
        const available = runner.simulation.memory.ram_bytes_available;
        assert(available >= delta_bytes);
        runner.simulation.available_set(available - delta_bytes);
    }

    fn free_external(runner: *ParityRunner, freed_bytes: u64) void {
        const available = runner.simulation.memory.ram_bytes_available;
        runner.simulation.available_set(available + freed_bytes);
    }

    fn tick_step(runner: *ParityRunner) void {
        runner.daemon.tick(&.{}, runner.now_ms);
        runner.now_ms += 500;
    }

    fn chosen_pids(
        runner: *const ParityRunner,
        output: *BoundedArrayType(i32, pauses_max),
    ) !void {
        if (runner.watch_only) {
            try testing.expectEqual(0, runner.simulation.signals.count);
            for (runner.simulation.notes.slice()) |*note| {
                try testing.expectEqual(.watched, note.kind);
                for (note.watched_pids.slice()) |pid| output.push(pid);
            }
            return;
        }
        for (runner.daemon.groups.slice()) |*group| {
            for (group.members.slice()) |*member| {
                output.push(member.process.identity.pid);
            }
        }
    }
};

fn parity_run_episode_recovery(runner: *ParityRunner) void {
    runner.add(100, 1 * gib, "worker");
    runner.add(101, 1 * gib, "worker");
    runner.add(102, 1 * gib, "worker");
    runner.simulation.available_set(7 * gib);
    runner.tick_step();
    runner.allocate(100, 2500 * mib);
    runner.tick_step(); // Chooses 100 (episode count 1).
    runner.allocate(100, 1 * gib);
    runner.allocate(101, 1 * gib);
    runner.tick_step(); // Chooses 101 (episode count 2 == max).
    runner.allocate(100, 500 * mib);
    runner.allocate(101, 500 * mib);
    runner.allocate(102, 1 * gib);
    runner.tick_step(); // Episode cap prevents choosing 102.
    runner.free_external(8 * gib);
    runner.tick_step(); // Recovers above low and resets the episode.
    runner.allocate(102, 4 * gib);
    runner.tick_step(); // Starts a new window in the new episode.
    runner.allocate(102, 1 * gib);
    runner.tick_step(); // Chooses 102 in episode 2.
    runner.allocate(102, 1 * gib);
    runner.tick_step();
}

test "watch-only reports the exact processes act mode pauses across scenarios" {
    // Runs realistic multi-tick scenarios in both modes where paused processes stop allocating
    // and running watch-only processes keep growing and draining RAM, verifying exact PID parity.
    inline for (std.enums.values(ParityScenario)) |scenario| {
        var act_pids = BoundedArrayType(i32, pauses_max).empty;
        var watch_pids = BoundedArrayType(i32, pauses_max).empty;
        var act_leak_size: u64 = 0;
        var watch_leak_size: u64 = 0;
        const episode_max: u32 = if (scenario == .episode_cap_and_recovery) 2 else pauses_max;
        inline for (.{ false, true }) |watch_only| {
            var runner: ParityRunner = undefined;
            runner.init(watch_only, episode_max);
            switch (scenario) {
                .single_runaway_with_bystander => {
                    runner.add(50, 2 * gib, "steady");
                    runner.add(100, 1 * gib, "node");
                    runner.add(200, 1 * gib, "bystander");
                    runner.simulation.available_set(available_near_bytes);
                    runner.tick_step();
                    runner.allocate(100, 2 * gib);
                    runner.allocate(200, 100 * mib);
                    runner.tick_step();
                    runner.allocate(100, 1 * gib);
                    runner.allocate(200, 40 * mib);
                    runner.tick_step();
                    runner.allocate(100, 1 * gib);
                    runner.tick_step();
                },
                .slow_leak => {
                    runner.add(50, 2 * gib, "steady");
                    runner.add(100, 1 * gib, "leak");
                    runner.simulation.available_set(available_low_bytes + 64 * mib);
                    runner.tick_step();
                    for (0..10) |_| {
                        runner.allocate(100, 16 * mib);
                        runner.tick_step();
                    }
                    const final_size = runner.simulation.get(100).process.size_bytes;
                    if (watch_only) watch_leak_size = final_size else act_leak_size = final_size;
                },
                .workers_same_name => {
                    for ([_]i32{ 100, 101, 102, 103 }) |pid| runner.add(pid, 1 * gib, "node");
                    runner.simulation.available_set(7 * gib);
                    runner.tick_step();
                    runner.allocate(100, 1 * gib);
                    runner.allocate(101, 800 * mib);
                    runner.allocate(102, 600 * mib);
                    runner.allocate(103, 100 * mib); // Below half of 1 GiB: left alone.
                    runner.tick_step();
                    for ([_]i32{ 100, 101, 102 }) |pid| runner.allocate(pid, 400 * mib);
                    runner.allocate(103, 20 * mib);
                    runner.tick_step();
                },
                .consecutive_same_name_workers => {
                    runner.add(100, 1 * gib, "node");
                    runner.add(101, 1 * gib, "node");
                    runner.simulation.available_set(7 * gib);
                    runner.tick_step();
                    runner.allocate(100, 2500 * mib);
                    runner.tick_step();
                    runner.allocate(100, 1 * gib);
                    runner.allocate(101, 1 * gib);
                    runner.tick_step();
                    runner.allocate(100, 500 * mib);
                    runner.allocate(101, 500 * mib);
                    runner.tick_step();
                },
                .workers_different_names => {
                    runner.add(100, 1 * gib, "node");
                    runner.add(101, 1 * gib, "cc1plus");
                    runner.add(102, 1 * gib, "node");
                    runner.simulation.available_set(7 * gib);
                    runner.tick_step();
                    runner.allocate(100, 1 * gib);
                    runner.allocate(101, 900 * mib);
                    runner.allocate(102, 700 * mib);
                    runner.tick_step();
                    for ([_]i32{ 100, 101, 102 }) |pid| runner.allocate(pid, 400 * mib);
                    runner.tick_step();
                },
                .episode_cap_and_recovery => parity_run_episode_recovery(&runner),
                .mid_window_worker_arrival => {
                    runner.add(50, 2 * gib, "steady");
                    runner.add(100, 1 * gib, "node");
                    runner.simulation.available_set(7 * gib);
                    runner.tick_step();
                    runner.allocate(100, 400 * mib);
                    runner.add(200, 100 * mib, "node");
                    runner.tick_step();
                    runner.allocate(100, 1400 * mib);
                    runner.allocate(200, 1000 * mib);
                    runner.tick_step();
                    runner.allocate(100, 500 * mib);
                    runner.allocate(200, 500 * mib);
                    runner.tick_step();
                },
                .fast_runaway_ahead_of_low => {
                    runner.add(50, 2 * gib, "steady");
                    runner.add(100, 1 * gib, "fast");
                    runner.simulation.available_set(20 * gib);
                    runner.tick_step();
                    runner.allocate(100, 6 * gib);
                    runner.tick_step();
                    runner.allocate(100, 6 * gib);
                    runner.tick_step();
                    runner.allocate(100, 2 * gib);
                    runner.tick_step();
                },
                .resumed_process_doubles => {
                    runner.add(50, 2 * gib, "steady");
                    runner.add(100, 2 * gib, "node");
                    runner.daemon.restore(&.{
                        .{ .spared = .{ .process = runner.simulation.get(100).process } },
                    }, 0);
                    runner.simulation.available_set(available_near_bytes);
                    runner.tick_step();
                    runner.allocate(100, 1 * gib); // 3 GiB, below 4 GiB mark.
                    runner.tick_step();
                    runner.allocate(100, 1 * gib); // 4 GiB mark reached.
                    runner.tick_step();
                    runner.allocate(100, 1 * gib);
                    runner.tick_step();
                },
                .sub_threshold_leak_none => {
                    runner.add(100, 1 * gib, "tiny");
                    runner.simulation.available_set(available_low_bytes);
                    for (0..40) |_| {
                        runner.tick_step();
                        runner.allocate(100, 1 * mib);
                    }
                },
            }
            try runner.chosen_pids(if (watch_only) &watch_pids else &act_pids);
        }
        if (scenario == .sub_threshold_leak_none) {
            try testing.expectEqual(0, act_pids.count);
        } else {
            try testing.expect(act_pids.count > 0);
        }
        if (scenario == .slow_leak) {
            try testing.expect(watch_leak_size > act_leak_size);
        }
        try testing.expectEqualSlices(i32, act_pids.slice(), watch_pids.slice());
    }
}
