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

const Daemon = DaemonType(Simulation, Simulation.effects, .{
    .processes_max = 8,
    .pauses_max = 4,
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
    const QuestionSent = struct { subject: question.Subject, memory: ?procfs.Memory };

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
        .stop_after_running_pid = 0,
        .request_last = 0,
        .closes = .empty,
        .signals = .empty,
        .questions = .empty,
    };

    fn process_add(simulation: *Simulation, pid: i32, size_bytes: u64) void {
        assert(pid > 0);
        var entry = Process{
            .identity = .{ .pid = pid, .start_ticks = 1000 + @as(u64, @intCast(pid)) },
            .size_bytes = size_bytes,
            .name_length = 4,
            .name = @splat(0),
        };
        @memcpy(entry.name[0..4], "test");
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
        subject: *const question.Subject,
        memory: ?procfs.Memory,
    ) ?u64 {
        assert(subject.process.identity.pid > 0);
        simulation.questions.push(.{ .subject = subject.*, .memory = memory });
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
    try testing.expectEqual(0, daemon.pauses.count);

    simulation.grow(100, 1 * gib);
    simulation.available_set(available_low_bytes);
    daemon.tick(&.{}, 500);
    try testing.expectEqual(1, daemon.pauses.count);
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
    try testing.expectEqual(7, daemon.pauses.get(0).notification_id);
    try testing.expect(daemon.state_dirty);
    tick_with(&daemon, .{ .action = .{ .notification_id = 7, .answer = .kill } }, 1500);
    try testing.expectEqual(1, simulation.signaled_count(100, .kill));
    try testing.expectEqual(0, daemon.pauses.count);
    try testing.expect(simulation.closed(7));
}

test "resume spares the process: it is not paused again however it grows" {
    var simulation = Simulation.empty;
    var daemon: Daemon = undefined;
    try scenario_pause(&simulation, &daemon);

    tick_with(&daemon, reply_from_owner(1, 7), 1000);
    tick_with(&daemon, .{ .action = .{ .notification_id = 7, .answer = .@"resume" } }, 1500);
    try testing.expectEqual(1, simulation.signaled_count(100, .@"resume"));
    try testing.expectEqual(0, daemon.pauses.count);
    try testing.expectEqual(1, daemon.spared.count);

    simulation.grow(100, 1 * gib);
    simulation.available_set(available_low_bytes - 1 * gib);
    daemon.tick(&.{}, 2000);
    try testing.expectEqual(1, simulation.signaled_count(100, .stop));
    try testing.expectEqual(0, daemon.pauses.count);
}

test "a process resumed elsewhere is spared, and its notification closed" {
    var simulation = Simulation.empty;
    var daemon: Daemon = undefined;
    try scenario_pause(&simulation, &daemon);
    tick_with(&daemon, reply_from_owner(1, 7), 1000);

    simulation.get(100).state = .running; // Someone sent SIGCONT.
    daemon.tick(&.{}, 1500);
    try testing.expectEqual(0, daemon.pauses.count);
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
    try testing.expectEqual(1, daemon.pauses.count);
    try testing.expectEqual(0, daemon.spared.count);

    simulation.stops_deliver();
    daemon.tick(&.{}, 1500);
    try testing.expect(daemon.pauses.get(0).stopped_seen);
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
    try testing.expect(daemon.pauses.get(0).stopped_seen);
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
    try testing.expectEqual(1, daemon.pauses.count);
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
    try testing.expectEqual(0, daemon.pauses.count);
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
    try testing.expectEqual(0, daemon.pauses.get(0).notification_id);

    // The server that the call started: the call stays on its way, and nothing is recorded.
    daemon.state_dirty = false;
    tick_with(&daemon, server_started, 2000);
    try testing.expect(!daemon.state_dirty);
    try testing.expectEqual(2, simulation.request_last);
    try testing.expectEqual(2, daemon.pauses.get(0).request);

    tick_with(&daemon, reply_from_owner(2, 8), 2500);
    try testing.expectEqual(8, daemon.pauses.get(0).notification_id);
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
    try testing.expectEqual(2, daemon.pauses.get(0).request);

    tick_with(&daemon, server_started, 3000);
    tick_with(&daemon, reply_from_owner(2, 8), 3500);
    try testing.expectEqual(8, daemon.pauses.get(0).notification_id);
    try testing.expectEqual(2, simulation.request_last);
}

test "a replaced server's late answer is ignored, and the new server is asked" {
    // A server replaces the one that question 1 went to, which stays on the bus and answers late
    // with notification 6. The new server gives the second question the same ID: only its button
    // answers, and the old server's 6 is neither recorded nor closed at the name, where the new
    // server's 6 is.
    var simulation = Simulation.empty;
    var daemon: Daemon = undefined;
    try scenario_pause(&simulation, &daemon);

    tick_with(&daemon, server_replaced, 1000);
    try testing.expectEqual(2, simulation.request_last);
    tick_with(&daemon, reply_from_other(1, 6), 1500);
    try testing.expectEqual(0, daemon.pauses.get(0).notification_id);
    try testing.expect(!simulation.closed(6));

    tick_with(&daemon, reply_from_owner(2, 6), 2000);
    try testing.expectEqual(6, daemon.pauses.get(0).notification_id);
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
    try testing.expectEqual(0, daemon.pauses.get(0).notification_id);

    tick_with(&daemon, reply_from_owner(2, 9), 2000);
    try testing.expectEqual(9, daemon.pauses.get(0).notification_id);
    try testing.expect(!simulation.closed(9));
    try testing.expectEqual(2, simulation.request_last);
}

test "an answer from a server without the name is neither recorded nor closed at the name" {
    // A reply that names a notification of another server than the name's owner, with no
    // change of owner read before it: the question is asked again after the repeat interval,
    // not at once, so that a wrong view of the owner cannot flood the screen.
    var simulation = Simulation.empty;
    var daemon: Daemon = undefined;
    try scenario_pause(&simulation, &daemon);

    tick_with(&daemon, reply_from_other(1, 6), 1000);
    try testing.expectEqual(0, daemon.pauses.get(0).notification_id);
    try testing.expectEqual(0, daemon.pauses.get(0).request);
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
    try testing.expectEqual(0, daemon.pauses.count);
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
    try testing.expectEqual(config_test.pauses_per_episode_max, daemon.pauses.count);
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
        .{ .spared = simulation.identity_of(50) },
        .{ .spared = gone },
    };
    daemon.restore(&records);
    try testing.expect(simulation.closed(9)); // The previous run's notification.
    // Not closed: the process exited, and the ID may be another application's by now.
    try testing.expect(!simulation.closed(12));
    try testing.expectEqual(1, daemon.pauses.count);
    const restored_identity = daemon.pauses.get(0).subject.process.identity;
    try testing.expect(restored_identity.eql(simulation.identity_of(100)));
    try testing.expectEqual(2, daemon.spared.count); // 102, which runs, and 50.

    // The adopted pause is asked about at once, without growth, and what was restored is saved.
    simulation.available_set(20 * gib);
    daemon.tick(&.{}, 0);
    try testing.expectEqual(1, simulation.request_last);
    try testing.expectEqual(1, simulation.questions.count);
    try testing.expectEqual(null, simulation.questions.get(0).subject.growth);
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
        .{ .spared = simulation.identity_of(100) },
        .{ .paused = .{ .process = simulation.get(100).process, .notification_id = 0 } },
        .{ .spared = simulation.identity_of(101) },
    };
    daemon.restore(&records);
    try testing.expectEqual(1, daemon.pauses.count);
    try testing.expectEqual(0, daemon.spared.count);

    simulation.available_set(20 * gib);
    daemon.tick(&.{}, 0);
    tick_with(&daemon, reply_from_owner(1, 7), 500);
    tick_with(&daemon, .{ .action = .{ .notification_id = 7, .answer = .kill } }, 1000);
    try testing.expectEqual(1, simulation.signaled_count(100, .kill));
    try testing.expectEqual(0, daemon.pauses.count);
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
    try testing.expectEqual(0, daemon.pauses.count);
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
    try testing.expectEqual(0, daemon.pauses.count);
    simulation.grow(100, 6 * gib);
    simulation.available_set(8 * gib);
    daemon.tick(&.{}, 1000);
    try testing.expectEqual(1, daemon.pauses.count);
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
        try testing.expectEqual(0, daemon.pauses.count);
        simulation.grow(100, 8 * mib);
        available_bytes -= 16 * mib;
        simulation.available_set(available_bytes);
        daemon.tick(&.{}, step * 500);
    }
    try testing.expectEqual(1, daemon.pauses.count);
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
    try testing.expectEqual(0, daemon.pauses.count);
}

