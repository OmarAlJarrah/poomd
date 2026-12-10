//! Checks the parts of TigerStyle that a machine can check, in every Zig file of the repository,
//! so that `zig build test` fails when one is broken. AGENTS.md lists the rest, which need a
//! reader. `zig fmt --check` runs beside it, as another step of `zig build test`.
//!
//! It runs from the repository's root, where build.zig points it, and reads the files there.
//! It also checks that main.zig's test block imports every file, since Zig compiles the tests
//! of the files it reaches, and a file left out would lose its tests without a word. Its second
//! test holds each rule to a violation planted on purpose, in testdata/tidy-planted.zig or, for
//! the two that file does not hold, in the test itself.

const std = @import("std");
const assert = std.debug.assert;

const line_columns_max = 100;
const function_lines_max = 70;
/// A function this short forwards a call or answers a field, and its callee's assertions cover
/// it: the assertion density leaves it out, so that it asks for assertions where there is logic.
const function_lines_trivial_max = 4;
const assertions_per_function_min = 2;
const files_max = 64;
const file_bytes_max = 1024 * 1024;
const lines_max = 16 * 1024;
const functions_open_max = 8;

/// Words that mark work left undone, where TigerStyle allows no technical debt. Each is split
/// so that this file does not match itself.
const debt_markers = [_][]const u8{ "TO" ++ "DO", "FIX" ++ "ME", "XX" ++ "X", "HA" ++ "CK" };

/// Dynamic allocation, which poomd does not do at all: only this test allocates.
const allocation_markers = [_][]const u8{
    "Alloc" ++ "ator",
    "std." ++ "heap",
    "Array" ++ "List",
    "Hash" ++ "Map",
    "alloc" ++ "Print",
    "." ++ "alloc(",
    "mal" ++ "loc(",
};

const assertion_marker = "assert" ++ "(";

/// The file that breaks tidy's rules on purpose, but for the two plants the test adds itself.
const plant_path = "testdata/tidy-planted.zig";
/// Ends each planted line, before the name of the finding that the line must draw.
const plant_marker = "draws: ";
const findings_max = 16;

/// The rules tidy checks. Each has a plant, a violation its second test must find, so that a
/// rule that stopped recognizing anything fails that test instead of passing a clean tree.
const Rule = enum {
    file_name,
    file_utf8,
    file_imported,
    line_columns,
    debt,
    allocation,
    comment_spaced,
    function_name,
    function_lines,
    function_end,
    assertion_density,

    fn text(rule: Rule) []const u8 {
        return switch (rule) {
            .file_name => "file names are snake_case",
            .file_utf8 => "files are UTF-8",
            .file_imported => "main.zig's test block imports every file, or its tests never run",
            .line_columns => "lines have 100 columns at most",
            .debt => "no technical debt: do it now, or not at all",
            .allocation => "poomd allocates no memory dynamically",
            .comment_spaced => "comments have a space after the slashes",
            .function_name => "function names are snake_case, or TitleCase ending in Type",
            .function_lines => "functions have 70 lines at most",
            .function_end => "tidy finds no end to this function: its brace is not at its indent",
            .assertion_density => "two assertions a function on average, across production code",
        };
    }
};

/// A rule broken at a line of a file, or at line 0 for the file as a whole.
const Finding = struct {
    line_number: u32,
    rule: Rule,
};

const Findings = struct {
    list: [findings_max]Finding,
    count: u32,

    const empty = Findings{ .list = undefined, .count = 0 };

    fn add(findings: *Findings, finding: Finding) void {
        assert(findings.count < findings_max);
        assert(finding.line_number <= lines_max);
        findings.list[findings.count] = finding;
        findings.count += 1;
    }

    fn contains(findings: *const Findings, finding: Finding) bool {
        for (findings.list[0..findings.count]) |kept| {
            if (std.meta.eql(kept, finding)) return true;
        }
        return false;
    }
};

const Totals = struct {
    files: u32,
    functions: u32,
    assertions: u32,
    problems: u32,
    /// Where the findings are kept instead of printed, for the test of the plants.
    findings: ?*Findings,

    const empty = Totals{
        .files = 0,
        .functions = 0,
        .assertions = 0,
        .problems = 0,
        .findings = null,
    };

    /// Counts a problem, and keeps it when the findings are kept: false when they are not, and
    /// the caller prints it.
    fn problem_add(totals: *Totals, finding: Finding) bool {
        const problems_before = totals.problems;
        totals.problems += 1;
        assert(totals.problems > problems_before);
        const findings = totals.findings orelse return false;
        findings.add(finding);
        return true;
    }
};

