const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // ── Shared module for downstream consumers ──────────────────────

    const viewport_mod = b.addModule("viewport", .{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true, // needed by gpu/wgpu_native.zig's @cImport + std.DynLib (dlopen)
    });

    // wgpu-native's C headers (vendored — see vendor/wgpu-native/VERSION.md)
    // are @cImport-ed by gpu/wgpu_native.zig for correct descriptor-struct
    // layouts; the actual .so is resolved at *runtime* via std.DynLib, not
    // linked here, so its absence doesn't fail the build (see that file's
    // doc comment and zig/CLAUDE.md's GPU section).
    viewport_mod.addIncludePath(b.path("vendor/wgpu-native/include"));
    viewport_mod.addIncludePath(b.path("vendor/wgpu-native/include/webgpu"));

    const wgpu_opts = b.addOptions();
    wgpu_opts.addOption([]const u8, "lib_path", b.pathFromRoot("vendor/wgpu-native/lib/libwgpu_native.so"));
    viewport_mod.addOptions("wgpu_paths", wgpu_opts);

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
        .link_libc = true,
    });
    test_mod.addOptions("golden_paths", golden_opts);
    test_mod.addIncludePath(b.path("vendor/wgpu-native/include"));
    test_mod.addIncludePath(b.path("vendor/wgpu-native/include/webgpu"));
    test_mod.addOptions("wgpu_paths", wgpu_opts);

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

    // ── GPU demo: render the same tree through the wgpu render path ──

    const gpu_demo_exe = b.addExecutable(.{
        .name = "viewport-gpu-demo",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/viewer/gpu/demo.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "viewport", .module = viewport_mod },
            },
        }),
    });
    b.installArtifact(gpu_demo_exe);

    const gpu_demo_cmd = b.addRunArtifact(gpu_demo_exe);
    gpu_demo_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| gpu_demo_cmd.addArgs(args);

    const gpu_demo_step = b.step("gpu-demo", "Render the same demo tree through the wgpu (GPU) render path to zig-out/gpu-demo.png");
    gpu_demo_step.dependOn(&gpu_demo_cmd.step);
}
