// wgpu_renderer.zig — headless wgpu-native render backend: instance →
// adapter → device → an offscreen RGBA8Unorm texture, two pipelines (solid
// rects, atlas-sampled glyphs), instanced draws, readback. No window or
// surface anywhere in this file — see zig/CLAUDE.md's GPU section for the
// full architecture writeup and what's deferred (platform text shaping,
// subpixel variants, SDF rounded corners, a windowed surface).
//
// Consumes `scene.Scene` (built by `scene.buildScene`) the same way
// `paint.paint` consumes a laid-out tree — this is that pass's GPU sibling,
// not a replacement; both read the same `RenderNode` tree via the same
// `paint.Ctx` resolution helpers (see scene.zig's module doc comment).

const std = @import("std");
const Allocator = std.mem.Allocator;
const wgpu = @import("wgpu_native.zig");
const c = wgpu.c;
const scene_mod = @import("scene.zig");
const atlas_mod = @import("atlas.zig");
const wgpu_paths = @import("wgpu_paths");

const Scene = scene_mod.Scene;
const Atlas = atlas_mod.Atlas;

// ── Instance data layouts (must match the WGSL structs below field-for-field) ──

pub const RectInstance = extern struct {
    rect: [4]f32, // x, y, w, h
    color: [4]f32, // r, g, b, a (0..1)
    clip: [4]f32, // x0, y0, x1, y1
    // corner_radius, border_width, unused, unused — packed into one
    // vec4f slot rather than two separate f32 attributes, since WGSL
    // vertex attributes are most naturally declared in vec4 chunks and
    // this avoids a 5th/6th attribute slot for two scalars.
    style: [4]f32,
};

pub const GlyphInstance = extern struct {
    rect: [4]f32,
    uv: [4]f32, // u0, v0, u1, v1
    color: [4]f32,
    clip: [4]f32,
};

const UniformData = extern struct {
    viewport_size: [2]f32,
    _pad: [2]f32 = .{ 0, 0 },
};

/// `RectInstance` field layout as WGSL vertex attributes — shared by the
/// offscreen (`makeRgba8Pipeline`) and windowed (`window_viewer.zig`)
/// pipeline-creation call sites, so the two can never drift apart.
pub const RECT_ATTRIBUTES = [_]c.WGPUVertexAttribute{
    .{ .format = c.WGPUVertexFormat_Float32x4, .offset = @offsetOf(RectInstance, "rect"), .shaderLocation = 0 },
    .{ .format = c.WGPUVertexFormat_Float32x4, .offset = @offsetOf(RectInstance, "color"), .shaderLocation = 1 },
    .{ .format = c.WGPUVertexFormat_Float32x4, .offset = @offsetOf(RectInstance, "clip"), .shaderLocation = 2 },
    .{ .format = c.WGPUVertexFormat_Float32x4, .offset = @offsetOf(RectInstance, "style"), .shaderLocation = 3 },
};

/// `GlyphInstance` field layout as WGSL vertex attributes (see
/// `RECT_ATTRIBUTES`'s doc comment).
pub const GLYPH_ATTRIBUTES = [_]c.WGPUVertexAttribute{
    .{ .format = c.WGPUVertexFormat_Float32x4, .offset = @offsetOf(GlyphInstance, "rect"), .shaderLocation = 0 },
    .{ .format = c.WGPUVertexFormat_Float32x4, .offset = @offsetOf(GlyphInstance, "uv"), .shaderLocation = 1 },
    .{ .format = c.WGPUVertexFormat_Float32x4, .offset = @offsetOf(GlyphInstance, "color"), .shaderLocation = 2 },
    .{ .format = c.WGPUVertexFormat_Float32x4, .offset = @offsetOf(GlyphInstance, "clip"), .shaderLocation = 3 },
};

/// Compiles a WGSL shader module from source. Free function so the
/// windowed surface renderer can build the same rect/glyph shaders as the
/// offscreen path without depending on `Renderer`'s struct shape.
pub fn makeShaderModule(api: *const wgpu.Api, device: c.WGPUDevice, src: [:0]const u8) !c.WGPUShaderModule {
    var wgsl: c.WGPUShaderModuleWGSLDescriptor = std.mem.zeroes(c.WGPUShaderModuleWGSLDescriptor);
    wgsl.chain.sType = @intCast(c.WGPUSType_ShaderModuleWGSLDescriptor);
    wgsl.code = src;
    var desc: c.WGPUShaderModuleDescriptor = std.mem.zeroes(c.WGPUShaderModuleDescriptor);
    desc.nextInChain = @ptrCast(&wgsl.chain);
    return api.deviceCreateShaderModule(device, &desc);
}

/// Path to the vendored wgpu-native shared library, exposed for the
/// windowed renderer (`window_viewer.zig`) — same `build.zig`-injected
/// `wgpu_paths` option the offscreen `Renderer.init` uses.
pub fn libPathForWindow() []const u8 {
    return wgpu_paths.lib_path;
}

