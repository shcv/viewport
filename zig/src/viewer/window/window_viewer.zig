// window_viewer.zig — the windowed surface: opens a real GLFW window,
// creates a wgpu-native surface against its native handle (X11 or Wayland,
// detected at runtime), configures a swapchain, and each frame acquires a
// surface texture, renders the scene into it via the shared instanced-draw
// pipelines from ../gpu/wgpu_renderer.zig, and presents.
//
// This is the last piece of "Zig as the primary standalone viewer": every
// other render path (../gpu/wgpu_renderer.zig) is headless/offscreen-only,
// with no `wgpuSurface*` calls anywhere (see that file's module doc
// comment and zig/CLAUDE.md's GPU section, "Deferred: a windowed surface").
// `WindowRenderer` in this file is the first caller of the surface half of
// the WebGPU API.
//
// Architecture:
//
//   GLFW window (glfw.zig, runtime dlopen)
//        │  glfwGetX11Display/Window or glfwGetWaylandDisplay/Window
//        ▼
//   wgpuInstanceCreateSurface(instance, SurfaceDescriptorFrom{Xlib,Wayland})
//        │
//        ▼
//   wgpuSurfaceGetCapabilities(surface, adapter)  — pick preferred format
//   wgpuSurfaceConfigure(surface, {device, format, usage, width, height,
//                                  presentMode})
//        │  once per frame:
//        ▼
//   wgpuSurfaceGetCurrentTexture(surface) → WGPUSurfaceTexture{texture, status}
//        │  wgpuTextureCreateView
//        ▼
//   gpu_renderer.recordSceneDraws(...)   — same shared draw-recording code
//        │                                 the headless Renderer.render uses
//        ▼
//   wgpuQueueSubmit + wgpuSurfacePresent (no readback — the swapchain IS
//                                          the destination)
//
// Reuses (does not reimplement) the headless renderer's pipeline/shader
// machinery: `gpu_renderer.makeInstancedPipeline` (module-level after the
// gpu/ refactor — see wgpu_renderer.zig's doc comments on that split) and
// `gpu_renderer.recordSceneDraws` build/run the *same* WGSL shaders and
// instance layouts the offscreen path uses, just targeting a
// surface-acquired texture view (in whatever format the surface prefers —
// often `BGRA8Unorm` on Linux, not the offscreen path's fixed `RGBA8Unorm`)
// instead of an owned offscreen one, and presenting instead of reading back.

const std = @import("std");
const Allocator = std.mem.Allocator;
const glfw = @import("glfw.zig");
const wgpu = @import("../gpu/wgpu_native.zig");
const c = wgpu.c;
const gpu_renderer = @import("../gpu/wgpu_renderer.zig");
const atlas_mod = @import("../gpu/atlas.zig");
const scene_mod = @import("../gpu/scene.zig");
const types = @import("../../core/types.zig");

const Atlas = atlas_mod.Atlas;
const Scene = scene_mod.Scene;

/// Every error that means "this environment can't open a window / create a
/// GPU surface right now" — mirrors `gpu_renderer.UnavailableError`'s role
/// for the headless path. Callers (the windowed exe, window tests) should
/// treat every one of these as "skip/report cleanly", not crash.
pub const WindowError = error{
    /// libglfw.so.3 could not be dlopen'd, or a required symbol is missing
    /// (version mismatch) — see glfw.zig's `Api.load`.
    WindowUnavailable,
    /// GLFW loaded, but neither DISPLAY nor WAYLAND_DISPLAY produced a
    /// usable native handle (glfwInit failed, or window creation failed).
    NoDisplay,
} || gpu_renderer.UnavailableError;

fn mapGlfwErr(err: anyerror) WindowError {
    return switch (err) {
        error.LibraryNotFound, error.MissingSymbol => WindowError.WindowUnavailable,
        else => WindowError.NoDisplay,
    };
}