/// What a file is, which decides the rules that apply to it.
const FileKind = enum {
    /// Counted for assertion density, up to its first test.
    production,
    /// A file of tests, which check with expect, not assert.
    tests,
    /// build.zig, a script for the build system.
    build,
    /// This file, the only one that allocates.
    tidy,

    fn of(name: []const u8) FileKind {
        if (std.mem.eql(u8, name, "build.zig")) return .build;
        if (std.mem.eql(u8, name, "tidy.zig")) return .tidy;
        if (std.mem.endsWith(u8, name, "_test.zig")) return .tests;
        return .production;
    }
};

const FunctionOpen = struct {
    line_number: u32,
    indent: u32,
    /// A function that returns a type, named in TitleCase as Zig's style asks: it declares the
    /// type, whose methods are functions of their own, so its length is not a function's.
    returns_type: bool,
};

/// The functions open at a line of a file, innermost last: a function opens at its signature's
/// line, and closes at the brace that sits at the signature's indent.
const Functions = struct {
    open: [functions_open_max]FunctionOpen,
    count: u32,

    const empty = Functions{ .open = undefined, .count = 0 };

    fn line_track(
        functions: *Functions,
        path: Path,
        line_number: u32,
        line: []const u8,
        density_counted: bool,
        totals: *Totals,
    ) !void {
        assert(functions.count <= functions_open_max);
        const trimmed = std.mem.trimStart(u8, line, " ");
        const indent: u32 = @intCast(line.len - trimmed.len);
        if (function_starts(trimmed)) {
            const name = function_name(trimmed);
            if (!function_name_valid(name)) path_report(path, line_number, .function_name, totals);
            if (function_ends_on_its_line(trimmed)) return;
            if (functions.count == functions_open_max) return error.FunctionsTooDeep;
            functions.open[functions.count] = .{
                .line_number = line_number,
                .indent = indent,
                .returns_type = std.ascii.isUpper(name[0]),
            };
            functions.count += 1;
            return;
        }
        if (functions.count == 0) return;
        const open = functions.open[functions.count - 1];
        if (indent != open.indent) return;
        if (!function_closes(trimmed)) return;
        functions.count -= 1;
        if (open.returns_type) return; // A type's declaration: its methods count one by one.

        const function_lines = line_number - open.line_number + 1;
        if (function_lines > function_lines_max) {
            path_report(path, open.line_number, .function_lines, totals);
        }
        if (!density_counted) return;
        if (function_lines > function_lines_trivial_max) totals.functions += 1;
    }
};

test "tidy: TigerStyle's mechanical rules hold" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var totals = Totals.empty;

    const root = std.Io.Dir.cwd();
    try file_check(io, gpa, root, .{ .directory = "", .name = "build.zig" }, &totals);
    var source = try root.openDir(io, "src", .{ .iterate = true });
    defer source.close(io);
    const main_text = try source.readFileAlloc(io, "main.zig", gpa, .limited(file_bytes_max));
    defer gpa.free(main_text);

    var walker = try source.walk(gpa);
    defer walker.deinit();
    for (0..files_max + 1) |_| {
        const entry = try walker.next(io) orelse break;
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.basename, ".zig")) continue;
        const path = Path{ .directory = "src/", .name = entry.path };
        try file_check(io, gpa, entry.dir, path, &totals);
        try file_imported_check(gpa, main_text, path, &totals);
    } else return error.TooManyFiles;

    density_check(&totals);
    assert(totals.files > 1);
    try std.testing.expectEqual(0, totals.problems);
}

test "tidy: each rule draws the finding planted for it, and no other" {
    // A rule that stopped recognizing anything would leave the tree clean, and pass. So each rule
    // is broken on purpose, most on a line of the plant file that names the finding it must draw,
    // and tidy must find exactly those.
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const limit = std.Io.Limit.limited(file_bytes_max);
    const plants = try std.Io.Dir.cwd().readFileAlloc(io, plant_path, gpa, limit);
    defer gpa.free(plants);
    // The plant file stays valid UTF-8, as every file of the repository does, so the line that
    // is not is added here.
    const text = try std.mem.concat(gpa, u8, &.{ plants, "// \xff draws: file_utf8\n" });
    defer gpa.free(text);

    var found = Findings.empty;
    var totals = Totals.empty;
    totals.findings = &found;
    const path = Path{ .directory = "testdata/", .name = std.fs.path.basename(plant_path) };
    try text_check(path, text, &totals);
    try file_imported_check(gpa, "", path, &totals);
    density_check(&totals);

    // The file as a whole draws three: its name has a hyphen, main.zig's text is empty here, and
    // its one long function holds one assertion where two are due.
    var planted = Findings.empty;
    planted.add(.{ .line_number = 0, .rule = .file_name });
    planted.add(.{ .line_number = 0, .rule = .file_imported });
    planted.add(.{ .line_number = 0, .rule = .assertion_density });
    try planted_findings(text, &planted);

    // Each rule has its plant, so that a new rule comes with one.
    for (std.enums.values(Rule)) |rule| {
        for (planted.list[0..planted.count]) |finding| {
            if (finding.rule == rule) break;
        } else return error.RuleNotPlanted;
    }
    for (planted.list[0..planted.count]) |finding| try std.testing.expect(found.contains(finding));
    for (found.list[0..found.count]) |finding| try std.testing.expect(planted.contains(finding));
    try std.testing.expectEqual(planted.count, totals.problems);
}