pub const RECT_SHADER_SRC =
    \\struct Uniforms { viewport_size: vec2f, _pad: vec2f };
    \\@group(0) @binding(0) var<uniform> uniforms: Uniforms;
    \\
    \\struct VOut {
    \\  @builtin(position) pos: vec4f,
    \\  @location(0) color: vec4f,
    \\  @location(1) @interpolate(flat) clip: vec4f,
    \\  @location(2) @interpolate(flat) rect: vec4f,
    \\  @location(3) @interpolate(flat) style: vec4f,
    \\};
    \\
    \\@vertex
    \\fn vs_main(
    \\  @builtin(vertex_index) vidx: u32,
    \\  @location(0) rect: vec4f,
    \\  @location(1) color: vec4f,
    \\  @location(2) clip: vec4f,
    \\  @location(3) style: vec4f,
    \\) -> VOut {
    \\  // Naga only allows module-scope `const` arrays to be indexed by a
    \\  // constant, not a runtime value (@builtin(vertex_index) is runtime)
    \\  // — so this has to be a function-local `var`, not a module `const`.
    \\  var corners = array<vec2f, 6>(
    \\    vec2f(0.0, 0.0), vec2f(1.0, 0.0), vec2f(0.0, 1.0),
    \\    vec2f(1.0, 0.0), vec2f(1.0, 1.0), vec2f(0.0, 1.0),
    \\  );
    \\  let corner = corners[vidx];
    \\  let px = rect.xy + corner * rect.zw;
    \\  let ndc = vec2f(
    \\    (px.x / uniforms.viewport_size.x) * 2.0 - 1.0,
    \\    1.0 - (px.y / uniforms.viewport_size.y) * 2.0,
    \\  );
    \\  var out: VOut;
    \\  out.pos = vec4f(ndc, 0.0, 1.0);
    \\  out.color = color;
    \\  out.clip = clip;
    \\  out.rect = rect;
    \\  out.style = style;
    \\  return out;
    \\}
    \\
    \\// Inigo Quilez rounded-box SDF: signed distance from point p (rect-
    \\// relative to its center) to a box of half-extents b with corner
    \\// radius r. Matches raster.zig's `fillRoundedRect`/`strokeRoundedRect`
    \\// formula exactly (there in f64, here in f32 per the parity strategy —
    \\// GPU-vs-CPU may differ by <= 1 on AA edge pixels).
    \\fn roundedBoxSdf(p: vec2f, b: vec2f, r: f32) -> f32 {
    \\  let q = abs(p) - (b - vec2f(r, r));
    \\  return length(max(q, vec2f(0.0, 0.0))) + min(max(q.x, q.y), 0.0) - r;
    \\}
    \\
    \\@fragment
    \\fn fs_main(in: VOut) -> @location(0) vec4f {
    \\  if (in.pos.x < in.clip.x || in.pos.x > in.clip.z || in.pos.y < in.clip.y || in.pos.y > in.clip.w) {
    \\    discard;
    \\  }
    \\  let corner_radius = in.style.x;
    \\  let border_width = in.style.y;
    \\  if (corner_radius <= 0.0 && border_width <= 0.0) {
    \\    return vec4f(in.color.rgb, in.color.a);
    \\  }
    \\  let half = in.rect.zw * 0.5;
    \\  let center = in.rect.xy + half;
    \\  let p = in.pos.xy - center;
    \\  let r = min(corner_radius, min(half.x, half.y));
    \\  var coverage = 1.0;
    \\  if (corner_radius > 0.0) {
    \\    let d = roundedBoxSdf(p, half, r);
    \\    coverage = clamp(0.5 - d, 0.0, 1.0);
    \\  }
    \\  if (border_width > 0.0) {
    \\    let inner_half = max(half - vec2f(border_width, border_width), vec2f(0.0, 0.0));
    \\    let inner_r = max(r - border_width, 0.0);
    \\    let d_inner = roundedBoxSdf(p, inner_half, inner_r);
    \\    let inner_exclusion = clamp(0.5 + d_inner, 0.0, 1.0);
    \\    coverage = coverage * inner_exclusion;
    \\  }
    \\  if (coverage <= 0.0) {
    \\    discard;
    \\  }
    \\  return vec4f(in.color.rgb, in.color.a * coverage);
    \\}
;

pub const GLYPH_SHADER_SRC =
    \\struct Uniforms { viewport_size: vec2f, _pad: vec2f };
    \\@group(0) @binding(0) var<uniform> uniforms: Uniforms;
    \\@group(1) @binding(0) var atlas_tex: texture_2d<f32>;
    \\@group(1) @binding(1) var atlas_samp: sampler;
    \\
    \\struct VOut {
    \\  @builtin(position) pos: vec4f,
    \\  @location(0) uv: vec2f,
    \\  @location(1) color: vec4f,
    \\  @location(2) @interpolate(flat) clip: vec4f,
    \\};
    \\
    \\@vertex
    \\fn vs_main(
    \\  @builtin(vertex_index) vidx: u32,
    \\  @location(0) rect: vec4f,
    \\  @location(1) uv: vec4f,
    \\  @location(2) color: vec4f,
    \\  @location(3) clip: vec4f,
    \\) -> VOut {
    \\  // See rect shader's identical comment: must be function-local.
    \\  var corners = array<vec2f, 6>(
    \\    vec2f(0.0, 0.0), vec2f(1.0, 0.0), vec2f(0.0, 1.0),
    \\    vec2f(1.0, 0.0), vec2f(1.0, 1.0), vec2f(0.0, 1.0),
    \\  );
    \\  let corner = corners[vidx];
    \\  let px = rect.xy + corner * rect.zw;
    \\  let ndc = vec2f(
    \\    (px.x / uniforms.viewport_size.x) * 2.0 - 1.0,
    \\    1.0 - (px.y / uniforms.viewport_size.y) * 2.0,
    \\  );
    \\  var out: VOut;
    \\  out.pos = vec4f(ndc, 0.0, 1.0);
    \\  out.uv = mix(uv.xy, uv.zw, corner);
    \\  out.color = color;
    \\  out.clip = clip;
    \\  return out;
    \\}
    \\
    \\@fragment
    \\fn fs_main(in: VOut) -> @location(0) vec4f {
    \\  if (in.pos.x < in.clip.x || in.pos.x > in.clip.z || in.pos.y < in.clip.y || in.pos.y > in.clip.w) {
    \\    discard;
    \\  }
    \\  let a = textureSample(atlas_tex, atlas_samp, in.uv).r;
    \\  return vec4f(in.color.rgb, in.color.a * a);
    \\}
;

fn colorToArray(c4: scene_mod.Color) [4]f32 {
    return .{
        @as(f32, @floatFromInt(c4.r)) / 255.0,
        @as(f32, @floatFromInt(c4.g)) / 255.0,
        @as(f32, @floatFromInt(c4.b)) / 255.0,
        c4.a,
    };
}

fn clipToArray(clip: scene_mod.ClipRect) [4]f32 {
    return .{ clip.x0, clip.y0, clip.x1, clip.y1 };
}

