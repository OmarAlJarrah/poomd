//! poomd's settings: their defaults, and how they are read from the environment.
//!
//! The numbers read from the environment are a table, which `parse` walks at compile time; a
//! setting whose default falls outside its range fails the build. The test switches,
//! POOMD_ONLY_CGROUP and POOMD_TEST_ANSWER, exist only in a build for tests.

const std = @import("std");
const assert = std.debug.assert;

const Answer = @import("question.zig").Answer;

pub const Config = struct {
    interval_ms: u32,
    /// Below this share of RAM available, memory is low.
    available_percent_low: u32,
    /// Memory falls when RAM available plus swap free drop at least this much within a window.
    fall_bytes_min: u64,
    /// A process grows when its size rises at least this much within a window.
    growth_bytes_min: u64,
    /// The span over which falls and growth add up, however often poomd checks: a slow leak
    /// adds up to the minimums within it, a fast one within an interval. It starts afresh after
    /// each pause, and every `window_ms`, so what grew long ago does not count.
    window_ms: u32,
    pauses_per_episode_max: u32,
    /// How long after a notification closed unanswered poomd asks again.
    notification_repeat_ms: u32,
    /// For tests: when not empty, only processes whose cgroup path contains it qualify.
    cgroup_required: []const u8,
    /// For tests: answer every pause this way instead of asking.
    answer_automatic: ?Answer,
    /// Report what would be paused; pause nothing new.
    watch_only: bool,
};

pub const ParseOptions = struct {
    /// Whether POOMD_ONLY_CGROUP and POOMD_TEST_ANSWER are read: an automatic answer acts
    /// without asking, so a build for users does not even contain the code that reads it, and
    /// refuses to run when they are set.
    test_switches: bool,
};

/// The longest interval, which bounds every wait of the watch loop.
pub const interval_ms_max = 10 * std.time.ms_per_s;

pub const default = Config{
    .interval_ms = 500,
    .available_percent_low = 15,
    .fall_bytes_min = 64 * mib,
    .growth_bytes_min = 32 * mib,
    .window_ms = 10 * std.time.ms_per_s,
    .pauses_per_episode_max = 5,
    .notification_repeat_ms = 30 * std.time.ms_per_s,
    .cgroup_required = "",
    .answer_automatic = null,
    .watch_only = false,
};

/// A setting that is 0 or 1, beside the numbers' table, walked at compile time as it is.
const Flag = struct {
    variable: [:0]const u8,
    field: []const u8,
};

const flags = [_]Flag{
    .{ .variable = "POOMD_WATCH_ONLY", .field = "watch_only" },
};

/// A number read from the environment into a field of `Config`.
const Setting = struct {
    variable: [:0]const u8,
    field: []const u8,
    value_min: u32,
    value_max: u32,
};

const settings = [_]Setting{
    .{
        .variable = "POOMD_LOW_PERCENT",
        .field = "available_percent_low",
        .value_min = 1,
        .value_max = 99,
    },
    .{
        .variable = "POOMD_INTERVAL_MS",
        .field = "interval_ms",
        .value_min = 100,
        .value_max = interval_ms_max,
    },
};

pub const Invalid = struct {
    variable: []const u8,
    value: []const u8,
    reason: Reason,

    pub const Reason = enum {
        not_a_number,
        below_minimum,
        above_maximum,
        empty,
        needs_only_cgroup,
        not_quit_or_resume,
        test_build_only,
        not_zero_or_one,

        pub fn text(reason: Reason) []const u8 {
            return switch (reason) {
                .not_a_number => "not a number",
                .below_minimum => "below the minimum",
                .above_maximum => "above the maximum",
                .empty => "empty",
                .needs_only_cgroup => "only allowed with POOMD_ONLY_CGROUP",
                .not_quit_or_resume => "neither quit nor resume",
                .test_build_only => "only read by a build for tests, with -Dtest-switches",
                .not_zero_or_one => "neither 0 nor 1",
            };
        }
    };
};

pub const Result = union(enum) {
    valid: Config,
    invalid: Invalid,
};

const mib = 1024 * 1024;

comptime {
    for (settings) |setting| {
        assert(setting.value_min <= setting.value_max);
        assert(@FieldType(Config, setting.field) == u32);
        assert(@field(default, setting.field) >= setting.value_min);
        assert(@field(default, setting.field) <= setting.value_max);
    }
    for (flags) |flag| {
        assert(@FieldType(Config, flag.field) == bool);
        assert(!@field(default, flag.field));
    }
    assert(default.growth_bytes_min < default.fall_bytes_min);
    assert(default.available_percent_low * 2 < 100);
    assert(default.interval_ms < default.notification_repeat_ms);
    // A window spans one interval at least, whatever the interval.
    assert(default.window_ms >= interval_ms_max);
}

