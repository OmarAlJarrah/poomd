//! A stand-in notification server for the integration tests, on a private bus. It owns
//! org.freedesktop.Notifications, answers GetServerInformation, Notify and CloseNotification, and
//! presses a button itself: ActionInvoked, with the key it was given, `press_after_ms` after it
//! answered Notify. It answers Notify `reply_delay_ms` late, which may be longer than any call's
//! timeout, to show that poomd waits for no reply.
//!
//! It never takes the name from a server that owns it, so on a desktop's own bus it stops at once
//! while the desktop's server runs. It cannot tell that bus from a private one while the server is
//! down, or not yet started by D-Bus activation: point DBUS_SESSION_BUS_ADDRESS at a private bus
//! first.

const std = @import("std");
const assert = std.debug.assert;
const builtin = @import("builtin");

const clock = @import("linux/clock.zig");
const sd_bus = @import("dbus/sd_bus.zig");
const Message = sd_bus.Message;

pub fn main(init: std.process.Init.Minimal) u8 {
    const settings = settings_parse(init.args.vector) orelse {
        std.debug.print(usage, .{});
        return @backingInt(Exit.usage);
    };
    var bus_opened: ?*sd_bus.Bus = null;
    const opened = sd_bus.sd_bus_open_user(&bus_opened);
    if (opened < 0) {
        info("could not connect to the session bus (errno {d}): start a private bus, and point " ++
            "DBUS_SESSION_BUS_ADDRESS at it", .{-opened});
        return @backingInt(Exit.bus_missing);
    }
    const bus = bus_opened.?;
    defer _ = sd_bus.sd_bus_flush_close_unref(bus);
    const requested = sd_bus.sd_bus_request_name(bus, bus_name, 0);
    if (requested < 0) {
        // Without SD_BUS_NAME_QUEUE, EEXIST says that another connection owns the name; any
        // other error is the bus refusing it, as its policy may.
        if (requested == -@as(c_int, @backingInt(std.os.linux.E.EXIST))) {
            info("{s} is taken: point DBUS_SESSION_BUS_ADDRESS at a private bus", .{bus_name});
            return @backingInt(Exit.name_taken);
        }
        info("could not own {s} (errno {d})", .{ bus_name, -requested });
        return @backingInt(Exit.name_refused);
    }
    assert(settings.reply_delay_ms <= delay_ms_max);
    server_one = .{
        .bus = bus,
        .settings = settings,
        .notification_id_last = 0,
        .schedule = .empty,
    };
    defer server_one.schedule.deinit();
    const added = sd_bus.sd_bus_add_object(bus, null, object_path, method_callback, &server_one);
    if (added < 0) {
        info("could not serve {s} (errno {d})", .{ object_path, -added });
        return @backingInt(Exit.object_refused);
    }
    info("serving {s}", .{bus_name});

    for (0..lifetime_ms / wait_ms) |_| {
        if (!messages_process(bus)) return @backingInt(Exit.disconnected);
        const now_ms = clock.monotonic_ms();
        for (0..due_max) |_| {
            const due = server_one.schedule.take_due(now_ms) orelse break;
            if (due.call) |call| {
                server_one.reply(call, due.notification_id, due.has_actions, now_ms);
            } else {
                server_one.press(due.notification_id);
            }
        }
        if (sd_bus.sd_bus_flush(bus) < 0) return @backingInt(Exit.disconnected);
        if (sd_bus.sd_bus_wait(bus, wait_ms * std.time.us_per_ms) < 0) {
            if (sd_bus.sd_bus_is_ready(bus) <= 0) return @backingInt(Exit.disconnected);
        }
    }
    return @backingInt(Exit.done);
}

const usage =
    \\usage: integration-notifications KEY REPLY_DELAY_MS PRESS_AFTER_MS
    \\Serves org.freedesktop.Notifications on DBUS_SESSION_BUS_ADDRESS. It answers each Notify
    \\REPLY_DELAY_MS late, then presses the button KEY (quit, resume or monitor) PRESS_AFTER_MS
    \\after that; KEY "none" presses nothing.
    \\
