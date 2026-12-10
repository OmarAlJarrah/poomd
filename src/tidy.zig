//! Checks the parts of TigerStyle that a machine can check, in every Zig file of the repository,
//! so that `zig build test` fails when one is broken. AGENTS.md lists the rest, which need a
//! reader. `zig fmt --check` runs beside it, as another step of `zig build test`.
//!
//! It runs from the repository's root, where build.zig points it, and reads the files there.
//! Zig compiles only what a build reaches, so tidy also checks that main.zig's test block imports
//! every file, or a file left out would lose its tests without a word, and that code names every
//! function, or one nothing names would never even be type-checked. Its second test holds each
//! rule to a violation planted on purpose, in testdata/tidy-planted.zig or, for the two that file
//! does not hold, in the test itself.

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
    ".allo" ++ "cator",
    "std." ++ "heap",
    "Array" ++ "List",
    "Hash" ++ "Map",
    "alloc" ++ "Print",
    "." ++ "alloc(",
    "mal" ++ "loc(",
    "cal" ++ "loc(",
    "real" ++ "loc(",
    "aligned_al" ++ "loc(",
    "posix_mema" ++ "lign(",
    "str" ++ "dup(",
    "strn" ++ "dup(",
    "as" ++ "printf(",
};

const assertion_marker = "assert" ++ "(";

/// The file that breaks tidy's rules on purpose, but for the two plants the test adds itself.
const plant_path = "testdata/tidy-planted.zig";
/// The functions that no code names, since what runs them calls them: the program's entry point,
/// and the build runner's.
const functions_called_unnamed = [_][]const u8{ "main", "build" };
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
    function_called,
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
            .function_called => "no code names this function, so Zig never compiles it",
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
    /// Every name that code says, outside comments and literals, with how often it says it.
    names: std.StringHashMapUnmanaged(u32),
    /// Every function with a body, and how many share each name, looked up in `names` once
    /// every file is read.
    declarations: std.ArrayList(Declaration),
    declarations_named: std.StringHashMapUnmanaged(u32),
    /// Owns what outlives a file's text: the names, and the declarations' paths.
    arena: std.mem.Allocator,

    fn init(arena: std.mem.Allocator) Totals {
        return .{
            .files = 0,
            .functions = 0,
            .assertions = 0,
            .problems = 0,
            .findings = null,
            .names = .empty,
            .declarations = .empty,
            .declarations_named = .empty,
            .arena = arena,
        };
    }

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

    /// Counts the names that a line says in code.
    fn names_add(totals: *Totals, trimmed: []const u8) !void {
        var names = LineNames.init(trimmed);
        for (0..trimmed.len + 1) |_| {
            const name = names.next() orelse break;
            try name_count(&totals.names, totals.arena, name);
        } else unreachable; // Each name takes one character at least.
    }

    fn declaration_add(
        totals: *Totals,
        path: Path,
        line_number: u32,
        name: []const u8,
        exported: bool,
    ) !void {
        assert(line_number > 0);
        assert(name.len > 0);
        try totals.declarations.append(totals.arena, .{
            .path = .{ .directory = path.directory, .name = try totals.arena.dupe(u8, path.name) },
            .line_number = line_number,
            .name = try totals.arena.dupe(u8, name),
            .exported = exported,
        });
        try name_count(&totals.declarations_named, totals.arena, name);
    }

    fn name_count(
        counts: *std.StringHashMapUnmanaged(u32),
        arena: std.mem.Allocator,
        name: []const u8,
    ) !void {
        assert(name.len > 0);
        const entry = try counts.getOrPut(arena, name);
        if (entry.found_existing) {
            entry.value_ptr.* += 1;
        } else {
            entry.key_ptr.* = try arena.dupe(u8, name); // The line's text is freed with its file.
            entry.value_ptr.* = 1;
        }
    }
};

/// A function's declaration, kept until every file is read.
const Declaration = struct {
    path: Path,
    line_number: u32,
    name: []const u8,
    /// Zig compiles an exported function whether or not code names it.
    exported: bool,
};

