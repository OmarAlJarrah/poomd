//! A client of the desktop's notification server (org.freedesktop.Notifications), over sd-bus.
//!
//! A notification is sent asynchronously: its ID comes back through a callback, matched to the
//! call by the call's cookie, as the server's signals do. Only `server_check` and `notify_call`
//! wait for a reply, for use at startup and before exiting.

const std = @import("std");
const assert = std.debug.assert;

const BoundedArrayType = @import("../stdx/bounded_array.zig").BoundedArrayType;
const sd_bus = @import("sd_bus.zig");

pub const Callback = sd_bus.Callback;
pub const Error = sd_bus.Error;
pub const Message = sd_bus.Message;

pub const Urgency = enum(u8) { low = 0, normal = 1, critical = 2 };

/// A button, by the key the server reports when it is pressed, and its label.
pub const Action = struct {
    key: [:0]const u8,
    label: [:0]const u8,
};

pub const Notification = struct {
    application: [:0]const u8,
    /// The notification this one rewrites in place, or 0 for a new one.
    replaces_id: u32,
    icon: [:0]const u8,
    summary: [:0]const u8,
    body: [:0]const u8,
    actions: []const Action,
    urgency: Urgency,
    /// -1 uses the server's default timeout; 0 keeps the notification until it is closed.
    expire_timeout_ms: i32,
};

pub const Wait = enum { connected, disconnected };

/// The server's answer to `notify_send`: the call it answers, and the ID, or null on an error.
pub const Reply = struct {
    cookie: u64,
    notification_id: ?u32,
};

pub const Invoked = struct {
    notification_id: u32,
    /// Valid only during the callback that read it.
    key: []const u8,
};

/// The most messages one `wait` handles, which bounds the callbacks a wait makes.
pub const wait_messages_max = 16;
pub const actions_max = 8;
/// The most unanswered Notify calls kept in flight at once, bounding libsystemd's C-heap slots
/// even if a broken notification server stops replying without leaving the bus.
pub const pending_max = 32;

const destination = "org.freedesktop.Notifications";
const object_path = "/org/freedesktop/Notifications";
const interface = "org.freedesktop.Notifications";

/// The server's signals, from the server alone: the bus delivers a broadcast under a rule with
/// a well-known sender only when that name's owner sent it. Without the sender, any client of
/// the bus, a sandboxed one included, could answer a question by broadcasting an ActionInvoked.
const match_action = "type='signal',sender='" ++ destination ++ "',interface='" ++ interface ++
    "',path='" ++ object_path ++ "',member='ActionInvoked'";
const match_closed = "type='signal',sender='" ++ destination ++ "',interface='" ++ interface ++
    "',path='" ++ object_path ++ "',member='NotificationClosed'";
/// The bus itself sends this, under its own name, when the notification server starts or stops.
const match_owner = "type='signal',sender='org.freedesktop.DBus',path='/org/freedesktop/DBus'," ++
    "interface='org.freedesktop.DBus',member='NameOwnerChanged',arg0='" ++ destination ++ "'";

comptime {
    assert(wait_messages_max > 0);
    assert(pending_max > 0);
}

/// No timeout for Notify: sd-bus drops a reply that comes after its call's timeout, but the
/// server shows the notification all the same, with buttons poomd would not know. A call that
/// never returns ends when the server leaves the bus, which replies with an error for it; its
/// slot is owned here and capped at `pending_max` so a hung server cannot leak unbounded slots.
const notify_timeout_us = std.math.maxInt(u64);

const Pending = struct {
    cookie: u64,
    slot: *sd_bus.Slot,
};