;

const bus_name = "org.freedesktop.Notifications";
const object_path = "/org/freedesktop/Notifications";
const interface = bus_name;
/// NotificationClosed reasons, as the freedesktop specification numbers them.
const closed_by_dismissal = 2;
const closed_by_call = 3;
const delay_ms_max = 10 * 60 * std.time.ms_per_s;
const key_length_max = 32;
const actions_strings_max = 32;
const actions_log_max = 256;
const due_max = 16;
/// How long it waits for a message before it looks at what is due: how late a reply or a press
/// may be.
const wait_ms = 20;
const lifetime_ms = 60 * 60 * std.time.ms_per_s;
/// The messages that one wait handles at most.
const messages_per_wait_max = 64;

const Settings = struct {
    /// The button to press, or null for none.
    key: ?[*:0]const u8,
    reply_delay_ms: u32,
    press_after_ms: u32,
};

/// A reply to a Notify call, or a press of a notification's button, due at a time.
const Due = struct {
    notification_id: u32,
    due_ms: u64,
    /// The Notify call to reply to, held by a reference; null for a press.
    call: ?*Message,
    /// Whether the Notify call offered actions, so a press may follow its reply.
    has_actions: bool,
};

const Schedule = struct {
    entries: [due_max]Due,
    count: u32,

    const empty = Schedule{ .entries = undefined, .count = 0 };

    /// False when the schedule is full.
    fn add(schedule: *Schedule, due: Due) bool {
        assert(schedule.count <= due_max);
        assert(due.notification_id > 0);
        if (schedule.count == due_max) return false;
        schedule.entries[schedule.count] = due;
        schedule.count += 1;
        return true;
    }

    /// Takes an entry due by `now_ms`, if there is one.
    fn take_due(schedule: *Schedule, now_ms: u64) ?Due {
        assert(schedule.count <= due_max);
        for (schedule.entries[0..schedule.count], 0..) |due, index| {
            if (due.due_ms > now_ms) continue;
            assert(schedule.count > 0);
            schedule.count -= 1;
            schedule.entries[index] = schedule.entries[schedule.count];
            return due;
        }
        return null;
    }

    /// Drops the presses for a notification that was closed; its reply stays due.
    fn presses_cancel(schedule: *Schedule, notification_id: u32) void {
        assert(notification_id > 0);
        var index: u32 = 0;
        for (0..due_max) |_| {
            if (index >= schedule.count) break;
            const due = schedule.entries[index];
            if (due.call == null and due.notification_id == notification_id) {
                schedule.count -= 1;
                schedule.entries[index] = schedule.entries[schedule.count];
            } else {
                index += 1;
            }
        }
        assert(index == schedule.count);
    }

    /// Releases every pending Notify call reference still held when the server stops.
    fn deinit(schedule: *Schedule) void {
        assert(schedule.count <= due_max);
        for (schedule.entries[0..schedule.count]) |due| {
            if (due.call) |call| _ = sd_bus.sd_bus_message_unref(call);
        }
        schedule.count = 0;
        assert(schedule.count == 0);
    }
};

