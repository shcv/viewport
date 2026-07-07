// wgpu_native.zig — minimal bindings to the vendored wgpu-native shared
// library (see ../../../vendor/wgpu-native/VERSION.md for which release and
// why), for the headless GPU render path (wgpu_renderer.zig).
//
// Two deliberate choices, both explained in zig/CLAUDE.md's GPU section:
//
//  1. Types come from `@cImport`-ing the vendored C headers (correct struct
//     layouts for free — WebGPU's descriptor structs are numerous and
//     deeply nested; hand-transcribing them risks silent ABI bugs). The
//     *functions* are NOT called as `extern fn` against those headers,
//     though — see point 2.
//  2. Function *pointers* are resolved at runtime via `std.DynLib`
//     (`Api.load`), not linked at build time. This means `zig build`/
//     `zig build test` never depend on `vendor/wgpu-native/lib/` existing —
//     only *running* a GPU test or the gpu-demo does, and both handle a
//     missing library the same way they handle a missing GPU adapter:
//     `error.SkipZigTest` / a clear error, never a build failure.
pub const c = @cImport({
    @cInclude("webgpu/webgpu.h");
    @cInclude("wgpu/wgpu.h");
});

const std = @import("std");

/// Every wgpu-native entry point the headless render path needs: instance
/// → adapter → device → queue, shader/pipeline/bind-group creation, buffer
/// /texture/sampler creation, command recording, and submission +
/// buffer-mapped readback. Deliberately not the whole WebGPU C API surface
/// — just this headless subset (see zig/CLAUDE.md).
pub const Api = struct {
    lib: std.DynLib,

    createInstance: *const fn (?*const c.WGPUInstanceDescriptor) callconv(.c) c.WGPUInstance,
    instanceRequestAdapter: *const fn (c.WGPUInstance, ?*const c.WGPURequestAdapterOptions, c.WGPUInstanceRequestAdapterCallback, ?*anyopaque) callconv(.c) void,
    instanceRelease: *const fn (c.WGPUInstance) callconv(.c) void,
    /// Windowed surface (../window/window_viewer.zig) only — the headless
    /// path (wgpu_renderer.zig proper) never calls this.
    instanceCreateSurface: *const fn (c.WGPUInstance, *const c.WGPUSurfaceDescriptor) callconv(.c) c.WGPUSurface,

    adapterGetInfo: *const fn (c.WGPUAdapter, *c.WGPUAdapterInfo) callconv(.c) void,
    adapterInfoFreeMembers: *const fn (c.WGPUAdapterInfo) callconv(.c) void,
    adapterRequestDevice: *const fn (c.WGPUAdapter, ?*const c.WGPUDeviceDescriptor, c.WGPUAdapterRequestDeviceCallback, ?*anyopaque) callconv(.c) void,
    adapterRelease: *const fn (c.WGPUAdapter) callconv(.c) void,

    deviceGetQueue: *const fn (c.WGPUDevice) callconv(.c) c.WGPUQueue,
    deviceCreateShaderModule: *const fn (c.WGPUDevice, *const c.WGPUShaderModuleDescriptor) callconv(.c) c.WGPUShaderModule,
    deviceCreateBindGroupLayout: *const fn (c.WGPUDevice, *const c.WGPUBindGroupLayoutDescriptor) callconv(.c) c.WGPUBindGroupLayout,
    deviceCreatePipelineLayout: *const fn (c.WGPUDevice, *const c.WGPUPipelineLayoutDescriptor) callconv(.c) c.WGPUPipelineLayout,
    deviceCreateRenderPipeline: *const fn (c.WGPUDevice, *const c.WGPURenderPipelineDescriptor) callconv(.c) c.WGPURenderPipeline,
    deviceCreateBuffer: *const fn (c.WGPUDevice, *const c.WGPUBufferDescriptor) callconv(.c) c.WGPUBuffer,
    deviceCreateTexture: *const fn (c.WGPUDevice, *const c.WGPUTextureDescriptor) callconv(.c) c.WGPUTexture,
    deviceCreateSampler: *const fn (c.WGPUDevice, ?*const c.WGPUSamplerDescriptor) callconv(.c) c.WGPUSampler,
    deviceCreateBindGroup: *const fn (c.WGPUDevice, *const c.WGPUBindGroupDescriptor) callconv(.c) c.WGPUBindGroup,
    deviceCreateCommandEncoder: *const fn (c.WGPUDevice, ?*const c.WGPUCommandEncoderDescriptor) callconv(.c) c.WGPUCommandEncoder,
    deviceRelease: *const fn (c.WGPUDevice) callconv(.c) void,

    textureCreateView: *const fn (c.WGPUTexture, ?*const c.WGPUTextureViewDescriptor) callconv(.c) c.WGPUTextureView,
    textureRelease: *const fn (c.WGPUTexture) callconv(.c) void,
    textureViewRelease: *const fn (c.WGPUTextureView) callconv(.c) void,

    shaderModuleRelease: *const fn (c.WGPUShaderModule) callconv(.c) void,
    bindGroupLayoutRelease: *const fn (c.WGPUBindGroupLayout) callconv(.c) void,
    pipelineLayoutRelease: *const fn (c.WGPUPipelineLayout) callconv(.c) void,
    renderPipelineRelease: *const fn (c.WGPURenderPipeline) callconv(.c) void,
    samplerRelease: *const fn (c.WGPUSampler) callconv(.c) void,
    bindGroupRelease: *const fn (c.WGPUBindGroup) callconv(.c) void,

    bufferMapAsync: *const fn (c.WGPUBuffer, c.WGPUMapModeFlags, usize, usize, c.WGPUBufferMapAsyncCallback, ?*anyopaque) callconv(.c) void,
    bufferGetMappedRange: *const fn (c.WGPUBuffer, usize, usize) callconv(.c) ?*anyopaque,
    bufferUnmap: *const fn (c.WGPUBuffer) callconv(.c) void,
    bufferRelease: *const fn (c.WGPUBuffer) callconv(.c) void,

    queueSubmit: *const fn (c.WGPUQueue, usize, [*]const c.WGPUCommandBuffer) callconv(.c) void,
    queueWriteBuffer: *const fn (c.WGPUQueue, c.WGPUBuffer, u64, ?*const anyopaque, usize) callconv(.c) void,
    queueWriteTexture: *const fn (c.WGPUQueue, *const c.WGPUImageCopyTexture, ?*const anyopaque, usize, *const c.WGPUTextureDataLayout, *const c.WGPUExtent3D) callconv(.c) void,

    commandEncoderBeginRenderPass: *const fn (c.WGPUCommandEncoder, *const c.WGPURenderPassDescriptor) callconv(.c) c.WGPURenderPassEncoder,
    commandEncoderCopyTextureToBuffer: *const fn (c.WGPUCommandEncoder, *const c.WGPUImageCopyTexture, *const c.WGPUImageCopyBuffer, *const c.WGPUExtent3D) callconv(.c) void,
    commandEncoderFinish: *const fn (c.WGPUCommandEncoder, ?*const c.WGPUCommandBufferDescriptor) callconv(.c) c.WGPUCommandBuffer,
    commandEncoderRelease: *const fn (c.WGPUCommandEncoder) callconv(.c) void,

    renderPassEncoderSetPipeline: *const fn (c.WGPURenderPassEncoder, c.WGPURenderPipeline) callconv(.c) void,
    renderPassEncoderSetBindGroup: *const fn (c.WGPURenderPassEncoder, u32, c.WGPUBindGroup, usize, ?[*]const u32) callconv(.c) void,
    renderPassEncoderSetVertexBuffer: *const fn (c.WGPURenderPassEncoder, u32, c.WGPUBuffer, u64, u64) callconv(.c) void,
    renderPassEncoderDraw: *const fn (c.WGPURenderPassEncoder, u32, u32, u32, u32) callconv(.c) void,
    renderPassEncoderEnd: *const fn (c.WGPURenderPassEncoder) callconv(.c) void,
    renderPassEncoderRelease: *const fn (c.WGPURenderPassEncoder) callconv(.c) void,

    commandBufferRelease: *const fn (c.WGPUCommandBuffer) callconv(.c) void,

    devicePoll: *const fn (c.WGPUDevice, c.WGPUBool, ?*const c.WGPUWrappedSubmissionIndex) callconv(.c) c.WGPUBool,

    setLogCallback: *const fn (?*const fn (c_int, [*c]const u8, ?*anyopaque) callconv(.c) void, ?*anyopaque) callconv(.c) void,
    setLogLevel: *const fn (c_uint) callconv(.c) void,

    // ── Surface (windowed viewer only, ../window/window_viewer.zig) ──────
    surfaceGetCapabilities: *const fn (c.WGPUSurface, c.WGPUAdapter, *c.WGPUSurfaceCapabilities) callconv(.c) void,
    surfaceCapabilitiesFreeMembers: *const fn (c.WGPUSurfaceCapabilities) callconv(.c) void,
    surfaceConfigure: *const fn (c.WGPUSurface, *const c.WGPUSurfaceConfiguration) callconv(.c) void,
    surfaceGetCurrentTexture: *const fn (c.WGPUSurface, *c.WGPUSurfaceTexture) callconv(.c) void,
    surfacePresent: *const fn (c.WGPUSurface) callconv(.c) void,
    surfaceRelease: *const fn (c.WGPUSurface) callconv(.c) void,

    pub fn load(path: []const u8) !Api {
        var lib = std.DynLib.open(path) catch return error.LibraryNotFound;
        errdefer lib.close();

        // Every field above, resolved by C symbol name. Any missing symbol
        // means a wgpu-native version mismatch with what these bindings
        // expect — surfaced as `error.MissingSymbol` rather than a null
        // function pointer waiting to segfault.
        var api: Api = undefined;
        api.lib = lib;
        inline for (@typeInfo(Api).@"struct".fields) |f| {
            if (comptime std.mem.eql(u8, f.name, "lib")) continue;
            const sym = "wgpu" ++ [_]u8{std.ascii.toUpper(f.name[0])} ++ f.name[1..];
            @field(api, f.name) = api.lib.lookup(f.type, sym) orelse return error.MissingSymbol;
        }
        return api;
    }

    pub fn close(self: *Api) void {
        self.lib.close();
    }
};

