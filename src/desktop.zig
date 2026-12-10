//! The real system, as the daemon's context: /proc, signals, the notification server and the
//! system monitor. CachyOS and Arch Linux with KDE Plasma come first, which shows in the
//! system monitor's command, and in the monitor's name among the protected processes.
//!
//! The bus callbacks run inside a wait, and record events, which the next tick applies. They
//! act on nothing: they only keep the client's own books, the slot of a call answered and the
//! owner of the server's name, so that the client can tell the next reply's server.

const std = @import("std");
const assert = std.debug.assert;
const linux = std.os.linux;

const BoundedArrayType = @import("stdx/bounded_array.zig").BoundedArrayType;
const clock = @import("linux/clock.zig");
const config = @import("config.zig");
const EffectsType = @import("daemon.zig").EffectsType;
const Event = @import("event.zig").Event;
const log = @import("log.zig");
const notifications = @import("dbus/notifications.zig");
const policy = @import("policy.zig");
const process = @import("linux/process.zig");
const process_describe = @import("linux/process_describe.zig");
const process_scan = @import("linux/process_scan.zig");
const procfs = @import("linux/procfs.zig");
const question = @import("question.zig");

/// The most waits for messages in one interval, after which the desktop rests out the interval.
const wait_wakes_max = 16;

/// Plasma's system monitor, the program that the question's third button opens.
const monitor_program = "plasma-systemmonitor";

/// The system monitor, started by the user manager as a service of its own under app.slice: it
/// outlives a restart of poomd, its memory is not counted as poomd's, and it takes none of poomd's
/// limits, such as its system call filter. Only systemd-run, which returns once the service
/// started, is poomd's child.
const monitor_argv = [_:null]?[*:0]const u8{
    "systemd-run",
    "--user",
    "--quiet",
    "--collect",
    "--slice=app.slice",
    "--",
    monitor_program,
};

comptime {
    // The kernel names a process after its program's file, cut to 15 characters. That name is the
    // one policy protects, or poomd could pause the monitor it opened for the user.
    const program_name = std.fs.path.basename(monitor_program);
    const name_kernel = program_name[0..@min(program_name.len, procfs.name_length_max)];
    if (!std.mem.eql(u8, name_kernel, policy.name_monitor)) {
        @compileError("policy.name_monitor must be \"" ++ name_kernel ++ "\", the name the " ++
            "kernel gives " ++ monitor_program);
    }
}

/// The question's buttons, keyed by the answers' names, for one process and for a group.
const actions_single = actions_from(&question.choices_single);
const actions_group = actions_from(&question.choices_group);

fn actions_from(comptime choices: []const question.Choice) [choices.len]notifications.Action {
    var result: [choices.len]notifications.Action = undefined;
    for (choices, &result) |choice, *action| {
        action.* = .{ .key = @tagName(choice.answer), .label = choice.label };
    }
    return result;
}

/// Where the user manager keeps a slice of the user's: the format's text, twice the 10 digits
/// of the largest uid, and the longest slice.
const cgroup_format = "/user.slice/user-{d}.slice/user@{d}.service/{s}/";
const cgroup_length_max = cgroup_length_max: {
    var slice_length_max = 0;
    for (policy.slices_admitted) |slice| slice_length_max = @max(slice_length_max, slice.len);
    break :cgroup_length_max cgroup_format.len - "{d}{d}{s}".len + 2 * 10 + slice_length_max;
};

comptime {
    assert(actions_single.len <= notifications.actions_max);
    assert(actions_group.len <= notifications.actions_max);
    assert(std.math.maxInt(linux.uid_t) == 4294967295); // 10 digits, as cgroup_length_max assumes.
}