/// Uploads `items` as a vertex (instance-stepped) buffer. Free function
/// (not a `Renderer` method) so both the headless `Renderer.render` and the
/// windowed surface renderer (`../window/window_viewer.zig`) can share it
/// without either depending on the other's struct shape.
fn uploadInstancesWith(api: *const wgpu.Api, device: c.WGPUDevice, queue: c.WGPUQueue, comptime T: type, items: []const T) !c.WGPUBuffer {
    var desc: c.WGPUBufferDescriptor = std.mem.zeroes(c.WGPUBufferDescriptor);
    desc.usage = c.WGPUBufferUsage_Vertex | c.WGPUBufferUsage_CopyDst;
    // wgpu-native rejects zero-size buffers; keep a harmless 1-instance
    // floor for empty layers (never drawn: instanceCount stays 0).
    desc.size = @max(1, items.len) * @sizeOf(T);
    const buf = api.deviceCreateBuffer(device, &desc);
    if (items.len > 0) {
        api.queueWriteBuffer(queue, buf, 0, items.ptr, items.len * @sizeOf(T));
    }
    return buf;
}

/// Everything `recordSceneDraws` needs, gathered so both the headless
/// offscreen path (`Renderer.render`) and the windowed surface path
/// (`../window/window_viewer.zig`) can call it identically — the only
/// difference between the two callers is *where* `color_view` points (an
/// offscreen texture view vs. a swapchain-acquired surface texture view)
/// and what happens to the encoder afterwards (readback vs. present).
pub const RecordTarget = struct {
    allocator: Allocator,
    api: *const wgpu.Api,
    device: c.WGPUDevice,
    queue: c.WGPUQueue,
    encoder: c.WGPUCommandEncoder,
    color_view: c.WGPUTextureView,
    uniform_bind_group: c.WGPUBindGroup,
    atlas_bind_group: c.WGPUBindGroup,
    rect_pipeline: c.WGPURenderPipeline,
    glyph_pipeline: c.WGPURenderPipeline,
};

/// Records a clear + one instanced draw call per primitive kind per layer
/// into `target.encoder`, matching `Renderer.render`'s pre-refactor body
/// exactly (see zig/CLAUDE.md's GPU section for the shader/instance-layout
/// rationale). Does not submit or finish the encoder — the caller (offscreen
/// readback or windowed present) owns that, since what happens to the
/// command buffer afterwards differs between the two.
pub fn recordSceneDraws(target: RecordTarget, scene: *const Scene) !void {
    const arena_alloc = target.allocator;
    const api = target.api;

    var rect_buffers: std.ArrayList(c.WGPUBuffer) = .empty;
    defer {
        for (rect_buffers.items) |b| api.bufferRelease(b);
        rect_buffers.deinit(arena_alloc);
    }
    var glyph_buffers: std.ArrayList(c.WGPUBuffer) = .empty;
    defer {
        for (glyph_buffers.items) |b| api.bufferRelease(b);
        glyph_buffers.deinit(arena_alloc);
    }

    var color_attachment: c.WGPURenderPassColorAttachment = std.mem.zeroes(c.WGPURenderPassColorAttachment);
    color_attachment.view = target.color_view;
    color_attachment.depthSlice = c.WGPU_DEPTH_SLICE_UNDEFINED;
    color_attachment.loadOp = c.WGPULoadOp_Clear;
    color_attachment.storeOp = c.WGPUStoreOp_Store;
    const cc = scene.clear_color;
    color_attachment.clearValue = .{
        .r = @as(f64, @floatFromInt(cc.r)) / 255.0,
        .g = @as(f64, @floatFromInt(cc.g)) / 255.0,
        .b = @as(f64, @floatFromInt(cc.b)) / 255.0,
        .a = 1.0,
    };

    var pass_desc: c.WGPURenderPassDescriptor = std.mem.zeroes(c.WGPURenderPassDescriptor);
    pass_desc.colorAttachmentCount = 1;
    pass_desc.colorAttachments = &color_attachment;
    const pass = api.commandEncoderBeginRenderPass(target.encoder, &pass_desc);

    api.renderPassEncoderSetBindGroup(pass, 0, target.uniform_bind_group, 0, null);

    for (scene.layers.items) |layer| {
        if (layer.rects.items.len > 0) {
            var rect_instances = try arena_alloc.alloc(RectInstance, layer.rects.items.len);
            defer arena_alloc.free(rect_instances);
            for (layer.rects.items, 0..) |r, i| {
                rect_instances[i] = .{
                    .rect = .{ r.x, r.y, r.w, r.h },
                    .color = colorToArray(r.color),
                    .clip = clipToArray(r.clip),
                    .style = .{ r.corner_radius, r.border_width, 0, 0 },
                };
            }
            const buf = try uploadInstancesWith(api, target.device, target.queue, RectInstance, rect_instances);
            try rect_buffers.append(arena_alloc, buf);

            api.renderPassEncoderSetPipeline(pass, target.rect_pipeline);
            api.renderPassEncoderSetVertexBuffer(pass, 0, buf, 0, rect_instances.len * @sizeOf(RectInstance));
            api.renderPassEncoderDraw(pass, 6, @intCast(rect_instances.len), 0, 0);
        }

        if (layer.glyphs.items.len > 0) {
            var glyph_instances = try arena_alloc.alloc(GlyphInstance, layer.glyphs.items.len);
            defer arena_alloc.free(glyph_instances);
            for (layer.glyphs.items, 0..) |g, i| {
                glyph_instances[i] = .{
                    .rect = .{ g.x, g.y, g.w, g.h },
                    .uv = .{ g.uv.u0, g.uv.v0, g.uv.u1, g.uv.v1 },
                    .color = colorToArray(g.color),
                    .clip = clipToArray(g.clip),
                };
            }
            const buf = try uploadInstancesWith(api, target.device, target.queue, GlyphInstance, glyph_instances);
            try glyph_buffers.append(arena_alloc, buf);

            api.renderPassEncoderSetPipeline(pass, target.glyph_pipeline);
            api.renderPassEncoderSetBindGroup(pass, 1, target.atlas_bind_group, 0, null);
            api.renderPassEncoderSetVertexBuffer(pass, 0, buf, 0, glyph_instances.len * @sizeOf(GlyphInstance));
            api.renderPassEncoderDraw(pass, 6, @intCast(glyph_instances.len), 0, 0);
        }
    }

    api.renderPassEncoderEnd(pass);
    api.renderPassEncoderRelease(pass);
}

