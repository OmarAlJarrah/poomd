//! The parts of libsystemd's sd-bus that poomd uses, declared as sd-bus.h declares them.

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
pub extern "c" fn sd_bus_set_method_call_timeout(bus: *Bus, usec: u64) c_int;
pub extern "c" fn sd_bus_is_open(bus: *Bus) c_int;
pub extern "c" fn sd_bus_process(bus: *Bus, ret: ?*?*Message) c_int;
pub extern "c" fn sd_bus_wait(bus: *Bus, timeout_usec: u64) c_int;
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
pub extern "c" fn sd_bus_message_get_reply_cookie(message: *Message, cookie: *u64) c_int;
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
pub extern "c" fn sd_bus_error_free(bus_error: *Error) void;