pub const Client = struct {
    bus: *sd_bus.Bus,
    call_timeout_us: u64,
    pending: BoundedArrayType(Pending, pending_max),
    match_slots: [3]?*sd_bus.Slot,

    /// Connects to the user's session bus; null when there is none.
    pub fn open(call_timeout_us: u64) ?Client {
        assert(call_timeout_us >= std.time.us_per_s);
        var bus_open: ?*sd_bus.Bus = null;
        if (sd_bus.sd_bus_open_user(&bus_open) < 0) return null;
        assert(bus_open != null); // sd-bus sets the bus whenever it succeeds.
        const bus = bus_open.?;
        if (sd_bus.sd_bus_set_method_call_timeout(bus, call_timeout_us) < 0) {
            _ = sd_bus.sd_bus_flush_close_unref(bus);
            return null;
        }
        return .{
            .bus = bus,
            .call_timeout_us = call_timeout_us,
            .pending = .empty,
            .match_slots = @splat(null),
        };
    }

    /// Releases every owned sd-bus slot and closes the bus connection.
    pub fn deinit(client: *Client) void {
        for (client.pending.slice()) |entry| {
            _ = sd_bus.sd_bus_slot_unref(entry.slot);
        }
        client.pending.clear();
        client.match_slots_clear();
        _ = sd_bus.sd_bus_flush_close_unref(client.bus);
        assert(client.pending.count == 0);
        for (client.match_slots) |slot| assert(slot == null);
    }

    /// Asks the server's name, which starts the server through D-Bus activation when it is not
    /// running yet, and exercises the whole call path once.
    pub fn server_check(client: *const Client) bool {
        var message_new: ?*Message = null;
        const created = sd_bus.sd_bus_message_new_method_call(
            client.bus,
            &message_new,
            destination,
            object_path,
            interface,
            "GetServerInformation",
        );
        if (created < 0) return false;
        const message = message_new.?;
        defer _ = sd_bus.sd_bus_message_unref(message);

        const reply = client.call(message) orelse return false;
        defer _ = sd_bus.sd_bus_message_unref(reply);
        var fields: [4][*:0]const u8 = undefined;
        const read = sd_bus.sd_bus_message_read(
            reply,
            "ssss",
            &fields[0],
            &fields[1],
            &fields[2],
            &fields[3],
        );
        return read > 0;
    }

    /// Sends a notification without waiting: returns the call's cookie, which the reply that
    /// `callback` receives names, or null when the call could not be sent or `pending` is full.
    pub fn notify_send(
        client: *Client,
        notification: *const Notification,
        userdata: ?*anyopaque,
        callback: Callback,
    ) ?u64 {
        if (client.pending.full()) return null;
        const message = client.notify_message(notification) orelse return null;
        defer _ = sd_bus.sd_bus_message_unref(message);

        var slot: ?*sd_bus.Slot = null;
        const sent = sd_bus.sd_bus_call_async(
            client.bus,
            &slot,
            message,
            callback,
            userdata,
            notify_timeout_us,
        );
        if (sent < 0) return null;
        const slot_held = slot.?;
        var cookie: u64 = 0;
        if (sd_bus.sd_bus_message_get_cookie(message, &cookie) < 0) {
            _ = sd_bus.sd_bus_slot_unref(slot_held);
            return null;
        }
        assert(cookie > 0); // Sending sealed the message, which gave it a cookie.
        client.pending.push(.{ .cookie = cookie, .slot = slot_held });
        return cookie;
    }

    /// Releases the sd-bus slot owned for an answered `notify_send` call.
    pub fn pending_finish(client: *Client, cookie: u64) void {
        assert(cookie > 0);
        for (client.pending.slice(), 0..) |entry, index| {
            if (entry.cookie != cookie) continue;
            const removed = client.pending.swap_remove(@intCast(index));
            _ = sd_bus.sd_bus_slot_unref(removed.slot);
            assert(removed.cookie == cookie);
            return;
        }
    }

    /// Sends a notification and asks for no reply: for an outcome or watch-only note.
    pub fn notify_post(client: *const Client, notification: *const Notification) bool {
        assert(notification.actions.len == 0);
        const message = client.notify_message(notification) orelse return false;
        defer _ = sd_bus.sd_bus_message_unref(message);
        // A null cookie marks the unsealed message NO_REPLY_EXPECTED so the server need not reply.
        return sd_bus.sd_bus_send(client.bus, message, null) >= 0;
    }

    /// Shows a notification and waits until the server took it, returning its ID: for the last
    /// words before exiting.
    pub fn notify_call(client: *const Client, notification: *const Notification) ?u32 {
        const message = client.notify_message(notification) orelse return null;
        defer _ = sd_bus.sd_bus_message_unref(message);

        const reply = client.call(message) orelse return null;
        defer _ = sd_bus.sd_bus_message_unref(reply);
        var notification_id: c_uint = 0;
        if (sd_bus.sd_bus_message_read(reply, "u", &notification_id) <= 0) return null;
        if (notification_id == 0) return null;
        return notification_id;
    }

    /// Asks the server to close a notification, without waiting for its reply.
    pub fn close_send(client: *const Client, notification_id: u32) bool {
        assert(notification_id > 0);
        var message_new: ?*Message = null;
        const created = sd_bus.sd_bus_message_new_method_call(
            client.bus,
            &message_new,
            destination,
            object_path,
            interface,
            "CloseNotification",
        );
        if (created < 0) return false;
        const message = message_new.?;
        defer _ = sd_bus.sd_bus_message_unref(message);

        if (sd_bus.sd_bus_message_append(message, "u", @as(c_uint, notification_id)) < 0) {
            return false;
        }
        // A null cookie marks the unsealed message NO_REPLY_EXPECTED so the server need not reply.
        return sd_bus.sd_bus_send(client.bus, message, null) >= 0;
    }

    /// Routes the server's ActionInvoked and NotificationClosed signals, and its start or stop,
    /// to the callbacks, each with `userdata`.
    pub fn subscribe(
        client: *Client,
        userdata: ?*anyopaque,
        action_callback: Callback,
        closed_callback: Callback,
        owner_callback: Callback,
    ) bool {
        assert(action_callback != closed_callback);
        assert(closed_callback != owner_callback);
        for (client.match_slots) |slot| assert(slot == null);

        const rules = [3][*:0]const u8{ match_action, match_closed, match_owner };
        const callbacks = [3]Callback{ action_callback, closed_callback, owner_callback };
        for (rules, callbacks, &client.match_slots) |rule, callback, *slot| {
            if (sd_bus.sd_bus_add_match(client.bus, slot, rule, callback, userdata) < 0) {
                client.match_slots_clear();
                return false;
            }
            assert(slot.* != null);
        }
        return true;
    }

    /// Waits up to `timeout_ms` for a message, 0 for not at all, then handles at most
    /// `wait_messages_max` of those that arrived; a message queued already ends the wait at once.
    ///
    /// A bus that fails to handle a message counts as lost, whatever sd-bus says of the
    /// connection: it fails that way again at every wait, for instance when a message too large
    /// for poomd's locked memory arrives, and a restart gives poomd a fresh connection.
    pub fn wait(client: *Client, timeout_ms: u32) Wait {
        assert(timeout_ms <= 60 * std.time.ms_per_s);

        const timeout_us = @as(u64, timeout_ms) * std.time.us_per_ms;
        if (sd_bus.sd_bus_wait(client.bus, timeout_us) < 0) return client.connection();
        for (0..wait_messages_max) |_| {
            const processed = sd_bus.sd_bus_process(client.bus, null);
            if (processed < 0) return .disconnected;
            if (processed == 0) break;
        }
        return .connected;
    }

    /// After a failed wait, which may be interrupted: whether the bus is ready, or closing/gone.
    fn connection(client: *const Client) Wait {
        if (sd_bus.sd_bus_is_ready(client.bus) > 0) return .connected;
        return .disconnected;
    }

    fn match_slots_clear(client: *Client) void {
        for (&client.match_slots) |*slot| {
            _ = sd_bus.sd_bus_slot_unref(slot.*);
            slot.* = null;
        }
    }

    fn call(client: *const Client, message: *Message) ?*Message {
        var bus_error = sd_bus.Error.empty;
        defer sd_bus.sd_bus_error_free(&bus_error);
        var reply: ?*Message = null;
        const timeout_us = client.call_timeout_us;
        if (sd_bus.sd_bus_call(client.bus, message, timeout_us, &bus_error, &reply) < 0) {
            return null;
        }
        assert(reply != null);
        return reply.?;
    }

    /// The Notify call for `notification`, built argument by argument, so that any number of
    /// actions goes through the same code.
    fn notify_message(client: *const Client, notification: *const Notification) ?*Message {
        assert(notification.summary.len > 0);
        assert(notification.actions.len <= actions_max);

        var message_new: ?*Message = null;
        const created = sd_bus.sd_bus_message_new_method_call(
            client.bus,
            &message_new,
            destination,
            object_path,
            interface,
            "Notify",
        );
        if (created < 0) return null;
        const message = message_new.?;
        if (!notify_append(message, notification)) {
            _ = sd_bus.sd_bus_message_unref(message);
            return null;
        }
        return message;
    }
};

