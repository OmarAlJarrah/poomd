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
        /// Sends the question about a group; `replaces_id` rewrites the one on screen, or is 0.
        /// Returns the request, which a `notify_reply` event names later, or null.
        question_send: fn (
            context: *Context,
            subjects: []const question.Subject,
            memory: ?procfs.Memory,
            replaces_id: u32,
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

pub fn DaemonType(
    comptime Context: type,
    comptime effects: EffectsType(Context),
    comptime limits: Limits,
) type {
    comptime assert(limits.processes_max > 0);
    comptime assert(limits.pauses_max > 0);
    comptime assert(limits.pauses_max <= question.members_max);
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
        /// Groups of same-name processes paused together; total members never exceed `pauses_max`.
        groups: BoundedArrayType(Group, limits.pauses_max),
        /// Processes the user resumed, spared until their mark; the oldest goes first.
        spared: BoundedArrayType(Process, limits.spared_max),
        episode_pause_count: u32,
        /// Whether groups or spared changed since the state file was last written.
        state_dirty: bool,

        const Daemon = @This();

        pub const Group = struct {
            /// Biggest grower first; never added to after the group forms.
            members: BoundedArrayType(question.Subject, limits.pauses_max),
            /// The notification on screen, or 0 for none.
            notification_id: u32,
            /// The question or rewrite on its way, or 0 for none.
            request: u64,
            /// When to ask, if no notification is on screen or on its way.
            ask_due_ms: u64,
            /// Members ended, or were first seen stopped, since the question on screen was written.
            text_stale: bool,
            /// True when the latest sent question went out before every member was seen stopped.
            asked_unstopped: bool,

            pub fn name_slice(group: *const Group) []const u8 {
                assert(group.members.count > 0);
                return group.members.buffer[0].process.name_slice();
            }

            pub fn all_stopped_seen(group: *const Group) bool {
                assert(group.members.count > 0);
                for (group.members.slice()) |*member| {
                    if (!member.stopped_seen) return false;
                }
                return true;
            }
        };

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
                .groups = .empty,
                .spared = .empty,
                .episode_pause_count = 0,
                .state_dirty = false,
            };
        }

        pub fn pauses_count(daemon: *const Daemon) u32 {
            var count: u32 = 0;
            for (daemon.groups.slice()) |*group| {
                assert(group.members.count > 0);
                count += group.members.count;
            }
            assert(count <= limits.pauses_max);
            return count;
        }

        /// Takes back what the state file recorded before a restart. Paused records with the same
        /// non-zero notification ID and name rejoin one group; notification ID 0 forms its own.
        pub fn restore(daemon: *Daemon, records: []const state_file.Record) void {
            assert(daemon.groups.count == 0);
            assert(daemon.spared.count == 0);
            var restored_ids: [limits.pauses_max]u32 = @splat(0);
            for (records, 0..) |*record, index| {
                switch (record.*) {
                    .paused => |paused| {
                        // Close each previous notification ID once, even if several records share
                        // it.
                        if (paused.notification_id != 0) {
                            if (!notification_id_seen(records[0..index], paused.notification_id)) {
                                effects.question_close(daemon.context, paused.notification_id);
                            }
                        }
                        daemon.pause_restore(
                            &paused.process,
                            paused.notification_id,
                            &restored_ids,
                        );
                    },
                    .spared => {},
                }
            }
            for (records) |*record| {
                switch (record.*) {
                    .paused => {},
                    .spared => |spared| daemon.spare_restore(&spared.process),
                }
            }
            daemon.state_dirty = true; // Drops what is gone from the file.
        }

        /// What the state file records: every paused member (carrying its group's ID), then spared.
        pub fn records_write(daemon: *const Daemon, records: []state_file.Record) u32 {
            assert(records.len >= records_max);
            var count: u32 = 0;
            for (daemon.groups.slice()) |*group| {
                for (group.members.slice()) |*member| {
                    records[count] = .{ .paused = .{
                        .process = member.process,
                        .notification_id = group.notification_id,
                    } };
                    count += 1;
                }
            }
            for (daemon.spared.slice()) |*entry| {
                records[count] = .{ .spared = .{ .process = entry.* } };
                count += 1;
            }
            assert(count <= records_max);
            return count;
        }

        /// One step: the events since the last step first, then memory, then the groups.
        pub fn tick(daemon: *Daemon, events: []const Event, now_ms: u64) void {
            assert(daemon.episode_pause_count <= daemon.config.pauses_per_episode_max);
            for (events) |*event| daemon.event_apply(event, now_ms);
            const memory = daemon.check(now_ms);
            daemon.groups_tend(memory, now_ms);
            assert(daemon.episode_pause_count <= daemon.config.pauses_per_episode_max);
        }

        fn event_apply(daemon: *Daemon, event: *const Event, now_ms: u64) void {
            switch (event.*) {
                .notify_reply => |reply| daemon.notify_reply(&reply, now_ms),
                .action => |action| {
                    const index = daemon.group_find_notification(action.notification_id) orelse
                        return;
                    daemon.answer_apply(index, action.answer, now_ms);
                },
                .closed => |closed| {
                    // An action closes its notification too, and its event came first. Keep any
                    // in-flight rewrite request and its stale flag so its reply still reflects
                    // any member that ended while it was on its way.
                    const index = daemon.group_find_notification(closed.notification_id) orelse
                        return;
                    const group = daemon.groups.get(index);
                    group.notification_id = 0;
                    if (group.request == 0) {
                        group.text_stale = false;
                        group.asked_unstopped = false;
                    }
                    group.ask_due_ms = now_ms + daemon.config.notification_repeat_ms;
                    daemon.state_dirty = true;
                },
                .server_change => |change| daemon.server_change(change.owner_left, now_ms),
            }
        }

        fn notify_reply(daemon: *Daemon, reply: *const NotifyReply, now_ms: u64) void {
            assert(reply.request > 0);
            const index_found = daemon.group_find_request(reply.request);
            if (index_found) |index| {
                const group = daemon.groups.get(index);
                assert(group.request == reply.request);
                group.request = 0;
            }
            const notification_id = reply.notification_id orelse {
                const index = index_found orelse return;
                // An error from another sender than the server is the bus's, for no server.
                if (reply.from_owner) {
                    log.info("the notification server refused the question about {s}", .{
                        daemon.groups.get(index).name_slice(),
                    });
                } else {
                    log.info("no notification server answered the question about {s}", .{
                        daemon.groups.get(index).name_slice(),
                    });
                }
                daemon.group_ask_later(index, now_ms);
                return;
            };
            assert(notification_id > 0);
            if (!reply.from_owner) {
                // Shown by a server that has left the name, whose change came first and asked
                // again: no button of it answers, and a close would reach another notification.
                const index = index_found orelse return;
                log.info("a server that has left the name answered about {s}", .{
                    daemon.groups.get(index).name_slice(),
                });
                daemon.group_ask_later(index, now_ms);
                return;
            }
            const index = index_found orelse {
                // Answered, or emptied, while the question or rewrite was on its way; or sent as
                // the name changed hands, so that it reached the server asked again since.
                effects.question_close(daemon.context, notification_id);
                return;
            };
            const group = daemon.groups.get(index);
            group.notification_id = notification_id;
            daemon.state_dirty = true;
            log.info("asked about {d} {s} process(es) in notification {d}", .{
                group.members.count, group.name_slice(), notification_id,
            });
        }

        /// The notification server started, stopped or was replaced, so no notification of
        /// poomd's is on screen: each group is asked about again at once.
        ///
        /// A question on its way went to the server that had the name when it was sent. When no
        /// server had it, the bus holds the call, starts a server through D-Bus activation and
        /// delivers the call to it: the question stays on its way, or it would show twice. When
        /// a server left the name, the question went to that server, which may never answer
        /// once replaced, and it is asked again: a reply from a server without the name is
        /// ignored.
        fn server_change(daemon: *Daemon, owner_left: bool, now_ms: u64) void {
            for (daemon.groups.slice_mutable()) |*group| {
                if (group.notification_id != 0) {
                    group.notification_id = 0;
                    daemon.state_dirty = true;
                }
                if (owner_left) {
                    group.request = 0;
                    group.text_stale = false;
                    group.asked_unstopped = false;
                } else if (group.request == 0) {
                    group.text_stale = false;
                    group.asked_unstopped = false;
                }
                group.ask_due_ms = now_ms;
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

        /// Pauses the biggest grower in the window and any growers alike, grouped by name, as far
        /// as the episode and pause table allow. Returns how many it paused.
        fn growers_pause(daemon: *Daemon, current_index: u1, now_ms: u64) u32 {
            const episode_left = daemon.config.pauses_per_episode_max - daemon.episode_pause_count;
            if (episode_left == 0) return 0;
            assert(episode_left <= limits.pauses_max);
            const window = daemon.window.?;
            assert(now_ms >= window.start_ms);

            const count = daemon.table_counts[current_index];
            const current = daemon.tables[current_index][0..count];
            const sizes_start = daemon.sizes_bytes_start[current_index][0..count];
            var growers: [limits.pauses_max]u32 = undefined;
            const growers_count = daemon.growers_select(
                current,
                sizes_start,
                growers[0..episode_left],
            );
            const paused_count = daemon.growers_stop(.{
                .processes = current,
                .sizes_start = sizes_start,
                .growers = growers[0..growers_count],
                .within_ms = now_ms - window.start_ms,
                .now_ms = now_ms,
            });
            assert(paused_count <= episode_left);
            daemon.episode_pause_count += paused_count;
            if (daemon.episode_pause_count == daemon.config.pauses_per_episode_max) {
                log.info("paused {d} processes since memory ran low; no more until it recovers", .{
                    daemon.episode_pause_count,
                });
            }
            return paused_count;
        }

        fn growers_select(
            daemon: *const Daemon,
            processes: []const Process,
            sizes_start: []const u64,
            growers: []u32,
        ) u32 {
            assert(processes.len == sizes_start.len);
            assert(growers.len > 0);
            var paused: [limits.pauses_max]Identity = undefined;
            const paused_existing = daemon.paused_identities_collect(&paused);
            var spared_policy: [limits.spared_max]policy.Spared = undefined;
            const spared_count = daemon.spared_policy_collect(&spared_policy);
            return policy.growers_find(.{
                .processes = processes,
                .sizes_bytes_start = sizes_start,
                .spared = spared_policy[0..spared_count],
                .excluded = paused[0..paused_existing],
                .growth_bytes_min = daemon.config.growth_bytes_min,
            }, growers);
        }

        const GrowersStop = struct {
            processes: []const Process,
            sizes_start: []const u64,
            growers: []const u32,
            within_ms: u64,
            now_ms: u64,
        };

        fn growers_stop(daemon: *Daemon, options: GrowersStop) u32 {
            var group_of_grower: [limits.pauses_max]u32 = undefined;
            const group_count = policy.groups_split(
                options.processes,
                options.growers,
                group_of_grower[0..options.growers.len],
            );
            assert(group_count <= options.growers.len);

            // Walk growers biggest-first so a full pause table still stops the biggest growers
            // across different names, routing each stopped process into its name's group.
            var group_indices: [limits.pauses_max]?u32 = @splat(null);
            var paused_count: u32 = 0;
            for (options.growers, group_of_grower[0..options.growers.len]) |grower, group_id| {
                const entry = &options.processes[grower];
                if (daemon.pauses_count() == limits.pauses_max) {
                    log.info("not pausing {s} (PID {d}): {d} processes are paused already", .{
                        entry.name_slice(), entry.identity.pid, limits.pauses_max,
                    });
                    break;
                }
                assert(entry.size_bytes >= options.sizes_start[grower]);
                const growth_bytes = entry.size_bytes - options.sizes_start[grower];
                assert(growth_bytes >= daemon.config.growth_bytes_min);
                const resumed_size = if (daemon.spared_find(entry.identity)) |spared_index|
                    daemon.spared.get(spared_index).size_bytes
                else
                    null;
                const subject = question.Subject{
                    .process = entry.*,
                    .growth = .{ .bytes = growth_bytes, .within_ms = options.within_ms },
                    .size_bytes_resumed = resumed_size,
                    .stopped_seen = false,
                };
                if (daemon.group_member_pause(&subject, &group_indices[group_id], options.now_ms)) {
                    // Remove any prior spared mark once paused again so groups and spared stay
                    // disjoint; a later resume sets a fresh mark from the new size.
                    daemon.spared_remove(entry.identity);
                    paused_count += 1;
                }
            }
            return paused_count;
        }

        fn group_member_pause(
            daemon: *Daemon,
            subject: *const question.Subject,
            group_slot: *?u32,
            now_ms: u64,
        ) bool {
            const entry = &subject.process;
            assert(entry.identity.pid > 0);
            assert(daemon.pauses_count() < limits.pauses_max);
            if (!effects.process_signal(daemon.context, entry.identity, .stop)) return false;
            const group_index = group_slot.* orelse index: {
                const new_index = daemon.groups.count;
                daemon.groups.push(.{
                    .members = .empty,
                    .notification_id = 0,
                    .request = 0,
                    .ask_due_ms = now_ms,
                    .text_stale = false,
                    .asked_unstopped = false,
                });
                group_slot.* = new_index;
                break :index new_index;
            };
            daemon.groups.get(group_index).members.push(subject.*);
            daemon.state_dirty = true;
            var size_buffer: [question.size_length_max]u8 = undefined;
            const size = question.size_format(entry.size_bytes, &size_buffer);
            log.info("paused {s} (PID {d}, {s}), growing as memory ran low", .{
                entry.name_slice(), entry.identity.pid, size,
            });
            return true;
        }

        fn spared_policy_collect(
            daemon: *const Daemon,
            buffer: *[limits.spared_max]policy.Spared,
        ) u32 {
            for (daemon.spared.slice(), 0..) |*entry, index| {
                buffer[index] = .{
                    .identity = entry.identity,
                    .size_bytes_resumed = entry.size_bytes,
                };
            }
            assert(daemon.spared.count <= limits.spared_max);
            return daemon.spared.count;
        }

        fn paused_identities_collect(
            daemon: *const Daemon,
            buffer: *[limits.pauses_max]Identity,
        ) u32 {
            var count: u32 = 0;
            for (daemon.groups.slice()) |*group| {
                for (group.members.slice()) |*member| {
                    assert(count < limits.pauses_max);
                    buffer[count] = member.process.identity;
                    count += 1;
                }
            }
            assert(count == daemon.pauses_count());
            return count;
        }

        /// Tends every group's members, rewrites shrinking questions in place, closes emptied
        /// groups, and asks about groups that are due. Walks backwards because ending a group
        /// moves the last one into its place.
        fn groups_tend(daemon: *Daemon, memory: ?procfs.Memory, now_ms: u64) void {
            var index = daemon.groups.count;
            for (0..limits.pauses_max) |_| {
                if (index == 0) break;
                index -= 1;
                assert(index < daemon.groups.count);
                const members_changed = daemon.group_members_tend(index);
                const group = daemon.groups.get(index);
                if (group.members.count == 0) {
                    daemon.group_end(index);
                    continue;
                }
                if (group.notification_id != 0 or group.request != 0) {
                    if (members_changed) group.text_stale = true;
                    if (group.asked_unstopped) {
                        if (group.all_stopped_seen()) {
                            group.asked_unstopped = false;
                            group.text_stale = true;
                        }
                    }
                }
                if (group.request != 0) continue;
                if (daemon.config.answer_automatic) |answer| {
                    if (group.notification_id == 0 and now_ms >= group.ask_due_ms) {
                        daemon.answer_apply(index, answer, now_ms);
                    }
                    continue;
                }
                if (group.notification_id != 0) {
                    if (group.text_stale) daemon.group_ask(index, memory, now_ms);
                    continue;
                }
                if (now_ms < group.ask_due_ms) continue;
                daemon.group_ask(index, memory, now_ms);
            }
            assert(index == 0);
        }

        /// Checks every member of group `index`, removing those gone or resumed elsewhere while
        /// preserving biggest-first order. Returns whether any member was removed.
        fn group_members_tend(daemon: *Daemon, index: u32) bool {
            const group = daemon.groups.get(index);
            assert(group.members.count > 0);
            var changed = false;
            var member_index = group.members.count;
            for (0..limits.pauses_max) |_| {
                if (member_index == 0) break;
                member_index -= 1;
                assert(member_index < group.members.count);
                const member = group.members.get(member_index);
                const identity = member.process.identity;
                switch (effects.process_state(daemon.context, identity)) {
                    .gone => {
                        log.info("{s} (PID {d}) is gone", .{
                            member.process.name_slice(), identity.pid,
                        });
                        _ = group.members.ordered_remove(member_index);
                        daemon.state_dirty = true;
                        changed = true;
                    },
                    .stopped => member.stopped_seen = true,
                    .running => {
                        if (member.stopped_seen) {
                            log.info("{s} (PID {d}) was resumed elsewhere; sparing it", .{
                                member.process.name_slice(), identity.pid,
                            });
                            daemon.spare(&member.process);
                            _ = group.members.ordered_remove(member_index);
                            daemon.state_dirty = true;
                            changed = true;
                        } else {
                            // Never seen stopped: re-send SIGSTOP in case a SIGCONT cancelled it
                            // before it landed, or it is still on its way.
                            _ = effects.process_signal(daemon.context, identity, .stop);
                        }
                    },
                }
            }
            assert(member_index == 0);
            return changed;
        }

        fn answer_apply(daemon: *Daemon, index: u32, answer: Answer, now_ms: u64) void {
            assert(index < daemon.groups.count);
            const group = daemon.groups.get(index);
            assert(group.members.count > 0);
            if (answer == .monitor) {
                effects.monitor_open(daemon.context);
                group.request = 0; // Drop any in-flight rewrite; its reply will close itself.
                daemon.group_ask_later(index, now_ms);
                return;
            }
            const signal: process.Signal = if (answer == .kill) .kill else .@"resume";
            var member_index = group.members.count;
            for (0..limits.pauses_max) |_| {
                if (member_index == 0) break;
                member_index -= 1;
                const member = group.members.get(member_index);
                const identity = member.process.identity;
                const name = member.process.name_slice();
                if (effects.process_signal(daemon.context, identity, signal)) {
                    if (answer == .@"resume") {
                        log.info("resumed {s} (PID {d}) as asked; sparing it", .{
                            name, identity.pid,
                        });
                        daemon.spare(&member.process);
                    } else {
                        log.info("killed {s} (PID {d}) as asked", .{ name, identity.pid });
                        assert(daemon.spared_find(identity) == null);
                    }
                    _ = group.members.ordered_remove(member_index);
                    daemon.state_dirty = true;
                } else if (effects.process_state(daemon.context, identity) == .gone) {
                    log.info("{s} (PID {d}) is gone", .{ name, identity.pid });
                    _ = group.members.ordered_remove(member_index);
                    daemon.state_dirty = true;
                } else {
                    log.info("could not signal {s} (PID {d}); asking again later", .{
                        name, identity.pid,
                    });
                }
            }
            assert(member_index == 0);
            if (group.members.count == 0) {
                daemon.group_end(index);
            } else {
                group.request = 0;
                daemon.group_ask_later(index, now_ms);
            }
        }

        /// Takes the question off the screen, to ask it again after the repeat interval.
        fn group_ask_later(daemon: *Daemon, index: u32, now_ms: u64) void {
            const group = daemon.groups.get(index);
            assert(group.request == 0);
            if (group.notification_id != 0) {
                effects.question_close(daemon.context, group.notification_id);
                group.notification_id = 0;
                daemon.state_dirty = true;
            }
            group.text_stale = false;
            group.asked_unstopped = false;
            group.ask_due_ms = now_ms + daemon.config.notification_repeat_ms;
            assert(group.ask_due_ms > now_ms);
        }

        fn group_ask(daemon: *Daemon, index: u32, memory: ?procfs.Memory, now_ms: u64) void {
            const group = daemon.groups.get(index);
            assert(group.request == 0);
            assert(group.members.count > 0);
            const replaces_id = group.notification_id;
            if (effects.question_send(
                daemon.context,
                group.members.slice(),
                memory,
                replaces_id,
            )) |request| {
                assert(request > 0);
                group.request = request;
                group.text_stale = false;
                group.asked_unstopped = !group.all_stopped_seen();
            } else {
                log.info("could not ask about {s}; asking again later", .{group.name_slice()});
                daemon.group_ask_later(index, now_ms);
            }
        }

        /// Removes an emptied group, and its notification from the screen.
        fn group_end(daemon: *Daemon, index: u32) void {
            assert(index < daemon.groups.count);
            const group = daemon.groups.swap_remove(index);
            assert(group.members.count == 0);
            if (group.notification_id != 0) {
                effects.question_close(daemon.context, group.notification_id);
            }
            daemon.state_dirty = true;
        }

        fn pause_restore(
            daemon: *Daemon,
            subject: *const Process,
            notification_id: u32,
            restored_ids: *[limits.pauses_max]u32,
        ) void {
            assert(subject.identity.pid > 0);
            assert(subject.name_length > 0);
            // The file is poomd's own, but a stale or edited one must not take it past its filter,
            // which never admits poomd itself.
            if (!effects.process_admitted(daemon.context, subject.identity)) return;
            if (daemon.member_find_identity(subject.identity)) return; // Listed twice.
            if (daemon.spared_find(subject.identity) != null) return;
            switch (effects.process_state(daemon.context, subject.identity)) {
                .gone => {},
                .running => daemon.spare(subject),
                .stopped => {
                    if (daemon.pauses_count() == limits.pauses_max) {
                        log.info("not restoring {s} (PID {d}): {d} processes are paused already", .{
                            subject.name_slice(), subject.identity.pid, limits.pauses_max,
                        });
                        return;
                    }
                    const member = question.Subject{
                        .process = subject.*,
                        .growth = null,
                        .size_bytes_resumed = null,
                        .stopped_seen = true,
                    };
                    if (notification_id != 0) {
                        for (daemon.groups.slice_mutable(), 0..) |*group, group_index| {
                            if (restored_ids[group_index] != notification_id) continue;
                            const same_name = std.mem.eql(
                                u8,
                                group.name_slice(),
                                subject.name_slice(),
                            );
                            if (!same_name) continue;
                            group.members.push(member);
                            log.info("still paused from before: {s} (PID {d})", .{
                                subject.name_slice(), subject.identity.pid,
                            });
                            return;
                        }
                    }
                    var group = Group{
                        .members = .empty,
                        .notification_id = 0,
                        .request = 0,
                        .ask_due_ms = 0,
                        .text_stale = false,
                        .asked_unstopped = false,
                    };
                    group.members.push(member);
                    restored_ids[daemon.groups.count] = notification_id;
                    daemon.groups.push(group);
                    log.info("still paused from before: {s} (PID {d})", .{
                        subject.name_slice(), subject.identity.pid,
                    });
                },
            }
        }

        fn spare_restore(daemon: *Daemon, entry: *const Process) void {
            assert(entry.identity.pid > 0);
            assert(entry.name_length > 0);
            if (!effects.process_admitted(daemon.context, entry.identity)) return;
            if (daemon.member_find_identity(entry.identity)) return; // Paused, which wins.
            if (effects.process_state(daemon.context, entry.identity) == .gone) return;
            daemon.spare(entry);
            assert(!daemon.member_find_identity(entry.identity));
        }

        fn spare(daemon: *Daemon, entry: *const Process) void {
            assert(entry.identity.pid > 0);
            assert(entry.name_length > 0);
            if (daemon.spared_find(entry.identity)) |index| {
                daemon.spared.get(index).* = entry.*;
                daemon.state_dirty = true;
                return;
            }
            if (daemon.spared.full()) _ = daemon.spared.ordered_remove(0);
            daemon.spared.push(entry.*);
            daemon.state_dirty = true;
            assert(daemon.spared_find(entry.identity) != null);
        }

        fn spared_find(daemon: *const Daemon, identity: Identity) ?u32 {
            assert(identity.pid > 0);
            for (daemon.spared.slice(), 0..) |*entry, index| {
                if (entry.identity.eql(identity)) return @intCast(index);
            }
            return null;
        }

        fn spared_remove(daemon: *Daemon, identity: Identity) void {
            assert(identity.pid > 0);
            const index = daemon.spared_find(identity) orelse return;
            _ = daemon.spared.ordered_remove(index);
            daemon.state_dirty = true;
            assert(daemon.spared_find(identity) == null);
        }

        fn group_find_request(daemon: *const Daemon, request: u64) ?u32 {
            assert(request > 0);
            for (daemon.groups.slice(), 0..) |*group, index| {
                if (group.request == request) return @intCast(index);
            }
            return null;
        }

        fn group_find_notification(daemon: *const Daemon, notification_id: u32) ?u32 {
            assert(notification_id > 0);
            for (daemon.groups.slice(), 0..) |*group, index| {
                if (group.notification_id == notification_id) return @intCast(index);
            }
            return null;
        }

        fn member_find_identity(daemon: *const Daemon, identity: Identity) bool {
            assert(identity.pid > 0);
            for (daemon.groups.slice()) |*group| {
                for (group.members.slice()) |*member| {
                    if (member.process.identity.eql(identity)) return true;
                }
            }
            return false;
        }
    };
}

fn notification_id_seen(records: []const state_file.Record, notification_id: u32) bool {
    assert(notification_id > 0);
    for (records) |*record| {
        switch (record.*) {
            .paused => |paused| if (paused.notification_id == notification_id) return true,
            .spared => {},
        }
    }
    return false;
}
