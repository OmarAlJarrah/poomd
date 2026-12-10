//! The parts of libsystemd's sd-bus that poomd and the integration tests' stand-in notification
//! server use, declared as sd-bus.h declares them.

pub const Bus = opaque {};
pub const Message = opaque {};
pub const Slot = opaque {};

/// sd_bus_error.
pub const Error = extern struct {
    name: ?[*:0]const u8,
    message: ?[*:0]const u8,
    need_free: c_int,

    pub const empty = Error{ .name = null, .message = null, .need_free = 0 };
};

/// sd_bus_message_handler_t.
pub const Callback = *const fn (?*Message, ?*anyopaque, ?*Error) callconv(.c) c_int;

pub extern "c" fn sd_bus_open_user(bus: *?*Bus) c_int;
pub extern "c" fn sd_bus_flush_close_unref(bus: ?*Bus) ?*Bus;
pub extern "c" fn sd_bus_close(bus: ?*Bus) void;
pub extern "c" fn sd_bus_close_unref(bus: ?*Bus) ?*Bus;
pub extern "c" fn sd_bus_unref(bus: ?*Bus) ?*Bus;
pub extern "c" fn sd_bus_set_method_call_timeout(bus: *Bus, usec: u64) c_int;
pub extern "c" fn sd_bus_is_ready(bus: *Bus) c_int;
pub extern "c" fn sd_bus_process(bus: *Bus, ret: ?*?*Message) c_int;
pub extern "c" fn sd_bus_wait(bus: *Bus, timeout_usec: u64) c_int;
pub extern "c" fn sd_bus_send(bus: *Bus, message: *Message, cookie: ?*u64) c_int;
pub extern "c" fn sd_bus_add_match(
    bus: *Bus,
    slot: ?*?*Slot,
    match: [*:0]const u8,
    callback: Callback,
    userdata: ?*anyopaque,
) c_int;

pub extern "c" fn sd_bus_message_new_method_call(
    bus: *Bus,
    message: *?*Message,
    destination: [*:0]const u8,
    path: [*:0]const u8,
    interface: [*:0]const u8,
    member: [*:0]const u8,
) c_int;
pub extern "c" fn sd_bus_message_append(message: *Message, types: [*:0]const u8, ...) c_int;
pub extern "c" fn sd_bus_message_append_basic(
    message: *Message,
    type: c_char,
    pointer: *const anyopaque,
) c_int;
pub extern "c" fn sd_bus_message_open_container(
    message: *Message,
    type: c_char,
    contents: [*:0]const u8,
) c_int;
pub extern "c" fn sd_bus_message_close_container(message: *Message) c_int;
pub extern "c" fn sd_bus_message_read(message: *Message, types: [*:0]const u8, ...) c_int;
pub extern "c" fn sd_bus_message_is_method_error(message: *Message, name: ?[*:0]const u8) c_int;
pub extern "c" fn sd_bus_message_get_cookie(message: *Message, cookie: *u64) c_int;
pub extern "c" fn sd_bus_message_get_sender(message: *Message) ?[*:0]const u8;
pub extern "c" fn sd_bus_message_unref(message: ?*Message) ?*Message;

pub extern "c" fn sd_bus_call(
    bus: *Bus,
    message: *Message,
    usec: u64,
    ret_error: *Error,
    reply: *?*Message,
) c_int;
pub extern "c" fn sd_bus_call_async(
    bus: *Bus,
    slot: ?*?*Slot,
    message: *Message,
    callback: ?Callback,
    userdata: ?*anyopaque,
    usec: u64,
) c_int;
pub extern "c" fn sd_bus_slot_unref(slot: ?*Slot) ?*Slot;
pub extern "c" fn sd_bus_get_current_slot(bus: *Bus) ?*Slot;
pub extern "c" fn sd_bus_error_free(bus_error: *Error) void;

// The stand-in notification server's side: owning a name, serving an object, replying, and
// sending signals.
pub extern "c" fn sd_bus_request_name(bus: *Bus, name: [*:0]const u8, flags: u64) c_int;
pub extern "c" fn sd_bus_add_object(
    bus: *Bus,
    slot: ?*?*Slot,
    path: [*:0]const u8,
    callback: Callback,
    userdata: ?*anyopaque,
) c_int;
pub extern "c" fn sd_bus_message_is_method_call(
    message: *Message,
    interface: ?[*:0]const u8,
    member: ?[*:0]const u8,
) c_int;
pub extern "c" fn sd_bus_message_get_expect_reply(message: *Message) c_int;
pub extern "c" fn sd_bus_message_enter_container(
    message: *Message,
    type: c_char,
    contents: [*:0]const u8,
) c_int;
pub extern "c" fn sd_bus_message_exit_container(message: *Message) c_int;
pub extern "c" fn sd_bus_message_read_basic(
    message: *Message,
    type: c_char,
    ret: *anyopaque,
) c_int;
pub extern "c" fn sd_bus_message_ref(message: *Message) ?*Message;
pub extern "c" fn sd_bus_reply_method_return(call: *Message, types: ?[*:0]const u8, ...) c_int;
pub extern "c" fn sd_bus_emit_signal(
    bus: *Bus,
    path: [*:0]const u8,
    interface: [*:0]const u8,
    member: [*:0]const u8,
    types: ?[*:0]const u8,
    ...,
) c_int;
pub extern "c" fn sd_bus_flush(bus: *Bus) c_int;
