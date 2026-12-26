const std = @import("std");

/// FreeType/HarfBuzz include-path discovery for `viewer/ft_hb.zig`'s
/// `@cImport` (types only — the libraries themselves are dlopen'd at
/// runtime, never linked here; see that file's doc comment). These headers
/// are *not* vendored — they come from whatever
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
        .link_libc = true, // needed by viewer/ft_hb.zig's @cImport + std.DynLib (dlopen)
    });

    // FreeType/HarfBuzz headers (system, not vendored — see
    // discoverIncludePath's doc comment); same dlopen-at-runtime pattern.
    viewport_mod.addIncludePath(.{ .cwd_relative = freetype_include });
    viewport_mod.addIncludePath(.{ .cwd_relative = harfbuzz_include });

    // ── Library ──────────────────────────────────────────────────────

    const lib = b.addLibrary(.{
        .name = "viewport",
        .root_module = viewport_mod,
        .linkage = .static,
    });
    b.installArtifact(lib);

    // Standalone C interface for hosts with their own rendering loop.
    // No FreeType, window system or GPU link dependencies.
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
    test_mod.addIncludePath(.{ .cwd_relative = freetype_include });
    test_mod.addIncludePath(.{ .cwd_relative = harfbuzz_include });

    const t = b.addTest(.{
        .use_llvm = system_linker,
        .use_lld = system_linker,
        .root_module = test_mod,
    });
    const run_t = b.addRunArtifact(t);
    test_step.dependOn(&run_t.step);

    // The example app has tests of its own.
    const gallery_t = b.addTest(.{
        .name = "gallery",
        .use_llvm = system_linker,
        .use_lld = system_linker,
        .root_module = b.createModule(.{
            .root_source_file = b.path("../examples/gallery/gallery.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "viewport", .module = viewport_mod },
            },
        }),
    });
    test_step.dependOn(&b.addRunArtifact(gallery_t).step);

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

    // ── An app and its viewer in two processes (specs/remote.md) ─────

    const remote_exe = b.addExecutable(.{
        .use_llvm = system_linker,
        .use_lld = system_linker,
        .name = "viewport-remote-demo",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/viewer/remote_demo.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "viewport", .module = viewport_mod },
            },
        }),
    });
    const remote_cmd = b.addRunArtifact(remote_exe);
    if (b.args) |args| remote_cmd.addArgs(args);
    const remote_step = b.step("remote-demo", "Run an app and a viewer in two processes");
    remote_step.dependOn(&remote_cmd.step);
    remote_step.dependOn(&b.addInstallArtifact(remote_exe, .{}).step);

    const proxy_exe = b.addExecutable(.{
        .use_llvm = system_linker,
        .use_lld = system_linker,
        .name = "viewport-proxy-demo",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/viewer/proxy_demo.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "viewport", .module = viewport_mod },
            },
        }),
    });
    const proxy_step = b.step("proxy-demo", "Run two apps, a proxy and two viewers in their own processes");
    proxy_step.dependOn(&b.addRunArtifact(proxy_exe).step);

    const bench_exe = b.addExecutable(.{
        .use_llvm = system_linker,
        .use_lld = system_linker,
        .name = "viewport-remote-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/viewer/remote_bench.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "viewport", .module = viewport_mod },
            },
        }),
    });
    const bench_step = b.step("remote-bench", "Measure an app and viewer apart (use -Doptimize=ReleaseFast)");
    bench_step.dependOn(&b.addRunArtifact(bench_exe).step);
}