/// Appends Notify's arguments: "susssasa{sv}i".
fn notify_append(message: *Message, notification: *const Notification) bool {
    assert(notification.application.len > 0);
    assert(notification.expire_timeout_ms >= -1);

    const head = sd_bus.sd_bus_message_append(
        message,
        "susss",
        notification.application.ptr,
        @as(c_uint, notification.replaces_id),
        notification.icon.ptr,
        notification.summary.ptr,
        notification.body.ptr,
    );
    if (head < 0) return false;

    // The actions: key and label, one after the other, in an array of strings.
    if (sd_bus.sd_bus_message_open_container(message, 'a', "s") < 0) return false;
    for (notification.actions) |action| {
        if (sd_bus.sd_bus_message_append_basic(message, 's', action.key.ptr) < 0) return false;
        if (sd_bus.sd_bus_message_append_basic(message, 's', action.label.ptr) < 0) return false;
    }
    if (sd_bus.sd_bus_message_close_container(message) < 0) return false;

    // One hint, the urgency: a count, then the key, the variant's type and its value, a byte
    // that varargs promote to a C int.
    const hints = sd_bus.sd_bus_message_append(
        message,
        "a{sv}",
        @as(c_int, 1),
        "urgency".ptr,
        "y".ptr,
        @as(c_int, @backingInt(notification.urgency)),
    );
    if (hints < 0) return false;
    const timeout = @as(c_int, notification.expire_timeout_ms);
    return sd_bus.sd_bus_message_append(message, "i", timeout) >= 0;
}