/// Builds one of the two instanced-draw pipelines (rect or glyph), targeting
/// `color_format`. Module-level (not a `Renderer` method) so the windowed
/// surface renderer can build pipelines matching its *surface's* preferred
/// format (frequently `BGRA8Unorm` on Linux, per `wgpuSurfaceGetCapabilities`)
/// — a render pipeline's color target format must match its render pass's
/// attachment format exactly, so this can't be hardcoded to the offscreen
/// path's `RGBA8Unorm` the way it was before this refactor (behavior for the
/// offscreen path is unchanged: `Renderer.init` calls `makeRgba8Pipeline`,
/// which forwards here with `color_format = RGBA8Unorm`, exactly as before).
pub fn makeInstancedPipeline(
    api: *const wgpu.Api,
    device: c.WGPUDevice,
    shader: c.WGPUShaderModule,
    layout: c.WGPUPipelineLayout,
    color_format: c.WGPUTextureFormat,
    comptime Instance: type,
    attributes: []const c.WGPUVertexAttribute,
) !c.WGPURenderPipeline {
    var vertex_buffer_layout: c.WGPUVertexBufferLayout = std.mem.zeroes(c.WGPUVertexBufferLayout);
    vertex_buffer_layout.arrayStride = @sizeOf(Instance);
    vertex_buffer_layout.stepMode = c.WGPUVertexStepMode_Instance;
    vertex_buffer_layout.attributeCount = attributes.len;
    vertex_buffer_layout.attributes = attributes.ptr;

    var blend: c.WGPUBlendState = .{
        .color = .{ .operation = c.WGPUBlendOperation_Add, .srcFactor = c.WGPUBlendFactor_SrcAlpha, .dstFactor = c.WGPUBlendFactor_OneMinusSrcAlpha },
        // Alpha channel is pinned at whatever the clear left it at
        // (1.0 = opaque): Zero*src + One*dst. Framebuffer.zig's CPU
        // blend always forces output alpha to 255 too (see raster.zig
        // `blend()`) — this is the GPU equivalent of that invariant.
        .alpha = .{ .operation = c.WGPUBlendOperation_Add, .srcFactor = c.WGPUBlendFactor_Zero, .dstFactor = c.WGPUBlendFactor_One },
    };
    var color_target: c.WGPUColorTargetState = std.mem.zeroes(c.WGPUColorTargetState);
    color_target.format = color_format;
    color_target.blend = &blend;
    color_target.writeMask = c.WGPUColorWriteMask_All;

    var fragment: c.WGPUFragmentState = std.mem.zeroes(c.WGPUFragmentState);
    fragment.module = shader;
    fragment.entryPoint = "fs_main";
    fragment.targetCount = 1;
    fragment.targets = &color_target;

    var desc: c.WGPURenderPipelineDescriptor = std.mem.zeroes(c.WGPURenderPipelineDescriptor);
    desc.layout = layout;
    desc.vertex.module = shader;
    desc.vertex.entryPoint = "vs_main";
    desc.vertex.bufferCount = 1;
    desc.vertex.buffers = &vertex_buffer_layout;
    desc.primitive.topology = c.WGPUPrimitiveTopology_TriangleList;
    desc.primitive.frontFace = c.WGPUFrontFace_CCW;
    desc.primitive.cullMode = c.WGPUCullMode_None;
    desc.multisample.count = 1;
    desc.multisample.mask = 0xFFFFFFFF;
    desc.fragment = &fragment;

    const pipeline = api.deviceCreateRenderPipeline(device, &desc);
    if (pipeline == null) return error.PipelineCreationFailed;
    return pipeline;
}

pub const AdapterInfo = struct {
    vendor: []u8,
    device: []u8,
    description: []u8,
    backend: c.WGPUBackendType,
    adapter_type: c.WGPUAdapterType,

    /// Public so the windowed surface renderer (`window_viewer.zig`) can
    /// build the same `AdapterInfo` shape from its own (surface-compatible)
    /// adapter request.
    pub fn dupeInfoPublic(allocator: Allocator, info: c.WGPUAdapterInfo) !AdapterInfo {
        return .{
            .vendor = try allocator.dupe(u8, std.mem.span(@as([*c]const u8, info.vendor orelse ""))),
            .device = try allocator.dupe(u8, std.mem.span(@as([*c]const u8, info.device orelse ""))),
            .description = try allocator.dupe(u8, std.mem.span(@as([*c]const u8, info.description orelse ""))),
            .backend = info.backendType,
            .adapter_type = info.adapterType,
        };
    }

    pub fn deinit(self: *AdapterInfo, allocator: Allocator) void {
        allocator.free(self.vendor);
        allocator.free(self.device);
        allocator.free(self.description);
    }
};

/// Every render-path error that means "this environment can't do GPU
/// rendering right now" — callers (tests, gpu-demo) should treat all of
/// these as "skip gracefully", not "fail". `error.LibraryNotFound` /
/// `error.MissingSymbol` mean the vendored `.so` is absent or a version
/// mismatch (see vendor/wgpu-native/VERSION.md); `error.NoAdapter` /
/// `error.NoDevice` mean wgpu-native itself couldn't find a usable GPU
/// (e.g. no working Vulkan ICD — see zig/CLAUDE.md's GPU section for the
/// exact failure this hit in the dev sandbox and how it was resolved).
pub const UnavailableError = error{ LibraryNotFound, MissingSymbol, NoAdapter, NoDevice };