/// Detects whether a windowed surface is even worth attempting in this
/// process: both an env-declared display *and* a loadable GLFW are
/// required. Cheap and side-effect-free (does not call glfwInit) — meant
/// for tests/callers that want to skip before paying any GLFW/wgpu cost.
pub fn displayAvailable() bool {
    const has_env = std.posix.getenv("DISPLAY") != null or std.posix.getenv("WAYLAND_DISPLAY") != null;
    if (!has_env) return false;
    var api = glfw.Api.load("libglfw.so.3") catch return false;
    api.close();
    return true;
}

/// Which native windowing backend produced the surface — recorded for
/// diagnostics/tests, not behaviorally load-bearing after surface creation.
pub const Backend = enum { x11, wayland };

pub const WindowRenderer = struct {
    allocator: Allocator,
    glfw_api: glfw.Api,
    window: *glfw.Window,
    backend: Backend,

    api: wgpu.Api,
    instance: c.WGPUInstance,
    adapter: c.WGPUAdapter,
    device: c.WGPUDevice,
    queue: c.WGPUQueue,
    adapter_info: gpu_renderer.AdapterInfo,

    surface: c.WGPUSurface,
    surface_format: c.WGPUTextureFormat,
    width: u32,
    height: u32,

    uniform_buffer: c.WGPUBuffer,
    uniform_bind_group_layout: c.WGPUBindGroupLayout,
    uniform_bind_group: c.WGPUBindGroup,

    atlas: Atlas,
    atlas_texture: c.WGPUTexture,
    atlas_view: c.WGPUTextureView,
    atlas_sampler: c.WGPUSampler,
    atlas_bind_group_layout: c.WGPUBindGroupLayout,
    atlas_bind_group: c.WGPUBindGroup,

    rect_shader: c.WGPUShaderModule,
    rect_pipeline_layout: c.WGPUPipelineLayout,
    rect_pipeline: c.WGPURenderPipeline,

    glyph_shader: c.WGPUShaderModule,
    glyph_pipeline_layout: c.WGPUPipelineLayout,
    glyph_pipeline: c.WGPURenderPipeline,

    /// Opens a GLFW window of `width`x`height` titled `title`, creates a
    /// wgpu-native surface against it (X11 or Wayland, whichever GLFW is
    /// actually running under — `glfwGetPlatform` when available, else
    /// probed by which native-handle getter returns non-null), and
    /// configures the swapchain. Returns `WindowError` (never crashes) if
    /// GLFW or wgpu-native can't be reached — see module doc comment.
    pub fn init(allocator: Allocator, width: u32, height: u32, title: [*:0]const u8) !WindowRenderer {
        var glfw_api = glfw.Api.load("libglfw.so.3") catch |err| return mapGlfwErr(err);
        errdefer glfw_api.close();

        if (glfw_api.glfwInit() != glfw.TRUE) return WindowError.NoDisplay;
        errdefer glfw_api.glfwTerminate();

        // GLFW_NO_API: this window is never used with an OpenGL/GLES
        // context (wgpu-native talks to the platform compositor directly
        // via the native handle) — without this hint GLFW tries to create
        // a GL context and can fail on a system with no GL drivers wired
        // up for the current platform.
        glfw_api.glfwWindowHint(glfw.CLIENT_API, glfw.NO_API);
        glfw_api.glfwWindowHint(glfw.RESIZABLE, glfw.TRUE);
        glfw_api.glfwWindowHint(glfw.VISIBLE, glfw.TRUE);

        const window = glfw_api.glfwCreateWindow(@intCast(width), @intCast(height), title, null, null) orelse return WindowError.NoDisplay;
        errdefer glfw_api.glfwDestroyWindow(window);

        // ── wgpu-native instance/adapter/device (same recipe as the
        //    headless Renderer.init — see gpu/wgpu_renderer.zig) ────────
        var api = wgpu.Api.load(gpu_renderer.libPathForWindow()) catch |err| return switch (err) {
            error.LibraryNotFound => WindowError.LibraryNotFound,
            error.MissingSymbol => WindowError.MissingSymbol,
        };
        errdefer api.close();

        var instance_extras: c.WGPUInstanceExtras = std.mem.zeroes(c.WGPUInstanceExtras);
        instance_extras.chain.sType = @intCast(c.WGPUSType_InstanceExtras);
        instance_extras.backends = c.WGPUInstanceBackend_Primary | c.WGPUInstanceBackend_Secondary;
        var instance_desc: c.WGPUInstanceDescriptor = std.mem.zeroes(c.WGPUInstanceDescriptor);
        instance_desc.nextInChain = @ptrCast(&instance_extras.chain);
        const instance = api.createInstance(&instance_desc) orelse return WindowError.NoAdapter;
        errdefer api.instanceRelease(instance);

        // ── Native surface: X11 first (glfwGetX11Window returns None/0 if
        //    GLFW isn't running under X11), else Wayland. ────────────────
        var backend: Backend = .x11;
        var surface: c.WGPUSurface = null;

        const x11_display = glfw_api.glfwGetX11Display();
        if (x11_display != null) {
            const x11_window = glfw_api.glfwGetX11Window(window);
            if (x11_window != 0) {
                var chain: c.WGPUSurfaceDescriptorFromXlibWindow = std.mem.zeroes(c.WGPUSurfaceDescriptorFromXlibWindow);
                chain.chain.sType = c.WGPUSType_SurfaceDescriptorFromXlibWindow;
                chain.display = x11_display;
                chain.window = @intCast(x11_window);
                var desc: c.WGPUSurfaceDescriptor = std.mem.zeroes(c.WGPUSurfaceDescriptor);
                desc.nextInChain = @ptrCast(&chain.chain);
                surface = api.instanceCreateSurface(instance, &desc);
                backend = .x11;
            }
        }
        if (surface == null) {
            const wl_display = glfw_api.glfwGetWaylandDisplay();
            if (wl_display != null) {
                const wl_surface = glfw_api.glfwGetWaylandWindow(window);
                if (wl_surface != null) {
                    var chain: c.WGPUSurfaceDescriptorFromWaylandSurface = std.mem.zeroes(c.WGPUSurfaceDescriptorFromWaylandSurface);
                    chain.chain.sType = c.WGPUSType_SurfaceDescriptorFromWaylandSurface;
                    chain.display = wl_display;
                    chain.surface = wl_surface;
                    var desc: c.WGPUSurfaceDescriptor = std.mem.zeroes(c.WGPUSurfaceDescriptor);
                    desc.nextInChain = @ptrCast(&chain.chain);
                    surface = api.instanceCreateSurface(instance, &desc);
                    backend = .wayland;
                }
            }
        }
        if (surface == null) return WindowError.NoDisplay;
        errdefer api.surfaceRelease(surface);

        // Adapter must be *compatible with this surface* (unlike the
        // headless path's `requestAdapterSync(..., null)`) so its
        // capabilities/preferred format are meaningful.
        var adapter_opts: c.WGPURequestAdapterOptions = std.mem.zeroes(c.WGPURequestAdapterOptions);
        adapter_opts.compatibleSurface = surface;
        const adapter_resp = wgpu.requestAdapterSync(&api, instance, &adapter_opts);
        if (!adapter_resp.done or adapter_resp.adapter == null) return WindowError.NoAdapter;
        const adapter = adapter_resp.adapter;
        errdefer api.adapterRelease(adapter);

        var raw_info: c.WGPUAdapterInfo = std.mem.zeroes(c.WGPUAdapterInfo);
        api.adapterGetInfo(adapter, &raw_info);
        var adapter_info = try gpu_renderer.AdapterInfo.dupeInfoPublic(allocator, raw_info);
        errdefer adapter_info.deinit(allocator);
        api.adapterInfoFreeMembers(raw_info);

        const device_resp = wgpu.requestDeviceSync(&api, adapter, null);
        if (!device_resp.done or device_resp.device == null) return WindowError.NoDevice;
        const device = device_resp.device;
        errdefer api.deviceRelease(device);

        const queue = api.deviceGetQueue(device);

        // ── Surface capabilities → configure ────────────────────────────
        var caps: c.WGPUSurfaceCapabilities = std.mem.zeroes(c.WGPUSurfaceCapabilities);
        api.surfaceGetCapabilities(surface, adapter, &caps);
        defer api.surfaceCapabilitiesFreeMembers(caps);
        if (caps.formatCount == 0) return WindowError.NoDevice;
        const surface_format = caps.formats[0];

        var config: c.WGPUSurfaceConfiguration = std.mem.zeroes(c.WGPUSurfaceConfiguration);
        config.device = device;
        config.format = surface_format;
        config.usage = c.WGPUTextureUsage_RenderAttachment;
        config.alphaMode = c.WGPUCompositeAlphaMode_Auto;
        config.width = width;
        config.height = height;
        // Fifo = classic vsync, supported by every backend per the WebGPU
        // spec (unlike Mailbox/Immediate, which are best-effort) — caps at
        // the display's refresh rate, avoiding a busy-loop render (see
        // module doc comment / zig/CLAUDE.md's window section).
        config.presentMode = c.WGPUPresentMode_Fifo;
        api.surfaceConfigure(surface, &config);

        // ── Everything below mirrors gpu/wgpu_renderer.zig's Renderer.init
        //    verbatim (uniform buffer/bind group, glyph atlas texture/
        //    sampler/bind group, two shader modules + pipelines) — except
        //    the pipelines target `surface_format`, not the offscreen
        //    path's fixed RGBA8Unorm (see makeInstancedPipeline's doc
        //    comment on why that had to become a parameter). ─────────────
        var uniform_buf_desc: c.WGPUBufferDescriptor = std.mem.zeroes(c.WGPUBufferDescriptor);
        uniform_buf_desc.usage = c.WGPUBufferUsage_Uniform | c.WGPUBufferUsage_CopyDst;
        uniform_buf_desc.size = 16; // vec2f + vec2f pad, matches UniformData
        const uniform_buffer = api.deviceCreateBuffer(device, &uniform_buf_desc);
        errdefer api.bufferRelease(uniform_buffer);

        const uniform_data = [4]f32{ @floatFromInt(width), @floatFromInt(height), 0, 0 };
        api.queueWriteBuffer(queue, uniform_buffer, 0, &uniform_data, @sizeOf([4]f32));

        var uniform_layout_entry: c.WGPUBindGroupLayoutEntry = std.mem.zeroes(c.WGPUBindGroupLayoutEntry);
        uniform_layout_entry.binding = 0;
        uniform_layout_entry.visibility = c.WGPUShaderStage_Vertex;
        uniform_layout_entry.buffer.type = c.WGPUBufferBindingType_Uniform;
        var uniform_bgl_desc: c.WGPUBindGroupLayoutDescriptor = std.mem.zeroes(c.WGPUBindGroupLayoutDescriptor);
        uniform_bgl_desc.entryCount = 1;
        uniform_bgl_desc.entries = &uniform_layout_entry;
        const uniform_bind_group_layout = api.deviceCreateBindGroupLayout(device, &uniform_bgl_desc);
        errdefer api.bindGroupLayoutRelease(uniform_bind_group_layout);

        var uniform_bg_entry: c.WGPUBindGroupEntry = std.mem.zeroes(c.WGPUBindGroupEntry);
        uniform_bg_entry.binding = 0;
        uniform_bg_entry.buffer = uniform_buffer;
        uniform_bg_entry.offset = 0;
        uniform_bg_entry.size = @sizeOf([4]f32);
        var uniform_bg_desc: c.WGPUBindGroupDescriptor = std.mem.zeroes(c.WGPUBindGroupDescriptor);
        uniform_bg_desc.layout = uniform_bind_group_layout;
        uniform_bg_desc.entryCount = 1;
        uniform_bg_desc.entries = &uniform_bg_entry;
        const uniform_bind_group = api.deviceCreateBindGroup(device, &uniform_bg_desc);
        errdefer api.bindGroupRelease(uniform_bind_group);

        var atlas = try Atlas.build(allocator, 512);
        errdefer atlas.deinit();

        var atlas_tex_desc: c.WGPUTextureDescriptor = std.mem.zeroes(c.WGPUTextureDescriptor);
        atlas_tex_desc.usage = c.WGPUTextureUsage_TextureBinding | c.WGPUTextureUsage_CopyDst;
        atlas_tex_desc.dimension = c.WGPUTextureDimension_2D;
        atlas_tex_desc.size = .{ .width = atlas.width, .height = atlas.height, .depthOrArrayLayers = 1 };
        atlas_tex_desc.format = c.WGPUTextureFormat_R8Unorm;
        atlas_tex_desc.mipLevelCount = 1;
        atlas_tex_desc.sampleCount = 1;
        const atlas_texture = api.deviceCreateTexture(device, &atlas_tex_desc);
        errdefer api.textureRelease(atlas_texture);
        const atlas_view = api.textureCreateView(atlas_texture, null) orelse return WindowError.NoDevice;
        errdefer api.textureViewRelease(atlas_view);

        var atlas_copy_dst: c.WGPUImageCopyTexture = std.mem.zeroes(c.WGPUImageCopyTexture);
        atlas_copy_dst.texture = atlas_texture;
        var atlas_layout: c.WGPUTextureDataLayout = std.mem.zeroes(c.WGPUTextureDataLayout);
        atlas_layout.bytesPerRow = atlas.width;
        atlas_layout.rowsPerImage = atlas.height;
        var atlas_extent: c.WGPUExtent3D = .{ .width = atlas.width, .height = atlas.height, .depthOrArrayLayers = 1 };
        api.queueWriteTexture(queue, &atlas_copy_dst, atlas.pixels.ptr, atlas.pixels.len, &atlas_layout, &atlas_extent);

        var sampler_desc: c.WGPUSamplerDescriptor = std.mem.zeroes(c.WGPUSamplerDescriptor);
        sampler_desc.addressModeU = c.WGPUAddressMode_ClampToEdge;
        sampler_desc.addressModeV = c.WGPUAddressMode_ClampToEdge;
        sampler_desc.addressModeW = c.WGPUAddressMode_ClampToEdge;
        sampler_desc.magFilter = c.WGPUFilterMode_Nearest;
        sampler_desc.minFilter = c.WGPUFilterMode_Nearest;
        sampler_desc.mipmapFilter = c.WGPUMipmapFilterMode_Nearest;
        sampler_desc.lodMaxClamp = 1.0;
        sampler_desc.maxAnisotropy = 1;
        const atlas_sampler = api.deviceCreateSampler(device, &sampler_desc) orelse return WindowError.NoDevice;
        errdefer api.samplerRelease(atlas_sampler);

        var atlas_bgl_entries = [_]c.WGPUBindGroupLayoutEntry{
            blk: {
                var e: c.WGPUBindGroupLayoutEntry = std.mem.zeroes(c.WGPUBindGroupLayoutEntry);
                e.binding = 0;
                e.visibility = c.WGPUShaderStage_Fragment;
                e.texture.sampleType = c.WGPUTextureSampleType_Float;
                e.texture.viewDimension = c.WGPUTextureViewDimension_2D;
                break :blk e;
            },
            blk: {
                var e: c.WGPUBindGroupLayoutEntry = std.mem.zeroes(c.WGPUBindGroupLayoutEntry);
                e.binding = 1;
                e.visibility = c.WGPUShaderStage_Fragment;
                e.sampler.type = c.WGPUSamplerBindingType_NonFiltering;
                break :blk e;
            },
        };
        var atlas_bgl_desc: c.WGPUBindGroupLayoutDescriptor = std.mem.zeroes(c.WGPUBindGroupLayoutDescriptor);
        atlas_bgl_desc.entryCount = atlas_bgl_entries.len;
        atlas_bgl_desc.entries = &atlas_bgl_entries;
        const atlas_bind_group_layout = api.deviceCreateBindGroupLayout(device, &atlas_bgl_desc);
        errdefer api.bindGroupLayoutRelease(atlas_bind_group_layout);

        var atlas_bg_entries = [_]c.WGPUBindGroupEntry{
            blk: {
                var e: c.WGPUBindGroupEntry = std.mem.zeroes(c.WGPUBindGroupEntry);
                e.binding = 0;
                e.textureView = atlas_view;
                break :blk e;
            },
            blk: {
                var e: c.WGPUBindGroupEntry = std.mem.zeroes(c.WGPUBindGroupEntry);
                e.binding = 1;
                e.sampler = atlas_sampler;
                break :blk e;
            },
        };
        var atlas_bg_desc: c.WGPUBindGroupDescriptor = std.mem.zeroes(c.WGPUBindGroupDescriptor);
        atlas_bg_desc.layout = atlas_bind_group_layout;
        atlas_bg_desc.entryCount = atlas_bg_entries.len;
        atlas_bg_desc.entries = &atlas_bg_entries;
        const atlas_bind_group = api.deviceCreateBindGroup(device, &atlas_bg_desc);
        errdefer api.bindGroupRelease(atlas_bind_group);

        const rect_shader = try gpu_renderer.makeShaderModule(&api, device, gpu_renderer.RECT_SHADER_SRC);
        errdefer api.shaderModuleRelease(rect_shader);
        var rect_pl_bgls = [_]c.WGPUBindGroupLayout{uniform_bind_group_layout};
        var rect_pl_desc: c.WGPUPipelineLayoutDescriptor = std.mem.zeroes(c.WGPUPipelineLayoutDescriptor);
        rect_pl_desc.bindGroupLayoutCount = rect_pl_bgls.len;
        rect_pl_desc.bindGroupLayouts = &rect_pl_bgls;
        const rect_pipeline_layout = api.deviceCreatePipelineLayout(device, &rect_pl_desc);
        errdefer api.pipelineLayoutRelease(rect_pipeline_layout);
        const rect_pipeline = try gpu_renderer.makeInstancedPipeline(&api, device, rect_shader, rect_pipeline_layout, surface_format, gpu_renderer.RectInstance, &gpu_renderer.RECT_ATTRIBUTES);
        errdefer api.renderPipelineRelease(rect_pipeline);

        const glyph_shader = try gpu_renderer.makeShaderModule(&api, device, gpu_renderer.GLYPH_SHADER_SRC);
        errdefer api.shaderModuleRelease(glyph_shader);
        var glyph_pl_bgls = [_]c.WGPUBindGroupLayout{ uniform_bind_group_layout, atlas_bind_group_layout };
        var glyph_pl_desc: c.WGPUPipelineLayoutDescriptor = std.mem.zeroes(c.WGPUPipelineLayoutDescriptor);
        glyph_pl_desc.bindGroupLayoutCount = glyph_pl_bgls.len;
        glyph_pl_desc.bindGroupLayouts = &glyph_pl_bgls;
        const glyph_pipeline_layout = api.deviceCreatePipelineLayout(device, &glyph_pl_desc);
        errdefer api.pipelineLayoutRelease(glyph_pipeline_layout);
        const glyph_pipeline = try gpu_renderer.makeInstancedPipeline(&api, device, glyph_shader, glyph_pipeline_layout, surface_format, gpu_renderer.GlyphInstance, &gpu_renderer.GLYPH_ATTRIBUTES);
        errdefer api.renderPipelineRelease(glyph_pipeline);

        return .{
            .allocator = allocator,
            .glfw_api = glfw_api,
            .window = window,
            .backend = backend,
            .api = api,
            .instance = instance,
            .adapter = adapter,
            .device = device,
            .queue = queue,
            .adapter_info = adapter_info,
            .surface = surface,
            .surface_format = surface_format,
            .width = width,
            .height = height,
            .uniform_buffer = uniform_buffer,
            .uniform_bind_group_layout = uniform_bind_group_layout,
            .uniform_bind_group = uniform_bind_group,
            .atlas = atlas,
            .atlas_texture = atlas_texture,
            .atlas_view = atlas_view,
            .atlas_sampler = atlas_sampler,
            .atlas_bind_group_layout = atlas_bind_group_layout,
            .atlas_bind_group = atlas_bind_group,
            .rect_shader = rect_shader,
            .rect_pipeline_layout = rect_pipeline_layout,
            .rect_pipeline = rect_pipeline,
            .glyph_shader = glyph_shader,
            .glyph_pipeline_layout = glyph_pipeline_layout,
            .glyph_pipeline = glyph_pipeline,
        };
    }

    pub fn deinit(self: *WindowRenderer) void {
        self.adapter_info.deinit(self.allocator);
        self.atlas.deinit();
        self.api.renderPipelineRelease(self.glyph_pipeline);
        self.api.pipelineLayoutRelease(self.glyph_pipeline_layout);
        self.api.shaderModuleRelease(self.glyph_shader);
        self.api.renderPipelineRelease(self.rect_pipeline);
        self.api.pipelineLayoutRelease(self.rect_pipeline_layout);
        self.api.shaderModuleRelease(self.rect_shader);
        self.api.bindGroupRelease(self.atlas_bind_group);
        self.api.bindGroupLayoutRelease(self.atlas_bind_group_layout);
        self.api.samplerRelease(self.atlas_sampler);
        self.api.textureViewRelease(self.atlas_view);
        self.api.textureRelease(self.atlas_texture);
        self.api.bindGroupRelease(self.uniform_bind_group);
        self.api.bindGroupLayoutRelease(self.uniform_bind_group_layout);
        self.api.bufferRelease(self.uniform_buffer);
        self.api.surfaceRelease(self.surface);
        self.api.deviceRelease(self.device);
        self.api.adapterRelease(self.adapter);
        self.api.instanceRelease(self.instance);
        self.api.close();
        self.glfw_api.glfwDestroyWindow(self.window);
        self.glfw_api.glfwTerminate();
        self.glfw_api.close();
    }

    /// Reconfigures the surface after a framebuffer-size change (the
    /// caller's framebuffer-size callback should call this, then re-run
    /// layout and re-render — see `demo.zig`'s event loop).
    pub fn resize(self: *WindowRenderer, width: u32, height: u32) void {
        if (width == 0 or height == 0) return; // minimized: nothing to configure
        self.width = width;
        self.height = height;
        var config: c.WGPUSurfaceConfiguration = std.mem.zeroes(c.WGPUSurfaceConfiguration);
        config.device = self.device;
        config.format = self.surface_format;
        config.usage = c.WGPUTextureUsage_RenderAttachment;
        config.alphaMode = c.WGPUCompositeAlphaMode_Auto;
        config.width = width;
        config.height = height;
        config.presentMode = c.WGPUPresentMode_Fifo;
        self.api.surfaceConfigure(self.surface, &config);

        const uniform_data = [4]f32{ @floatFromInt(width), @floatFromInt(height), 0, 0 };
        self.api.queueWriteBuffer(self.queue, self.uniform_buffer, 0, &uniform_data, @sizeOf([4]f32));
    }

    /// Acquires the current surface texture, records+runs the shared
    /// scene-draw pass into it, submits, and presents. Returns
    /// `error.SurfaceLost`/`error.SurfaceOutdated` if the swapchain needs
    /// reconfiguration (caller should `resize()` and retry) rather than
    /// silently drawing garbage.
    pub fn renderAndPresent(self: *WindowRenderer, scene: *const Scene, scratch: Allocator) !void {
        var surface_texture: c.WGPUSurfaceTexture = std.mem.zeroes(c.WGPUSurfaceTexture);
        self.api.surfaceGetCurrentTexture(self.surface, &surface_texture);
        switch (surface_texture.status) {
            c.WGPUSurfaceGetCurrentTextureStatus_Success => {},
            c.WGPUSurfaceGetCurrentTextureStatus_Timeout => return error.SurfaceTimeout,
            c.WGPUSurfaceGetCurrentTextureStatus_Outdated => return error.SurfaceOutdated,
            c.WGPUSurfaceGetCurrentTextureStatus_Lost => return error.SurfaceLost,
            else => return error.SurfaceUnavailable,
        }
        defer self.api.textureRelease(surface_texture.texture);

        const view = self.api.textureCreateView(surface_texture.texture, null) orelse return error.SurfaceUnavailable;
        defer self.api.textureViewRelease(view);

        var encoder_desc: c.WGPUCommandEncoderDescriptor = std.mem.zeroes(c.WGPUCommandEncoderDescriptor);
        const encoder = self.api.deviceCreateCommandEncoder(self.device, &encoder_desc);
        defer self.api.commandEncoderRelease(encoder);

        try gpu_renderer.recordSceneDraws(.{
            .allocator = scratch,
            .api = &self.api,
            .device = self.device,
            .queue = self.queue,
            .encoder = encoder,
            .color_view = view,
            .uniform_bind_group = self.uniform_bind_group,
            .atlas_bind_group = self.atlas_bind_group,
            .rect_pipeline = self.rect_pipeline,
            .glyph_pipeline = self.glyph_pipeline,
        }, scene);

        const cmd_buf = self.api.commandEncoderFinish(encoder, null);
        defer self.api.commandBufferRelease(cmd_buf);
        var cmd_bufs = [_]c.WGPUCommandBuffer{cmd_buf};
        self.api.queueSubmit(self.queue, 1, &cmd_bufs);

        self.api.surfacePresent(self.surface);
    }

    /// `true` once GLFW reports the window's close flag (user clicked the
    /// close button, or the caller called
    /// `glfwSetWindowShouldClose`/`Escape` handling).
    pub fn shouldClose(self: *WindowRenderer) bool {
        return self.glfw_api.glfwWindowShouldClose(self.window) == glfw.TRUE;
    }

    pub fn pollEvents(self: *WindowRenderer) void {
        self.glfw_api.glfwPollEvents();
    }

    pub fn framebufferSize(self: *WindowRenderer) struct { w: u32, h: u32 } {
        var w: c_int = 0;
        var h: c_int = 0;
        self.glfw_api.glfwGetFramebufferSize(self.window, &w, &h);
        return .{ .w = @intCast(@max(0, w)), .h = @intCast(@max(0, h)) };
    }
};