pub const AdapterResponse = struct {
    status: c.WGPURequestAdapterStatus = c.WGPURequestAdapterStatus_Unknown,
    adapter: c.WGPUAdapter = null,
    done: bool = false,
};

fn onAdapter(status: c.WGPURequestAdapterStatus, adapter: c.WGPUAdapter, message: [*c]const u8, userdata: ?*anyopaque) callconv(.c) void {
    _ = message;
    const resp: *AdapterResponse = @ptrCast(@alignCast(userdata));
    resp.* = .{ .status = status, .adapter = adapter, .done = true };
}

/// wgpu-native's classic (v22-era) C API is callback-based, but native
/// backends (unlike a browser) resolve adapter/device requests synchronously
/// within the call itself — there's no real async I/O to wait on. These
/// helpers make that fact explicit instead of maintaining an event loop.
pub fn requestAdapterSync(api: *const Api, instance: c.WGPUInstance, options: ?*const c.WGPURequestAdapterOptions) AdapterResponse {
    var resp: AdapterResponse = .{};
    api.instanceRequestAdapter(instance, options, onAdapter, &resp);
    return resp;
}

pub const DeviceResponse = struct {
    status: c.WGPURequestDeviceStatus = c.WGPURequestDeviceStatus_Unknown,
    device: c.WGPUDevice = null,
    done: bool = false,
};

