// glfw.zig — minimal runtime-dlopen bindings to libglfw.so.3, for the
// windowed surface (window_viewer.zig). Same pattern as
// `../gpu/wgpu_native.zig`: hand-declared extern surface (not @cImport of
// glfw3.h) because glfw3native.h's X11/Wayland handle getters would pull in
// <X11/Xlib.h> / <wayland-client.h> as a *build-time* header dependency —
// bindings resolved at *runtime* via std.DynLib have no such need, only the
// small, extremely stable C ABI surface declared below.
//
// Two deliberate choices, mirroring wgpu_native.zig's doc comment:
//
//  1. Only the subset of GLFW's API the windowed viewer actually needs:
//     init/terminate, window create/destroy/poll, framebuffer size, the
//     input callbacks (key/char/mouse-button/cursor-pos/scroll/
//     framebuffer-size/window-close), and the native-handle getters for
//     X11 and Wayland (no @cImport, so no libX11/libwayland-client build
//     dependency — the *returned* pointers are opaque to Zig, passed
//     straight into WGPUSurfaceDescriptorFromXlibWindow/
//     FromWaylandSurface, which only need `void*`/integer fields anyway).
//  2. Function pointers resolved at runtime via `std.DynLib` (`Api.load`),
//     not linked at build time — `zig build`/`zig build test` never depend
//     on libglfw.so.3 existing; only running the windowed exe or a window
//     test does, and both treat a missing library as `error.WindowUnavailable`
//     (see window_viewer.zig), never a build failure.
const std = @import("std");

pub const Window = opaque {};
pub const Monitor = opaque {};

// ── Constants (from GLFW/glfw3.h — stable across the 3.x series) ──────

pub const TRUE: c_int = 1;
pub const FALSE: c_int = 0;

pub const RELEASE: c_int = 0;
pub const PRESS: c_int = 1;
pub const REPEAT: c_int = 2;

pub const MOD_SHIFT: c_int = 0x0001;
pub const MOD_CONTROL: c_int = 0x0002;
pub const MOD_ALT: c_int = 0x0004;
pub const MOD_SUPER: c_int = 0x0008;

pub const MOUSE_BUTTON_LEFT: c_int = 0;
pub const MOUSE_BUTTON_RIGHT: c_int = 1;
pub const MOUSE_BUTTON_MIDDLE: c_int = 2;

pub const RESIZABLE: c_int = 0x00020003;
pub const VISIBLE: c_int = 0x00020004;
pub const CLIENT_API: c_int = 0x00022001;
pub const NO_API: c_int = 0;

pub const PLATFORM: c_int = 0x00050003;
pub const ANY_PLATFORM: c_int = 0x00060000;
pub const PLATFORM_WAYLAND: c_int = 0x00060003;
pub const PLATFORM_X11: c_int = 0x00060004;

// A handful of GLFW_KEY_* used by the demo / tests (extend as needed —
// GLFW's key enum is a stable, hand-assigned integer table, safe to extend
// additively without touching the loader).
pub const KEY_SPACE: c_int = 32;
pub const KEY_ESCAPE: c_int = 256;
pub const KEY_ENTER: c_int = 257;
pub const KEY_TAB: c_int = 258;
pub const KEY_BACKSPACE: c_int = 259;
pub const KEY_RIGHT: c_int = 262;
pub const KEY_LEFT: c_int = 263;
pub const KEY_DOWN: c_int = 264;
pub const KEY_UP: c_int = 265;

// ── Callback function pointer types (must match glfw3.h field-for-field) ──

pub const ErrorFun = *const fn (err: c_int, description: [*c]const u8) callconv(.c) void;
pub const WindowCloseFun = *const fn (window: ?*Window) callconv(.c) void;
pub const FramebufferSizeFun = *const fn (window: ?*Window, width: c_int, height: c_int) callconv(.c) void;
pub const MouseButtonFun = *const fn (window: ?*Window, button: c_int, action: c_int, mods: c_int) callconv(.c) void;
pub const CursorPosFun = *const fn (window: ?*Window, xpos: f64, ypos: f64) callconv(.c) void;
pub const ScrollFun = *const fn (window: ?*Window, xoffset: f64, yoffset: f64) callconv(.c) void;
pub const KeyFun = *const fn (window: ?*Window, key: c_int, scancode: c_int, action: c_int, mods: c_int) callconv(.c) void;
pub const CharFun = *const fn (window: ?*Window, codepoint: c_uint) callconv(.c) void;

