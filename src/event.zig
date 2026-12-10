//! What the notification server told poomd, recorded by the bus callbacks for the next tick to
//! apply: poomd acts at its own pace, not the bus's.

const Answer = @import("question.zig").Answer;

pub const Event = union(enum) {
    /// The server's reply to a Notify call, by the call's cookie: the ID, or null on an error.
    notify_reply: struct { request: u64, notification_id: ?u32 },
    action: struct { notification_id: u32, answer: Answer },
    closed: struct { notification_id: u32 },
    /// The notification server claimed its bus name: no earlier notification is on screen, so
    /// poomd asks again at once.
    server_started,
    /// The notification server left the bus with no replacement yet: no earlier notification is
    /// on screen, so poomd waits for a server to start, or retries after the repeat interval.
    server_stopped,
};