const Server = struct {
    bus: *sd_bus.Bus,
    settings: Settings,
    notification_id_last: u32,
    schedule: Schedule,

    fn notify(server: *Server, call: *Message) c_int {
        var app: [*:0]const u8 = undefined;
        var replaces_id: c_uint = 0;
        var icon: [*:0]const u8 = undefined;
        var summary: [*:0]const u8 = undefined;
        var body: [*:0]const u8 = undefined;
        const read = sd_bus.sd_bus_message_read(
            call,
            "susss",
            &app,
            &replaces_id,
            &icon,
            &summary,
            &body,
        );
        if (read <= 0) return read_error(read);
        var actions_buffer: [actions_log_max]u8 = undefined;
        const actions = actions_read(call, &actions_buffer) orelse return read_error(0);

        const notification_id: u32 = if (replaces_id > 0) id: {
            server.schedule.presses_cancel(replaces_id);
            break :id replaces_id;
        } else id: {
            if (server.notification_id_last == std.math.maxInt(u32)) return read_error(0);
            server.notification_id_last += 1;
            break :id server.notification_id_last;
        };
        assert(notification_id > 0); // 0 is no notification, as replaces_id says.
        assert(server.schedule.count <= due_max);
        info("Notify {d} (replaces {d}, actions [{s}]): {s} | {s}", .{
            notification_id, replaces_id, actions.text, summary, body,
        });
        if (sd_bus.sd_bus_message_get_expect_reply(call) == 0) return 1;

        const due = Due{
            .notification_id = notification_id,
            .due_ms = clock.monotonic_ms() + server.settings.reply_delay_ms,
            .call = call,
            .has_actions = actions.count > 0,
        };
        if (!server.schedule.add(due)) {
            info("Notify {d}: too many pending; answered at once", .{notification_id});
            const id: c_uint = notification_id;
            return reply_handled(sd_bus.sd_bus_reply_method_return(call, "u", id));
        }
        const held = sd_bus.sd_bus_message_ref(call); // Released once it is answered.
        assert(held == call);
        return 1;
    }

    fn close(server: *Server, call: *Message) c_int {
        var notification_id: c_uint = 0;
        const read = sd_bus.sd_bus_message_read(call, "u", &notification_id);
        if (read <= 0) return read_error(read);
        const count_before = server.schedule.count;
        if (notification_id > 0) server.schedule.presses_cancel(notification_id);
        assert(server.schedule.count <= count_before);
        info("CloseNotification {d}", .{notification_id});

        const replied = sd_bus.sd_bus_reply_method_return(call, null);
        if (replied < 0) return replied;
        const reason: c_uint = closed_by_call;
        const id: c_uint = notification_id;
        const member = "NotificationClosed";
        const emitted = sd_bus.sd_bus_emit_signal(
            server.bus,
            object_path,
            interface,
            member,
            "uu",
            id,
            reason,
        );
        // The call is answered. A failure here returned to sd-bus would answer it a second time,
        // with an error, so it is only logged.
        if (emitted < 0) info("could not emit {s} for {d} (errno {d})", .{ member, id, -emitted });
        return 1;
    }

    /// Answers a Notify call that is due, then schedules its press when it offered actions.
    fn reply(
        server: *Server,
        call: *Message,
        notification_id: u32,
        has_actions: bool,
        now_ms: u64,
    ) void {
        assert(notification_id > 0);
        defer _ = sd_bus.sd_bus_message_unref(call);
        const id: c_uint = notification_id;
        if (sd_bus.sd_bus_reply_method_return(call, "u", id) < 0) {
            info("could not answer Notify {d}", .{notification_id});
            return;
        }
        info("answered Notify {d}", .{notification_id});
        if (!has_actions) return;
        if (server.settings.key == null) return;
        const press_due = Due{
            .notification_id = notification_id,
            .due_ms = now_ms + server.settings.press_after_ms,
            .call = null,
            .has_actions = true,
        };
        if (!server.schedule.add(press_due)) {
            info("too many pending: no press on {d}", .{notification_id});
        }
    }

    fn press(server: *Server, notification_id: u32) void {
        assert(notification_id > 0);
        const key = server.settings.key orelse unreachable; // Only a key schedules a press.
        const id: c_uint = notification_id;
        assert(std.mem.span(key).len <= key_length_max); // As settings_parse admitted it.
        const member = "ActionInvoked";
        const sent = sd_bus.sd_bus_emit_signal(
            server.bus,
            object_path,
            interface,
            member,
            "us",
            id,
            key,
        );
        if (sent < 0) {
            info("could not press {s} on {d}", .{ key, notification_id });
            return;
        }
        info("pressed {s} on {d}", .{ key, notification_id });
        // Plasma closes the notification after a button press; emit NotificationClosed too.
        const closed = sd_bus.sd_bus_emit_signal(
            server.bus,
            object_path,
            interface,
            "NotificationClosed",
            "uu",
            id,
            @as(c_uint, closed_by_dismissal),
        );
        if (closed < 0) info("could not emit NotificationClosed for {d}", .{notification_id});
    }
};

