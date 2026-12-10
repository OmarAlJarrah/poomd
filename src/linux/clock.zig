//! Monotonic time in milliseconds, and sleeping for a while of it.

const std = @import("std");
const assert = std.debug.assert;
const linux = std.os.linux;

pub fn monotonic_ms() u64 {
    var now: linux.timespec = undefined;
    const got = linux.clock_gettime(.MONOTONIC, &now);
    assert(linux.errno(got) == .SUCCESS);
    assert(now.sec >= 0);
    return @as(u64, @intCast(now.sec)) * std.time.ms_per_s +
        @divFloor(@as(u64, @intCast(now.nsec)), std.time.ns_per_ms);
}

const sleep_interrupts_max = 64;

pub fn sleep_ms(duration_ms: u64) void {
    assert(duration_ms > 0);
    assert(duration_ms <= 60 * std.time.ms_per_s);
    var request = linux.timespec{
        .sec = @intCast(@divFloor(duration_ms, std.time.ms_per_s)),
        .nsec = @intCast((duration_ms % std.time.ms_per_s) * std.time.ns_per_ms),
    };
    var remaining: linux.timespec = undefined;
    for (0..sleep_interrupts_max) |_| {
        const slept = linux.nanosleep(&request, &remaining);
        if (linux.errno(slept) != .INTR) break;
        request = remaining;
    }
}

test "monotonic_ms: never goes back, and a sleep moves it forward" {
    const before_ms = monotonic_ms();
    sleep_ms(2);
    const after_ms = monotonic_ms();
    try std.testing.expect(after_ms >= before_ms + 2);
}
