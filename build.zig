const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // POOMD_ONLY_CGROUP and POOMD_TEST_ANSWER act without asking, so only a build for tests,
    // such as the integration tests, reads them.
    const test_switches = b.option(
        bool,
        "test-switches",
        "Read POOMD_ONLY_CGROUP and POOMD_TEST_ANSWER, for the integration tests",
    ) orelse false;
    const options = b.addOptions();
    options.addOption(bool, "test_switches", test_switches);

    const module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    module.addOptions("build_options", options);
    // Not through pkg-config, where "systemd" names the service manager and links nothing.
    module.linkSystemLibrary("systemd", .{ .use_pkg_config = .no });
    // main.zig checks at compile time that the unit agrees with its exit codes.
    module.addAnonymousImport("poomd.service", .{ .root_source_file = b.path("poomd.service") });
    // readme.zig checks at compile time that the README agrees with the defaults and names.
    module.addAnonymousImport("README.md", .{ .root_source_file = b.path("README.md") });

    const exe = b.addExecutable(.{ .name = "poomd", .root_module = module });
    b.installArtifact(exe);

    // The user unit, where systemd looks for user units under the prefix.
    b.installFile("poomd.service", "share/systemd/user/poomd.service");

    const test_step = b.step("test", "Run the unit tests, the style checks and zig fmt --check");
    // Zig analyzes only the code a build reaches, and the tests do not reach main: compiling the
    // executable too catches its errors.
    test_step.dependOn(&exe.step);
    const tests = b.addTest(.{ .root_module = module });
    test_step.dependOn(&b.addRunArtifact(tests).step);

    const tidy = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/tidy.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    const tidy_run = b.addRunArtifact(tidy);
    tidy_run.setCwd(b.path("."));
    // It reads the sources itself, which the build cache cannot see: without this, a cached
    // pass would hide any change.
    tidy_run.has_side_effects = true;
    test_step.dependOn(&tidy_run.step);

    integration_add(b, target, optimize, test_step);

    const fmt = b.addFmt(.{
        .paths = &.{ b.path("build.zig"), b.path("build.zig.zon"), b.path("src") },
        .exclude_paths = &.{},
        .check = true,
    });
    test_step.dependOn(&fmt.step);
}

/// The integration tests' tools, a grower and a stand-in notification server: built by
/// `zig build integration` into zig-out/bin, never installed with poomd, and compiled by
/// `zig build test`, which runs their tests through main.zig's test block.
fn integration_add(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    test_step: *std.Build.Step,
) void {
    const integration_step = b.step(
        "integration",
        "Build the integration tests' grower and stand-in notification server",
    );
    const Tool = struct { name: []const u8, root: []const u8, links_systemd: bool };
    const tools = [_]Tool{
        .{
            .name = "integration-grower",
            .root = "src/integration_grower.zig",
            .links_systemd = false,
        },
        .{
            .name = "integration-notifications",
            .root = "src/integration_notifications.zig",
            .links_systemd = true,
        },
    };
    for (tools) |tool| {
        const tool_module = b.createModule(.{
            .root_source_file = b.path(tool.root),
            .target = target,
            .optimize = optimize,
            .link_libc = tool.links_systemd,
        });
        if (tool.links_systemd) {
            tool_module.linkSystemLibrary("systemd", .{ .use_pkg_config = .no });
        }
        const tool_exe = b.addExecutable(.{ .name = tool.name, .root_module = tool_module });
        integration_step.dependOn(&b.addInstallArtifact(tool_exe, .{}).step);
        test_step.dependOn(&tool_exe.step);
    }
}