test "growers alike are paused together, in one interval" {
    // Test workers side by side: three grow by 1, 0.8 and 0.6 GiB in the same interval, and are
    // paused at once. A fourth grew less than half as much as the biggest: it is no runaway.
    var simulation = Simulation.empty;
    for ([_]i32{ 50, 100, 101, 102, 103 }) |pid| simulation.process_add(pid, 1 * gib);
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
    try testing.expectEqual(3, daemon.pauses.count);
    for ([_]i32{ 100, 101, 102 }) |pid| {
        try testing.expectEqual(1, simulation.signaled_count(pid, .stop));
    }
    try testing.expectEqual(0, simulation.signaled_count(103, .stop));
    try testing.expectEqual(0, simulation.signaled_count(50, .stop));
    try testing.expectEqual(3, simulation.request_last);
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
    try testing.expectEqual(2, daemon.pauses.count);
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
    try testing.expectEqual(1, daemon.pauses.count);
    daemon.tick(&.{}, 1000);
    daemon.tick(&.{}, 1500);
    try testing.expectEqual(1, daemon.pauses.count);
    try testing.expectEqual(0, simulation.signaled_count(101, .stop));
}

test "a question states the growth and the span the daemon measured" {
    // Process 100 grows across two checks in a 6.5 s window; process 200 appears partway through
    // and grows at least half as much. Each question carries that process's measured growth and
    // the window's span, plus the check's available RAM.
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
    try testing.expectEqual(0, daemon.pauses.count);

    simulation.grow(100, 1400 * mib);
    simulation.grow(200, 1000 * mib);
    simulation.available_set(available_low_bytes);
    daemon.tick(&.{}, window_start_ms + 6500);
    try testing.expectEqual(2, simulation.questions.count);

    var saw_100 = false;
    var saw_200 = false;
    for (simulation.questions.slice()) |sent| {
        try testing.expectEqual(available_low_bytes, sent.memory.?.ram_bytes_available);
        if (sent.subject.process.identity.pid == 100) {
            saw_100 = true;
            try testing.expectEqual(1 * gib + 1800 * mib, sent.subject.process.size_bytes);
            try testing.expectEqual(
                question.Growth{ .bytes = 1800 * mib, .within_ms = 6500 },
                sent.subject.growth.?,
            );
        }
        if (sent.subject.process.identity.pid == 200) {
            saw_200 = true;
            try testing.expectEqual(1100 * mib, sent.subject.process.size_bytes);
            try testing.expectEqual(
                question.Growth{ .bytes = 1000 * mib, .within_ms = 6500 },
                sent.subject.growth.?,
            );
        }
    }
    try testing.expect(saw_100);
    try testing.expect(saw_200);
}