pub const Renderer = struct {
    allocator: Allocator,
    api: wgpu.Api,
    instance: c.WGPUInstance,
    adapter: c.WGPUAdapter,
    device: c.WGPUDevice,
    queue: c.WGPUQueue,

    width: u32,
    height: u32,
    color_texture: c.WGPUTexture,
    color_view: c.WGPUTextureView,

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

    /// Real adapter identity, captured once at init — used by tests/demo to
    /// prove a real device backs this renderer, not a stub.
    adapter_info: AdapterInfo,

    pub fn init(allocator: Allocator, width: u32, height: u32) !Renderer {
        var api = wgpu.Api.load(wgpu_paths.lib_path) catch |err| return switch (err) {
            error.LibraryNotFound => UnavailableError.LibraryNotFound,
            error.MissingSymbol => UnavailableError.MissingSymbol,
        };
        errdefer api.close();

        var instance_extras: c.WGPUInstanceExtras = std.mem.zeroes(c.WGPUInstanceExtras);
        instance_extras.chain.sType = @intCast(c.WGPUSType_InstanceExtras);
        instance_extras.backends = c.WGPUInstanceBackend_Primary | c.WGPUInstanceBackend_Secondary;
        var instance_desc: c.WGPUInstanceDescriptor = std.mem.zeroes(c.WGPUInstanceDescriptor);
        instance_desc.nextInChain = @ptrCast(&instance_extras.chain);

        const instance = api.createInstance(&instance_desc) orelse return UnavailableError.NoAdapter;
        errdefer api.instanceRelease(instance);

        const adapter_resp = wgpu.requestAdapterSync(&api, instance, null);
        if (!adapter_resp.done or adapter_resp.adapter == null) return UnavailableError.NoAdapter;
        const adapter = adapter_resp.adapter;
        errdefer api.adapterRelease(adapter);

        var raw_info: c.WGPUAdapterInfo = std.mem.zeroes(c.WGPUAdapterInfo);
        api.adapterGetInfo(adapter, &raw_info);
        var adapter_info = try AdapterInfo.dupeInfoPublic(allocator, raw_info);
        errdefer adapter_info.deinit(allocator);
        api.adapterInfoFreeMembers(raw_info);

        const device_resp = wgpu.requestDeviceSync(&api, adapter, null);
        if (!device_resp.done or device_resp.device == null) return UnavailableError.NoDevice;
        const device = device_resp.device;
        errdefer api.deviceRelease(device);

        const queue = api.deviceGetQueue(device);

        // ── Offscreen color target ──────────────────────────────────
        var color_tex_desc: c.WGPUTextureDescriptor = std.mem.zeroes(c.WGPUTextureDescriptor);
        color_tex_desc.usage = c.WGPUTextureUsage_RenderAttachment | c.WGPUTextureUsage_CopySrc;
        color_tex_desc.dimension = c.WGPUTextureDimension_2D;
        color_tex_desc.size = .{ .width = width, .height = height, .depthOrArrayLayers = 1 };
        color_tex_desc.format = c.WGPUTextureFormat_RGBA8Unorm;
        color_tex_desc.mipLevelCount = 1;
        color_tex_desc.sampleCount = 1;
        const color_texture = api.deviceCreateTexture(device, &color_tex_desc);
        errdefer api.textureRelease(color_texture);
        const color_view = api.textureCreateView(color_texture, null) orelse return UnavailableError.NoDevice;
        errdefer api.textureViewRelease(color_view);

        // ── Uniform buffer (group 0): viewport size ─────────────────
        var uniform_buf_desc: c.WGPUBufferDescriptor = std.mem.zeroes(c.WGPUBufferDescriptor);
        uniform_buf_desc.usage = c.WGPUBufferUsage_Uniform | c.WGPUBufferUsage_CopyDst;
        uniform_buf_desc.size = @sizeOf(UniformData);
        const uniform_buffer = api.deviceCreateBuffer(device, &uniform_buf_desc);
        errdefer api.bufferRelease(uniform_buffer);

        const uniform_data = UniformData{ .viewport_size = .{ @floatFromInt(width), @floatFromInt(height) } };
        api.queueWriteBuffer(queue, uniform_buffer, 0, &uniform_data, @sizeOf(UniformData));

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
        uniform_bg_entry.size = @sizeOf(UniformData);
        var uniform_bg_desc: c.WGPUBindGroupDescriptor = std.mem.zeroes(c.WGPUBindGroupDescriptor);
        uniform_bg_desc.layout = uniform_bind_group_layout;
        uniform_bg_desc.entryCount = 1;
        uniform_bg_desc.entries = &uniform_bg_entry;
        const uniform_bind_group = api.deviceCreateBindGroup(device, &uniform_bg_desc);
        errdefer api.bindGroupRelease(uniform_bind_group);

        // ── Glyph atlas texture + sampler (group 1, glyph pipeline only) ──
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
        const atlas_view = api.textureCreateView(atlas_texture, null) orelse return UnavailableError.NoDevice;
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
        // Nearest filtering: reproduces the bitmap font's blocky upscaling
        // exactly (see scene.zig's doc comment) — required for CPU/GPU
        // pixel parity, not just an aesthetic choice.
        sampler_desc.magFilter = c.WGPUFilterMode_Nearest;
        sampler_desc.minFilter = c.WGPUFilterMode_Nearest;
        sampler_desc.mipmapFilter = c.WGPUMipmapFilterMode_Nearest;
        sampler_desc.lodMaxClamp = 1.0;
        sampler_desc.maxAnisotropy = 1;
        const atlas_sampler = api.deviceCreateSampler(device, &sampler_desc) orelse return UnavailableError.NoDevice;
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

        // ── Rect pipeline ────────────────────────────────────────────
        const rect_shader = try makeShaderModule(&api, device, RECT_SHADER_SRC);
        errdefer api.shaderModuleRelease(rect_shader);

        var rect_pl_bgls = [_]c.WGPUBindGroupLayout{uniform_bind_group_layout};
        var rect_pl_desc: c.WGPUPipelineLayoutDescriptor = std.mem.zeroes(c.WGPUPipelineLayoutDescriptor);
        rect_pl_desc.bindGroupLayoutCount = rect_pl_bgls.len;
        rect_pl_desc.bindGroupLayouts = &rect_pl_bgls;
        const rect_pipeline_layout = api.deviceCreatePipelineLayout(device, &rect_pl_desc);
        errdefer api.pipelineLayoutRelease(rect_pipeline_layout);

        const rect_pipeline = try makeRgba8Pipeline(&api, device, rect_shader, rect_pipeline_layout, RectInstance, &RECT_ATTRIBUTES);
        errdefer api.renderPipelineRelease(rect_pipeline);

        // ── Glyph pipeline ───────────────────────────────────────────
        const glyph_shader = try makeShaderModule(&api, device, GLYPH_SHADER_SRC);
        errdefer api.shaderModuleRelease(glyph_shader);

        var glyph_pl_bgls = [_]c.WGPUBindGroupLayout{ uniform_bind_group_layout, atlas_bind_group_layout };
        var glyph_pl_desc: c.WGPUPipelineLayoutDescriptor = std.mem.zeroes(c.WGPUPipelineLayoutDescriptor);
        glyph_pl_desc.bindGroupLayoutCount = glyph_pl_bgls.len;
        glyph_pl_desc.bindGroupLayouts = &glyph_pl_bgls;
        const glyph_pipeline_layout = api.deviceCreatePipelineLayout(device, &glyph_pl_desc);
        errdefer api.pipelineLayoutRelease(glyph_pipeline_layout);

        const glyph_pipeline = try makeRgba8Pipeline(&api, device, glyph_shader, glyph_pipeline_layout, GlyphInstance, &GLYPH_ATTRIBUTES);
        errdefer api.renderPipelineRelease(glyph_pipeline);

        return .{
            .allocator = allocator,
            .api = api,
            .instance = instance,
            .adapter = adapter,
            .device = device,
            .queue = queue,
            .width = width,
            .height = height,
            .color_texture = color_texture,
            .color_view = color_view,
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
            .adapter_info = adapter_info,
        };
    }

    /// Thin forwarder kept for call-site brevity inside `init` below;
    /// always targets `RGBA8Unorm` (the offscreen color texture's format).
    /// The windowed surface renderer (`../window/window_viewer.zig`) calls
    /// the module-level `makeInstancedPipeline` directly with the surface's
    /// own preferred format instead (often `BGRA8Unorm` on Linux), since a
    /// render pipeline's target format must match its render pass's
    /// attachment format exactly.
    fn makeRgba8Pipeline(
        api: *const wgpu.Api,
        device: c.WGPUDevice,
        shader: c.WGPUShaderModule,
        layout: c.WGPUPipelineLayout,
        comptime Instance: type,
        attributes: []const c.WGPUVertexAttribute,
    ) !c.WGPURenderPipeline {
        return makeInstancedPipeline(api, device, shader, layout, c.WGPUTextureFormat_RGBA8Unorm, Instance, attributes);
    }

    pub fn deinit(self: *Renderer) void {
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
        self.api.textureViewRelease(self.color_view);
        self.api.textureRelease(self.color_texture);
        self.api.deviceRelease(self.device);
        self.api.adapterRelease(self.adapter);
        self.api.instanceRelease(self.instance);
        self.api.close();
    }

    fn uploadInstances(self: *Renderer, comptime T: type, items: []const T) !c.WGPUBuffer {
        return uploadInstancesWith(&self.api, self.device, self.queue, T, items);
    }

    /// Re-uploads `self.atlas.pixels` to the GPU atlas texture — call after
    /// `self.atlas.insertGlyph` adds platform-shaping glyphs (see
    /// `scene.buildScene`'s `text_stack` parameter), since those mutate the
    /// CPU-side atlas after `init()` already wrote the initial texture.
    /// Cheap (`queueWriteTexture` — no allocation, no pipeline rebuild) as
    /// long as the atlas hasn't grown taller than the texture's fixed 512px
    /// height (see `init`'s `Atlas.build(allocator, 512)`); if `insertGlyph`
    /// ever grows `self.atlas.height` past 512, this asserts rather than
    /// silently uploading a truncated atlas — see zig/CLAUDE.md's
    /// text-stack section for the (deferred) resizable-texture follow-up.
    pub fn reuploadAtlas(self: *Renderer) void {
        std.debug.assert(self.atlas.height <= 512);
        var copy_dst: c.WGPUImageCopyTexture = std.mem.zeroes(c.WGPUImageCopyTexture);
        copy_dst.texture = self.atlas_texture;
        var layout: c.WGPUTextureDataLayout = std.mem.zeroes(c.WGPUTextureDataLayout);
        layout.bytesPerRow = self.atlas.width;
        layout.rowsPerImage = self.atlas.height;
        var extent: c.WGPUExtent3D = .{ .width = self.atlas.width, .height = self.atlas.height, .depthOrArrayLayers = 1 };
        self.api.queueWriteTexture(self.queue, &copy_dst, self.atlas.pixels.ptr, self.atlas.pixels.len, &layout, &extent);
    }

    /// Renders `scene` into the offscreen texture and reads it back as
    /// tightly-packed RGBA8 (`width * height * 4` bytes, row-major — same
    /// layout as `raster.Framebuffer.data` / what `png.encodePng` expects).
    /// Caller owns the returned slice.
    pub fn render(self: *Renderer, scene: *const Scene) ![]u8 {
        var encoder_desc: c.WGPUCommandEncoderDescriptor = std.mem.zeroes(c.WGPUCommandEncoderDescriptor);
        const encoder = self.api.deviceCreateCommandEncoder(self.device, &encoder_desc);
        defer self.api.commandEncoderRelease(encoder);

        try recordSceneDraws(.{
            .allocator = self.allocator,
            .api = &self.api,
            .device = self.device,
            .queue = self.queue,
            .encoder = encoder,
            .color_view = self.color_view,
            .uniform_bind_group = self.uniform_bind_group,
            .atlas_bind_group = self.atlas_bind_group,
            .rect_pipeline = self.rect_pipeline,
            .glyph_pipeline = self.glyph_pipeline,
        }, scene);

        // ── Readback: copy texture -> buffer -> map -> tightly-packed RGBA ──
        const unpadded_bytes_per_row = self.width * 4;
        const padded_bytes_per_row = std.mem.alignForward(u32, unpadded_bytes_per_row, 256);
        const readback_size: usize = @as(usize, padded_bytes_per_row) * self.height;

        var readback_desc: c.WGPUBufferDescriptor = std.mem.zeroes(c.WGPUBufferDescriptor);
        readback_desc.usage = c.WGPUBufferUsage_MapRead | c.WGPUBufferUsage_CopyDst;
        readback_desc.size = readback_size;
        const readback_buffer = self.api.deviceCreateBuffer(self.device, &readback_desc);
        defer self.api.bufferRelease(readback_buffer);

        var src: c.WGPUImageCopyTexture = std.mem.zeroes(c.WGPUImageCopyTexture);
        src.texture = self.color_texture;
        var dst: c.WGPUImageCopyBuffer = std.mem.zeroes(c.WGPUImageCopyBuffer);
        dst.buffer = readback_buffer;
        dst.layout = .{ .offset = 0, .bytesPerRow = padded_bytes_per_row, .rowsPerImage = self.height };
        var copy_extent: c.WGPUExtent3D = .{ .width = self.width, .height = self.height, .depthOrArrayLayers = 1 };
        self.api.commandEncoderCopyTextureToBuffer(encoder, &src, &dst, &copy_extent);

        const cmd_buf = self.api.commandEncoderFinish(encoder, null);
        defer self.api.commandBufferRelease(cmd_buf);
        var cmd_bufs = [_]c.WGPUCommandBuffer{cmd_buf};
        self.api.queueSubmit(self.queue, 1, &cmd_bufs);

        try wgpu.mapBufferReadSync(&self.api, self.device, readback_buffer, readback_size);
        defer self.api.bufferUnmap(readback_buffer);

        const mapped_ptr = self.api.bufferGetMappedRange(readback_buffer, 0, readback_size) orelse return error.MapFailed;
        const mapped: [*]const u8 = @ptrCast(mapped_ptr);

        const out = try self.allocator.alloc(u8, @as(usize, self.width) * self.height * 4);
        var row: usize = 0;
        while (row < self.height) : (row += 1) {
            const src_row = mapped[row * padded_bytes_per_row .. row * padded_bytes_per_row + unpadded_bytes_per_row];
            const dst_row = out[row * unpadded_bytes_per_row .. (row + 1) * unpadded_bytes_per_row];
            @memcpy(dst_row, src_row);
        }
        return out;
    }
};

