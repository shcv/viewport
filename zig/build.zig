const std = @import("std");

/// FreeType/HarfBuzz include-path discovery for `viewer/ft_hb.zig`'s
/// `@cImport` (types only — the libraries themselves are dlopen'd at
/// runtime, never linked here; see that file's doc comment). Unlike
/// wgpu-native, these headers are *not* vendored — they come from whatever
/// FreeType2/HarfBuzz development package is on the machine. Resolution
/// order:
///
///   1. `VIEWPORT_FREETYPE_INCLUDE`/`VIEWPORT_HARFBUZZ_INCLUDE` env vars —
///      explicit override, e.g. this repo's Guix sandbox recipe
///      (`guix build freetype harfbuzz`, see zig/CLAUDE.md's text-stack
///      section) where the system's headers are a different glibc's.
///   2. Common system locations, tried in order; the first that exists on
///      disk wins.
///   3. If none exist, falls back to the first candidate anyway — a
///      missing header only breaks the build if something actually
///      `@cImport`s it (`ft_hb.zig`/`text_stack.zig`, referenced from
///      `main.zig`), matching the existing "opt-in" contract: a system with
///      no FreeType/HarfBuzz *development* headers at all cannot compile
///      the platform text stack, same as it cannot compile any other
///      @cImport-based binding in this codebase without its headers.
fn discoverIncludePath(b: *std.Build, env_var: []const u8, candidates: []const []const u8) []const u8 {
    if (b.graph.environ_map.get(env_var)) |p| return p;
    for (candidates) |c| {
        std.Io.Dir.accessAbsolute(b.graph.io, c, .{}) catch continue;
        return c;
    }
    return candidates[0];
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Zig 0.16's own linker rejects the .sframe relocations in recent
    // distributions' crt1.o (R_X86_64_PC64), so Linux builds use LLD.
    const system_linker: ?bool = if (target.result.os.tag == .linux) true else null;

    const freetype_include = discoverIncludePath(b, "VIEWPORT_FREETYPE_INCLUDE", &.{
        "/usr/include/freetype2",
        "/usr/local/include/freetype2",
    });
    const harfbuzz_include = discoverIncludePath(b, "VIEWPORT_HARFBUZZ_INCLUDE", &.{
        "/usr/include/harfbuzz",
        "/usr/local/include/harfbuzz",
    });

    // ── Shared module for downstream consumers ──────────────────────

    const viewport_mod = b.addModule("viewport", .{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true, // needed by gpu/wgpu_native.zig and viewer/ft_hb.zig's @cImport + std.DynLib (dlopen)
    });

    // wgpu-native's C headers (vendored — see vendor/wgpu-native/VERSION.md)
    // are @cImport-ed by gpu/wgpu_native.zig for correct descriptor-struct
    // layouts; the actual .so is resolved at *runtime* via std.DynLib, not
    // linked here, so its absence doesn't fail the build (see that file's
    // doc comment and zig/CLAUDE.md's GPU section).
    viewport_mod.addIncludePath(b.path("vendor/wgpu-native/include"));
    viewport_mod.addIncludePath(b.path("vendor/wgpu-native/include/webgpu"));

    // FreeType/HarfBuzz headers (system, not vendored — see
    // discoverIncludePath's doc comment); same dlopen-at-runtime pattern.
    viewport_mod.addIncludePath(.{ .cwd_relative = freetype_include });
    viewport_mod.addIncludePath(.{ .cwd_relative = harfbuzz_include });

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

    // Standalone C interface for hosts with their own rendering loop.
    // No FreeType, window system or wgpu-native link dependencies.
    const ui_mod = b.createModule(.{
        .root_source_file = b.path("src/embedded_c.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .pic = true,
    });
    ui_mod.addImport("viewport", viewport_mod);
    ui_mod.addIncludePath(b.path("../include"));
    const ui = b.addLibrary(.{
        .name = "viewport_ui",
        .root_module = ui_mod,
        .linkage = .static,
        .use_llvm = true,
    });
    ui.bundle_compiler_rt = true;
    ui.installHeader(b.path("../include/viewport.h"), "viewport.h");
    const install_ui = b.addInstallArtifact(ui, .{});
    const c_step = b.step("c", "Build and install the standalone C embedding API");
    c_step.dependOn(&install_ui.step);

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
    test_mod.addIncludePath(.{ .cwd_relative = freetype_include });
    test_mod.addIncludePath(.{ .cwd_relative = harfbuzz_include });

    const t = b.addTest(.{
        .use_llvm = system_linker,
        .use_lld = system_linker,
        .root_module = test_mod,
    });
    const run_t = b.addRunArtifact(t);
    test_step.dependOn(&run_t.step);

    // ── Example / smoke test binary ─────────────────────────────────

    const exe = b.addExecutable(.{
        .use_llvm = system_linker,
        .use_lld = system_linker,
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
        .use_llvm = system_linker,
        .use_lld = system_linker,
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
        .use_llvm = system_linker,
        .use_lld = system_linker,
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

    // ── Windowed viewer: a real on-screen window (GLFW + wgpu surface) ──

    const window_exe = b.addExecutable(.{
        .use_llvm = system_linker,
        .use_lld = system_linker,
        .name = "viewport-window",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/viewer/window/demo.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "viewport", .module = viewport_mod },
            },
        }),
    });
    b.installArtifact(window_exe);

    const window_cmd = b.addRunArtifact(window_exe);
    window_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| window_cmd.addArgs(args);

    const window_step = b.step("window", "Open a real on-screen window (GLFW + wgpu surface) showing an interactive counter demo");
    window_step.dependOn(&window_cmd.step);
}
