//! What the notification server told poomd, recorded by the bus callbacks for the next tick to
//! apply: poomd acts at its own pace, not the bus's.

const Answer = @import("question.zig").Answer;

pub const Event = union(enum) {
    notify_reply: NotifyReply,
    action: struct { notification_id: u32, answer: Answer },
    closed: struct { notification_id: u32 },
    /// The notification server started, stopped or was replaced, so no notification of poomd's is
    /// on screen. `owner_left` says whether a server had the name before: the questions on their
    /// way went to that server.
    server_change: struct { owner_left: bool },
};

/// The reply to a Notify call, by the call's request: the ID, or null on an error.
pub const NotifyReply = struct {
    request: u64,
    notification_id: ?u32,
    /// Whether it came from the server that has the name. Another server's notification can be
    /// neither answered, since poomd takes presses from the name's owner alone, nor closed by
    /// the daemon, since a close sent to the name reaches the owner: the client closes it at
    /// the server that showed it.
    from_owner: bool,
};
