//! A process that grows, for the integration tests: it takes `step_mib` of anonymous memory every
//! `interval_ms`, up to `total_mib`, then holds it until it is killed, or for an hour.
//!
//! It refuses to run outside a cgroup that caps both its memory and its swap. A grower without a
//! cap fills RAM at gigabytes a second, and where systemd-oomd runs, the whole terminal
//! application goes with it. A cap on memory alone is not enough: CachyOS swaps to zram, which is
//! RAM too. It maps its memory with mmap, as the one tool whose job is to take memory.

const std = @import("std");
const assert = std.debug.assert;
const linux = std.os.linux;

const clock = @import("linux/clock.zig");
const procfs = @import("linux/procfs.zig");

pub fn main(init: std.process.Init.Minimal) u8 {
    const plan = plan_parse(init.args.vector) orelse {
        std.debug.print(usage, .{});
        return @backingInt(Exit.usage);
    };
    if (!cgroup_capped()) {
        std.debug.print("integration-grower: refusing to run: its cgroup must set both " ++
            "memory.max and memory.swap.max\n", .{});
        return @backingInt(Exit.uncapped);
    }
    assert(plan.step_mib <= plan.total_mib);
    if (!grow(plan)) return @backingInt(Exit.memory_refused);
    std.debug.print("integration-grower: holding {d} MiB\n", .{plan.total_mib});
    for (0..hold_ms / interval_ms_max) |_| {
        if (!clock.sleep_ms(interval_ms_max)) main_woke_early();
    }
    return @backingInt(Exit.grown);
}

const usage =
    \\usage: integration-grower STEP_MIB INTERVAL_MS TOTAL_MIB
    \\Takes STEP_MIB of memory every INTERVAL_MS until it holds TOTAL_MIB, then holds it.
    \\It runs only in a cgroup whose memory.max and memory.swap.max are both set, such as:
    \\  systemd-run --user --scope --slice=app.slice --unit=probe-poomd-1 \
    \\    -p MemoryMax=3G -p MemorySwapMax=0 integration-grower 100 100 2048
    \\
;

const mib = 1024 * 1024;
const step_mib_max = 1024;
/// The longest that clock.sleep_ms sleeps at once.
const interval_ms_max = 60 * std.time.ms_per_s;
const total_mib_max = 64 * 1024;
const hold_ms = 60 * 60 * std.time.ms_per_s;
/// The smallest page on Linux: a byte written every this many makes every page resident, whatever
/// the page size.
const touch_stride_bytes = 4096;
/// "/sys/fs/cgroup", the cgroup's path and a file's name, with the terminating zero: the kernel
/// opens no longer path, so a cgroup whose file does not fit could not be read anyway.
const cgroup_file_path_max = std.os.linux.PATH_MAX;
/// A limit file holds "max" or a number of bytes, at most the widest u64, and a newline.
const limit_text_max = std.fmt.comptimePrint("{d}\n", .{std.math.maxInt(u64)}).len;

const Plan = struct {
    step_mib: u32,
    interval_ms: u32,
    total_mib: u32,
};

const Exit = enum(u8) {
    grown = 0,
    usage = 2,
    uncapped = 3,
    memory_refused = 4,
};

comptime {
    assert(interval_ms_max * (hold_ms / interval_ms_max) == hold_ms);
    assert(step_mib_max <= total_mib_max);
    assert(mib % touch_stride_bytes == 0);
}

/// The plan its arguments give, or null when one is missing, zero or too large.
fn plan_parse(argv: []const [*:0]const u8) ?Plan {
    if (argv.len != 4) return null;
    const plan = Plan{
        .step_mib = number_parse(argv[1], step_mib_max) orelse return null,
        .interval_ms = number_parse(argv[2], interval_ms_max) orelse return null,
        .total_mib = number_parse(argv[3], total_mib_max) orelse return null,
    };
    if (plan.step_mib > plan.total_mib) return null;
    assert(plan.step_mib > 0);
    assert(plan.total_mib <= total_mib_max);
    return plan;
}

/// A whole number from 1 to `value_max`, or null.
fn number_parse(text: [*:0]const u8, value_max: u32) ?u32 {
    assert(value_max > 0);
    const value = std.fmt.parseInt(u32, std.mem.span(text), 10) catch return null;
    if (value == 0) return null;
    if (value > value_max) return null;
    assert(value <= value_max);
    return value;
}

/// Takes the plan's memory a step at a time; false when the kernel refuses a step.
fn grow(plan: Plan) bool {
    assert(plan.step_mib <= plan.total_mib);
    var taken_mib: u32 = 0;
    for (0..total_mib_max) |_| {
        const step_mib = @min(plan.step_mib, plan.total_mib - taken_mib);
        assert(step_mib > 0);
        if (!memory_take(step_mib)) {
            std.debug.print("integration-grower: refused {d} MiB at {d}\n", .{
                step_mib,
                taken_mib,
            });
            return false;
        }
        taken_mib += step_mib;
        std.debug.print("integration-grower: {d} MiB\n", .{taken_mib});
        if (taken_mib == plan.total_mib) break;
        if (!clock.sleep_ms(plan.interval_ms)) main_woke_early();
    } else unreachable; // A step takes 1 MiB at least, so total_mib_max steps take any plan.
    assert(taken_mib == plan.total_mib);
    return true;
}