// ── Tests ──────────────────────────────────────────────────────────

const testing = std.testing;
const types = @import("../../core/types.zig");
const layout_mod = @import("../layout.zig");
const raster = @import("../raster.zig");
const paint = @import("../paint.zig");
const viewer_core_mod = @import("../viewer_core.zig");

fn skipIfUnavailable(err: anyerror) anyerror {
    return switch (err) {
        UnavailableError.LibraryNotFound, UnavailableError.MissingSymbol, UnavailableError.NoAdapter, UnavailableError.NoDevice => error.SkipZigTest,
        else => err,
    };
}

test "Renderer.init reports a real adapter, or skips cleanly if none is available" {
    var renderer = Renderer.init(testing.allocator, 16, 16) catch |err| return skipIfUnavailable(err);
    defer renderer.deinit();

    try testing.expect(renderer.adapter_info.vendor.len > 0 or renderer.adapter_info.device.len > 0);
}

test "render() clears an empty scene to the resolved clear color" {
    var renderer = Renderer.init(testing.allocator, 4, 4) catch |err| return skipIfUnavailable(err);
    defer renderer.deinit();

    var scene = Scene{ .allocator = testing.allocator, .clear_color = .{ .r = 10, .g = 20, .b = 30, .a = 1 } };
    defer scene.deinit();

    const pixels = try renderer.render(&scene);
    defer testing.allocator.free(pixels);

    try testing.expectEqual(@as(u8, 10), pixels[0]);
    try testing.expectEqual(@as(u8, 20), pixels[1]);
    try testing.expectEqual(@as(u8, 30), pixels[2]);
}

