const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const tsan = b.option(bool, "tsan", "Enable ThreadSanitizer");

    const mimalloc = b.addModule("mimalloc", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .sanitize_thread = tsan,
    });

    const config = b.addOptions();
    config.addOption(bool, "remote_free_batch", b.option(
        bool,
        "remote-free-batch",
        "Hold back blocks freed for other threads, to push them at once (default: true)",
    ) orelse true);
    mimalloc.addOptions("config", config);

    const test_filters = b.option(
        []const []const u8,
        "test-filter",
        "Only run tests whose name contains this",
    ) orelse &.{};
    const tests = b.addTest(.{ .root_module = mimalloc, .filters = test_filters });
    // For targets which the host cannot run, such as Wasm with a runtime
    // whose options `zig build -fwasmtime` does not know.
    const test_bin_step = b.step("test-bin", "Install the test binary");
    test_bin_step.dependOn(&b.addInstallArtifact(tests, .{}).step);

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);

    const bench = b.addExecutable(.{
        .name = "bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/bench.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "mimalloc", .module = mimalloc }},
        }),
    });
    // Optional baseline: the C mimalloc, from a checkout of its sources.
    const c_dir = b.option([]const u8, "mimalloc-c", "Path to C mimalloc sources, adds the `c` allocator to bench");
    const options = b.addOptions();
    options.addOption(bool, "have_c", c_dir != null);
    bench.root_module.addOptions("options", options);
    if (c_dir) |dir| {
        const root: std.Build.LazyPath = .{ .cwd_relative = dir };
        bench.root_module.link_libc = true;
        bench.root_module.addIncludePath(root.path(b, "include"));
        bench.root_module.addCSourceFile(.{
            .file = root.path(b, "src/static.c"),
            .flags = &.{ "-DNDEBUG", "-O3" },
        });
    }
    b.installArtifact(bench);
}