/// The one server, which the bus's callback reaches through its userdata.
var server_one: Server = undefined;

const Exit = enum(u8) {
    done = 0,
    usage = 2,
    bus_missing = 3,
    name_taken = 4,
    disconnected = 5,
    name_refused = 6,
    object_refused = 7,
};

/// Handles the messages that have come, at most `messages_per_wait_max`; false when the bus is
/// gone.
fn messages_process(bus: *sd_bus.Bus) bool {
    for (0..messages_per_wait_max) |_| {
        const processed = sd_bus.sd_bus_process(bus, null);
        if (processed < 0) return false;
        if (processed == 0) return true;
    }
    return true; // The rest waits for the next round.
}

fn method_callback(
    message: ?*Message,
    userdata: ?*anyopaque,
    _: ?*sd_bus.Error,
) callconv(.c) c_int {
    const call = message orelse return 0;
    const server: *Server = @ptrCast(@alignCast(userdata orelse return 0));
    assert(server == &server_one);
    if (method_is(call, "GetServerInformation")) {
        const fields = [4][*:0]const u8{ "integration-notifications", "poomd", "1", "1.2" };
        const types = "ssss";
        const replied = sd_bus.sd_bus_reply_method_return(
            call,
            types,
            fields[0],
            fields[1],
            fields[2],
            fields[3],
        );
        return reply_handled(replied);
    }
    if (method_is(call, "Notify")) return server.notify(call);
    if (method_is(call, "CloseNotification")) return server.close(call);
    return 0; // Not one it serves: sd-bus answers that the method is unknown.
}

/// Reads the Notify actions string array into a comma-separated summary for the log.
fn actions_read(
    call: *Message,
    buffer: *[actions_log_max]u8,
) ?struct { count: u32, text: []const u8 } {
    if (sd_bus.sd_bus_message_enter_container(call, 'a', "s") <= 0) return null;
    var count: u32 = 0;
    var length: usize = 0;
    var truncated = false;
    var ended = false;
    for (0..actions_strings_max + 1) |_| {
        var entry: [*:0]const u8 = undefined;
        const got = sd_bus.sd_bus_message_read_basic(call, 's', @ptrCast(&entry));
        if (got < 0) return null;
        if (got == 0) {
            ended = true;
            break;
        }
        if (count == actions_strings_max) return null; // Too many action strings.
        const text = std.mem.span(entry);
        const separator: []const u8 = if (count == 0) "" else if (count % 2 == 1) "=" else ", ";
        if (!truncated) {
            if (length + separator.len + text.len <= buffer.len) {
                @memcpy(buffer[length..][0..separator.len], separator);
                length += separator.len;
                @memcpy(buffer[length..][0..text.len], text);
                length += text.len;
            } else {
                truncated = true;
            }
        }
        count += 1;
    }
    if (!ended) return null;
    if (count % 2 != 0) return null; // Actions must be key/label pairs.
    if (sd_bus.sd_bus_message_exit_container(call) < 0) return null;
    assert(length <= buffer.len);
    assert(count <= actions_strings_max);
    return .{ .count = count / 2, .text = buffer[0..length] };
}

fn read_error(read: c_int) c_int {
    assert(read <= 0);
    return if (read < 0) read else -@as(c_int, @backingInt(std.os.linux.E.INVAL));
}

fn reply_handled(replied: c_int) c_int {
    return if (replied < 0) replied else 1;
}

fn method_is(call: *Message, comptime member: [:0]const u8) bool {
    return sd_bus.sd_bus_message_is_method_call(call, interface, member) > 0;
}

/// Its settings from its arguments, or null when one is missing or out of range.
fn settings_parse(argv: []const [*:0]const u8) ?Settings {
    if (argv.len != 4) return null;
    const key = std.mem.span(argv[1]);
    if (key.len == 0) return null;
    if (key.len > key_length_max) return null;
    const settings = Settings{
        .key = if (std.mem.eql(u8, key, "none")) null else argv[1],
        .reply_delay_ms = delay_parse(argv[2]) orelse return null,
        .press_after_ms = delay_parse(argv[3]) orelse return null,
    };
    assert(settings.reply_delay_ms <= delay_ms_max);
    assert(settings.press_after_ms <= delay_ms_max);
    return settings;
}