fn file_check(
    io: std.Io,
    gpa: std.mem.Allocator,
    directory: std.Io.Dir,
    path: Path,
    totals: *Totals,
) !void {
    assert(path.name.len > 0);
    const basename = std.fs.path.basename(path.name);
    const text = try directory.readFileAlloc(io, basename, gpa, .limited(file_bytes_max));
    defer gpa.free(text);
    try text_check(path, text, totals);
}

/// The rules that `path`'s name and its `text` break, if any.
fn text_check(path: Path, text: []const u8, totals: *Totals) !void {
    assert(path.name.len > 0);
    const problems_before = totals.problems;
    totals.files += 1;
    assert(totals.files <= files_max + 1); // build.zig, and the files of src.
    const basename = std.fs.path.basename(path.name);
    if (!name_snake_case(basename)) path_report(path, 0, .file_name, totals);

    const kind = FileKind.of(path.name);
    // Assertion density is for production code, up to its tests and their helpers.
    var density_counted = kind == .production;
    var functions = Functions.empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var line_number: u32 = 0;
    for (0..lines_max + 1) |_| {
        const line = lines.next() orelse break;
        line_number += 1;
        line_check(path, line_number, line, kind == .tidy, totals);
        if (std.mem.startsWith(u8, line, "test ")) density_counted = false;
        if (density_counted) totals.assertions += assertions_count(line);
        try functions.line_track(path, line_number, line, density_counted, totals);
    } else return error.FileTooLong;

    if (functions.count > 0) {
        path_report(path, functions.open[0].line_number, .function_end, totals);
    }
    assert(totals.problems >= problems_before);
}

/// Every file of src but main.zig itself and this test, which build.zig runs on its own, is
/// imported in main.zig's test block.
fn file_imported_check(
    gpa: std.mem.Allocator,
    main_text: []const u8,
    path: Path,
    totals: *Totals,
) !void {
    assert(path.name.len > 0);
    if (std.mem.eql(u8, path.name, "main.zig")) return;
    if (std.mem.eql(u8, path.name, "tidy.zig")) return;
    const import_line = try std.fmt.allocPrint(gpa, "    _ = @import(\"{s}\");\n", .{path.name});
    defer gpa.free(import_line);
    if (std.mem.indexOf(u8, main_text, import_line) == null) {
        path_report(path, 0, .file_imported, totals);
    }
}

/// TigerStyle asks for two assertions a function on average, across production code.
fn density_check(totals: *Totals) void {
    assert(totals.files > 0);
    if (totals.assertions >= assertions_per_function_min * totals.functions) return;
    const finding = Finding{ .line_number = 0, .rule = .assertion_density };
    if (totals.problem_add(finding)) return;
    std.debug.print("tidy: {d} assertions for {d} functions, under {d} a function\n", .{
        totals.assertions, totals.functions, assertions_per_function_min,
    });
}

const Path = struct {
    directory: []const u8,
    name: []const u8,
};

/// The rules a single line breaks, if any.
fn line_check(
    path: Path,
    line_number: u32,
    line: []const u8,
    allocation_allowed: bool,
    totals: *Totals,
) void {
    assert(line_number > 0);
    assert(std.mem.indexOfScalar(u8, line, '\n') == null);

    const columns = std.unicode.utf8CountCodepoints(line) catch {
        path_report(path, line_number, .file_utf8, totals);
        return;
    };
    assert(columns <= line.len); // A codepoint takes one byte at least.
    if (columns > line_columns_max) path_report(path, line_number, .line_columns, totals);
    for (debt_markers) |marker| {
        if (std.mem.indexOf(u8, line, marker) != null) {
            path_report(path, line_number, .debt, totals);
        }
    }
    if (!allocation_allowed) {
        for (allocation_markers) |marker| {
            if (std.mem.indexOf(u8, line, marker) != null) {
                path_report(path, line_number, .allocation, totals);
            }
        }
    }
    if (!comments_spaced(std.mem.trimStart(u8, line, " "))) {
        path_report(path, line_number, .comment_spaced, totals);
    }
}