test "a repeated question carries its own check's memory reading, or none when unreadable" {
    // A repeat after the notification closes uses the repeat check's available RAM while keeping
    // the original growth; when /proc/meminfo cannot be read, the repeat carries no reading.
    var simulation = Simulation.empty;
    var daemon: Daemon = undefined;
    try scenario_pause(&simulation, &daemon);
    try testing.expectEqual(1, simulation.questions.count);
    const first_growth = simulation.questions.get(0).subject.growth.?;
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
    try testing.expectEqual(first_growth, simulation.questions.get(1).subject.growth.?);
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
    try testing.expectEqual(first_growth, simulation.questions.get(2).subject.growth.?);
    try testing.expectEqual(null, simulation.questions.get(2).memory);
}

test "a restored pause asked while /proc/meminfo is unreadable carries no growth or memory" {
    // A restored pause carries null growth; when /proc/meminfo is unreadable on the ask tick,
    // question_send fires with both growth and memory null, then reads memory once readable.
    var simulation = Simulation.empty;
    simulation.process_add(100, 1 * gib);
    simulation.get(100).state = .stopped;
    var daemon: Daemon = undefined;
    daemon.init(&simulation, &config_test);

    const records = [_]state_file.Record{
        .{ .paused = .{ .process = simulation.get(100).process, .notification_id = 0 } },
    };
    daemon.restore(&records);
    try testing.expectEqual(1, daemon.pauses.count);

    simulation.memory_unreadable = true;
    daemon.tick(&.{}, 0);
    try testing.expectEqual(1, simulation.request_last);
    try testing.expectEqual(1, simulation.questions.count);
    const first = simulation.questions.get(0);
    try testing.expect(first.subject.process.identity.eql(simulation.identity_of(100)));
    try testing.expectEqual(null, first.subject.growth);
    try testing.expectEqual(null, first.memory);

    // Once /proc/meminfo is readable on a repeat, RAM appears while growth stays null.
    tick_with(&daemon, reply_from_owner(1, 7), 500);
    tick_with(&daemon, .{ .closed = .{ .notification_id = 7 } }, 500);
    simulation.memory_unreadable = false;
    simulation.available_set(18 * gib);
    daemon.tick(&.{}, 500 + config_test.notification_repeat_ms);
    try testing.expectEqual(2, simulation.questions.count);
    try testing.expectEqual(null, simulation.questions.get(1).subject.growth);
    try testing.expectEqual(18 * gib, simulation.questions.get(1).memory.?.ram_bytes_available);
}