// ── Tests ──────────────────────────────────────────────────────────

const testing = std.testing;

test "displayAvailable is a pure probe that never throws" {
    // Whatever it returns depends on the test environment (DISPLAY/
    // WAYLAND_DISPLAY + a loadable libglfw.so.3) — this just proves the
    // function itself is safe to call unconditionally, everywhere.
    _ = displayAvailable();
}

test "WindowRenderer.init reports a distinct error when no display is reachable" {
    if (std.posix.getenv("DISPLAY") != null or std.posix.getenv("WAYLAND_DISPLAY") != null) {
        return error.SkipZigTest; // this test only exercises the *unavailable* path
    }
    const result = WindowRenderer.init(testing.allocator, 64, 64, "test");
    try testing.expectError(WindowError.NoDisplay, result);
}

test "WindowRenderer.init opens a real window and creates a surface when a display is reachable" {
    if (!displayAvailable()) return error.SkipZigTest;

    var renderer = WindowRenderer.init(testing.allocator, 64, 64, "viewport window test") catch |err| {
        // A display env var can be set but stale/unreachable in CI-like
        // sandboxes; treat every WindowError as skip here too, matching
        // gpu/wgpu_renderer.zig's skipIfUnavailable posture for its own
        // "environment claims to have a GPU but doesn't" case.
        return switch (err) {
            error.NoDisplay, error.WindowUnavailable, error.NoAdapter, error.NoDevice, error.LibraryNotFound, error.MissingSymbol => error.SkipZigTest,
            else => err,
        };
    };
    defer renderer.deinit();

    try testing.expect(renderer.surface != null);
    try testing.expect(renderer.adapter_info.vendor.len > 0 or renderer.adapter_info.device.len > 0);
}

test "WindowRenderer.renderAndPresent draws one frame without erroring" {
    if (!displayAvailable()) return error.SkipZigTest;

    var renderer = WindowRenderer.init(testing.allocator, 64, 64, "viewport window test") catch |err| {
        return switch (err) {
            error.NoDisplay, error.WindowUnavailable, error.NoAdapter, error.NoDevice, error.LibraryNotFound, error.MissingSymbol => error.SkipZigTest,
            else => err,
        };
    };
    defer renderer.deinit();

    var scene = Scene{ .allocator = testing.allocator, .clear_color = .{ .r = 20, .g = 30, .b = 40, .a = 1 } };
    defer scene.deinit();

    renderer.pollEvents();
    try renderer.renderAndPresent(&scene, testing.allocator);
}