fn assertions_count(line: []const u8) u32 {
    const trimmed = std.mem.trimStart(u8, line, " ");
    if (std.mem.startsWith(u8, trimmed, "//")) return 0;
    const count: u32 = @intCast(std.mem.count(u8, line, assertion_marker));
    assert(count <= line.len);
    return count;
}

/// Whether the line declares a function with a body, as opposed to an extern declaration.
fn function_starts(trimmed: []const u8) bool {
    assert(trimmed.len == 0 or trimmed[0] != ' ');
    if (std.mem.indexOf(u8, trimmed, "extern ") != null) return false;
    const qualifiers = [_][]const u8{ "pub ", "export ", "inline " };
    var rest = trimmed;
    for (0..qualifiers.len) |_| {
        const qualifier = for (qualifiers) |qualifier| {
            if (std.mem.startsWith(u8, rest, qualifier)) break qualifier;
        } else break;
        rest = rest[qualifier.len..];
    }
    const starts = std.mem.startsWith(u8, rest, "fn ");
    if (starts) assert(std.mem.indexOf(u8, trimmed, "fn ") != null);
    return starts;
}

/// A function's closing brace: alone, or with a comment after it.
fn function_closes(trimmed: []const u8) bool {
    if (!std.mem.startsWith(u8, trimmed, "}")) return false;
    const rest = std.mem.trimStart(u8, trimmed["}".len..], " ");
    if (rest.len == 0) return true;
    return std.mem.startsWith(u8, rest, "//");
}

fn function_ends_on_its_line(trimmed: []const u8) bool {
    assert(trimmed.len > 0);
    if (!std.mem.endsWith(u8, trimmed, "}")) return false;
    return std.mem.indexOfScalar(u8, trimmed, '{') != null;
}

/// The name in a line that `function_starts`.
fn function_name(trimmed: []const u8) []const u8 {
    const start = (std.mem.indexOf(u8, trimmed, "fn ") orelse unreachable) + "fn ".len;
    assert(start <= trimmed.len);
    var end = start;
    while (end < trimmed.len) : (end += 1) {
        const character = trimmed[end];
        if (character == '_') continue;
        if (!std.ascii.isAlphanumeric(character)) break;
    }
    assert(end <= trimmed.len);
    return trimmed[start..end];
}

/// snake_case, which holds no capitals: no camelCase. A function that returns a type is named
/// in TitleCase ending in "Type", as in Zig's own style: `DaemonType`.
fn function_name_valid(name: []const u8) bool {
    if (name.len == 0) return false;
    if (std.ascii.isUpper(name[0])) return std.mem.endsWith(u8, name, "Type");
    for (name) |character| {
        if (std.ascii.isUpper(character)) return false;
    }
    return true;
}

fn name_snake_case(name: []const u8) bool {
    assert(name.len > 0);
    assert(std.mem.indexOfScalar(u8, name, '/') == null); // A name, not a path.
    for (name) |character| {
        if (std.ascii.isLower(character)) continue;
        if (std.ascii.isDigit(character)) continue;
        if (character == '_') continue;
        if (character == '.') continue;
        return false;
    }
    return true;
}

/// Whether the line's comment, if it has one, is spaced.
fn comments_spaced(trimmed: []const u8) bool {
    const index = comment_index(trimmed) orelse return true;
    return comment_spaced(trimmed[index..]);
}

/// Where the line's comment starts, outside string and character literals; null for none.
fn comment_index(trimmed: []const u8) ?usize {
    // A line of a multiline string literal is all string.
    if (std.mem.startsWith(u8, trimmed, "\\\\")) return null;
    var quote: ?u8 = null;
    var index: usize = 0;
    for (0..trimmed.len) |_| {
        if (index >= trimmed.len) break;
        const character = trimmed[index];
        index += 1;
        if (quote) |quote_open| {
            if (character == '\\') {
                index += 1; // The escaped character, a quote included, ends nothing.
            } else if (character == quote_open) {
                quote = null;
            }
            continue;
        }
        switch (character) {
            '"', '\'' => quote = character,
            '/' => if (index < trimmed.len) {
                if (trimmed[index] == '/') return index - 1;
            },
            else => {},
        }
    }
    return null;
}