/// Every libglfw.so.3 entry point the windowed viewer needs. Deliberately
/// not the whole GLFW API surface — just this subset (see module doc
/// comment above and zig/CLAUDE.md's window section).
pub const Api = struct {
    lib: std.DynLib,

    glfwInit: *const fn () callconv(.c) c_int,
    glfwTerminate: *const fn () callconv(.c) void,
    glfwGetError: *const fn (description: ?*[*c]const u8) callconv(.c) c_int,
    glfwSetErrorCallback: *const fn (callback: ?ErrorFun) callconv(.c) ?ErrorFun,
    glfwGetPlatform: *const fn () callconv(.c) c_int,
    glfwPlatformSupported: *const fn (platform: c_int) callconv(.c) c_int,

    glfwWindowHint: *const fn (hint: c_int, value: c_int) callconv(.c) void,
    glfwCreateWindow: *const fn (width: c_int, height: c_int, title: [*:0]const u8, monitor: ?*Monitor, share: ?*Window) callconv(.c) ?*Window,
    glfwDestroyWindow: *const fn (window: ?*Window) callconv(.c) void,
    glfwWindowShouldClose: *const fn (window: ?*Window) callconv(.c) c_int,
    glfwSetWindowShouldClose: *const fn (window: ?*Window, value: c_int) callconv(.c) void,

    glfwGetWindowSize: *const fn (window: ?*Window, width: *c_int, height: *c_int) callconv(.c) void,
    glfwGetFramebufferSize: *const fn (window: ?*Window, width: *c_int, height: *c_int) callconv(.c) void,
    glfwGetCursorPos: *const fn (window: ?*Window, xpos: *f64, ypos: *f64) callconv(.c) void,

    glfwSetWindowUserPointer: *const fn (window: ?*Window, pointer: ?*anyopaque) callconv(.c) void,
    glfwGetWindowUserPointer: *const fn (window: ?*Window) callconv(.c) ?*anyopaque,

    glfwSetWindowCloseCallback: *const fn (window: ?*Window, callback: ?WindowCloseFun) callconv(.c) ?WindowCloseFun,
    glfwSetFramebufferSizeCallback: *const fn (window: ?*Window, callback: ?FramebufferSizeFun) callconv(.c) ?FramebufferSizeFun,
    glfwSetMouseButtonCallback: *const fn (window: ?*Window, callback: ?MouseButtonFun) callconv(.c) ?MouseButtonFun,
    glfwSetCursorPosCallback: *const fn (window: ?*Window, callback: ?CursorPosFun) callconv(.c) ?CursorPosFun,
    glfwSetScrollCallback: *const fn (window: ?*Window, callback: ?ScrollFun) callconv(.c) ?ScrollFun,
    glfwSetKeyCallback: *const fn (window: ?*Window, callback: ?KeyFun) callconv(.c) ?KeyFun,
    glfwSetCharCallback: *const fn (window: ?*Window, callback: ?CharFun) callconv(.c) ?CharFun,

    glfwPollEvents: *const fn () callconv(.c) void,

    // Native-handle getters (declared by hand — see module doc comment for
    // why this skips @cImport-ing glfw3native.h). Only the platform whose
    // getter is actually called needs to be running under GLFW; calling
    // the wrong one on this build of GLFW (X11-and-Wayland-enabled, the
    // common Linux distro packaging) returns NULL/0 rather than crashing.
    glfwGetX11Display: *const fn () callconv(.c) ?*anyopaque,
    glfwGetX11Window: *const fn (window: ?*Window) callconv(.c) c_ulong,
    glfwGetWaylandDisplay: *const fn () callconv(.c) ?*anyopaque,
    glfwGetWaylandWindow: *const fn (window: ?*Window) callconv(.c) ?*anyopaque,

    pub fn load(path: []const u8) !Api {
        var lib = std.DynLib.open(path) catch return error.LibraryNotFound;
        errdefer lib.close();

        var api: Api = undefined;
        api.lib = lib;
        inline for (@typeInfo(Api).@"struct".fields) |f| {
            if (comptime std.mem.eql(u8, f.name, "lib")) continue;
            @field(api, f.name) = api.lib.lookup(f.type, f.name) orelse return error.MissingSymbol;
        }
        return api;
    }

    pub fn close(self: *Api) void {
        self.lib.close();
    }
};

// ── Tests ──────────────────────────────────────────────────────────

const testing = std.testing;

test "Api field names are well-formed glfw* C symbol names" {
    // Pure naming-convention check — doesn't touch a real library, so it
    // runs everywhere (no error.WindowUnavailable needed).
    inline for (@typeInfo(Api).@"struct".fields) |f| {
        if (comptime std.mem.eql(u8, f.name, "lib")) continue;
        try testing.expect(f.name.len > 5);
        try testing.expect(std.mem.startsWith(u8, f.name, "glfw"));
    }
}

test "Api.load surfaces a distinct error for a missing library" {
    const result = Api.load("/nonexistent/path/libglfw-does-not-exist.so.3");
    try testing.expectError(error.LibraryNotFound, result);
}
