const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // ── Shared module for downstream consumers ──────────────────────

    const viewport_mod = b.addModule("viewport", .{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });

    // ── Library ──────────────────────────────────────────────────────

    const lib = b.addLibrary(.{
        .name = "viewport",
        .root_module = viewport_mod,
        .linkage = .static,
    });
    b.installArtifact(lib);

    // ── Unit tests ──────────────────────────────────────────────────

    // main.zig's `test` block uses refAllDeclsRecursive, so a single test
    // root covers every sub-module. Per-file test roots would break the
    // relative `../core/...` imports ("import of file outside module path").
    const test_step = b.step("test", "Run unit tests");

    // Golden-vector corpus lives at the repo root (shared with the TS
    // implementation); pass its absolute path into the test build.
    const golden_opts = b.addOptions();
    golden_opts.addOption([]const u8, "dir", b.pathFromRoot("../tests/golden"));

    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    test_mod.addOptions("golden_paths", golden_opts);

    const t = b.addTest(.{
        .root_module = test_mod,
    });
    const run_t = b.addRunArtifact(t);
    test_step.dependOn(&run_t.step);

    // ── Example / smoke test binary ─────────────────────────────────

    const exe = b.addExecutable(.{
        .name = "viewport-example",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/viewer/example.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "viewport", .module = viewport_mod },
            },
        }),
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());

    const run_step = b.step("run", "Run the example");
    run_step.dependOn(&run_cmd.step);

    // ── Demo: render a counter-like tree to a PNG (phase 3) ──────────

    const demo_exe = b.addExecutable(.{
        .name = "viewport-demo",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/viewer/demo.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "viewport", .module = viewport_mod },
            },
        }),
    });
    b.installArtifact(demo_exe);

    const demo_cmd = b.addRunArtifact(demo_exe);
    demo_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| demo_cmd.addArgs(args);

    const demo_step = b.step("demo", "Render a counter-like tree to zig-out/demo.png");
    demo_step.dependOn(&demo_cmd.step);
}