test "render() draws a solid rect at the expected pixel" {
    var renderer = Renderer.init(testing.allocator, 8, 8) catch |err| return skipIfUnavailable(err);
    defer renderer.deinit();

    var scene = Scene{ .allocator = testing.allocator, .clear_color = .{ .r = 0, .g = 0, .b = 0, .a = 1 } };
    defer scene.deinit();
    try scene.layers.append(testing.allocator, .{});
    try scene.layers.items[0].rects.append(testing.allocator, .{
        .x = 2,
        .y = 2,
        .w = 4,
        .h = 4,
        .color = .{ .r = 255, .g = 0, .b = 0, .a = 1 },
        .clip = scene_mod.ClipRect.FULL,
    });

    const pixels = try renderer.render(&scene);
    defer testing.allocator.free(pixels);

    const i = (4 * 8 + 4) * 4; // inside the rect
    try testing.expectEqual(@as(u8, 255), pixels[i]);
    try testing.expectEqual(@as(u8, 0), pixels[i + 1]);

    const j = (0 * 8 + 0) * 4; // outside the rect
    try testing.expectEqual(@as(u8, 0), pixels[j]);
}

fn noopEmit(ctx: ?*anyopaque, msg: viewer_core_mod.OutMessage) void {
    _ = ctx;
    _ = msg;
}

fn makeNode(allocator: Allocator, id: u32, node_type: types.NodeType, props: types.NodeProps) !*types.RenderNode {
    const node = try allocator.create(types.RenderNode);
    node.* = types.RenderNode.init(allocator, id, node_type, props);
    return node;
}