/// The reply to `notify_send`, or null when it names no call.
pub fn reply_read(message: *Message) ?Reply {
    var cookie: u64 = 0;
    if (sd_bus.sd_bus_message_get_reply_cookie(message, &cookie) < 0) return null;
    if (cookie == 0) return null;
    assert(cookie > 0);
    if (sd_bus.sd_bus_message_is_method_error(message, null) > 0) {
        return .{ .cookie = cookie, .notification_id = null };
    }
    var notification_id: c_uint = 0;
    if (sd_bus.sd_bus_message_read(message, "u", &notification_id) <= 0) {
        return .{ .cookie = cookie, .notification_id = null };
    }
    // The specification reserves 0 for "none".
    const id: ?u32 = if (notification_id == 0) null else notification_id;
    return .{ .cookie = cookie, .notification_id = id };
}

pub fn action_read(message: *Message) ?Invoked {
    var notification_id: c_uint = 0;
    var key: [*:0]const u8 = undefined;
    if (sd_bus.sd_bus_message_read(message, "us", &notification_id, &key) <= 0) return null;
    if (notification_id == 0) return null;
    return .{ .notification_id = notification_id, .key = std.mem.span(key) };
}

/// The ID of the notification that closed, for whatever reason.
pub fn closed_read(message: *Message) ?u32 {
    var notification_id: c_uint = 0;
    var reason: c_uint = 0;
    if (sd_bus.sd_bus_message_read(message, "uu", &notification_id, &reason) <= 0) return null;
    if (notification_id == 0) return null;
    return notification_id;
}

/// Whether a NameOwnerChanged signal for the notification server reports a new owner on the bus;
/// null when the message is unreadable or names another service.
pub fn owner_read(message: *Message) ?bool {
    var name: [*:0]const u8 = undefined;
    var old_owner: [*:0]const u8 = undefined;
    var new_owner: [*:0]const u8 = undefined;
    const read = sd_bus.sd_bus_message_read(message, "sss", &name, &old_owner, &new_owner);
    if (read <= 0) return null;
    if (!std.mem.eql(u8, std.mem.span(name), destination)) return null;
    return new_owner[0] != 0;
}