test "a server-change re-ask carries the current memory reading and keeps original growth" {
    // When the notification server is replaced or leaves while a question is on screen or in
    // flight, the re-ask uses that tick's memory reading (or null if unreadable) and preserves
    // the pause's original growth.
    var simulation = Simulation.empty;
    var daemon: Daemon = undefined;
    try scenario_pause(&simulation, &daemon);
    const first = simulation.questions.get(0);
    const first_growth = first.subject.growth.?;
    try testing.expectEqual(available_low_bytes, first.memory.?.ram_bytes_available);

    tick_with(&daemon, reply_from_owner(1, 7), 1000);
    simulation.available_set(12 * gib);
    tick_with(&daemon, server_replaced, 1500);
    try testing.expectEqual(2, simulation.questions.count);
    const second = simulation.questions.get(1);
    try testing.expectEqual(first_growth, second.subject.growth.?);
    try testing.expectEqual(12 * gib, second.memory.?.ram_bytes_available);

    // An unreadable /proc/meminfo on a subsequent owner_left leaves memory null, not stale.
    simulation.memory_unreadable = true;
    tick_with(&daemon, server_stopped, 2000);
    try testing.expectEqual(3, simulation.questions.count);
    const third = simulation.questions.get(2);
    try testing.expectEqual(first_growth, third.subject.growth.?);
    try testing.expectEqual(null, third.memory);
}

test "a grower paused in the same millisecond as window start records a zero span" {
    // When the check that triggers a pause shares the window's start timestamp, the recorded
    // growth carries within_ms == 0; formatting then clamps the span to 0.1 s.
    var simulation = Simulation.empty;
    simulation.process_add(50, 2 * gib);
    simulation.process_add(100, 1 * gib);
    var daemon: Daemon = undefined;
    daemon.init(&simulation, &config_test);

    const same_ms = 1000;
    simulation.available_set(available_near_bytes);
    daemon.tick(&.{}, same_ms);
    try testing.expectEqual(0, daemon.pauses.count);

    simulation.grow(100, 1 * gib);
    simulation.available_set(available_low_bytes);
    daemon.tick(&.{}, same_ms);
    try testing.expectEqual(1, daemon.pauses.count);
    try testing.expectEqual(1, simulation.questions.count);
    const sent = simulation.questions.get(0);
    try testing.expectEqual(
        question.Growth{ .bytes = 1 * gib, .within_ms = 0 },
        sent.subject.growth.?,
    );
    var buffers: question.Buffers = undefined;
    const text = question.text_write(&sent.subject, sent.memory, &buffers);
    try testing.expect(std.mem.indexOf(u8, text.body, "within 0.1 s") != null);
    try testing.expect(std.mem.indexOf(u8, text.body, "within 0.0 s") == null);
}

