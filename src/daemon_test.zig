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
    request_last: u64,
    closes: BoundedArrayType(u32, 16),
    signals: BoundedArrayType(Signaled, 16),
    questions: BoundedArrayType(QuestionSent, 16),

    const Simulated = struct {
        process: Process,
        state: process.State,
        admitted: bool,
        stop_pending: bool,
    };

    const Signaled = struct { pid: i32, signal: process.Signal };
    const QuestionSent = struct {
        subjects: BoundedArrayType(question.Subject, pauses_max),
        memory: ?procfs.Memory,
        replaces_id: u32,
    };

    const effects = EffectsType(Simulation){
        .memory_read = memory_read,
        .processes_scan = processes_scan,
        .process_state = process_state,
        .process_admitted = process_admitted,
        .process_signal = process_signal,
        .question_send = question_send,
        .question_close = question_close,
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
        .request_last = 0,
        .closes = .empty,
        .signals = .empty,
        .questions = .empty,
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
        simulation.signals.push(.{ .pid = identity.pid, .signal = signal });
        switch (signal) {
            .stop => if (simulation.stops_delayed) {
                simulated.stop_pending = true;
            } else {
                simulated.state = .stopped;
            },
            .kill => simulated.state = .gone,
            .@"resume" => simulated.state = .running,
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

test "a grower is paused, asked about, and killed on the answer" {
    var simulation = Simulation.empty;
    var daemon: Daemon = undefined;
    try scenario_pause(&simulation, &daemon);

    // The notification's ID goes into the state file, so that a restart can close it.
    daemon.state_dirty = false;
    tick_with(&daemon, reply_from_owner(1, 7), 1000);
    try testing.expectEqual(7, daemon.groups.get(0).notification_id);
    try testing.expect(daemon.state_dirty);
    tick_with(&daemon, .{ .action = .{ .notification_id = 7, .answer = .kill } }, 1500);
    try testing.expectEqual(1, simulation.signaled_count(100, .kill));
    try testing.expectEqual(0, daemon.pauses_count());
    try testing.expect(simulation.closed(7));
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

    // Asked again after the repeat interval, and the kill goes through this time.
    simulation.signals_fail = false;
    daemon.tick(&.{}, 1500 + config_test.notification_repeat_ms);
    try testing.expectEqual(2, simulation.request_last);
    tick_with(&daemon, reply_from_owner(2, 8), 40_000);
    tick_with(&daemon, .{ .action = .{ .notification_id = 8, .answer = .kill } }, 40_500);
    try testing.expectEqual(1, simulation.signaled_count(100, .kill));
    try testing.expectEqual(0, daemon.pauses_count());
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
    tick_with(&daemon, .{ .action = .{ .notification_id = 6, .answer = .kill } }, 2500);
    try testing.expectEqual(1, simulation.signaled_count(100, .kill));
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
        .{ .paused = .{ .process = simulation.get(100).process, .notification_id = 9 } },
        .{ .paused = .{ .process = simulation.get(100).process, .notification_id = 0 } },
        .{ .paused = .{ .process = simulation.get(101).process, .notification_id = 0 } },
        .{ .paused = .{ .process = simulation.get(102).process, .notification_id = 0 } },
        .{ .paused = .{ .process = gone_process, .notification_id = 12 } },
        .{ .spared = .{ .process = simulation.get(50).process } },
        .{ .spared = .{ .process = gone_process } },
    };
    daemon.restore(&records);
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

test "restore: a process listed both paused and spared is paused, and a kill answer kills it" {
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
    daemon.restore(&records);
    try testing.expectEqual(1, daemon.pauses_count());
    try testing.expectEqual(0, daemon.spared.count);

    simulation.available_set(20 * gib);
    daemon.tick(&.{}, 0);
    tick_with(&daemon, reply_from_owner(1, 7), 500);
    tick_with(&daemon, .{ .action = .{ .notification_id = 7, .answer = .kill } }, 1000);
    try testing.expectEqual(1, simulation.signaled_count(100, .kill));
    try testing.expectEqual(0, daemon.pauses_count());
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
    daemon.restore(&records);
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
    // Both kill and resume apply to every member in the group and close its notification.
    inline for (.{ question.Answer.kill, question.Answer.@"resume" }) |answer| {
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

        const expected_signal: process.Signal = if (answer == .kill) .kill else .@"resume";
        for ([_]i32{ 100, 101, 102 }) |pid| {
            try testing.expectEqual(1, simulation.signaled_count(pid, expected_signal));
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
    // presses kill on ID 7: remaining member 100 is killed, and reply 2 closes its notification.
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

    tick_with(&daemon, .{ .action = .{ .notification_id = 7, .answer = .kill } }, 2000);
    try testing.expectEqual(1, simulation.signaled_count(100, .kill));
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

test "automatic answer applies to every member of a group" {
    var simulation = Simulation.empty;
    simulation.process_add_named(100, 1 * gib, "node");
    simulation.process_add_named(101, 1 * gib, "node");
    var config = config_test;
    config.answer_automatic = .kill;
    var daemon: Daemon = undefined;
    daemon.init(&simulation, &config);

    simulation.available_set(available_near_bytes);
    daemon.tick(&.{}, 0);
    simulation.grow(100, 1 * gib);
    simulation.grow(101, 900 * mib);
    simulation.available_set(available_low_bytes);
    daemon.tick(&.{}, 500);
    try testing.expectEqual(1, simulation.signaled_count(100, .kill));
    try testing.expectEqual(1, simulation.signaled_count(101, .kill));
    try testing.expectEqual(0, daemon.groups.count);
    try testing.expectEqual(0, simulation.questions.count);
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
    daemon.restore(&records);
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
    });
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
    });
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
    });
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