/// Maps `size_mib` of anonymous memory and writes to each of its pages, which makes them
/// resident: memory mapped but never written takes no RAM.
fn memory_take(size_mib: u32) bool {
    assert(size_mib > 0);
    assert(size_mib <= step_mib_max);
    const size_bytes = @as(usize, size_mib) * mib;
    assert(size_bytes % touch_stride_bytes == 0); // Every page is written, the last included.
    const mapped = linux.mmap(
        null,
        size_bytes,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
        -1,
        0,
    );
    if (linux.errno(mapped) != .SUCCESS) return false;
    const memory: [*]volatile u8 = @ptrFromInt(mapped);
    // Not zero, which the kernel could leave unbacked.
    for (0..size_bytes / touch_stride_bytes) |page| memory[page * touch_stride_bytes] = 1;
    return true;
}

/// Whether this process's cgroup caps both its memory and its swap.
fn cgroup_capped() bool {
    const text = procfs.cgroup_read(linux.getpid()) orelse return false;
    const path = cgroup_path(text) orelse return false;
    assert(path[0] == '/');
    if (!cgroup_limit_set(path, "memory.max")) return false;
    return cgroup_limit_set(path, "memory.swap.max");
}

/// The cgroup v2 path in the text of /proc/PID/cgroup: its "0::" line.
fn cgroup_path(text: []const u8) ?[]const u8 {
    const prefix = "0::";
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    for (0..text.len + 1) |_| {
        const line = lines.next() orelse return null;
        if (!std.mem.startsWith(u8, line, prefix)) continue;
        const path = line[prefix.len..];
        if (path.len == 0) return null;
        if (path[0] != '/') return null;
        assert(path.len < text.len);
        return path;
    } else unreachable; // A text has fewer lines than bytes.
}

fn cgroup_limit_set(path: []const u8, comptime name: []const u8) bool {
    assert(path[0] == '/');
    var path_buffer: [cgroup_file_path_max]u8 = undefined;
    // A byte to spare, by which file_read sees that it read the file whole.
    var file_buffer: [limit_text_max + 1]u8 = undefined;
    const format = "/sys/fs/cgroup{s}/" ++ name;
    const file_path = std.mem.printSentinel(&path_buffer, format, .{path}, 0) catch return false;
    assert(file_path.len < path_buffer.len);
    assert(std.mem.endsWith(u8, file_path, name));
    const text = procfs.file_read(file_path, &file_buffer) orelse return false;
    return limit_set(text);
}

/// Whether a cgroup limit file holds a limit: a number, not "max". The text is input, so anything
/// else, a second line included, is no limit.
fn limit_set(text: []const u8) bool {
    const value = std.mem.trimEnd(u8, text, "\n");
    if (value.len == 0) return false;
    if (std.mem.eql(u8, value, "max")) return false;
    for (value) |character| {
        if (!std.ascii.isDigit(character)) return false;
    }
    return true;
}

fn main_woke_early() void {
    std.debug.print("integration-grower: the kernel cut a sleep short\n", .{});
}

test plan_parse {
    // Three numbers, each from 1 to its maximum, with no step larger than the whole.
    const plan = plan_parse(&.{ "grower", "100", "100", "2048" }).?;
    const expected = Plan{ .step_mib = 100, .interval_ms = 100, .total_mib = 2048 };
    try std.testing.expectEqual(expected, plan);
    try std.testing.expectEqual(null, plan_parse(&.{ "grower", "100", "100" }));
    try std.testing.expectEqual(null, plan_parse(&.{ "grower", "0", "100", "2048" }));
    try std.testing.expectEqual(null, plan_parse(&.{ "grower", "100", "100", "50" }));
    try std.testing.expectEqual(null, plan_parse(&.{ "grower", "100", "60001", "2048" }));
    try std.testing.expectEqual(null, plan_parse(&.{ "grower", "1025", "100", "2048" }));
    try std.testing.expectEqual(null, plan_parse(&.{ "grower", "-1", "100", "2048" }));
    try std.testing.expect(plan_parse(&.{ "grower", "1024", "60000", "65536" }) != null);
}

test cgroup_path {
    // The v2 line alone counts; a v1 line before it, as a hybrid hierarchy writes, is passed over.
    const scope = "/user.slice/user-1000.slice/user@1000.service/app.slice/probe-poomd-1.scope";
    try std.testing.expectEqualStrings(scope, cgroup_path("0::" ++ scope ++ "\n").?);
    try std.testing.expectEqualStrings(scope, cgroup_path("1:name=systemd:/x\n0::" ++ scope).?);
    try std.testing.expectEqual(null, cgroup_path("1:name=systemd:/x\n"));
    try std.testing.expectEqual(null, cgroup_path("0::\n"));
    try std.testing.expectEqual(null, cgroup_path(""));
}

test limit_set {
    // A number of bytes is a limit; "max", nothing, or anything else is not.
    try std.testing.expect(limit_set("3221225472\n"));
    try std.testing.expect(limit_set("0\n"));
    try std.testing.expect(!limit_set("max\n"));
    try std.testing.expect(!limit_set("\n"));
    try std.testing.expect(!limit_set("12 MiB\n"));
    try std.testing.expect(!limit_set("1\n2\n"));
}