/// The names a line says in code, one by one: before its comment, and outside string and
/// character literals, so that a name in a comment or a message calls nothing.
const LineNames = struct {
    line: []const u8,
    index: usize,

    fn init(trimmed: []const u8) LineNames {
        // A line of a multiline string literal is all string.
        const string = std.mem.startsWith(u8, trimmed, "\\\\");
        return .{ .line = trimmed, .index = if (string) trimmed.len else 0 };
    }

    fn next(names: *LineNames) ?[]const u8 {
        const line = names.line;
        for (0..line.len + 1) |_| {
            if (names.index >= line.len) return null;
            const start = names.index;
            const character = line[start];
            if (literal_opens(character)) {
                names.index = literal_end(line, start);
                continue;
            }
            if (std.mem.startsWith(u8, line[start..], "//")) {
                names.index = line.len;
                return null;
            }
            var end = start;
            for (line[start..]) |byte| {
                if (!name_character(byte)) break;
                end += 1;
            }
            names.index = @max(end, start + 1);
            assert(names.index > start);
            // A run that starts with a digit is a number, as 0x1F or 1_000.
            if (std.ascii.isAlphabetic(character) or character == '_') return line[start..end];
        }
        unreachable; // Each pass moves on by a character at least.
    }

    fn name_character(character: u8) bool {
        return std.ascii.isAlphanumeric(character) or character == '_';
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
            if (name.len > 0) {
                const exported = function_exported(trimmed);
                try totals.declaration_add(path, line_number, name, exported);
            }
            if (function_ends_on_its_line(trimmed)) return;
            if (functions.count == functions_open_max) return error.FunctionsTooDeep;
            // A TitleCase name returns a type; a line whose name tidy cannot read returns none.
            var returns_type = false;
            if (name.len > 0) returns_type = std.ascii.isUpper(name[0]);
            functions.open[functions.count] = .{
                .line_number = line_number,
                .indent = indent,
                .returns_type = returns_type,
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
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var totals = Totals.init(arena.allocator());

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
    function_called_check(&totals);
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

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var found = Findings.empty;
    var totals = Totals.init(arena.allocator());
    totals.findings = &found;
    const path = Path{ .directory = "testdata/", .name = std.fs.path.basename(plant_path) };
    try text_check(path, text, &totals);
    try file_imported_check(gpa, "", path, &totals);
    density_check(&totals);
    function_called_check(&totals);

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
        try totals.names_add(std.mem.trimStart(u8, line, " "));
        if (std.mem.startsWith(u8, line, "test ")) density_counted = false;
        if (density_counted) totals.assertions += assertions_count(line);
        try functions.line_track(path, line_number, line, density_counted, totals);
    } else return error.FileTooLong;

    if (functions.count > 0) {
        path_report(path, functions.open[functions.count - 1].line_number, .function_end, totals);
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
    const import_line = try std.fmt.allocPrint(gpa, "\n    _ = @import(\"{s}\");\n", .{path.name});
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

/// Zig compiles only the functions that code reaches, so one that no code names is never even
/// type-checked. An exported function is compiled all the same, and exempt. A name counts in
/// code alone, not in a comment or a literal. Names are matched by their text across the tree, so
/// a function passes when code says its name for anything: another function, a field, a variable.
/// A function named only by one that nothing calls passes until that one goes.
fn function_called_check(totals: *Totals) void {
    for (totals.declarations.items) |declaration| {
        if (declaration.exported) continue;
        const exempt = for (functions_called_unnamed) |name| {
            if (std.mem.eql(u8, name, declaration.name)) break true;
        } else false;
        if (exempt) continue;
        const declared = totals.declarations_named.get(declaration.name).?;
        // Each declaration says its own name once, in code.
        const said = totals.names.get(declaration.name).?;
        assert(declared > 0);
        assert(said >= declared);
        if (said > declared) continue;
        path_report(declaration.path, declaration.line_number, .function_called, totals);
    }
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
    if (std.mem.startsWith(u8, trimmed, "\\\\")) return 0;
    const code_end = comment_index(trimmed) orelse trimmed.len;
    const code = trimmed[0..code_end];
    var count: u32 = 0;
    var index: usize = 0;
    for (0..code.len + 1) |_| {
        if (index >= code.len) break;
        const character = code[index];
        if (literal_opens(character)) {
            index = literal_end(code, index);
            continue;
        }
        if (std.mem.startsWith(u8, code[index..], assertion_marker)) {
            // The name itself, not the end of a longer one such as my_assert(.
            var boundary = true;
            if (index > 0) boundary = !LineNames.name_character(code[index - 1]);
            if (boundary) count += 1;
            index += assertion_marker.len;
            continue;
        }
        index += 1;
    } else unreachable;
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

/// Whether a line that `function_starts` declares an exported function.
fn function_exported(trimmed: []const u8) bool {
    assert(function_starts(trimmed));
    // Only qualifiers come before the first "fn ", so the name and parameters are not searched.
    const qualifiers = trimmed[0 .. std.mem.indexOf(u8, trimmed, "fn ") orelse unreachable];
    assert(qualifiers.len < trimmed.len);
    return std.mem.indexOf(u8, qualifiers, "export ") != null;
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
    const code_end = comment_index(trimmed) orelse trimmed.len;
    const code = std.mem.trimEnd(u8, trimmed[0..code_end], " ");
    if (!std.mem.endsWith(u8, code, "}")) return false;
    return std.mem.indexOfScalar(u8, code, '{') != null;
}

/// The name in a line that `function_starts`.
fn function_name(trimmed: []const u8) []const u8 {
    const start = (std.mem.indexOf(u8, trimmed, "fn ") orelse unreachable) + "fn ".len;
    assert(start <= trimmed.len);
    var end = start;
    for (trimmed[start..]) |character| {
        if (character == '_') {
            end += 1;
            continue;
        }
        if (!std.ascii.isAlphanumeric(character)) break;
        end += 1;
    }
    assert(end <= trimmed.len);
    return trimmed[start..end];
}

/// snake_case, which holds no capitals: no camelCase. A function that returns a type is named
/// in TitleCase ending in "Type", as in Zig's own style: `DaemonType`.
fn function_name_valid(name: []const u8) bool {
    if (name.len == 0) return false;
    if (std.ascii.isUpper(name[0])) {
        if (name.len <= "Type".len) return false;
        if (!std.mem.endsWith(u8, name, "Type")) return false;
        return std.mem.indexOfScalar(u8, name, '_') == null;
    }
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
    var index: usize = 0;
    for (0..trimmed.len + 1) |_| {
        if (index >= trimmed.len) return null;
        const character = trimmed[index];
        if (literal_opens(character)) {
            index = literal_end(trimmed, index);
        } else if (std.mem.startsWith(u8, trimmed[index..], "//")) {
            return index;
        } else {
            index += 1;
        }
    } else unreachable; // Each pass moves on by a character at least.
}

/// Whether `character` opens a string or character literal.
fn literal_opens(character: u8) bool {
    return switch (character) {
        '"', '\'' => true,
        else => false,
    };
}

/// Where the string or character literal that opens at `start` ends: past its closing quote, or
/// at the end of the line when it has none.
fn literal_end(line: []const u8, start: usize) usize {
    const quote = line[start];
    assert(quote == '"' or quote == '\'');
    var index = start + 1;
    for (0..line.len) |_| {
        if (index >= line.len) return line.len;
        if (line[index] == '\\') {
            index += 2; // The escaped character, a quote included, ends nothing.
        } else if (line[index] == quote) {
            return index + 1;
        } else {
            index += 1;
        }
    } else return line.len;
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
    // TitleCase is for a function that returns a type, whose name says so, with no underscores.
    try std.testing.expect(!function_name_valid(function_name("fn Table(T: type) type {")));
    try std.testing.expect(!function_name_valid(function_name("fn Grow() void {")));
    try std.testing.expect(!function_name_valid(function_name("fn Type() type {")));
    try std.testing.expect(!function_name_valid(function_name("fn Foo_barType() type {")));
}

test assertions_count {
    // Only real assertions in code count: never comments, string literals or longer identifiers.
    try std.testing.expectEqual(1, assertions_count("    assert(a);"));
    try std.testing.expectEqual(1, assertions_count("    std.debug.assert(a);"));
    try std.testing.expectEqual(2, assertions_count("    assert(a); assert(b);"));
    try std.testing.expectEqual(0, assertions_count("    // assert(a);"));
    try std.testing.expectEqual(0, assertions_count("    x = 1; // assert(a);"));
    try std.testing.expectEqual(0, assertions_count("    const s = \"assert(a)\";"));
    try std.testing.expectEqual(0, assertions_count("    \\\\assert(a)"));
    try std.testing.expectEqual(0, assertions_count("    my_assert(a);"));
}

test function_ends_on_its_line {
    // A trailing inline comment must not hide a one-line function's closing brace.
    try std.testing.expect(function_ends_on_its_line("fn empty() void {}"));
    try std.testing.expect(function_ends_on_its_line("fn empty() void {} // Nothing to do."));
    try std.testing.expect(!function_ends_on_its_line("fn open() void { // Comment."));
}

test "text_check: empty function name does not crash, and nested unclosed reports inner line" {
    // Runs text_check on an unnamed multiline function and a nested unclosed method, verifying
    // no crash and that function_end points at the innermost unclosed function.
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var found = Findings.empty;
    var totals = Totals.init(arena.allocator());
    totals.findings = &found;
    const text =
        \\fn () void {
        \\    return;
        \\}
        \\fn OuterType() type {
        \\    fn inner() void {
        \\        return;
        \\      }
        \\}
    ;
    try text_check(.{ .directory = "", .name = "sample.zig" }, text, &totals);
    try std.testing.expect(found.contains(.{ .line_number = 1, .rule = .function_name }));
    try std.testing.expect(found.contains(.{ .line_number = 5, .rule = .function_end }));
}

test "file_imported_check: a commented-out import does not pass" {
    // Anchoring the import search at a newline prevents a commented-out import line from passing.
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var found = Findings.empty;
    var totals = Totals.init(arena.allocator());
    totals.findings = &found;
    const commented = "test {\n    //     _ = @import(\"foo.zig\");\n}\n";
    try file_imported_check(gpa, commented, .{ .directory = "src/", .name = "foo.zig" }, &totals);
    try std.testing.expect(found.contains(.{ .line_number = 0, .rule = .file_imported }));
}

test "line_check: catches C and Zig dynamic allocation markers" {
    // Verifies that C allocators and .allocator access draw the allocation finding outside tidy.
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const cases = [_][]const u8{
        "const a = std.testing." ++ "allocator;",
        "const p = " ++ "cal" ++ "loc(1, 8);",
        "const q = " ++ "real" ++ "loc(p, 16);",
        "const s = " ++ "str" ++ "dup(x);",
    };
    for (cases) |line| {
        var found = Findings.empty;
        var totals = Totals.init(arena.allocator());
        totals.findings = &found;
        line_check(.{ .directory = "src/", .name = "sample.zig" }, 1, line, false, &totals);
        try std.testing.expect(found.contains(.{ .line_number = 1, .rule = .allocation }));
    }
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

test LineNames {
    const lines = [_][]const u8{
        "const x = f(y.z, 0x1F); // Not w.",
        "log.info(\"could not start {s}\", .{name}); // \"Quoted\" after.",
        "if (c == '\"') g('\\'', @\"h i\");",
        "\\\\a multiline string, fn x()",
        "// fn only_a_comment()",
    };
    const said = [_][]const []const u8{
        &.{ "const", "x", "f", "y", "z" },
        &.{ "log", "info", "name" },
        &.{ "if", "c", "g" },
        &.{},
        &.{},
    };
    for (lines, said) |line, names_expected| {
        var names = LineNames.init(line);
        for (names_expected) |name| try std.testing.expectEqualStrings(name, names.next().?);
        try std.testing.expectEqual(null, names.next());
    }
}

test function_called_check {
    // Three functions that no other line names, each on a line of its own: the entry point and
    // the exported function are compiled all the same, so only the third draws the finding.
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var found = Findings.empty;
    var totals = Totals.init(arena.allocator());
    totals.findings = &found;
    const text =
        \\pub fn main() void {}
        \\pub export fn exported() void {}
        \\fn unnamed() void {}
    ;
    try text_check(.{ .directory = "", .name = "unnamed.zig" }, text, &totals);
    function_called_check(&totals);
    try std.testing.expectEqual(1, found.count);
    const finding = Finding{ .line_number = 3, .rule = .function_called };
    try std.testing.expectEqual(finding, found.list[0]);
}

test FileKind {
    try std.testing.expectEqual(.production, FileKind.of("linux/procfs.zig"));
    try std.testing.expectEqual(.tests, FileKind.of("daemon_test.zig"));
    try std.testing.expectEqual(.build, FileKind.of("build.zig"));
    try std.testing.expectEqual(.tidy, FileKind.of("tidy.zig"));
}