/// A delay from 0 to `delay_ms_max`, or null.
fn delay_parse(text: [*:0]const u8) ?u32 {
    const value = std.fmt.parseInt(u32, std.mem.span(text), 10) catch return null;
    if (value > delay_ms_max) return null;
    assert(value <= delay_ms_max);
    return value;
}

fn info(comptime format: []const u8, args: anytype) void {
    comptime assert(format[format.len - 1] != '\n'); // The newline is added here.
    if (builtin.is_test) return;
    std.debug.print("integration-notifications: " ++ format ++ "\n", args);
}

test settings_parse {
    // A key and two delays, each from 0 to ten minutes; "none" presses nothing.
    const settings = settings_parse(&.{ "server", "quit", "0", "3000" }).?;
    try std.testing.expectEqualStrings("quit", std.mem.span(settings.key.?));
    try std.testing.expectEqual(0, settings.reply_delay_ms);
    try std.testing.expectEqual(3000, settings.press_after_ms);
    try std.testing.expectEqual(null, settings_parse(&.{ "server", "none", "30000", "0" }).?.key);
    try std.testing.expect(settings_parse(&.{ "server", "resume", "600000", "600000" }) != null);
    try std.testing.expectEqual(null, settings_parse(&.{ "server", "resume", "600001", "0" }));
    try std.testing.expectEqual(null, settings_parse(&.{ "server", "", "0", "0" }));
    try std.testing.expectEqual(null, settings_parse(&.{ "server", "quit", "-1", "0" }));
    try std.testing.expectEqual(null, settings_parse(&.{ "server", "quit", "0" }));
}

test Schedule {
    // Entries come out once due, in any order, and a closed notification loses its presses but
    // keeps its reply; a full schedule refuses more.
    var schedule = Schedule.empty;
    try std.testing.expect(schedule.add(.{
        .notification_id = 1,
        .due_ms = 100,
        .call = null,
        .has_actions = true,
    }));
    try std.testing.expect(schedule.add(.{
        .notification_id = 2,
        .due_ms = 50,
        .call = null,
        .has_actions = true,
    }));
    try std.testing.expectEqual(null, schedule.take_due(49));
    try std.testing.expectEqual(2, schedule.take_due(50).?.notification_id);
    try std.testing.expectEqual(null, schedule.take_due(99));
    try std.testing.expectEqual(1, schedule.take_due(1000).?.notification_id);
    try std.testing.expectEqual(0, schedule.count);

    const call: *Message = @ptrFromInt(0x1000); // Never followed: the schedule only keeps it.
    try std.testing.expect(schedule.add(.{
        .notification_id = 3,
        .due_ms = 10,
        .call = call,
        .has_actions = true,
    }));
    try std.testing.expect(schedule.add(.{
        .notification_id = 3,
        .due_ms = 20,
        .call = null,
        .has_actions = true,
    }));
    try std.testing.expect(schedule.add(.{
        .notification_id = 4,
        .due_ms = 20,
        .call = null,
        .has_actions = false,
    }));
    schedule.presses_cancel(3);
    try std.testing.expectEqual(2, schedule.count);
    try std.testing.expectEqual(call, schedule.take_due(10).?.call.?);
    try std.testing.expectEqual(4, schedule.take_due(20).?.notification_id);

    for (0..due_max) |index| {
        const id: u32 = @intCast(index + 1);
        try std.testing.expect(schedule.add(.{
            .notification_id = id,
            .due_ms = 0,
            .call = null,
            .has_actions = true,
        }));
    }
    try std.testing.expect(!schedule.add(.{
        .notification_id = 99,
        .due_ms = 0,
        .call = null,
        .has_actions = true,
    }));
    schedule.deinit();
    try std.testing.expectEqual(0, schedule.count);
}