/// "// Text", "/// Text" and "//! Text", or the slashes alone on an empty comment line.
fn comment_spaced(trimmed: []const u8) bool {
    assert(std.mem.startsWith(u8, trimmed, "//"));
    var rest = trimmed["//".len..];
    if (rest.len > 0) {
        if (rest[0] == '/') rest = rest[1..];
    }
    if (rest.len > 0) {
        if (rest[0] == '!') rest = rest[1..];
    }
    assert(rest.len < trimmed.len);
    if (rest.len == 0) return true;
    return rest[0] == ' ';
}

fn path_report(path: Path, line_number: u32, rule: Rule, totals: *Totals) void {
    assert(path.name.len > 0);
    assert(line_number <= lines_max);
    if (totals.problem_add(.{ .line_number = line_number, .rule = rule })) return;
    const location = .{ path.directory, path.name, line_number, rule.text() };
    std.debug.print("{s}{s}:{d}: {s}\n", location);
}

/// The findings that the lines of `text` say they draw: a line holding `plant_marker` and a
/// rule's name must draw that rule's finding.
fn planted_findings(text: []const u8, planted: *Findings) !void {
    assert(text.len > 0);
    var lines = std.mem.splitScalar(u8, text, '\n');
    var line_number: u32 = 0;
    for (0..lines_max + 1) |_| {
        const line = lines.next() orelse break;
        line_number += 1;
        const index = std.mem.indexOf(u8, line, plant_marker) orelse continue;
        const name = std.mem.trimEnd(u8, line[index + plant_marker.len ..], " ");
        const rule = std.meta.stringToEnum(Rule, name) orelse return error.PlantNamesNoRule;
        planted.add(.{ .line_number = line_number, .rule = rule });
    } else return error.FileTooLong;
    assert(line_number > 0);
}

test function_starts {
    try std.testing.expect(function_starts("fn tick(daemon: *Daemon) void {"));
    try std.testing.expect(function_starts("pub fn main() noreturn {"));
    try std.testing.expect(function_starts("pub inline fn x() void {}"));
    try std.testing.expect(!function_starts("extern \"c\" fn getenv(name: [*:0]const u8) ?u8;"));
    try std.testing.expect(!function_starts("pub extern \"c\" fn read(fd: i32) isize;"));
    try std.testing.expect(!function_starts("// fn in a comment"));
    try std.testing.expect(!function_starts("const callback: fn () void = undefined;"));
}

test function_name_valid {
    try std.testing.expect(function_name_valid(function_name("fn growers_find(x: X) u32 {")));
    try std.testing.expect(function_name_valid(function_name("fn TableType(T: type) type {")));
    try std.testing.expect(!function_name_valid(function_name("fn growerFind(x: X) u32 {")));
    try std.testing.expect(!function_name_valid(function_name("fn (x: X) u32 {")));
    // TitleCase is for a function that returns a type, whose name says so.
    try std.testing.expect(!function_name_valid(function_name("fn Table(T: type) type {")));
    try std.testing.expect(!function_name_valid(function_name("fn Grow() void {")));
}

test function_closes {
    try std.testing.expect(function_closes("}"));
    try std.testing.expect(function_closes("} // The loop never ends."));
    try std.testing.expect(!function_closes("};"));
    try std.testing.expect(!function_closes("},"));
    try std.testing.expect(!function_closes("} else {"));
    try std.testing.expect(!function_closes("return;"));
}

test comments_spaced {
    try std.testing.expect(comments_spaced("// A sentence."));
    try std.testing.expect(comments_spaced("/// A doc comment."));
    try std.testing.expect(comments_spaced("//! A file comment."));
    try std.testing.expect(comments_spaced("//"));
    try std.testing.expect(comments_spaced("x += 1; // After code."));
    // Slashes inside a string, a character literal or a multiline string are no comment.
    try std.testing.expect(comments_spaced("const url = \"https://example.org\";"));
    try std.testing.expect(comments_spaced("f(\" //x\", '\"'); // Fine."));
    try std.testing.expect(comments_spaced("f(\"\\\" //x\");"));
    try std.testing.expect(comments_spaced("\\\\//x"));
    try std.testing.expect(!comments_spaced("//A sentence."));
    try std.testing.expect(!comments_spaced("///A doc comment."));
    try std.testing.expect(!comments_spaced("x += 1; //After code."));
    try std.testing.expect(!comments_spaced("f('\"'); //After a quote character."));
}

test FileKind {
    try std.testing.expectEqual(.production, FileKind.of("linux/procfs.zig"));
    try std.testing.expectEqual(.tests, FileKind.of("daemon_test.zig"));
    try std.testing.expectEqual(.build, FileKind.of("build.zig"));
    try std.testing.expectEqual(.tidy, FileKind.of("tidy.zig"));
}