test "distinct pauses across separate windows keep their own growth while refreshing RAM" {
    // Pausing one runaway starts a fresh window; a second runaway paused in the later window
    // records only that window's growth and span, and repeats of each refresh only available RAM.
    var simulation = Simulation.empty;
    simulation.process_add(50, 2 * gib);
    simulation.process_add(100, 1 * gib);
    simulation.process_add(200, 1 * gib);
    var daemon: Daemon = undefined;
    daemon.init(&simulation, &config_test);

    const window_one_start_ms = 10_000;
    simulation.available_set(available_near_bytes);
    daemon.tick(&.{}, window_one_start_ms);

    // Window one: 100 grows 1 GiB in 1.5 s while 200 stays under half, starting window two.
    const window_two_start_ms = window_one_start_ms + 1500;
    simulation.grow(100, 1 * gib);
    simulation.grow(200, 100 * mib);
    simulation.available_set(available_low_bytes);
    daemon.tick(&.{}, window_two_start_ms);
    try testing.expectEqual(1, daemon.pauses.count);
    try testing.expectEqual(1, simulation.questions.count);
    const growth_100 = question.Growth{ .bytes = 1 * gib, .within_ms = 1500 };
    try testing.expectEqual(growth_100, simulation.questions.get(0).subject.growth.?);
    try testing.expectEqual(
        available_low_bytes,
        simulation.questions.get(0).memory.?.ram_bytes_available,
    );

    // Dismiss 100's notification so it repeats later, then let process 200 grow in window two.
    const closed_100_ms = window_two_start_ms + 500;
    tick_with(&daemon, reply_from_owner(1, 7), closed_100_ms);
    tick_with(&daemon, .{ .closed = .{ .notification_id = 7 } }, closed_100_ms);

    const paused_200_ms = window_two_start_ms + 3500;
    simulation.grow(200, 600 * mib);
    simulation.available_set(3 * gib);
    daemon.tick(&.{}, paused_200_ms);
    try testing.expectEqual(2, daemon.pauses.count);
    try testing.expectEqual(2, simulation.questions.count);
    const growth_200 = question.Growth{ .bytes = 600 * mib, .within_ms = 3500 };
    try testing.expectEqual(growth_200, simulation.questions.get(1).subject.growth.?);
    try testing.expectEqual(3 * gib, simulation.questions.get(1).memory.?.ram_bytes_available);

    // Dismiss 200's notification too, then let each pause repeat with distinct RAM readings.
    const closed_200_ms = paused_200_ms + 500;
    tick_with(&daemon, reply_from_owner(2, 8), closed_200_ms);
    tick_with(&daemon, .{ .closed = .{ .notification_id = 8 } }, closed_200_ms);

    const repeat_ms = config_test.notification_repeat_ms;
    simulation.available_set(9 * gib);
    daemon.tick(&.{}, closed_100_ms + repeat_ms);
    try testing.expectEqual(3, simulation.questions.count);
    try testing.expect(simulation.questions.get(2).subject.process.identity.eql(
        simulation.identity_of(100),
    ));
    try testing.expectEqual(growth_100, simulation.questions.get(2).subject.growth.?);
    try testing.expectEqual(9 * gib, simulation.questions.get(2).memory.?.ram_bytes_available);

    simulation.available_set(11 * gib);
    daemon.tick(&.{}, closed_200_ms + repeat_ms);
    try testing.expectEqual(4, simulation.questions.count);
    try testing.expect(simulation.questions.get(3).subject.process.identity.eql(
        simulation.identity_of(200),
    ));
    try testing.expectEqual(growth_200, simulation.questions.get(3).subject.growth.?);
    try testing.expectEqual(11 * gib, simulation.questions.get(3).memory.?.ram_bytes_available);
}
