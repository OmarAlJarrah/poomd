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

    const fmt = b.addFmt(.{
        .paths = &.{ b.path("build.zig"), b.path("build.zig.zon"), b.path("src") },
        .exclude_paths = &.{},
        .check = true,
    });
    test_step.dependOn(&fmt.step);
}