/// Reads the settings from `environment`, anything with `fn get([*:0]const u8) ?[]const u8`.
pub fn parse(environment: anytype, comptime options: ParseOptions) Result {
    var config = default;
    inline for (settings) |setting| {
        if (environment.get(setting.variable)) |text| {
            @field(config, setting.field) = switch (number_parse(setting, text)) {
                .valid => |value| value,
                .invalid => |invalid| return .{ .invalid = invalid },
            };
        }
    }
    inline for (flags) |flag| {
        if (environment.get(flag.variable)) |text| {
            @field(config, flag.field) = switch (flag_parse(flag, text)) {
                .valid => |value| value,
                .invalid => |invalid| return .{ .invalid = invalid },
            };
        }
    }
    assert(config.interval_ms >= 100);
    assert(config.available_percent_low < 100);
    if (!options.test_switches) {
        inline for (.{ "POOMD_ONLY_CGROUP", "POOMD_TEST_ANSWER" }) |variable| {
            if (environment.get(variable)) |text| {
                return invalid_result(variable, text, .test_build_only);
            }
        }
        assert(config.answer_automatic == null);
        return .{ .valid = config };
    }

    if (environment.get("POOMD_ONLY_CGROUP")) |text| {
        if (text.len == 0) return invalid_result("POOMD_ONLY_CGROUP", text, .empty);
        config.cgroup_required = text;
    }
    if (environment.get("POOMD_TEST_ANSWER")) |text| {
        // An automatic answer acts without asking, so it is only for a test's own cgroup.
        if (config.cgroup_required.len == 0) {
            return invalid_result("POOMD_TEST_ANSWER", text, .needs_only_cgroup);
        }
        config.answer_automatic = answer_automatic_parse(text) orelse
            return invalid_result("POOMD_TEST_ANSWER", text, .not_quit_or_resume);
    }
    return .{ .valid = config };
}

fn number_parse(
    comptime setting: Setting,
    text: []const u8,
) union(enum) { valid: u32, invalid: Invalid } {
    // parseInt's grammar, which settings have always had: decimal digits, a sign before them and
    // underscores between them. A number too large for a u32 overflows, and so does every
    // negative one but -0, which the range then judges as 0.
    const value = std.fmt.parseInt(u32, text, 10) catch |parse_error| switch (parse_error) {
        error.InvalidCharacter => {
            return .{ .invalid = invalid_of(setting.variable, text, .not_a_number) };
        },
        error.Overflow => {
            assert(text.len > 0);
            const reason: Invalid.Reason = if (text[0] == '-') .below_minimum else .above_maximum;
            return .{ .invalid = invalid_of(setting.variable, text, reason) };
        },
    };
    if (value < setting.value_min) {
        return .{ .invalid = invalid_of(setting.variable, text, .below_minimum) };
    }
    if (value > setting.value_max) {
        return .{ .invalid = invalid_of(setting.variable, text, .above_maximum) };
    }
    assert(value >= setting.value_min);
    assert(value <= setting.value_max);
    return .{ .valid = value };
}

fn flag_parse(
    comptime flag: Flag,
    text: []const u8,
) union(enum) { valid: bool, invalid: Invalid } {
    assert(flag.variable.len > 0);
    assert(std.mem.startsWith(u8, flag.variable, "POOMD_"));
    if (std.mem.eql(u8, text, "0")) return .{ .valid = false };
    if (std.mem.eql(u8, text, "1")) return .{ .valid = true };
    return .{ .invalid = invalid_of(flag.variable, text, .not_zero_or_one) };
}

/// Only the answers that act without the user: opening the monitor needs someone to look at it.
fn answer_automatic_parse(text: []const u8) ?Answer {
    const answer = std.meta.stringToEnum(Answer, text) orelse return null;
    return switch (answer) {
        .quit, .@"resume" => answer,
        .monitor => null,
    };
}

fn invalid_of(variable: []const u8, value: []const u8, reason: Invalid.Reason) Invalid {
    assert(variable.len > 0);
    assert(std.mem.startsWith(u8, variable, "POOMD_"));
    return .{ .variable = variable, .value = value, .reason = reason };
}

fn invalid_result(variable: []const u8, value: []const u8, reason: Invalid.Reason) Result {
    return .{ .invalid = invalid_of(variable, value, reason) };
}

/// An environment for tests: a fixed list of variables.
const EnvironmentTest = struct {
    variables: []const struct { name: []const u8, value: []const u8 },

    fn get(environment: EnvironmentTest, name: [*:0]const u8) ?[]const u8 {
        for (environment.variables) |variable| {
            if (std.mem.eql(u8, variable.name, std.mem.span(name))) return variable.value;
        }
        return null;
    }
};

test "parse: no variables give the defaults" {
    inline for (.{ false, true }) |test_switches| {
        const result = parse(EnvironmentTest{ .variables = &.{} }, .{
            .test_switches = test_switches,
        });
        try std.testing.expectEqual(default, result.valid);
    }
}

