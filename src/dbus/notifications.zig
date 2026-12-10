//! A client of the desktop's notification server (org.freedesktop.Notifications), over sd-bus.
//!
//! A notification is sent asynchronously: its ID comes back through a callback, which finds
//! its call by the slot sd-bus is dispatching and answers with the call's request. Only
//! `server_check` and `notify_call` wait for a reply, for use at startup and before exiting.
//!
//! The client follows the name's owner from the bus alone: its answer to GetNameOwner, asked
//! while the owner is unknown, as at startup, and its NameOwnerChanged signals. Each carries
//! the bus's own name as its sender, which no client can send under. A server's reply names no
//! owner: sd-bus matches a reply to its call by serial alone, and a bus that delivers replies
//! nobody asked for, as dbus-daemon does, lets any client send one first. So a reply only says
//! whether the server that sent it has the name. A notification that a server without the name
//! showed can never be answered: the client closes it at that server, once the messages at hand
//! are handled.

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
    icon: [:0]const u8,
    summary: [:0]const u8,
    body: [:0]const u8,
    actions: []const Action,
    urgency: Urgency,
    /// 0 keeps the notification until it is closed.
    expire_timeout_ms: i32,
};

pub const Wait = enum { connected, disconnected };

/// The server's answer to `notify_send`: the call it answers, and the ID, or null on an error.
pub const Reply = struct {
    request: u64,
    notification_id: ?u32,
    /// Whether the server that answered has the name now. Only that server's notifications can
    /// be answered, since the client takes presses from the name's owner alone, or closed by a
    /// call to the name; the client closes another's at the server that showed it.
    from_owner: bool,
};

