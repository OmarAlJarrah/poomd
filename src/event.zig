//! What the notification server told poomd, recorded by the bus callbacks for the next tick to
//! apply: poomd acts at its own pace, not the bus's.

const Answer = @import("question.zig").Answer;

pub const Event = union(enum) {
    /// The server's reply to a Notify call, by the call's cookie: the ID, or null on an error.
    notify_reply: struct { request: u64, notification_id: ?u32 },
    action: struct { notification_id: u32, answer: Answer },
    closed: struct { notification_id: u32 },
    /// The notification server started, stopped or was replaced, so no notification of poomd's is
    /// on screen. `owner_left` says whether a server had the name before: the questions on their
    /// way went to that server.
    server_change: struct { owner_left: bool },
};