test "parse: valid values are taken" {
    const result = parse(EnvironmentTest{ .variables = &.{
        .{ .name = "POOMD_LOW_PERCENT", .value = "99" },
        .{ .name = "POOMD_INTERVAL_MS", .value = "200" },
        .{ .name = "POOMD_WATCH_ONLY", .value = "1" },
        .{ .name = "POOMD_ONLY_CGROUP", .value = "probe" },
        .{ .name = "POOMD_TEST_ANSWER", .value = "resume" },
    } }, .{ .test_switches = true });
    try std.testing.expectEqual(99, result.valid.available_percent_low);
    try std.testing.expectEqual(200, result.valid.interval_ms);
    try std.testing.expect(result.valid.watch_only);
    try std.testing.expectEqualStrings("probe", result.valid.cgroup_required);
    try std.testing.expectEqual(.@"resume", result.valid.answer_automatic.?);

    const watch_off = parse(EnvironmentTest{ .variables = &.{
        .{ .name = "POOMD_WATCH_ONLY", .value = "0" },
    } }, .{ .test_switches = false });
    try std.testing.expect(!watch_off.valid.watch_only);
}

test "parse: a sign and underscores are taken, as parseInt takes them" {
    // Settings that ran before the parser checked overflow must run after it.
    const result = parse(EnvironmentTest{ .variables = &.{
        .{ .name = "POOMD_LOW_PERCENT", .value = "+15" },
        .{ .name = "POOMD_INTERVAL_MS", .value = "1_000" },
    } }, .{ .test_switches = false });
    try std.testing.expectEqual(15, result.valid.available_percent_low);
    try std.testing.expectEqual(1000, result.valid.interval_ms);
}

test "parse: invalid values are refused, with the reason" {
    // Each case sets one variable, at and past the edges of its range.
    const cases = [_]struct { name: []const u8, value: []const u8, reason: Invalid.Reason }{
        .{ .name = "POOMD_LOW_PERCENT", .value = "0", .reason = .below_minimum },
        .{ .name = "POOMD_LOW_PERCENT", .value = "100", .reason = .above_maximum },
        .{ .name = "POOMD_LOW_PERCENT", .value = "99999999999", .reason = .above_maximum },
        .{ .name = "POOMD_LOW_PERCENT", .value = "-15", .reason = .below_minimum },
        .{ .name = "POOMD_LOW_PERCENT", .value = "-0", .reason = .below_minimum },
        .{ .name = "POOMD_LOW_PERCENT", .value = "_15", .reason = .not_a_number },
        .{ .name = "POOMD_LOW_PERCENT", .value = "15%", .reason = .not_a_number },
        .{ .name = "POOMD_LOW_PERCENT", .value = "", .reason = .not_a_number },
        .{ .name = "POOMD_INTERVAL_MS", .value = "99", .reason = .below_minimum },
        .{ .name = "POOMD_INTERVAL_MS", .value = "10001", .reason = .above_maximum },
        .{ .name = "POOMD_INTERVAL_MS", .value = "99999999999", .reason = .above_maximum },
        .{ .name = "POOMD_WATCH_ONLY", .value = "", .reason = .not_zero_or_one },
        .{ .name = "POOMD_WATCH_ONLY", .value = "yes", .reason = .not_zero_or_one },
        .{ .name = "POOMD_WATCH_ONLY", .value = "2", .reason = .not_zero_or_one },
        .{ .name = "POOMD_WATCH_ONLY", .value = "01", .reason = .not_zero_or_one },
        .{ .name = "POOMD_ONLY_CGROUP", .value = "", .reason = .empty },
        .{ .name = "POOMD_TEST_ANSWER", .value = "quit", .reason = .needs_only_cgroup },
    };
    for (cases) |case| {
        const result = parse(EnvironmentTest{ .variables = &.{
            .{ .name = case.name, .value = case.value },
        } }, .{ .test_switches = true });
        try std.testing.expectEqual(case.reason, result.invalid.reason);
        try std.testing.expectEqualStrings(case.name, result.invalid.variable);
    }
    const monitor = parse(EnvironmentTest{ .variables = &.{
        .{ .name = "POOMD_ONLY_CGROUP", .value = "probe" },
        .{ .name = "POOMD_TEST_ANSWER", .value = "monitor" },
    } }, .{ .test_switches = true });
    try std.testing.expectEqual(.not_quit_or_resume, monitor.invalid.reason);
    const old_kill = parse(EnvironmentTest{ .variables = &.{
        .{ .name = "POOMD_ONLY_CGROUP", .value = "probe" },
        .{ .name = "POOMD_TEST_ANSWER", .value = "kill" },
    } }, .{ .test_switches = true });
    try std.testing.expectEqual(.not_quit_or_resume, old_kill.invalid.reason);
}

test "parse: a build for users refuses the test switches" {
    // Either switch alone, set as a test would set it, stops poomd rather than being ignored.
    inline for (.{ "POOMD_ONLY_CGROUP", "POOMD_TEST_ANSWER" }) |name| {
        const result = parse(EnvironmentTest{ .variables = &.{
            .{ .name = name, .value = "probe" },
        } }, .{ .test_switches = false });
        try std.testing.expectEqual(.test_build_only, result.invalid.reason);
        try std.testing.expectEqualStrings(name, result.invalid.variable);
    }
}