test "CPU/GPU parity: a small tree paints to matching (or near-matching) pixels" {
    const a = testing.allocator;

    var renderer = Renderer.init(a, 60, 30) catch |err| return skipIfUnavailable(err);
    defer renderer.deinit();

    var core = try viewer_core_mod.ViewerCore.init(a, noopEmit, null);
    defer core.deinit();

    var engine = layout_mod.LayoutEngine.init(a);
    defer engine.deinit();

    // A tree exercising both paths' shared cases: a background box, a
    // bordered separator, and bold text — same shape as paint.zig's own
    // "golden hash" tree, but sized to stay away from atlas-fallback glyphs.
    const child = try makeNode(a, 2, .text, .{ .content = "Hi", .weight = .bold, .color = "#112233" });
    const sep = try makeNode(a, 3, .separator, .{});
    var root = try makeNode(a, 1, .box, .{ .direction = .column, .padding = .{ .uniform = 2 }, .background = "#eeeeee" });
    defer {
        root.deinit();
        a.destroy(root);
    }
    try root.addChild(child);
    try root.addChild(sep);

    var result = try engine.layout(root, 60, 30);
    result.deinit(a);

    // CPU path (paint.zig).
    var fb = try raster.Framebuffer.init(a, 60, 30);
    defer fb.deinit();
    try paint.paint(a, &core, root, &fb);

    // GPU path — same laid-out tree, same ViewerCore, so any difference is
    // purely rasterization (not a resolution/layout discrepancy).
    var scene = try scene_mod.buildScene(a, &core, root, &renderer.atlas);
    defer scene.deinit();
    const gpu_pixels = try renderer.render(&scene);
    defer a.free(gpu_pixels);

    try testing.expectEqual(fb.data.len, gpu_pixels.len);

    var max_delta: i32 = 0;
    var mismatches: usize = 0;
    var first_mismatch: ?usize = null;
    var i: usize = 0;
    while (i < fb.data.len) : (i += 1) {
        const d = @as(i32, fb.data[i]) - @as(i32, gpu_pixels[i]);
        const ad: i32 = @intCast(@abs(d));
        if (ad > 0) {
            mismatches += 1;
            if (first_mismatch == null) first_mismatch = i;
        }
        max_delta = @max(max_delta, ad);
    }

    if (max_delta > 0) {
        std.debug.print(
            "CPU/GPU parity: max per-channel delta {d} at byte offset {?d} ({d} of {d} bytes differ)\n",
            .{ max_delta, first_mismatch, mismatches, fb.data.len },
        );
    }
    // Nearest-neighbor atlas sampling at integer positions + straight-alpha
    // blending should match exactly; allow +/-1 for float-blend rounding-mode
    // differences between the CPU's @round and the GPU driver's ROP (see
    // zig/CLAUDE.md's GPU section).
    try testing.expect(max_delta <= 1);
}

test "CPU/GPU parity: rounded corners (fill + border, incl. radius-clamped pill)" {
    const a = testing.allocator;

    var renderer = Renderer.init(a, 100, 40) catch |err| return skipIfUnavailable(err);
    defer renderer.deinit();

    var core = try viewer_core_mod.ViewerCore.init(a, noopEmit, null);
    defer core.deinit();

    var engine = layout_mod.LayoutEngine.init(a);
    defer engine.deinit();

    // Same shape as tests/golden/pixel-scenes.ts's "rounded-corners" scene:
    // a modest fill+border radius and a radius exceeding half the box's
    // height (must clamp to a stadium/pill, not a self-intersecting SDF).
    const rounded = try makeNode(a, 2, .box, .{
        .background = "#3355cc",
        .border = .{ .width = 2, .color = "#112244" },
        .border_radius = 6,
        .width = .{ .number = 30 },
        .height = .{ .number = 30 },
    });
    const pill = try makeNode(a, 3, .box, .{
        .background = "#cc3355",
        .border = .{ .width = 3, .color = "#440011" },
        .border_radius = 100,
        .width = .{ .number = 50 },
        .height = .{ .number = 20 },
    });
    var root = try makeNode(a, 1, .box, .{ .direction = .row, .gap = 6, .padding = .{ .uniform = 4 }, .background = "#ffffff" });
    defer {
        root.deinit();
        a.destroy(root);
    }
    try root.addChild(rounded);
    try root.addChild(pill);

    var result = try engine.layout(root, 100, 40);
    result.deinit(a);

    var fb = try raster.Framebuffer.init(a, 100, 40);
    defer fb.deinit();
    try paint.paint(a, &core, root, &fb);

    var scene = try scene_mod.buildScene(a, &core, root, &renderer.atlas);
    defer scene.deinit();
    const gpu_pixels = try renderer.render(&scene);
    defer a.free(gpu_pixels);

    try testing.expectEqual(fb.data.len, gpu_pixels.len);

    var max_delta: i32 = 0;
    var mismatches: usize = 0;
    var first_mismatch: ?usize = null;
    var i: usize = 0;
    while (i < fb.data.len) : (i += 1) {
        const d = @as(i32, fb.data[i]) - @as(i32, gpu_pixels[i]);
        const ad: i32 = @intCast(@abs(d));
        if (ad > 0) {
            mismatches += 1;
            if (first_mismatch == null) first_mismatch = i;
        }
        max_delta = @max(max_delta, ad);
    }

    if (max_delta > 0) {
        std.debug.print(
            "CPU/GPU rounded-corner parity: max per-channel delta {d} at byte offset {?d} ({d} of {d} bytes differ)\n",
            .{ max_delta, first_mismatch, mismatches, fb.data.len },
        );
    }
    // SDF coverage math runs in f64 on the CPU, f32 in the WGSL shader (see
    // wgpu_renderer.zig's rect shader / zig/CLAUDE.md's parity strategy) —
    // AA edge pixels may legitimately differ by +/-1.
    try testing.expect(max_delta <= 1);
}