fn onDevice(status: c.WGPURequestDeviceStatus, device: c.WGPUDevice, message: [*c]const u8, userdata: ?*anyopaque) callconv(.c) void {
    _ = message;
    const resp: *DeviceResponse = @ptrCast(@alignCast(userdata));
    resp.* = .{ .status = status, .device = device, .done = true };
}

pub fn requestDeviceSync(api: *const Api, adapter: c.WGPUAdapter, descriptor: ?*const c.WGPUDeviceDescriptor) DeviceResponse {
    var resp: DeviceResponse = .{};
    api.adapterRequestDevice(adapter, descriptor, onDevice, &resp);
    return resp;
}

pub const BufferMapResponse = struct {
    status: c.WGPUBufferMapAsyncStatus = c.WGPUBufferMapAsyncStatus_Unknown,
    done: bool = false,
};

fn onBufferMap(status: c.WGPUBufferMapAsyncStatus, userdata: ?*anyopaque) callconv(.c) void {
    const resp: *BufferMapResponse = @ptrCast(@alignCast(userdata));
    resp.* = .{ .status = status, .done = true };
}

/// Maps `buffer` for reading and polls the device until the map callback
/// fires (native backends complete map requests as part of queue work, so
/// this needs `wgpuDevicePoll(device, true, null)` to actually progress —
/// unlike `requestAdapterSync`/`requestDeviceSync`, which settle inline).
pub fn mapBufferReadSync(api: *const Api, device: c.WGPUDevice, buffer: c.WGPUBuffer, size: usize) !void {
    var resp: BufferMapResponse = .{};
    api.bufferMapAsync(buffer, c.WGPUMapMode_Read, 0, size, onBufferMap, &resp);
    var spins: usize = 0;
    while (!resp.done) : (spins += 1) {
        _ = api.devicePoll(device, 1, null);
        if (spins > 1_000_000) return error.MapTimedOut;
    }
    if (resp.status != c.WGPUBufferMapAsyncStatus_Success) return error.MapFailed;
}

// ── Tests ──────────────────────────────────────────────────────────

const testing = std.testing;

test "Api field names map to well-formed wgpu* C symbol names" {
    // Pure naming-convention check — doesn't touch a real library, so it
    // runs everywhere (no SkipZigTest needed).
    inline for (@typeInfo(Api).@"struct".fields) |f| {
        if (comptime std.mem.eql(u8, f.name, "lib")) continue;
        try testing.expect(f.name.len > 0);
        try testing.expect(std.ascii.isLower(f.name[0]));
    }
}
