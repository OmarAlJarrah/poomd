//! What README.md tells users that the code decides, checked while compiling: a default, a range
//! or a protected name changed in the code fails the build until the README says it too, and a
//! setting or a terminal the README adds fails it until the code has it.

const std = @import("std");
const assert = std.debug.assert;
const print = std.fmt.comptimePrint;

const config = @import("config.zig");
const default = config.default;
const policy = @import("policy.zig");

const readme = @embedFile("README.md");

const mib = 1024 * 1024;

/// The README as one line, every run of blanks made one space, so that a sentence reads the
/// same however its paragraph is wrapped.
const prose = prose: {
    @setEvalBranchQuota(64 * readme.len);
    var text: [readme.len]u8 = undefined;
    var length: usize = 0;
    for (readme) |character| {
        const blank = std.ascii.isWhitespace(character);
        if (blank) {
            if (std.mem.endsWith(u8, text[0..length], " ")) continue;
        }
        text[length] = if (blank) ' ' else character;
        length += 1;
    }
    assert(length <= readme.len);
    const result = text[0..length].*;
    break :prose &result;
};

/// Small counts, as the README spells them.
const numbers_spelt = [_][]const u8{
    "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten",
};

/// 1/`growers_alike_divisor`, as the README spells it.
const alike_spelt = switch (policy.growers_alike_divisor) {
    2 => "half",
    else => @compileError("spell 1/growers_alike_divisor here, as README.md says it"),
};

/// Sentences of the README that state a default, each written from the default it states.
const sentences = [_][]const u8{
    print("falls below {d}% and keeps falling", .{default.available_percent_low}),
    print("is below {d}%, now or by the next check", .{default.available_percent_low}),
    print("while {d}% of RAM is still available", .{default.available_percent_low}),
    print("dropped by {d} MiB or more", .{default.fall_bytes_min / mib}),
    print("the last {d} seconds at most", .{default.window_ms / std.time.ms_per_s}),
    print("grew by {d} MiB or more", .{default.growth_bytes_min / mib}),
    print("grew at least {s} as much", .{alike_spelt}),
    print("at most {s} processes", .{numbers_spelt[default.pauses_per_episode_max]}),
};

comptime {
    // Whole units, or the sentences would state a figure the code does not use.
    assert(default.fall_bytes_min % mib == 0);
    assert(default.growth_bytes_min % mib == 0);
    assert(default.window_ms % std.time.ms_per_s == 0);
    assert(default.pauses_per_episode_max < numbers_spelt.len);

    @setEvalBranchQuota(64 * sentences.len * prose.len);
    for (sentences) |sentence| {
        if (std.mem.indexOf(u8, prose, sentence) == null) {
            @compileError("README.md must say: " ++ sentence);
        }
    }
}

// The settings table: a row for each setting, with its default and its range, and no other.
comptime {
    @setEvalBranchQuota(64 * config.settings.len * readme.len);
    for (config.settings) |setting| {
        const value = @field(default, setting.field);
        const row_start = print("\n| `{s}` | `{d}` |", .{ setting.variable, value });
        const row_index = std.mem.indexOf(u8, readme, row_start) orelse
            @compileError("README.md's settings table must have a row: " ++ row_start[1..]);
        const row_rest = readme[row_index + 1 ..];
        const row = row_rest[0 .. std.mem.indexOfScalar(u8, row_rest, '\n') orelse row_rest.len];
        assert(std.mem.startsWith(u8, row, "| `POOMD_"));

        const range = print("{d} to {d}", .{ setting.value_min, setting.value_max });
        if (std.mem.indexOf(u8, row, range) == null) {
            @compileError("README.md's row for " ++ setting.variable ++ " must say: " ++ range);
        }
    }
    // A row for a setting config.zig does not read promises one that does nothing.
    if (std.mem.count(u8, readme, "\n| `POOMD_") != config.settings.len) {
        @compileError("README.md's settings table must have a row for each setting, and no more");
    }
}

// The terminals the README promises poomd never pauses, a word each: the start of every name
// the kernel gives one ("wezterm" for "wezterm-gui" and "wezterm-mux-ser").
comptime {
    @setEvalBranchQuota(64 * prose.len);
    const list_start = "Terminals and multiplexers: ";
    const list_index = std.mem.indexOf(u8, prose, list_start) orelse
        @compileError("README.md must list the terminals after: " ++ list_start);
    const list_rest = prose[list_index + list_start.len ..];
    const list = list_rest[0 .. std.mem.indexOfScalar(u8, list_rest, '.') orelse
        @compileError("README.md's list of terminals must end with a full stop")];

    var words: [policy.names_terminal.len][]const u8 = undefined;
    var words_count: u32 = 0;
    var tokens = std.mem.tokenizeSequence(u8, list, ", ");
    for (0..words.len + 1) |_| {
        const word = tokens.next() orelse break;
        if (words_count == words.len) {
            @compileError("README.md lists more terminals than policy.names_terminal holds");
        }
        words[words_count] = word;
        words_count += 1;
    }
    assert(words_count > 0);

    // A word that starts no protected name promises a terminal that poomd would pause.
    for (words[0..words_count]) |word| {
        for (policy.names_terminal) |name| {
            if (std.mem.startsWith(u8, name, word)) break;
        } else @compileError("README.md lists " ++ word ++ ", which policy.names_terminal lacks");
    }
    // A name that no word starts is a terminal the README leaves out.
    for (policy.names_terminal) |name| {
        for (words[0..words_count]) |word| {
            if (std.mem.startsWith(u8, name, word)) break;
        } else @compileError("README.md's list of terminals must name " ++ name);
    }
}