pub const Desktop = struct {
    client: notifications.Client,
    filter: process_scan.Filter,
    /// Every message a wait handles runs one callback at most, which records one event at most.
    events: BoundedArrayType(Event, wait_wakes_max * notifications.wait_messages_max),
    cgroups: [policy.slices_admitted.len][]const u8,
    cgroup_buffers: [policy.slices_admitted.len][cgroup_length_max]u8,
    /// Value of HOME at startup, for shortening working directories to "~".
    home: ?[]const u8,
    describe_buffers: [question.members_max]process_describe.Buffers,
    question_buffers: question.Buffers,
    note_buffers: question.NoteBuffers,

    pub const effects = EffectsType(Desktop){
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

    /// Initializes the desktop in place: its filter points into its own fields.
    pub fn init(desktop: *Desktop, client: notifications.Client, cgroup_required: []const u8) void {
        assert(client.pending.count == 0);
        for (client.match_slots) |slot| assert(slot == null);
        const uid = linux.getuid();
        for (
            policy.slices_admitted,
            &desktop.cgroup_buffers,
            &desktop.cgroups,
        ) |slice, *buffer, *cgroup| {
            cgroup.* = std.fmt.bufPrint(buffer, cgroup_format, .{ uid, uid, slice }) catch
                unreachable;
        }
        desktop.client = client;
        desktop.events = .empty;
        desktop.home = if (std.c.getenv("HOME")) |value| std.mem.span(value) else null;
        desktop.filter = .{
            .uid = uid,
            .pid_own = linux.getpid(),
            .cgroups_admitted = &desktop.cgroups,
            .names_protected = &policy.names_protected,
            .cgroup_required = cgroup_required,
        };
        assert(desktop.filter.pid_own > 0);
        assert(desktop.filter.cgroups_admitted.len == policy.slices_admitted.len);
    }

    /// Releases the bus connection and every owned sd-bus slot.
    pub fn deinit(desktop: *Desktop) void {
        desktop.client.deinit();
    }

    /// Routes the notification server's signals to this desktop's callbacks.
    pub fn subscribe(desktop: *Desktop) bool {
        assert(desktop.events.count == 0); // Once, at startup, before any event.
        return desktop.client.subscribe(
            desktop,
            notify_action_callback,
            notify_closed_callback,
            notify_owner_callback,
        );
    }

    /// Handles bus messages until `deadline_ms`; when messages keep coming, rests out the
    /// interval after `wait_wakes_max` of them, so that the pace stays poomd's own. A tick that
    /// overran the deadline still gets one pass over the messages that came meanwhile.
    pub fn wait_until(desktop: *Desktop, deadline_ms: u64) notifications.Wait {
        assert(deadline_ms > 0);
        assert(desktop.events.count == 0);
        for (0..wait_wakes_max) |_| {
            const now_ms = clock.monotonic_ms();
            const remaining_ms = if (now_ms < deadline_ms) deadline_ms - now_ms else 0;
            // The deadline is at most one interval away, which keeps the wait within its bounds.
            assert(remaining_ms <= config.interval_ms_max);
            const wait = desktop.client.wait(@intCast(remaining_ms));
            if (wait == .disconnected) return .disconnected;
            if (clock.monotonic_ms() >= deadline_ms) return .connected;
        }
        const now_ms = clock.monotonic_ms();
        if (now_ms < deadline_ms) {
            const slept = clock.sleep_ms(deadline_ms - now_ms);
            if (!slept) log.info("could not rest out the interval", .{});
        }
        return .connected;
    }

    /// Shows a notification without buttons, and waits until the server took it: for the last
    /// words before exiting.
    pub fn tell(desktop: *Desktop, summary: [:0]const u8, body: [:0]const u8) void {
        assert(summary.len > 0);
        assert(body.len > 0);
        const notification = notifications.Notification{
            .application = "poomd",
            .replaces_id = 0,
            .icon = "dialog-error",
            .summary = summary,
            .body = body,
            .actions = &.{},
            .urgency = .critical,
            .expire_timeout_ms = 0,
        };
        if (desktop.client.notify_call(&notification) == null) {
            log.info("could not tell the user: {s}", .{summary});
        }
    }

    fn memory_read(_: *Desktop) ?procfs.Memory {
        const memory = procfs.memory_read() orelse return null;
        assert(memory.ram_bytes_available <= memory.ram_bytes_total);
        return memory;
    }

    fn processes_scan(desktop: *Desktop, table: []process_scan.Process) u32 {
        assert(table.len > 0);
        const count = process_scan.scan(&desktop.filter, table);
        assert(count <= table.len);
        return count;
    }

    fn process_state(desktop: *Desktop, identity: process.Identity) process.State {
        assert(identity.pid > 0);
        assert(identity.pid != desktop.filter.pid_own); // poomd never watches itself.
        return process.state_of(identity);
    }

    fn process_size(desktop: *Desktop, identity: process.Identity) ?u64 {
        assert(identity.pid > 0);
        assert(identity.pid != desktop.filter.pid_own);
        return process.size_of(identity);
    }

    /// The identity comes from the state file, and may name poomd itself, which the filter
    /// never admits.
    fn process_admitted(desktop: *Desktop, identity: process.Identity) bool {
        assert(identity.pid > 0);
        const admitted = process_scan.admitted(&desktop.filter, identity);
        if (admitted) assert(identity.pid != desktop.filter.pid_own);
        return admitted;
    }

    fn process_signal(
        desktop: *Desktop,
        identity: process.Identity,
        signal: process.Signal,
    ) bool {
        assert(identity.pid > 1); // Never init: it lives outside every slice poomd admits.
        assert(identity.pid != desktop.filter.pid_own);
        return process.signal_send(identity, signal);
    }

    fn question_send(
        desktop: *Desktop,
        subjects: []const question.Subject,
        memory: ?procfs.Memory,
        replaces_id: u32,
    ) ?u64 {
        assert(subjects.len > 0);
        assert(subjects.len <= question.members_max);
        for (subjects) |*subject| {
            assert(subject.process.identity.pid != desktop.filter.pid_own);
            assert(subject.process.name_length > 0);
        }
        var descriptions: [question.members_max]question.Description = undefined;
        for (
            subjects,
            descriptions[0..subjects.len],
            desktop.describe_buffers[0..subjects.len],
        ) |*subject, *description, *buffers| {
            description.* = process_describe.describe(subject.process.identity, .{
                .stopped = subject.stopped_seen,
                .home = desktop.home,
                .cgroups_admitted = desktop.filter.cgroups_admitted,
            }, buffers);
        }
        const text = question.text_write(
            subjects,
            descriptions[0..subjects.len],
            memory,
            &desktop.question_buffers,
        );
        const menu: []const notifications.Action = if (subjects.len == 1)
            &actions_single
        else
            &actions_group;
        const notification = notifications.Notification{
            .application = "poomd",
            .replaces_id = replaces_id,
            .icon = "dialog-warning",
            .summary = text.summary,
            .body = text.body,
            .actions = menu,
            .urgency = .critical,
            .expire_timeout_ms = 0,
        };
        const callback = notify_reply_callback;
        const request = desktop.client.notify_send(&notification, desktop, callback) orelse
            return null;
        assert(request > 0); // The client counts requests from 1.
        return request;
    }

    fn question_close(desktop: *Desktop, notification_id: u32) void {
        assert(notification_id > 0); // The server reserves 0 for none.
        if (!desktop.client.close_send(notification_id)) {
            log.info("could not close notification {d}", .{notification_id});
        }
    }

    fn note_send(desktop: *Desktop, note: *const question.Note) void {
        var described = note.*;
        var descriptions: [question.members_max]question.Description = undefined;
        if (note.* == .watched) {
            assert(note.watched.descriptions.len == 0);
            const subjects = note.watched.subjects;
            assert(subjects.len > 0);
            assert(subjects.len <= question.members_max);
            for (
                subjects,
                descriptions[0..subjects.len],
                desktop.describe_buffers[0..subjects.len],
            ) |*subject, *description, *buffers| {
                assert(!subject.stopped_seen); // Watch-only never reads cmdline on running tasks.
                description.* = process_describe.describe(subject.process.identity, .{
                    .stopped = false,
                    .home = desktop.home,
                    .cgroups_admitted = desktop.filter.cgroups_admitted,
                }, buffers);
            }
            described.watched.descriptions = descriptions[0..subjects.len];
        }
        const text = question.note_write(&described, &desktop.note_buffers);
        assert(text.summary.len > 0);
        assert(text.body.len > 0);
        const notification = notifications.Notification{
            .application = "poomd",
            .replaces_id = 0,
            .icon = "dialog-information",
            .summary = text.summary,
            .body = text.body,
            .actions = &.{},
            .urgency = .normal,
            .expire_timeout_ms = -1,
        };
        if (!desktop.client.notify_post(&notification)) {
            log.info("could not send note: {s}", .{text.summary});
        }
    }

    fn monitor_open(_: *Desktop) void {
        comptime assert(monitor_argv[0] != null);
        if (!process.spawn(&monitor_argv)) log.info("could not start " ++ monitor_program, .{});
    }

    fn event_record(userdata: ?*anyopaque, event: Event) void {
        assert(userdata != null); // Every subscription and call passes the desktop.
        const desktop: *Desktop = @ptrCast(@alignCast(userdata.?));
        desktop.events.push(event);
        assert(desktop.events.count > 0);
    }

    // The callbacks run inside sd_bus_process, during a wait: each records what it saw, and
    // keeps the client's books, but acts on nothing.

    fn notify_reply_callback(
        message: ?*notifications.Message,
        userdata: ?*anyopaque,
        _: ?*notifications.Error,
    ) callconv(.c) c_int {
        assert(userdata != null);
        const desktop: *Desktop = @ptrCast(@alignCast(userdata.?));
        const reply = desktop.client.reply_take(message) orelse return 0;
        assert(reply.request > 0);
        event_record(userdata, .{ .notify_reply = .{
            .request = reply.request,
            .notification_id = reply.notification_id,
            .from_owner = reply.from_owner,
        } });
        return 0;
    }

    fn notify_action_callback(
        message: ?*notifications.Message,
        userdata: ?*anyopaque,
        _: ?*notifications.Error,
    ) callconv(.c) c_int {
        assert(userdata != null);
        const desktop: *Desktop = @ptrCast(@alignCast(userdata.?));
        const signal = message orelse return 0;
        // A press sent to poomd alone by another client would otherwise answer the question.
        if (!desktop.client.signal_from_owner(signal)) {
            log.info("ignoring a button press that the notification server did not send", .{});
            return 0;
        }
        const invoked = notifications.action_read(signal) orelse return 0;
        assert(invoked.notification_id > 0);
        // Another key, such as the server's "default", is no answer.
        const answer = question.answer_parse(invoked.key) orelse return 0;
        event_record(userdata, .{ .action = .{
            .notification_id = invoked.notification_id,
            .answer = answer,
        } });
        return 0;
    }

    fn notify_closed_callback(
        message: ?*notifications.Message,
        userdata: ?*anyopaque,
        _: ?*notifications.Error,
    ) callconv(.c) c_int {
        assert(userdata != null);
        const desktop: *Desktop = @ptrCast(@alignCast(userdata.?));
        const signal = message orelse return 0;
        if (!desktop.client.signal_from_owner(signal)) return 0;
        const notification_id = notifications.closed_read(signal) orelse return 0;
        assert(notification_id > 0);
        event_record(userdata, .{ .closed = .{ .notification_id = notification_id } });
        return 0;
    }

    fn notify_owner_callback(
        message: ?*notifications.Message,
        userdata: ?*anyopaque,
        _: ?*notifications.Error,
    ) callconv(.c) c_int {
        assert(userdata != null);
        const desktop: *Desktop = @ptrCast(@alignCast(userdata.?));
        const signal = message orelse return 0;
        // Another client could otherwise name any owner, and have every reply ignored.
        if (!notifications.signal_from_bus(signal)) return 0;
        const change = notifications.owner_change_read(signal);
        desktop.client.owner_follow(change);
        // Unread, the change counts as a server leaving: a question asked twice is the lesser
        // harm than one that no server will answer.
        const owner_left = if (change) |known| known.owner_left else true;
        event_record(userdata, .{ .server_change = .{ .owner_left = owner_left } });
        return 0;
    }
};
