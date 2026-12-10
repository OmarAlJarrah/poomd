//! The daemon's decisions over time: when to pause, what to ask, what each answer does, and what
//! to do when a process or the notification server changes under it.
//!
//! It acts on the world only through its effects: functions passed at compile time, each taking
//! the context it acts in. desktop.zig passes the real system's, daemon_test.zig a simulated
//! one's. Each is a direct call, and a function of the wrong type fails the build.

const std = @import("std");
const assert = std.debug.assert;

const BoundedArrayType = @import("stdx/bounded_array.zig").BoundedArrayType;
const question = @import("question.zig");
const Answer = question.Answer;
const Config = @import("config.zig").Config;
const Event = @import("event.zig").Event;
const NotifyReply = @import("event.zig").NotifyReply;
const log = @import("log.zig");
const policy = @import("policy.zig");
const process = @import("linux/process.zig");
const procfs = @import("linux/procfs.zig");
const Process = @import("linux/process_scan.zig").Process;
const state_file = @import("state_file.zig");

const Identity = process.Identity;

pub fn EffectsType(comptime Context: type) type {
    return struct {
        memory_read: fn (context: *Context) ?procfs.Memory,
        /// Fills the table with the running processes that qualify, and returns how many.
        processes_scan: fn (context: *Context, table: []Process) u32,
        process_state: fn (context: *Context, identity: Identity) process.State,
        /// Whether the process qualifies whatever its state: for one restored from the state file.
        process_admitted: fn (context: *Context, identity: Identity) bool,
        process_signal: fn (context: *Context, identity: Identity, signal: process.Signal) bool,
        /// Sends the question about a paused process. Returns the request, which a `notify_reply`
        /// event names later, or null when the question could not be sent.
        question_send: fn (
            context: *Context,
            subject: *const question.Subject,
            memory: ?procfs.Memory,
        ) ?u64,
        question_close: fn (context: *Context, notification_id: u32) void,
        monitor_open: fn (context: *Context) void,
    };
}

pub const Limits = struct {
    processes_max: u32,
    pauses_max: u32,
    spared_max: u32,
};

/// The span over which growth and falls add up: `Config.window_ms`.
pub const Window = struct {
    start_ms: u64,
    /// The most RAM available plus swap free seen since the window started.
    free_bytes_peak: u64,
};

/// RAM available at a check, for the rate at which it falls.
pub const Reading = struct {
    available_bytes: u64,
    ms: u64,
};

pub const Pause = struct {
    subject: question.Subject,
    /// The notification on screen, or 0 for none.
    notification_id: u32,
    /// The question on its way, or 0 for none.
    request: u64,
    /// When to ask, if no notification is on screen or on its way.
    ask_due_ms: u64,
    /// Whether the process was seen stopped, after which running again means someone resumed it.
    stopped_seen: bool,
};