/// A NameOwnerChanged signal for the notification server. Valid only during the callback that
/// read it.
pub const OwnerChange = struct {
    /// Whether a server had the name before: the calls on their way went to it.
    owner_left: bool,
    /// The unique name of the server that has the name now; empty for none.
    owner_new: []const u8,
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
/// The longest name the bus gives a connection, as the D-Bus specification limits every name.
const owner_length_max = 255;

const destination = "org.freedesktop.Notifications";
/// The bus's own name, which no client can own: it sends NameOwnerChanged, answers
/// GetNameOwner, and answers with errors for a call that no server took.
const bus_name = "org.freedesktop.DBus";
const bus_object_path = "/org/freedesktop/DBus";
const object_path = "/org/freedesktop/Notifications";
const interface = "org.freedesktop.Notifications";

/// The server's signals, as it broadcasts them: the bus delivers a broadcast under a rule with
/// a well-known sender only when that name's owner sent it. The rules do not make a signal the
/// server's: the bus delivers a signal sent to poomd alone whatever its rules say, and sd-bus
/// matches a well-known sender with any. So each callback checks the sender itself, which the
/// bus stamps on every message: `signal_from_owner` and `signal_from_bus`.
const match_action = "type='signal',sender='" ++ destination ++ "',interface='" ++ interface ++
    "',path='" ++ object_path ++ "',member='ActionInvoked'";
const match_closed = "type='signal',sender='" ++ destination ++ "',interface='" ++ interface ++
    "',path='" ++ object_path ++ "',member='NotificationClosed'";
/// The bus itself sends this, under its own name, when the notification server starts or stops;
/// another client can send poomd one too.
const match_owner = "type='signal',sender='" ++ bus_name ++ "',path='" ++ bus_object_path ++ "'," ++
    "interface='org.freedesktop.DBus',member='NameOwnerChanged',arg0='" ++ destination ++ "'";

comptime {
    assert(wait_messages_max > 0);
    assert(pending_max > 0);
    // `owner_length` holds the length of the longest owner's name.
    assert(owner_length_max <= std.math.maxInt(@FieldType(Client, "owner_length")));
}

/// No timeout for Notify: sd-bus drops a reply that comes after its call's timeout, but the
/// server shows the notification all the same, with buttons poomd would not know. A call that
/// never returns ends when the server leaves the bus, which replies with an error for it; its
/// slot is owned here and capped at `pending_max` so a hung server cannot leak unbounded slots.
/// A server that keeps the name and never answers leaves its question unasked for good, which
/// issue #22 tracks.
const notify_timeout_us = std.math.maxInt(u64);

const Pending = struct {
    request: u64,
    slot: *sd_bus.Slot,
};

/// A notification that a server without the name showed, and that server's unique name, ended
/// by a zero byte for sd-bus.
const Stranger = struct {
    notification_id: u32,
    server_buffer: [owner_length_max + 1]u8,
    server_length: u8,
};

pub const Client = struct {
    bus: *sd_bus.Bus,
    call_timeout_us: u64,
    pending: BoundedArrayType(Pending, pending_max),
    /// The notifications to close at the servers without the name that showed them, as their
    /// replies came. A reply moves its call from `pending` to here, and `notify_send` adds a
    /// call only when this is empty, so that the two together never hold more than
    /// `pending_max`.
    strangers: BoundedArrayType(Stranger, pending_max),
    /// The strangers' notifications that could not be closed since `strangers_unclosed_take`.
    strangers_unclosed_count: u32,
    match_slots: [3]?*sd_bus.Slot,
    /// The number of the last Notify call sent, counted from 1: a call's request. Not sd-bus's
    /// cookie, which wraps after 2^32 messages to 2^31, so that it orders nothing.
    request_last: u64,
    /// `request_last` when the bus last said that a server left the name. A call up to it
    /// went to a server that has left the name, which may stay on the bus and never answer, and
    /// no question waits for it; the newest of them may have reached the next server, if sent
    /// after the change and before poomd read it.
    owner_left_request_max: u64,
    /// The unique name of the server that has the name, as the bus last said, while
    /// `owner_known`; empty for none.
    owner_buffer: [owner_length_max]u8,
    owner_length: u8,
    owner_known: bool,
    /// The GetNameOwner call on its way, while the owner is unknown; null when none is.
    owner_ask_slot: ?*sd_bus.Slot,
    /// Whether the last answer to GetNameOwner left the owner unknown: an error, or another
    /// client's. The next is asked at the next interval, by `owner_ask_retry`, not after the next
    /// pass over received messages: each answer ends a wait, so that otherwise the bus, or the
    /// other client, would set the pace.
    owner_ask_failed: bool,

    /// Connects to the user's session bus; null when there is none.
    pub fn open(call_timeout_us: u64) ?Client {
        assert(call_timeout_us >= std.time.us_per_s);
        var bus_open: ?*sd_bus.Bus = null;
        if (sd_bus.sd_bus_open_user(&bus_open) < 0) return null;
        assert(bus_open != null); // sd-bus sets the bus whenever it succeeds.
        const bus = bus_open.?;
        if (sd_bus.sd_bus_set_method_call_timeout(bus, call_timeout_us) < 0) {
            _ = sd_bus.sd_bus_close_unref(bus);
            return null;
        }
        return .{
            .bus = bus,
            .call_timeout_us = call_timeout_us,
            .pending = .empty,
            .strangers = .empty,
            .strangers_unclosed_count = 0,
            .match_slots = @splat(null),
            .request_last = 0,
            .owner_left_request_max = 0,
            .owner_buffer = undefined,
            .owner_length = 0,
            .owner_known = false,
            .owner_ask_slot = null,
            .owner_ask_failed = false,
        };
    }

    /// Closes the bus connection, then releases every owned sd-bus slot. Nothing is flushed:
    /// flushing waits, with no timeout, until the bus daemon reads what is queued, and poomd
    /// closes before exiting, when the bus may be the reason. Closed first, the bus also sends
    /// no RemoveMatch call for the match slots released after it.
    pub fn deinit(client: *Client) void {
        sd_bus.sd_bus_close(client.bus);
        for (client.pending.slice()) |entry| {
            _ = sd_bus.sd_bus_slot_unref(entry.slot);
        }
        client.pending.clear();
        if (client.owner_ask_slot) |slot| _ = sd_bus.sd_bus_slot_unref(slot);
        client.owner_ask_slot = null;
        client.match_slots_clear();
        _ = sd_bus.sd_bus_unref(client.bus);
    }

    /// Asks the server's name, which starts the server through D-Bus activation when it is not
    /// running yet, and exercises the whole call path once. The reply's sender says nothing of
    /// who has the name: another client could have sent it.
    pub fn server_check(client: *Client) bool {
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

    /// Follows the notification server's name to its new owner, from a NameOwnerChanged
    /// signal. Unread, the change counts as a server leaving the name, to an owner unknown.
    pub fn owner_follow(client: *Client, change_read: ?OwnerChange) void {
        assert(client.owner_left_request_max <= client.request_last);
        const owner_left = if (change_read) |change| change.owner_left else true;
        if (owner_left) client.owner_left_request_max = client.request_last;
        // A change is news from the bus itself: an unread one asks again at once.
        client.owner_ask_failed = false;
        if (change_read) |change| {
            client.owner_set(change.owner_new);
        } else {
            // Only a bus that breaks the protocol sends a change poomd cannot read. No press
            // counts until the next change, or the bus's answer to the next pass's question,
            // names the owner.
            client.owner_known = false;
        }
    }

    /// An owner's name longer than the bus allows leaves the owner unknown, as an unread change
    /// does.
    fn owner_set(client: *Client, owner: []const u8) void {
        client.owner_known = owner.len <= owner_length_max;
        if (!client.owner_known) return;
        @memcpy(client.owner_buffer[0..owner.len], owner);
        client.owner_length = @intCast(owner.len);
        assert(client.owner_length == owner.len);
    }

    /// Whether the server that has the name sent the reply to call `request`: false with the
    /// owner unknown, which the bus answers about before a server can reply to a call sent
    /// since, as it answers at once.
    fn reply_from_owner(client: *const Client, request: u64, message: ?*Message) bool {
        assert(request > 0);
        assert(request <= client.request_last);
        const reply = message orelse return false;
        if (!client.owner_known) return false;
        return sender_is(reply, client.owner_buffer[0..client.owner_length]);
    }

    /// Whether the server that has the name sent a signal; false with the owner unknown, so
    /// that no other client of the bus, a sandboxed one included, can press a button.
    pub fn signal_from_owner(client: *const Client, message: *Message) bool {
        if (!client.owner_known) return false;
        return sender_is(message, client.owner_buffer[0..client.owner_length]);
    }

    /// Sends a notification without waiting: returns the call's request, which the reply that
    /// `callback` receives names, or null when the call could not be sent, or `pending` is full
    /// of calls to the server that has the name.
    pub fn notify_send(
        client: *Client,
        notification: *const Notification,
        userdata: ?*anyopaque,
        callback: Callback,
    ) ?u64 {
        // Every pass over received messages ends by closing the strangers' notifications.
        assert(client.strangers.count == 0);
        // A full table gives up a call to make room only once the new one is sent: a send that
        // fails keeps it, and the reply sd-bus would otherwise drop.
        var stale_index: ?u32 = null;
        if (client.pending.full()) {
            stale_index = client.notify_send_pending_stale() orelse return null;
        }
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
        assert(slot != null); // sd-bus sets the slot whenever it sends.
        if (stale_index) |index| {
            const removed = client.pending.swap_remove(index);
            assert(removed.request <= client.owner_left_request_max);
            _ = sd_bus.sd_bus_slot_unref(removed.slot);
        }
        assert(!client.pending.full());
        client.request_last += 1;
        client.pending.push(.{ .request = client.request_last, .slot = slot.? });
        assert(client.request_last > client.owner_left_request_max);
        return client.request_last;
    }

    /// The index of the call in `pending` to release for room: its oldest, when that call went
    /// to a server that has left the name, whose reply sd-bus then drops; null when it went to
    /// the server that has the name. The oldest goes first: a call sent as the name changed
    /// hands may have reached the server that has it now, and such a call is the newest of
    /// those sent before.
    fn notify_send_pending_stale(client: *const Client) ?u32 {
        assert(client.pending.count > 0);
        const entries = client.pending.slice();
        var oldest: u32 = 0;
        for (entries, 0..) |entry, index| {
            if (entry.request < entries[oldest].request) oldest = @intCast(index);
        }
        if (entries[oldest].request > client.owner_left_request_max) return null;
        assert(oldest < client.pending.count);
        return oldest;
    }

    /// The reply to a `notify_send` call, inside the callback it was sent with, by the call it
    /// answers; null when the slot sd-bus is dispatching is none of `pending`'s. The slot is
    /// released whatever the reply holds, and a reply that cannot be read counts as an error, so
    /// that the caller asks again rather than wait for good.
    pub fn reply_take(client: *Client, message: ?*Message) ?Reply {
        const slot = sd_bus.sd_bus_get_current_slot(client.bus);
        for (client.pending.slice(), 0..) |entry, index| {
            if (entry.slot != slot) continue;
            const removed = client.pending.swap_remove(@intCast(index));
            assert(removed.slot == slot);
            assert(removed.request > 0);
            assert(removed.request <= client.request_last);
            _ = sd_bus.sd_bus_slot_unref(removed.slot);
            const notification_id = if (message) |reply| reply_read(reply) else null;
            const from_owner = client.reply_from_owner(removed.request, message);
            if (!from_owner) {
                if (notification_id) |id| client.reply_take_stranger_record(message.?, id);
            }
            return .{
                .request = removed.request,
                .notification_id = notification_id,
                .from_owner = from_owner,
            };
        }
        return null;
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

    /// Records a notification that a server without the name showed, which the pass over
    /// received messages closes once it ends.
    fn reply_take_stranger_record(client: *Client, reply: *Message, notification_id: u32) void {
        assert(notification_id > 0);
        // The reply took its call out of `pending`, which leaves room for it here.
        assert(client.strangers.count + client.pending.count < pending_max);
        const sender = sd_bus.sd_bus_message_get_sender(reply) orelse return;
        const server = std.mem.span(sender);
        if (server.len == 0) return;
        if (server.len > owner_length_max) return;
        var stranger = Stranger{
            .notification_id = notification_id,
            .server_buffer = undefined,
            .server_length = @intCast(server.len),
        };
        @memcpy(stranger.server_buffer[0..server.len], server);
        stranger.server_buffer[server.len] = 0;
        client.strangers.push(stranger);
    }

    /// Closes each notification in `strangers` at the server that showed it, without waiting,
    /// and forgets them all: one that cannot be closed now never can be, and is counted.
    fn received_process_strangers_close(client: *Client) void {
        for (client.strangers.slice()) |*stranger| {
            const length = stranger.server_length;
            assert(length > 0);
            const server = stranger.server_buffer[0..length :0];
            if (!client.close_send_to(server, stranger.notification_id)) {
                client.strangers_unclosed_count +|= 1;
            }
        }
        client.strangers.clear();
        assert(client.strangers.count == 0);
    }

    /// The count of strangers' notifications that could not be closed since the last call.
    pub fn strangers_unclosed_take(client: *Client) u32 {
        const unclosed = client.strangers_unclosed_count;
        client.strangers_unclosed_count = 0;
        return unclosed;
    }

    /// Asks the server that has the name to close a notification, without waiting for its reply.
    pub fn close_send(client: *const Client, notification_id: u32) bool {
        return client.close_send_to(destination, notification_id);
    }

    fn close_send_to(client: *const Client, server: [:0]const u8, notification_id: u32) bool {
        assert(server.len > 0);
        assert(notification_id > 0);
        var message_new: ?*Message = null;
        const created = sd_bus.sd_bus_message_new_method_call(
            client.bus,
            &message_new,
            server.ptr,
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
        return client.received_process(wait_messages_max);
    }

    /// Handles the messages already received, at most `messages_max`, without waiting for more.
    /// The callbacks only record the strangers' notifications, which it then closes.
    pub fn received_process(client: *Client, messages_max: u32) Wait {
        assert(messages_max > 0);
        const received: Wait = for (0..messages_max) |_| {
            const processed = sd_bus.sd_bus_process(client.bus, null);
            if (processed < 0) break .disconnected;
            if (processed == 0) break .connected;
        } else .connected;
        client.received_process_strangers_close();
        if (received == .connected) client.owner_ask();
        return received;
    }

    /// Asks the bus again which connection has the server's name, after an answer that left it
    /// unknown: once an interval, from the loop.
    pub fn owner_ask_retry(client: *Client) void {
        client.owner_ask_failed = false;
        client.owner_ask();
    }

    /// Asks the bus which connection has the server's name, while the owner is unknown and no
    /// such question is on its way, or failed. One that cannot be sent is asked again after the
    /// next pass.
    fn owner_ask(client: *Client) void {
        if (client.owner_known) return;
        if (client.owner_ask_slot != null) return;
        if (client.owner_ask_failed) return;
        var message_new: ?*Message = null;
        const created = sd_bus.sd_bus_message_new_method_call(
            client.bus,
            &message_new,
            bus_name,
            bus_object_path,
            bus_name,
            "GetNameOwner",
        );
        if (created < 0) return;
        const message = message_new.?;
        defer _ = sd_bus.sd_bus_message_unref(message);
        if (sd_bus.sd_bus_message_append(message, "s", destination.ptr) < 0) return;
        var slot: ?*sd_bus.Slot = null;
        const sent = sd_bus.sd_bus_call_async(
            client.bus,
            &slot,
            message,
            owner_ask_callback,
            client,
            client.call_timeout_us,
        );
        if (sent < 0) return;
        assert(slot != null); // sd-bus sets the slot whenever it sends.
        client.owner_ask_slot = slot;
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
        @as(c_uint, 0), // Replaces no earlier notification.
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

/// The notification ID in a reply to `notify_send`; null for an error, a reply that cannot be
/// read, or 0, which the specification reserves for "none".
fn reply_read(message: *Message) ?u32 {
    if (sd_bus.sd_bus_message_is_method_error(message, null) > 0) return null;
    var notification_id: c_uint = 0;
    if (sd_bus.sd_bus_message_read(message, "u", &notification_id) <= 0) return null;
    if (notification_id == 0) return null;
    return notification_id;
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

/// Whether the bus itself sent a signal: it sends under its own name, which no client can own.
pub fn signal_from_bus(message: *Message) bool {
    return sender_is(message, bus_name);
}

/// Whether `name` sent the message. The bus stamps every message's sender, so that a client can
/// pass for no other.
fn sender_is(message: *Message, name: []const u8) bool {
    assert(name.len <= owner_length_max);
    const sender = sd_bus.sd_bus_message_get_sender(message) orelse return false;
    return std.mem.eql(u8, std.mem.span(sender), name);
}

/// The bus's answer to `owner_ask`, which names the owner, or says that none has the name. The
/// bus answers in order with its signals: a change read before is older than the answer.
fn owner_ask_callback(message: ?*Message, userdata: ?*anyopaque, _: ?*Error) callconv(.c) c_int {
    assert(userdata != null);
    const client: *Client = @ptrCast(@alignCast(userdata.?));
    assert(client.owner_ask_slot != null);
    _ = sd_bus.sd_bus_slot_unref(client.owner_ask_slot);
    client.owner_ask_slot = null;
    if (owner_ask_callback_owner(message)) |owner| client.owner_set(owner);
    client.owner_ask_failed = !client.owner_known;
    return 0;
}

/// The owner that the bus's answer names, empty for none; null when it names none. An answer
/// from another client counts for nothing: sd-bus took it for the bus's by its serial alone, and
/// drops the bus's own. Nor does an error other than NameHasNoOwner, whose body, a string too,
/// is its text: sd-bus sends its own "Method call timed out" under the bus's name.
fn owner_ask_callback_owner(message: ?*Message) ?[]const u8 {
    const answer = message orelse return null;
    if (!sender_is(answer, bus_name)) return null;
    if (sd_bus.sd_bus_message_is_method_error(answer, bus_name ++ ".Error.NameHasNoOwner") > 0) {
        return "";
    }
    if (sd_bus.sd_bus_message_is_method_error(answer, null) != 0) return null;
    var owner: [*:0]const u8 = undefined;
    if (sd_bus.sd_bus_message_read(answer, "s", &owner) <= 0) return null;
    return std.mem.span(owner);
}

/// The change a NameOwnerChanged signal reports for the notification server; null when it is
/// unreadable or names another service.
pub fn owner_change_read(message: *Message) ?OwnerChange {
    var name: [*:0]const u8 = undefined;
    var owner_old: [*:0]const u8 = undefined;
    var owner_new: [*:0]const u8 = undefined;
    const read = sd_bus.sd_bus_message_read(message, "sss", &name, &owner_old, &owner_new);
    if (read <= 0) return null;
    if (!std.mem.eql(u8, std.mem.span(name), destination)) return null;
    return .{ .owner_left = owner_old[0] != 0, .owner_new = std.mem.span(owner_new) };
}