pub fn DaemonType(
    comptime Context: type,
    comptime effects: EffectsType(Context),
    comptime limits: Limits,
) type {
    comptime assert(limits.processes_max > 0);
    comptime assert(limits.pauses_max > 0);
    comptime assert(limits.spared_max > 0);

    return struct {
        context: *Context,
        config: Config,
        tables: [2][limits.processes_max]Process,
        /// For each process of a table: its size when the window started, or when a scan first
        /// saw it since.
        sizes_bytes_start: [2][limits.processes_max]u64,
        table_counts: [2]u32,
        /// The table the next scan fills; the other holds the scan before it.
        table_next: u1,
        /// Null while memory is far from low, when poomd does not scan.
        window: ?Window,
        reading_last: ?Reading,
        pauses: BoundedArrayType(Pause, limits.pauses_max),
        /// The processes the user resumed, never to be paused again; the oldest goes first.
        spared: BoundedArrayType(Identity, limits.spared_max),
        episode_pause_count: u32,
        /// Whether pauses or spared changed since the state file was last written.
        state_dirty: bool,

        const Daemon = @This();

        pub const records_max = limits.pauses_max + limits.spared_max;

        pub fn init(daemon: *Daemon, context: *Context, config: *const Config) void {
            assert(config.pauses_per_episode_max > 0);
            assert(config.pauses_per_episode_max <= limits.pauses_max);
            daemon.* = .{
                .context = context,
                .config = config.*,
                .tables = undefined,
                .sizes_bytes_start = undefined,
                .table_counts = .{ 0, 0 },
                .table_next = 0,
                .window = null,
                .reading_last = null,
                .pauses = .empty,
                .spared = .empty,
                .episode_pause_count = 0,
                .state_dirty = false,
            };
        }

        /// Takes back what the state file recorded before a restart. The pauses go first,
        /// whatever the order of the lines: a process listed both ways is still stopped, and a
        /// pause is what asks about it.
        pub fn restore(daemon: *Daemon, records: []const state_file.Record) void {
            assert(daemon.pauses.count == 0);
            assert(daemon.spared.count == 0);
            for (records) |*record| {
                switch (record.*) {
                    .paused => |paused| {
                        daemon.pause_restore(&paused.process, paused.notification_id);
                    },
                    .spared => {},
                }
            }
            for (records) |*record| {
                switch (record.*) {
                    .paused => {},
                    .spared => |identity| daemon.spare_restore(identity),
                }
            }
            daemon.state_dirty = true; // Drops what is gone from the file.
        }

        /// What the state file records: the pauses, then the spared processes.
        pub fn records_write(daemon: *const Daemon, records: []state_file.Record) u32 {
            assert(records.len >= records_max);
            var count: u32 = 0;
            for (daemon.pauses.slice()) |*pause| {
                records[count] = .{ .paused = .{
                    .process = pause.subject.process,
                    .notification_id = pause.notification_id,
                } };
                count += 1;
            }
            for (daemon.spared.slice()) |identity| {
                records[count] = .{ .spared = identity };
                count += 1;
            }
            assert(count <= records_max);
            return count;
        }

        /// One step: the events since the last step first, then memory, then the pauses.
        pub fn tick(daemon: *Daemon, events: []const Event, now_ms: u64) void {
            assert(daemon.episode_pause_count <= daemon.config.pauses_per_episode_max);
            for (events) |*event| daemon.event_apply(event, now_ms);
            const memory = daemon.check(now_ms);
            daemon.pauses_tend(memory, now_ms);
            assert(daemon.episode_pause_count <= daemon.config.pauses_per_episode_max);
        }

        fn event_apply(daemon: *Daemon, event: *const Event, now_ms: u64) void {
            switch (event.*) {
                .notify_reply => |reply| daemon.notify_reply(&reply, now_ms),
                .action => |action| {
                    const index = daemon.pause_find_notification(action.notification_id) orelse
                        return;
                    daemon.answer_apply(index, action.answer, now_ms);
                },
                .closed => |closed| {
                    // An action closes its notification too, and its event came first.
                    const index = daemon.pause_find_notification(closed.notification_id) orelse
                        return;
                    const pause = daemon.pauses.get(index);
                    pause.notification_id = 0;
                    pause.ask_due_ms = now_ms + daemon.config.notification_repeat_ms;
                    daemon.state_dirty = true;
                },
                .server_change => |change| daemon.server_change(change.owner_left, now_ms),
            }
        }

        fn notify_reply(daemon: *Daemon, reply: *const NotifyReply, now_ms: u64) void {
            assert(reply.request > 0);
            const index_found = daemon.pause_find_request(reply.request);
            if (index_found) |index| {
                const pause = daemon.pauses.get(index);
                assert(pause.request == reply.request);
                assert(pause.notification_id == 0); // A reply sets both together.
                pause.request = 0;
            }
            const notification_id = reply.notification_id orelse {
                const pause = daemon.pauses.get(index_found orelse return);
                pause.ask_due_ms = now_ms + daemon.config.notification_repeat_ms;
                // An error from another sender than the server is the bus's, for no server.
                if (reply.from_owner) {
                    log.info("the notification server refused the question about {s}", .{
                        pause.subject.process.name_slice(),
                    });
                } else {
                    log.info("no notification server answered the question about {s}", .{
                        pause.subject.process.name_slice(),
                    });
                }
                return;
            };
            assert(notification_id > 0);
            if (!reply.from_owner) {
                // Shown by a server that has left the name, whose change came first and asked
                // again, or sent by another client first with the call's serial, which a bus that
                // delivers replies nobody asked for lets it do. No button of it answers, and a
                // close sent to the name would reach another server's notification: the client
                // closes it at its sender.
                const pause = daemon.pauses.get(index_found orelse return);
                pause.ask_due_ms = now_ms + daemon.config.notification_repeat_ms;
                log.info("an answer about {s} came from a client without the server's name", .{
                    pause.subject.process.name_slice(),
                });
                return;
            }
            const index = index_found orelse {
                // Answered, or gone, while the question was on its way; or sent as the name
                // changed hands, so that it reached the server asked again since.
                effects.question_close(daemon.context, notification_id);
                return;
            };
            const pause = daemon.pauses.get(index);
            pause.notification_id = notification_id;
            // Recorded, so that a restart closes the notification it can no longer act on.
            daemon.state_dirty = true;
            log.info("asked about {s} (PID {d}) in notification {d}", .{
                pause.subject.process.name_slice(),
                pause.subject.process.identity.pid,
                notification_id,
            });
        }

        /// The notification server started, stopped or was replaced, so no notification of
        /// poomd's is on screen: each pause is asked about again at once.
        ///
        /// A question on its way went to the server that had the name when it was sent. When no
        /// server had it, the bus holds the call, starts a server through D-Bus activation and
        /// delivers the call to it: the question stays on its way, or it would show twice. When
        /// a server left the name, the question went to that server, which may never answer
        /// once replaced, and it is asked again: a reply from a server without the name is
        /// ignored. One sent after the change and before poomd read it reached the server that
        /// has the name, and the reply to it is closed, as one that no pause waits for.
        fn server_change(daemon: *Daemon, owner_left: bool, now_ms: u64) void {
            // A notification already shown is not closed: a close sent to the name reaches the
            // new server. If the old server stays on the bus, its question stays on screen with
            // buttons that do nothing, which issue #24 tracks.
            for (daemon.pauses.slice_mutable()) |*pause| {
                // A reply sets the notification and ends the request together.
                if (pause.request != 0) assert(pause.notification_id == 0);
                if (pause.notification_id != 0) {
                    pause.notification_id = 0;
                    daemon.state_dirty = true;
                }
                if (owner_left) pause.request = 0;
                pause.ask_due_ms = now_ms;
            }
        }

        /// Reads memory, scans when it is near low, and pauses the biggest growers when it is
        /// low and falling. Returns the memory reading for this check, or null if unreadable.
        fn check(daemon: *Daemon, now_ms: u64) ?procfs.Memory {
            const memory = effects.memory_read(daemon.context) orelse {
                log.info("could not read /proc/meminfo", .{});
                return null;
            };
            const free_bytes = memory.free_bytes();
            const assessment = policy.memory_assess(.{
                .memory = memory,
                .available_bytes_next = daemon.available_project(memory, now_ms),
                .free_bytes_peak = if (daemon.window) |window| window.free_bytes_peak else null,
                .available_percent_low = daemon.config.available_percent_low,
                .fall_bytes_min = daemon.config.fall_bytes_min,
            });
            daemon.reading_last = .{ .available_bytes = memory.ram_bytes_available, .ms = now_ms };
            if (!assessment.low) daemon.episode_pause_count = 0;
            if (!assessment.near) {
                // Far from low: no scan, so no history for a later one to compare with.
                daemon.window = null;
                daemon.table_counts = .{ 0, 0 };
                return memory;
            }

            const current_index = daemon.scan();
            const window = if (daemon.window) |*window| window else {
                daemon.window_start(current_index, free_bytes, now_ms);
                return memory;
            };
            assert(now_ms >= window.start_ms);
            window.free_bytes_peak = @max(window.free_bytes_peak, free_bytes);
            var paused_count: u32 = 0;
            if (assessment.low and assessment.falling) {
                paused_count = daemon.growers_pause(current_index, now_ms);
            }
            // After a pause, what the paused processes took is no longer a fall to act on.
            if (paused_count > 0 or now_ms - window.start_ms >= daemon.config.window_ms) {
                daemon.window_start(current_index, free_bytes, now_ms);
            }
            return memory;
        }

        /// RAM available at the next check, at the rate it fell since the last.
        fn available_project(daemon: *const Daemon, memory: procfs.Memory, now_ms: u64) u64 {
            const last = daemon.reading_last orelse return memory.ram_bytes_available;
            assert(now_ms >= last.ms);
            return policy.available_project(.{
                .available_bytes = memory.ram_bytes_available,
                .available_bytes_last = last.available_bytes,
                .elapsed_ms = now_ms - last.ms,
                .interval_ms = daemon.config.interval_ms,
            });
        }

        /// Scans into the next table, sorted by PID, with the sizes each process started the
        /// window at, and makes it the current one. Returns its index.
        fn scan(daemon: *Daemon) u1 {
            const current_index = daemon.table_next;
            const previous_index = 1 - current_index;
            const table = &daemon.tables[current_index];
            const count = effects.processes_scan(daemon.context, table);
            assert(count <= limits.processes_max);
            std.mem.sort(Process, table[0..count], {}, policy.process_less);
            const previous_count = daemon.table_counts[previous_index];
            const previous_sizes = &daemon.sizes_bytes_start[previous_index];
            policy.sizes_carry(.{
                .current = table[0..count],
                .previous = daemon.tables[previous_index][0..previous_count],
                .previous_sizes_bytes_start = previous_sizes[0..previous_count],
                .sizes_bytes_start = daemon.sizes_bytes_start[current_index][0..count],
            });
            daemon.table_counts[current_index] = count;
            daemon.table_next = previous_index;
            assert(daemon.table_next != current_index);
            return current_index;
        }

        /// Starts the window at this check: growth and falls add up from here.
        fn window_start(daemon: *Daemon, current_index: u1, free_bytes: u64, now_ms: u64) void {
            const count = daemon.table_counts[current_index];
            for (
                daemon.tables[current_index][0..count],
                daemon.sizes_bytes_start[current_index][0..count],
            ) |*entry, *size_bytes_start| {
                size_bytes_start.* = entry.size_bytes;
            }
            daemon.window = .{ .start_ms = now_ms, .free_bytes_peak = free_bytes };
        }

        /// Pauses the biggest grower in the window, and with it every other that grew at least
        /// half as much, as far as the episode allows. Returns how many it paused.
        fn growers_pause(daemon: *Daemon, current_index: u1, now_ms: u64) u32 {
            const episode_left = daemon.config.pauses_per_episode_max - daemon.episode_pause_count;
            if (episode_left == 0) return 0;
            assert(episode_left <= limits.pauses_max);
            const window = daemon.window.?;
            assert(now_ms >= window.start_ms);
            const within_ms = now_ms - window.start_ms;

            var paused: [limits.pauses_max]Identity = undefined;
            for (daemon.pauses.slice(), 0..) |*pause, index| {
                paused[index] = pause.subject.process.identity;
            }
            const count = daemon.table_counts[current_index];
            const current = daemon.tables[current_index][0..count];
            const sizes_start = daemon.sizes_bytes_start[current_index][0..count];
            var growers: [limits.pauses_max]u32 = undefined;
            const growers_count = policy.growers_find(.{
                .processes = current,
                .sizes_bytes_start = sizes_start,
                .spared = daemon.spared.slice(),
                .paused = paused[0..daemon.pauses.count],
                .growth_bytes_min = daemon.config.growth_bytes_min,
            }, growers[0..episode_left]);
            var paused_count: u32 = 0;
            for (growers[0..growers_count]) |grower| {
                const entry = &current[grower];
                if (daemon.pauses.full()) {
                    log.info("not pausing {s} (PID {d}): {d} processes are paused already", .{
                        entry.name_slice(), entry.identity.pid, limits.pauses_max,
                    });
                    break;
                }
                assert(entry.size_bytes >= sizes_start[grower]);
                const growth_bytes = entry.size_bytes - sizes_start[grower];
                assert(growth_bytes >= daemon.config.growth_bytes_min);
                const subject = question.Subject{
                    .process = entry.*,
                    .growth = .{ .bytes = growth_bytes, .within_ms = within_ms },
                };
                if (daemon.pause_add(&subject, now_ms)) paused_count += 1;
            }
            assert(paused_count <= episode_left);
            daemon.episode_pause_count += paused_count;
            if (daemon.episode_pause_count == daemon.config.pauses_per_episode_max) {
                log.info("paused {d} processes since memory ran low; no more until it recovers", .{
                    daemon.episode_pause_count,
                });
            }
            return paused_count;
        }

        fn pause_add(daemon: *Daemon, subject: *const question.Subject, now_ms: u64) bool {
            const entry = &subject.process;
            assert(entry.identity.pid > 0);
            assert(entry.name_length > 0);
            assert(subject.growth != null);
            assert(subject.growth.?.bytes > 0);
            assert(subject.growth.?.bytes <= entry.size_bytes);
            assert(!daemon.pauses.full());
            if (!effects.process_signal(daemon.context, entry.identity, .stop)) return false;
            daemon.pauses.push(.{
                .subject = subject.*,
                .notification_id = 0,
                .request = 0,
                .ask_due_ms = now_ms,
                .stopped_seen = false,
            });
            daemon.state_dirty = true;
            var size_buffer: [question.size_length_max]u8 = undefined;
            const size = question.size_format(entry.size_bytes, &size_buffer);
            log.info("paused {s} (PID {d}, {s}), growing as memory ran low", .{
                entry.name_slice(), entry.identity.pid, size,
            });
            return true;
        }

        /// Forgets the processes that are gone or that someone resumed, and asks about the rest
        /// when it is time. It walks backwards, since ending a pause moves the last one into its
        /// place.
        fn pauses_tend(daemon: *Daemon, memory: ?procfs.Memory, now_ms: u64) void {
            var index = daemon.pauses.count;
            for (0..limits.pauses_max) |_| {
                if (index == 0) break;
                index -= 1;
                // Ending a pause takes only this entry, or moves a later one into its place.
                assert(index < daemon.pauses.count);
                const pause = daemon.pauses.get(index);
                const identity = pause.subject.process.identity;
                switch (effects.process_state(daemon.context, identity)) {
                    .gone => {
                        log.info("{s} (PID {d}) is gone", .{
                            pause.subject.process.name_slice(), identity.pid,
                        });
                        daemon.pause_end(index);
                        continue;
                    },
                    .stopped => pause.stopped_seen = true,
                    .running => {
                        if (pause.stopped_seen) {
                            log.info("{s} (PID {d}) was resumed elsewhere; sparing it", .{
                                pause.subject.process.name_slice(), identity.pid,
                            });
                            daemon.spare(identity);
                            daemon.pause_end(index);
                            continue;
                        }
                        // Never seen stopped: the stop is still on its way, or a SIGCONT
                        // cancelled it before it took effect. Sending it again does no harm in
                        // the first case and keeps the pause in the second. A process that is
                        // gone by now is found so at the next tick.
                        _ = effects.process_signal(daemon.context, identity, .stop);
                    },
                }
                if (pause.notification_id != 0) continue;
                if (pause.request != 0) continue;
                if (now_ms < pause.ask_due_ms) continue;
                if (daemon.config.answer_automatic) |answer| {
                    daemon.answer_apply(index, answer, now_ms);
                } else {
                    daemon.ask(index, memory, now_ms);
                }
            }
            assert(index == 0);
        }

        fn answer_apply(daemon: *Daemon, index: u32, answer: Answer, now_ms: u64) void {
            assert(index < daemon.pauses.count);
            const pause = daemon.pauses.get(index);
            // An answer comes from a notification on screen, or from the settings when none is.
            assert(pause.request == 0);
            const identity = pause.subject.process.identity;
            const name = pause.subject.process.name_slice();
            switch (answer) {
                .kill => {
                    if (!effects.process_signal(daemon.context, identity, .kill)) {
                        daemon.signal_failed(index, now_ms);
                        return;
                    }
                    log.info("killed {s} (PID {d}) as asked", .{ name, identity.pid });
                    daemon.pause_end(index);
                    assert(!policy.identities_contain(daemon.spared.slice(), identity));
                },
                .@"resume" => {
                    if (!effects.process_signal(daemon.context, identity, .@"resume")) {
                        daemon.signal_failed(index, now_ms);
                        return;
                    }
                    log.info("resumed {s} (PID {d}) as asked; sparing it", .{
                        name, identity.pid,
                    });
                    daemon.spare(identity);
                    daemon.pause_end(index);
                    assert(daemon.pause_find_identity(identity) == null);
                },
                .monitor => {
                    effects.monitor_open(daemon.context);
                    daemon.ask_later(index, now_ms);
                    assert(daemon.pause_find_identity(identity) == index); // Still paused.
                },
            }
        }

        /// The signal an answer asked for could not be sent. A process that is gone ends its
        /// pause; one that is still there stays paused, rather than be forgotten while stopped,
        /// and is asked about again.
        fn signal_failed(daemon: *Daemon, index: u32, now_ms: u64) void {
            const pause = daemon.pauses.get(index);
            const identity = pause.subject.process.identity;
            if (effects.process_state(daemon.context, identity) == .gone) {
                log.info("{s} (PID {d}) is gone", .{
                    pause.subject.process.name_slice(), identity.pid,
                });
                daemon.pause_end(index);
                return;
            }
            log.info("could not signal {s} (PID {d}); asking again later", .{
                pause.subject.process.name_slice(), identity.pid,
            });
            daemon.ask_later(index, now_ms);
            assert(daemon.pause_find_identity(identity) == index);
        }

        /// Takes the question off the screen, to ask it again after the repeat interval.
        fn ask_later(daemon: *Daemon, index: u32, now_ms: u64) void {
            const pause = daemon.pauses.get(index);
            assert(pause.request == 0);
            if (pause.notification_id != 0) {
                effects.question_close(daemon.context, pause.notification_id);
                pause.notification_id = 0;
                daemon.state_dirty = true;
            }
            pause.ask_due_ms = now_ms + daemon.config.notification_repeat_ms;
            assert(pause.ask_due_ms > now_ms);
        }

        fn ask(daemon: *Daemon, index: u32, memory: ?procfs.Memory, now_ms: u64) void {
            const pause = daemon.pauses.get(index);
            assert(pause.notification_id == 0);
            assert(pause.request == 0);
            if (effects.question_send(daemon.context, &pause.subject, memory)) |request| {
                assert(request > 0);
                pause.request = request;
            } else {
                pause.ask_due_ms = now_ms + daemon.config.notification_repeat_ms;
                log.info("could not ask about {s}; asking again later", .{
                    pause.subject.process.name_slice(),
                });
            }
        }

        /// Removes a pause, and its notification from the screen.
        fn pause_end(daemon: *Daemon, index: u32) void {
            const pause = daemon.pauses.swap_remove(index);
            if (pause.notification_id != 0) {
                effects.question_close(daemon.context, pause.notification_id);
            }
            daemon.state_dirty = true;
            assert(daemon.pause_find_identity(pause.subject.process.identity) == null);
        }

        fn pause_restore(daemon: *Daemon, subject: *const Process, notification_id: u32) void {
            assert(subject.identity.pid > 0);
            // The file is poomd's own, but a stale or edited one must not take it past its filter,
            // which never admits poomd itself.
            if (!effects.process_admitted(daemon.context, subject.identity)) return;
            if (daemon.pause_find_identity(subject.identity) != null) return; // Listed twice.
            // The notification belonged to the previous run, which can no longer act on it. The
            // file does not record which server issued the ID: a server that restarted while
            // poomd was down numbers its notifications afresh, so the ID may name another
            // application's, which this closes. Only a process still admitted, which poomd acts
            // on again, takes that risk: the question about one that exited stays on screen, if
            // its server still runs, until dismissed. Issue #25 tracks recording the server.
            if (notification_id != 0) effects.question_close(daemon.context, notification_id);
            if (policy.identities_contain(daemon.spared.slice(), subject.identity)) return;
            switch (effects.process_state(daemon.context, subject.identity)) {
                .gone => {},
                .running => daemon.spare(subject.identity),
                .stopped => {
                    if (daemon.pauses.full()) {
                        log.info("not restoring {s} (PID {d}): {d} processes are paused already", .{
                            subject.name_slice(), subject.identity.pid, limits.pauses_max,
                        });
                        return;
                    }
                    daemon.pauses.push(.{
                        .subject = .{ .process = subject.*, .growth = null },
                        .notification_id = 0,
                        .request = 0,
                        .ask_due_ms = 0,
                        .stopped_seen = true,
                    });
                    log.info("still paused from before: {s} (PID {d})", .{
                        subject.name_slice(), subject.identity.pid,
                    });
                },
            }
        }

        fn spare_restore(daemon: *Daemon, identity: Identity) void {
            assert(identity.pid > 0);
            // As for a pause: only a process that the filter admits, never poomd itself.
            if (!effects.process_admitted(daemon.context, identity)) return;
            if (daemon.pause_find_identity(identity) != null) return; // Paused, which wins.
            if (effects.process_state(daemon.context, identity) == .gone) return;
            daemon.spare(identity);
            assert(daemon.pause_find_identity(identity) == null);
        }

        fn spare(daemon: *Daemon, identity: Identity) void {
            assert(identity.pid > 0);
            if (policy.identities_contain(daemon.spared.slice(), identity)) return;
            if (daemon.spared.full()) _ = daemon.spared.ordered_remove(0);
            daemon.spared.push(identity);
            daemon.state_dirty = true;
            assert(policy.identities_contain(daemon.spared.slice(), identity));
        }

        fn pause_find_request(daemon: *const Daemon, request: u64) ?u32 {
            assert(request > 0);
            for (daemon.pauses.slice(), 0..) |*pause, index| {
                if (pause.request == request) return @intCast(index);
            }
            return null;
        }

        fn pause_find_notification(daemon: *const Daemon, notification_id: u32) ?u32 {
            assert(notification_id > 0);
            for (daemon.pauses.slice(), 0..) |*pause, index| {
                if (pause.notification_id == notification_id) return @intCast(index);
            }
            return null;
        }

        fn pause_find_identity(daemon: *const Daemon, identity: Identity) ?u32 {
            assert(identity.pid > 0);
            for (daemon.pauses.slice(), 0..) |*pause, index| {
                if (pause.subject.process.identity.eql(identity)) return @intCast(index);
            }
            return null;
        }
    };
}
