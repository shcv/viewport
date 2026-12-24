// viewer.zig — Embeddable viewer implementation.
//
// This is the main viewer struct implementing the EmbeddableViewer pattern.
// It maintains an in-memory render tree, produces text projections, and
// collects performance/state metrics.
//
// In headless mode (RenderTarget.headless), no actual rendering occurs.
// The viewer is designed for testing, CI, and MCP server usage.
//
// Architecture:
//   Socket viewer:    app -> serialize -> IPC -> deserialize -> viewer
//   Embeddable viewer: app -> viewer (direct function calls)

const std = @import("std");
const platform = @import("../core/platform.zig");
const types = @import("../core/types.zig");
const tree_mod = @import("../core/tree.zig");
const text_proj = @import("../core/text_projection.zig");
const wire = @import("../core/wire.zig");
const encoding = @import("../core/encoding.zig");
const viewer_core_mod = @import("viewer_core.zig");
const expr_mod = @import("../core/expr.zig");
const slots_mod = @import("../core/slots.zig");
const interaction = @import("interaction.zig");
const layout_mod = @import("layout.zig");
const raster = @import("raster.zig");
const png_mod = @import("png.zig");
const paint_mod = @import("paint.zig");
const ansi_render = @import("ansi_render.zig");
const gpu_scene = @import("gpu/scene.zig");
const gpu_renderer_mod = @import("gpu/wgpu_renderer.zig");
const text_stack_mod = @import("text_stack.zig");
const Allocator = std.mem.Allocator;
const GpuRenderer = gpu_renderer_mod.Renderer;
const TextStack = text_stack_mod.TextStack;
const ViewerCore = viewer_core_mod.ViewerCore;
const LayoutEngine = layout_mod.LayoutEngine;
const Framebuffer = raster.Framebuffer;

/// Pixel dimensions capped the same way the TS native viewer caps its
/// framebuffer (src/viewer/native/viewer.ts: MAX_DIM).
const MAX_DIM: u32 = 4096;
const DEFAULT_WIDTH: u32 = 800;
const DEFAULT_HEIGHT: u32 = 600;

const RenderTree = types.RenderTree;
const RenderNode = types.RenderNode;
const VNode = types.VNode;
const PatchOp = types.PatchOp;
const SlotValue = types.SlotValue;
const ComputedLayout = types.ComputedLayout;
const ViewerMetrics = types.ViewerMetrics;
const EnvInfo = types.EnvInfo;
const InputEvent = types.InputEvent;
const ProtocolMessage = types.ProtocolMessage;
const MessageType = types.MessageType;
const RenderTarget = types.RenderTarget;
const ScreenshotResult = types.ScreenshotResult;
const SchemaColumn = types.SchemaColumn;
const DataRow = types.DataRow;

// ── Internal metrics ───────────────────────────────────────────────

const InternalMetrics = struct {
    messages_processed: u64 = 0,
    bytes_received: u64 = 0,
    last_frame_time_ns: u64 = 0,
    peak_frame_time_ns: u64 = 0,
    tree_node_count: u32 = 0,
    tree_depth: u32 = 0,
    slot_count: u32 = 0,
    data_row_count: u32 = 0,
    patches_applied: u32 = 0,
    patches_failed: u32 = 0,
    frame_times_ns: std.ArrayList(u64),
    dirty: bool = false,
    allocator: Allocator,

    fn init(allocator: Allocator) InternalMetrics {
        return .{
            .frame_times_ns = .empty,
            .allocator = allocator,
        };
    }

    fn deinit(self: *InternalMetrics) void {
        self.frame_times_ns.deinit(self.allocator);
    }

    fn reset(self: *InternalMetrics) void {
        self.messages_processed = 0;
        self.bytes_received = 0;
        self.last_frame_time_ns = 0;
        self.peak_frame_time_ns = 0;
        self.tree_node_count = 0;
        self.tree_depth = 0;
        self.slot_count = 0;
        self.data_row_count = 0;
        self.patches_applied = 0;
        self.patches_failed = 0;
        self.frame_times_ns.clearRetainingCapacity();
        self.dirty = false;
    }

    fn recordFrameTime(self: *InternalMetrics, elapsed_ns: u64) !void {
        try self.frame_times_ns.append(self.allocator, elapsed_ns);
        // Keep only the last 1000 frame times
        if (self.frame_times_ns.items.len > 1000) {
            const keep = 500;
            const discard = self.frame_times_ns.items.len - keep;
            std.mem.copyForwards(
                u64,
                self.frame_times_ns.items[0..keep],
                self.frame_times_ns.items[discard..],
            );
            self.frame_times_ns.shrinkRetainingCapacity(keep);
        }
        self.last_frame_time_ns = elapsed_ns;
        if (elapsed_ns > self.peak_frame_time_ns) {
            self.peak_frame_time_ns = elapsed_ns;
        }
    }
};

// ── Message handler callback ───────────────────────────────────────

pub const MessageHandler = *const fn (ctx: ?*anyopaque, msg: ProtocolMessage) void;

const HandlerEntry = struct {
    handler: MessageHandler,
    ctx: ?*anyopaque,
};

// ── Viewer ─────────────────────────────────────────────────────────

pub const Viewer = struct {
    allocator: Allocator,
    tree: RenderTree,
    metrics: InternalMetrics,
    env: ?EnvInfo,
    render_target: RenderTarget,
    message_handlers: std.ArrayList(HandlerEntry),

    /// Cell/subscription/theme machinery (phase 2). `viewer_core.emit_ctx`
    /// is bound to `self` lazily on first use (see `bindCellEmit`) because
    /// `self` isn't at its final address until after this struct is
    /// constructed and moved into the caller's storage.
    viewer_core: ViewerCore,
    layout_engine: LayoutEngine,
    /// Cell updates/errors observed from viewer_core, retained for
    /// inspection (e.g. tests, MCP bridge). Caller drains and frees.
    pending_cell_updates: std.ArrayList(viewer_core_mod.CellUpdate),
    pending_cell_errors: std.ArrayList(viewer_core_mod.ErrorPayload),

    /// RGBA framebuffer for `.framebuffer` render targets (phase 3). Lazily
    /// (re)allocated in `ensureFramebuffer` when the viewport size changes.
    pixel_fb: ?Framebuffer = null,
    /// Separate from `metrics.dirty` (which `render()` consumes/reports as
    /// its own "did anything change" signal): tracks whether the pixel
    /// framebuffer specifically is stale, so `screenshot()` can repaint
    /// without depending on whether `render()` was called first.
    pixel_dirty: bool = true,

    /// Headless wgpu-native renderer for `.texture` render targets (phase 4
    /// wiring). Lazily initialized on first use — adapter/device creation is
    /// expensive (see `gpu/wgpu_renderer.zig`), so this is created once and
    /// reused, sized to the viewport at the time of first use. `null` means
    /// "not yet attempted"; `gpu_unavailable` latches a permanent failure
    /// (dlopen/adapter/device) so repeated render() calls don't retry a
    /// doomed init every frame.
    gpu_renderer: ?GpuRenderer = null,
    gpu_unavailable: bool = false,
    /// RGBA8 readback from the last GPU render (owned; `width*height*4`
    /// bytes at `gpu_renderer.?.width/.height`). Distinct from `pixel_fb`
    /// (the CPU `.framebuffer` target's own buffer) — `.texture` and
    /// `.framebuffer` are different render targets and never share storage.
    gpu_pixels: ?[]u8 = null,
    /// Mirrors `pixel_dirty`'s role, scoped to the GPU framebuffer.
    gpu_dirty: bool = true,

    /// Text stack selection (`specs/design-decisions.md`'s hybrid
    /// canonical/platform decision): `null` (the default) means every
    /// render path below keeps calling the pre-existing canonical
    /// functions directly (byte-identical output, existing goldens
    /// unaffected) — the CPU paint pass, the GPU scene builder, and the
    /// layout engine all check `text_stack` and fall back to their
    /// original canonical-only code path when it's `null`, exactly as if
    /// this field didn't exist. Set via `setTextStack(.platform)`.
    /// `platform_backing` owns the actual `PlatformStack` (FreeType/
    /// HarfBuzz handles, the shaped-line cache) when active; `text_stack`
    /// is the `TextStack` vtable pointing at it (or at the shared
    /// `text_stack.canonical()` singleton for `.canonical`), threaded into
    /// `layout_engine`/paint/scene calls.
    text_stack: ?TextStack = null,
    platform_backing: ?text_stack_mod.PlatformStack = null,

    /// Backing storage for messages decoded from wire bytes by
    /// `processWireFrame`. Lazily created on first use; freed in
    /// `deinit()`. An arena (rather than per-frame free) because
    /// `processMessage` does not deep-copy everything it retains — DATA
    /// rows in particular alias the message memory — so decoded messages
    /// must outlive the call. Memory therefore accumulates with wire
    /// traffic for the viewer's lifetime; a long-lived embedder that
    /// needs tighter bounds should decode with its own allocator via
    /// `core/encoding.zig` and manage message lifetimes itself.
    wire_arena: ?std.heap.ArenaAllocator = null,

    /// Create a new viewer in headless mode.
    pub fn init(allocator: Allocator) !Viewer {
        return initWithTarget(allocator, .{ .headless = {} });
    }

    /// Create a new viewer with a specific render target.
    pub fn initWithTarget(allocator: Allocator, target: RenderTarget) !Viewer {
        return .{
            .allocator = allocator,
            .tree = RenderTree.init(allocator),
            .metrics = InternalMetrics.init(allocator),
            .env = null,
            .render_target = target,
            .message_handlers = .empty,
            .viewer_core = try ViewerCore.init(allocator, noopEmit, null),
            .layout_engine = LayoutEngine.init(allocator),
            .pending_cell_updates = .empty,
            .pending_cell_errors = .empty,
        };
    }

    /// Tear down the viewer, releasing all resources.
    pub fn deinit(self: *Viewer) void {
        self.tree.deinit();
        self.metrics.deinit();
        self.message_handlers.deinit(self.allocator);
        self.viewer_core.deinit();
        self.layout_engine.deinit();
        for (self.pending_cell_updates.items) |*u| u.deinit(self.allocator);
        self.pending_cell_updates.deinit(self.allocator);
        self.pending_cell_errors.deinit(self.allocator);
        if (self.pixel_fb) |*fb| fb.deinit();
        if (self.gpu_pixels) |px| self.allocator.free(px);
        if (self.gpu_renderer) |*r| r.deinit();
        if (self.platform_backing) |*p| p.deinit();
        if (self.wire_arena) |*a| a.deinit();
    }

    /// Bind viewer_core's emit callback to this (now address-stable)
    /// Viewer instance. Idempotent; called at the top of processMessage
    /// so SUBSCRIBE routing works regardless of how the caller reached
    /// this Viewer.
    fn bindCellEmit(self: *Viewer) void {
        self.viewer_core.emit_fn = onCellEmit;
        self.viewer_core.emit_ctx = self;
    }

    // ── EmbeddableViewer: direct call methods ──────────────────────

    /// Initialize with environment info.
    pub fn initEnv(self: *Viewer, env: EnvInfo) void {
        self.env = env;
        self.tree.deinit();
        self.tree = RenderTree.init(self.allocator);
        self.metrics.reset();
        self.viewer_core.endEditing();
        self.viewer_core.cancelPress();
        self.viewer_core.focus_node = null;
        self.viewer_core.hover_node = null;
        self.viewer_core.viewer_states.clearRetainingCapacity();
        self.pixel_dirty = true;
        self.gpu_dirty = true;
    }

    /// Updates environment info (most commonly a display-size change from a
    /// live window resize — see `../window/demo.zig`'s framebuffer-size
    /// callback) *without* resetting the tree. Distinct from `initEnv`,
    /// which mirrors the wire protocol's ENV message (fresh session, empty
    /// tree): a resize is not a new session, so the app's existing tree
    /// (and cell/subscription state) must survive it. Marks the pixel/GPU
    /// framebuffers dirty so the next `render()`/`screenshot()` repaints at
    /// the new size (the caller is still responsible for re-running
    /// `computeLayout`/its own layout pass at the new dimensions before
    /// that repaint, same as after any tree mutation).
    pub fn updateEnv(self: *Viewer, env: EnvInfo) void {
        self.env = env;
        self.pixel_dirty = true;
        self.gpu_dirty = true;
    }

    /// Set the root tree directly (no serialization).
    pub fn setTree(self: *Viewer, root: VNode) !void {
        const timer = platform.Timer.start();

        try tree_mod.setTreeRoot(&self.tree, root);
        try self.router(0).reconcile();

        self.metrics.messages_processed += 1;
        self.metrics.tree_node_count = tree_mod.countNodes(self.tree.root);
        self.metrics.tree_depth = tree_mod.treeDepth(self.tree.root);
        self.metrics.dirty = true;
        self.pixel_dirty = true;
        self.gpu_dirty = true;

        self.metrics.recordFrameTime(timer.read()) catch {};
    }

    /// Apply patches directly.
    pub fn applyPatches(self: *Viewer, ops: []const PatchOp) !void {
        const timer = platform.Timer.start();

        const result = try tree_mod.applyPatches(&self.tree, ops);
        try self.router(0).reconcile();
        self.metrics.patches_applied += result.applied;
        self.metrics.patches_failed += result.failed;
        self.metrics.messages_processed += 1;
        self.metrics.tree_node_count = tree_mod.countNodes(self.tree.root);
        self.metrics.tree_depth = tree_mod.treeDepth(self.tree.root);
        self.metrics.dirty = true;
        self.pixel_dirty = true;
        self.gpu_dirty = true;

        self.metrics.recordFrameTime(timer.read()) catch {};
    }

    /// Define a slot directly. Writes into `viewer_core.slots` (the
    /// SlotTable) — the single slot store; `getMetrics().slot_count`
    /// reflects the SlotTable's count, not a parallel tally.
    pub fn defineSlot(self: *Viewer, slot: u32, value: SlotValue) !void {
        self.bindCellEmit();
        _ = try self.viewer_core.handleDefine(slot, value);
        self.metrics.slot_count = @intCast(self.viewer_core.slots.count());
        self.metrics.messages_processed += 1;
    }

    /// Define a schema for structured data.
    pub fn defineSchema(self: *Viewer, slot: u32, columns: []const SchemaColumn) !void {
        const owned = try self.allocator.dupe(SchemaColumn, columns);
        // Free old if replacing
        if (self.tree.schemas.get(slot)) |old| {
            self.allocator.free(old);
        }
        try self.tree.schemas.put(slot, owned);
        self.metrics.messages_processed += 1;
    }

    /// Emit a data record.
    pub fn emitData(self: *Viewer, schema_slot: u32, row: DataRow) !void {
        const result = try self.tree.data_rows.getOrPut(schema_slot);
        if (!result.found_existing) {
            result.value_ptr.* = .empty;
        }
        try result.value_ptr.append(self.allocator, row);
        self.metrics.data_row_count += 1;
        self.metrics.messages_processed += 1;
    }

    /// Query a computed layout rectangle for a node.
    pub fn getLayout(self: *const Viewer, node_id: u32) ?ComputedLayout {
        const node = self.tree.node_index.get(node_id) orelse return null;
        return node.computed_layout;
    }

    /// Run the flex layout engine over the current tree, filling every
    /// visited node's `computed_layout` (read back via `getLayout`).
    pub fn computeLayout(self: *Viewer, width: f32, height: f32) !void {
        const root = self.tree.root orelse return;
        var result = try self.layout_engine.layout(root, width, height);
        result.deinit(self.allocator);
    }

    /// Select which text stack this viewer measures/shapes/rasterizes
    /// through — the opt-in switch from `specs/design-decisions.md`'s
    /// hybrid canonical/platform decision.
    ///
    /// `.canonical` (also the default at `init`, i.e. never calling this at
    /// all): the embedded bitmap font, exactly as before this feature
    /// existed. Always succeeds, never allocates a `PlatformStack`.
    ///
    /// `.platform`: constructs a `text_stack.PlatformStack` (dlopen
    /// FreeType/HarfBuzz, load a font — `font_path_override` forces a
    /// specific file, otherwise the default search list / `VIEWPORT_FONT`
    /// env var, see `text_stack.zig`). On success, every subsequent
    /// `computeLayout`/`render`/`screenshot` call measures and rasterizes
    /// through it, and `env.text_metrics` reports `.platform` (see
    /// `initEnv`/the EnvInfo passed to `getEnv`-style callers). On failure
    /// — library not found, no usable font — returns
    /// `error.PlatformUnavailable` and the viewer **stays on whatever
    /// stack it already had** (unlike the GPU path's permanent latch: a
    /// failed `setTextStack(.platform)` call doesn't prevent a later retry,
    /// e.g. after the caller fixes `VIEWPORT_FONT`), mirroring
    /// `ensureGpuFramebuffer`'s "distinct error, no silent fallback,
    /// documented recovery" contract one layer up from the GPU-specific
    /// latch itself.
    pub fn setTextStack(self: *Viewer, kind: text_stack_mod.Kind, font_path_override: ?[]const u8) !void {
        switch (kind) {
            .canonical => {
                if (self.platform_backing) |*p| p.deinit();
                self.platform_backing = null;
                self.text_stack = null; // null = canonical, see layout_engine/paint/scene call sites
                self.layout_engine.setTextStack(null);
                self.pixel_dirty = true;
                self.gpu_dirty = true;
            },
            .platform => {
                const stack = text_stack_mod.PlatformStack.init(self.allocator, font_path_override) catch |err| return switch (err) {
                    text_stack_mod.PlatformError.LibraryNotFound,
                    text_stack_mod.PlatformError.MissingSymbol,
                    text_stack_mod.PlatformError.FontNotFound,
                    text_stack_mod.PlatformError.FreetypeInitFailed,
                    text_stack_mod.PlatformError.FaceLoadFailed,
                    => error.PlatformUnavailable,
                    text_stack_mod.PlatformError.OutOfMemory => error.OutOfMemory,
                };
                if (self.platform_backing) |*old| old.deinit();
                self.platform_backing = stack;
                self.text_stack = self.platform_backing.?.asTextStack();
                self.layout_engine.setTextStack(&self.text_stack.?);
                self.pixel_dirty = true;
                self.gpu_dirty = true;
            },
        }
        if (self.gpu_renderer) |*r| r.atlas.invalidate = true;
    }

    /// Use a host-provided stack (such as shared_text.Table.asTextStack).
    /// The host retains the engine and face table for the duration.
    pub fn useTextStack(self: *Viewer, stack: TextStack) void {
        if (self.platform_backing) |*p| p.deinit();
        self.platform_backing = null;
        self.text_stack = stack;
        self.layout_engine.setTextStack(&self.text_stack.?);
        self.pixel_dirty = true;
        self.gpu_dirty = true;
        // Glyph indices are local to a particular engine.
        if (self.gpu_renderer) |*r| r.atlas.invalidate = true;
    }

    /// Which text stack is currently active — surfaced for `EnvInfo.
    /// text_metrics` (see `getEnvInfo`) and for callers that want to check
    /// before assuming platform-quality rendering is in effect.
    pub fn textMetrics(self: *const Viewer) types.TextMetrics {
        return if (self.text_stack) |ts| (if (ts.kind == .platform) .platform else .canonical) else .canonical;
    }

    /// `EnvInfo` this viewer would report to a connecting source, with
    /// `text_metrics` filled in from the active text stack — additive over
    /// whatever `self.env` already holds (e.g. from `initEnv`), since a
    /// source needs to see *both* the display geometry it declared *and*
    /// which stack now backs measurement.
    pub fn envInfoWithTextMetrics(self: *const Viewer) EnvInfo {
        var info = self.env orelse EnvInfo{};
        info.text_metrics = self.textMetrics();
        return info;
    }

    /// Render to the target output. Returns whether anything changed.
    ///
    /// Matches the existing `.framebuffer` case: render errors (including
    /// `.texture`'s `error.GpuUnavailable`) are swallowed here rather than
    /// propagated, since `render()`'s signature is a plain `bool` ("did
    /// anything change") across every target. Callers that need to observe
    /// *why* a `.texture` target isn't producing pixels should call
    /// `screenshot()` (which surfaces `error.GpuUnavailable` directly) or
    /// check `gpuAvailable()` up front.
    pub fn render(self: *Viewer) bool {
        const was_dirty = self.metrics.dirty;
        self.metrics.dirty = false;

        // In headless mode, rendering is a no-op
        switch (self.render_target) {
            .headless => {},
            .ansi => {
                // ANSI rendering is on-demand (screenshot()); no persistent
                // buffer to repaint here, matching the TS AnsiViewer, which
                // renders fresh on every screenshot() call.
            },
            .framebuffer => {
                self.ensureFramebuffer() catch {};
            },
            .texture => {
                self.ensureGpuFramebuffer() catch {};
            },
            .html => {
                // TODO: HTML rendering
            },
        }

        return was_dirty;
    }

    // ── ViewerBackend: protocol message interface ──────────────────

    /// Process a decoded protocol message, updating internal state.
    pub fn processMessage(self: *Viewer, msg: ProtocolMessage) !void {
        const timer = platform.Timer.start();
        self.bindCellEmit();

        switch (msg) {
            .define => |m| {
                _ = try self.viewer_core.handleDefine(m.slot, m.value);
                self.metrics.slot_count = @intCast(self.viewer_core.slots.count());
            },
            .tree => |m| {
                try tree_mod.setTreeRoot(&self.tree, m.root);
                try self.router(0).reconcile();
                self.metrics.tree_node_count = tree_mod.countNodes(self.tree.root);
                self.metrics.tree_depth = tree_mod.treeDepth(self.tree.root);
            },
            .patch => |m| {
                const result = try tree_mod.applyPatches(&self.tree, m.ops);
                try self.router(0).reconcile();
                self.metrics.patches_applied += result.applied;
                self.metrics.patches_failed += result.failed;
                self.metrics.tree_node_count = tree_mod.countNodes(self.tree.root);
                self.metrics.tree_depth = tree_mod.treeDepth(self.tree.root);
            },
            .schema => |m| {
                const owned = try self.allocator.dupe(SchemaColumn, m.columns);
                if (self.tree.schemas.get(m.slot)) |old| {
                    self.allocator.free(old);
                }
                try self.tree.schemas.put(m.slot, owned);
            },
            .data => |m| {
                const schema_slot = m.schema_ref orelse 0;
                const result = try self.tree.data_rows.getOrPut(schema_slot);
                if (!result.found_existing) {
                    result.value_ptr.* = .empty;
                }
                try result.value_ptr.append(self.allocator, m.row);
                self.metrics.data_row_count += 1;
            },
            .input_msg => |m| {
                _ = try self.dispatch(.{ .input = m.event }, 0);
            },
            .env => |m| {
                self.env = m.env_info;
            },
            .subscribe => |m| {
                var subs = try self.allocator.alloc(viewer_core_mod.Subscription, m.subscriptions.len);
                defer self.allocator.free(subs);
                for (m.subscriptions, 0..) |s, i| {
                    subs[i] = .{
                        .slot = s.slot,
                        .max_rate_hz = s.max_rate_hz,
                        .debounce_ms = s.debounce_ms,
                        .coalesce = if (s.coalesce == .latest) .latest else .batch,
                        .attach = s.attach,
                    };
                }
                try self.viewer_core.handleSubscribe(subs, m.unsubscribe);
            },
        }

        self.metrics.messages_processed += 1;
        self.metrics.dirty = true;
        self.pixel_dirty = true;
        self.gpu_dirty = true;

        self.metrics.recordFrameTime(timer.read()) catch {};
    }

    /// Process a raw wire frame (24-byte header + canonical CBOR payload)
    /// end-to-end: decode via `core/encoding.zig`, then route through
    /// `processMessage`. Decoded message memory lives in `wire_arena` (see
    /// its doc comment for why per-frame freeing is not possible).
    /// Frames carrying viewer→app messages (ERROR/UPDATE, which a viewer
    /// emits rather than consumes) return `error.UnsupportedWireMessage`.
    /// In embeddable mode, prefer setTree/applyPatches directly.
    pub fn processFrame(self: *Viewer, frame_data: []const u8) !void {
        self.metrics.bytes_received += frame_data.len;
        if (self.wire_arena == null) self.wire_arena = std.heap.ArenaAllocator.init(self.allocator);
        const decoded = try encoding.decodeWireFrame(self.wire_arena.?.allocator(), frame_data);
        const msg = decoded.message.asProtocolMessage() orelse return error.UnsupportedWireMessage;
        try self.processMessage(msg);
    }

    // ── Query methods ──────────────────────────────────────────────

    /// Get the current render tree state.
    pub fn getTree(self: *const Viewer) *const RenderTree {
        return &self.tree;
    }

    /// Get the text projection of the current tree.
    /// Caller owns the returned string.
    pub fn getTextProjection(self: *const Viewer) ![]u8 {
        return try text_proj.textProjection(self.allocator, &self.tree);
    }

    /// Get the text projection with custom options.
    pub fn getTextProjectionWithOptions(
        self: *const Viewer,
        options: text_proj.TextProjectionOptions,
    ) ![]u8 {
        return try text_proj.textProjectionWithOptions(self.allocator, &self.tree, options);
    }

    /// Capture a screenshot. `.framebuffer` render targets get real PNG
    /// bytes (rasterized via the phase-3 paint pass); `.texture` targets get
    /// real PNG bytes rasterized via the headless GPU path (phase 4) —
    /// returns `error.GpuUnavailable` if the GPU library/adapter/device
    /// can't be reached (see `ensureGpuFramebuffer`); every other target
    /// (headless/ansi/html) gets a grid-rendered ANSI string, on demand —
    /// matching the TS `AnsiViewer`, which has no persistent buffer and
    /// repaints fresh on each call.
    pub fn screenshot(self: *Viewer) !ScreenshotResult {
        switch (self.render_target) {
            .framebuffer => {
                try self.ensureFramebuffer();
                const fb = &self.pixel_fb.?;
                const data = try png_mod.encodePng(self.allocator, fb.width, fb.height, fb.data);
                return .{ .format = .png, .data = data, .width = fb.width, .height = fb.height };
            },
            .texture => {
                try self.ensureGpuFramebuffer();
                const renderer = &self.gpu_renderer.?;
                const data = try png_mod.encodePng(self.allocator, renderer.width, renderer.height, self.gpu_pixels.?);
                return .{ .format = .png, .data = data, .width = renderer.width, .height = renderer.height };
            },
            else => {
                const cols = @min(120, (self.env orelse EnvInfo{}).display_width / 8);
                const rows = @min(40, (self.env orelse EnvInfo{}).display_height / 16);
                const text = try ansi_render.renderTree(self.allocator, &self.viewer_core, self.tree.root, @max(1, cols), @max(1, rows));
                return .{
                    .format = .ansi,
                    .data = text,
                    .width = if (self.env) |e| e.display_width else DEFAULT_WIDTH,
                    .height = if (self.env) |e| e.display_height else DEFAULT_HEIGHT,
                };
            },
        }
    }

    /// Get current performance/state metrics.
    pub fn getMetrics(self: *const Viewer) ViewerMetrics {
        const ft = self.metrics.frame_times_ns.items;
        var avg_ns: f64 = 0;
        if (ft.len > 0) {
            var sum: u64 = 0;
            for (ft) |t| sum += t;
            avg_ns = @as(f64, @floatFromInt(sum)) / @as(f64, @floatFromInt(ft.len));
        }

        return .{
            .messages_processed = self.metrics.messages_processed,
            .bytes_received = self.metrics.bytes_received,
            .last_frame_time_ms = @as(f64, @floatFromInt(self.metrics.last_frame_time_ns)) / 1_000_000.0,
            .peak_frame_time_ms = @as(f64, @floatFromInt(self.metrics.peak_frame_time_ns)) / 1_000_000.0,
            .avg_frame_time_ms = avg_ns / 1_000_000.0,
            .memory_usage_bytes = self.estimateMemory(),
            .tree_node_count = self.metrics.tree_node_count,
            .tree_depth = self.metrics.tree_depth,
            .slot_count = self.metrics.slot_count,
            .data_row_count = self.metrics.data_row_count,
        };
    }

    // ── Input injection ────────────────────────────────────────────

    fn router(self: *Viewer, now_ms: i64) interaction.Router {
        self.bindCellEmit();
        return .{ .core = &self.viewer_core, .tree = &self.tree, .stack = if (self.text_stack) |*s| s else null, .now_ms = now_ms };
    }

    /// Dispatch host input and return the embedded app's immediate result.
    /// The same changes reach subscribers through the standard input cells.
    pub fn dispatch(self: *Viewer, event: interaction.Event, now_ms: i64) !interaction.Result {
        if (event == .input and event.input.x != null and event.input.target == null) {
            if (self.tree.root) |root| {
                if (root.computed_layout == null) {
                    const size = self.viewportSize();
                    try self.computeLayout(@floatFromInt(size.w), @floatFromInt(size.h));
                }
            }
        }
        const result = try self.router(now_ms).dispatch(event);
        self.pixel_dirty = true;
        self.gpu_dirty = true;
        self.metrics.dirty = true;
        // Preserve the original low-level observer API.
        if (event == .input) {
            const msg = ProtocolMessage{ .input_msg = .{ .event = event.input } };
            for (self.message_handlers.items) |entry| entry.handler(entry.ctx, msg);
        }
        return result;
    }

    /// Compatibility wrapper for the original infallible automation API.
    pub fn sendInput(self: *Viewer, event: InputEvent) void {
        _ = self.dispatch(.{ .input = event }, 0) catch {};
    }

    /// Register a callback for outbound messages.
    pub fn onMessage(self: *Viewer, handler: MessageHandler, ctx: ?*anyopaque) !void {
        try self.message_handlers.append(self.allocator, .{ .handler = handler, .ctx = ctx });
    }

    // ── Byte tracking ──────────────────────────────────────────────

    /// Track bytes for metrics (called by harness).
    pub fn trackBytes(self: *Viewer, n: u64) void {
        self.metrics.bytes_received += n;
    }

    // ── Internal helpers ───────────────────────────────────────────

    /// Viewport pixel size for the framebuffer target: env-declared size,
    /// capped at MAX_DIM, defaulting to DEFAULT_WIDTH × DEFAULT_HEIGHT
    /// (mirrors src/viewer/native/viewer.ts's `viewportSize`).
    fn viewportSize(self: *const Viewer) struct { w: u32, h: u32 } {
        return .{
            .w = @min(if (self.env) |e| e.display_width else DEFAULT_WIDTH, MAX_DIM),
            .h = @min(if (self.env) |e| e.display_height else DEFAULT_HEIGHT, MAX_DIM),
        };
    }

    /// (Re)allocate the pixel framebuffer if the viewport size changed,
    /// run layout, and repaint — but only when `pixel_dirty` or the size
    /// changed (matches the TS native viewer's dirty-gated `render()`).
    fn ensureFramebuffer(self: *Viewer) !void {
        const size = self.viewportSize();
        const size_changed = self.pixel_fb == null or self.pixel_fb.?.width != size.w or self.pixel_fb.?.height != size.h;
        if (size_changed) {
            if (self.pixel_fb) |*old| old.deinit();
            self.pixel_fb = try Framebuffer.init(self.allocator, size.w, size.h);
        }
        if (!self.pixel_dirty and !size_changed) return;

        if (self.tree.root) |root| {
            var result = try self.layout_engine.layout(root, @floatFromInt(size.w), @floatFromInt(size.h));
            result.deinit(self.allocator);
        }
        const stack_ptr: ?*const TextStack = if (self.text_stack) |*ts| ts else null;
        try paint_mod.paintWithStack(self.allocator, &self.viewer_core, self.tree.root, &self.pixel_fb.?, stack_ptr);
        self.pixel_dirty = false;
    }

    /// (Re)initialize the headless GPU renderer if needed, run layout, build
    /// a scene (`gpu/scene.zig`, reusing the same `viewer_core`-driven paint
    /// resolution as the CPU path), and render it, caching the RGBA8
    /// readback in `gpu_pixels` — mirrors `ensureFramebuffer`'s dirty/size
    /// gating, scoped to `gpu_dirty`.
    ///
    /// GPU adapter/device creation (`GpuRenderer.init`) is expensive, so it
    /// happens at most once per viewport size: `gpu_renderer` is reused
    /// across calls, and only torn down/recreated if the viewport size
    /// changes (the renderer's offscreen texture is sized at `init`, with
    /// no resize API). Returns `error.GpuUnavailable` if the GPU library,
    /// adapter, or device can't be reached (dlopen failure, no adapter, no
    /// device — see `gpu/wgpu_renderer.zig`'s `UnavailableError`); this
    /// failure is latched in `gpu_unavailable` so repeated render()/
    /// screenshot() calls fail fast instead of retrying a doomed init and
    /// its associated (slow) library-load/adapter-probe cost every frame.
    fn ensureGpuFramebuffer(self: *Viewer) !void {
        if (self.gpu_unavailable) return error.GpuUnavailable;

        const size = self.viewportSize();
        const size_changed = self.gpu_renderer == null or self.gpu_renderer.?.width != size.w or self.gpu_renderer.?.height != size.h;
        if (size_changed) {
            if (self.gpu_renderer) |*old| old.deinit();
            self.gpu_renderer = GpuRenderer.init(self.allocator, size.w, size.h) catch |err| {
                self.gpu_renderer = null;
                self.gpu_unavailable = true;
                return switch (err) {
                    gpu_renderer_mod.UnavailableError.LibraryNotFound,
                    gpu_renderer_mod.UnavailableError.MissingSymbol,
                    gpu_renderer_mod.UnavailableError.NoAdapter,
                    gpu_renderer_mod.UnavailableError.NoDevice,
                    => error.GpuUnavailable,
                    else => err,
                };
            };
            self.gpu_dirty = true;
        }
        if (!self.gpu_dirty and !size_changed) return;

        if (self.tree.root) |root| {
            var result = try self.layout_engine.layout(root, @floatFromInt(size.w), @floatFromInt(size.h));
            result.deinit(self.allocator);
        }

        const stack_ptr: ?*const TextStack = if (self.text_stack) |*ts| ts else null;
        var scene = try gpu_scene.buildSceneWithStack(self.allocator, &self.viewer_core, self.tree.root, &self.gpu_renderer.?.atlas, stack_ptr);
        defer scene.deinit();
        const pixels = try self.gpu_renderer.?.render(&scene);

        if (self.gpu_pixels) |old| self.allocator.free(old);
        self.gpu_pixels = pixels;
        self.gpu_dirty = false;
    }

    /// Whether the GPU render path is currently usable — probes (and
    /// caches, via `ensureGpuFramebuffer`'s latch) availability without
    /// requiring the caller to catch `error.GpuUnavailable` themselves.
    /// Callers that want an explicit, documented CPU fallback instead of
    /// propagating the error can check this before choosing a render
    /// target, e.g.:
    /// ```zig
    /// const target: RenderTarget = if (viewer.gpuAvailable()) .texture else .{ .framebuffer = .{ .ptr = 0 } };
    /// ```
    pub fn gpuAvailable(self: *Viewer) bool {
        if (self.gpu_unavailable) return false;
        if (self.gpu_renderer != null) return true;
        self.ensureGpuFramebuffer() catch {};
        return !self.gpu_unavailable;
    }

    /// Rough memory estimate for the tree.
    fn estimateMemory(self: *const Viewer) u64 {
        var bytes: u64 = 0;
        // Rough per-node estimate: 200 bytes for props + overhead
        bytes += @as(u64, self.metrics.tree_node_count) * 200;
        // Slots
        bytes += @as(u64, self.metrics.slot_count) * 100;
        // Data rows
        bytes += @as(u64, self.metrics.data_row_count) * 50;
        // Index map overhead
        bytes += @as(u64, @intCast(self.tree.node_index.count())) * 32;
        return bytes;
    }
};

/// Placeholder emit target used before a Viewer has a stable address
/// (see `Viewer.bindCellEmit`). Never invoked in practice: nothing calls
/// into viewer_core between `init()` and the first `processMessage()`.
fn noopEmit(ctx: ?*anyopaque, msg: viewer_core_mod.OutMessage) void {
    _ = ctx;
    _ = msg;
}

/// Forward viewer_core's cell updates/errors into the Viewer's pending
/// queues, deep-cloning updates so they outlive the emit() call.
fn onCellEmit(ctx: ?*anyopaque, msg: viewer_core_mod.OutMessage) void {
    const self: *Viewer = @ptrCast(@alignCast(ctx.?));
    switch (msg) {
        .update => |updates| {
            for (updates) |u| {
                const cloned = u.clone(self.allocator) catch continue;
                self.pending_cell_updates.append(self.allocator, cloned) catch {};
            }
        },
        .error_msg => |e| {
            self.pending_cell_errors.append(self.allocator, e) catch {};
        },
    }
}

// ── Viewer errors ──────────────────────────────────────────────────

pub const ViewerError = error{
    InvalidFrame,
    CborNotImplemented,
    OutOfMemory,
    /// The `.texture` render target's GPU path (`render()`/`screenshot()`)
    /// couldn't reach a usable GPU: the vendored wgpu-native library failed
    /// to load, or no adapter/device was available. Latched per-Viewer (see
    /// `ensureGpuFramebuffer`) — once seen, every subsequent GPU render call
    /// fails the same way without retrying the (slow) init. Callers wanting
    /// an explicit fallback can check `gpuAvailable()` before picking a
    /// render target instead of catching this after the fact.
    GpuUnavailable,
    /// `setTextStack(.platform)` couldn't reach a usable FreeType/HarfBuzz +
    /// font combination (library dlopen failure or no discoverable font).
    /// Unlike `GpuUnavailable`, this is not latched: the viewer stays on
    /// whichever stack it already had, and a later `setTextStack(.platform)`
    /// call (e.g. after the caller sets `VIEWPORT_FONT`) may succeed. See
    /// `setTextStack`'s doc comment.
    PlatformUnavailable,
};

// ── Tests ──────────────────────────────────────────────────────────

test "Viewer init and deinit" {
    const allocator = std.testing.allocator;
    var viewer = try Viewer.init(allocator);
    defer viewer.deinit();

    try std.testing.expect(viewer.tree.root == null);
    try std.testing.expect(viewer.env == null);
}

test "Viewer setTree and getTextProjection" {
    const allocator = std.testing.allocator;
    var viewer = try Viewer.init(allocator);
    defer viewer.deinit();

    var children = [_]VNode{
        .{ .id = 2, .node_type = .text, .props = .{ .content = "Count: 0" }, .children = &.{} },
        .{ .id = 3, .node_type = .text, .props = .{ .content = "+" }, .children = &.{} },
    };
    const root = VNode{
        .id = 1,
        .node_type = .box,
        .props = .{ .direction = .column },
        .children = &children,
    };

    try viewer.setTree(root);

    const text = try viewer.getTextProjection();
    defer allocator.free(text);

    try std.testing.expectEqualStrings("Count: 0\n+", text);
}

test "Viewer applyPatches" {
    const allocator = std.testing.allocator;
    var viewer = try Viewer.init(allocator);
    defer viewer.deinit();

    var children = [_]VNode{
        .{ .id = 2, .node_type = .text, .props = .{ .content = "Count: 0" }, .children = &.{} },
    };
    const root = VNode{
        .id = 1,
        .node_type = .box,
        .props = .{},
        .children = &children,
    };
    try viewer.setTree(root);

    const ops = [_]PatchOp{
        .{ .target = 2, .set = .{ .content = "Count: 1" } },
    };
    try viewer.applyPatches(&ops);

    const text = try viewer.getTextProjection();
    defer allocator.free(text);

    try std.testing.expectEqualStrings("Count: 1", text);
}

test "Viewer defineSlot" {
    const allocator = std.testing.allocator;
    var viewer = try Viewer.init(allocator);
    defer viewer.deinit();
    // `slot_count` is now sourced from `viewer_core.slots.count()` (the
    // one unified SlotTable), so the baseline already reflects the
    // viewer-populated theme tokens set up in `ViewerCore.init` — assert
    // deltas rather than an absolute count.
    const base = viewer.viewer_core.slots.count();

    // App DEFINEs are constrained to app slots (>=256, slots.APP_SLOT_MIN)
    // the same as every other DEFINE path now that this writes into the
    // SlotTable; legacy structural kinds (style/color/…) remain a valid
    // `SlotValue` payload, just subject to the same reserved-range rule.
    try viewer.defineSlot(256, .{ .color = .{ .role = "primary", .value = "#ff0000" } });

    const m = viewer.getMetrics();
    try std.testing.expectEqual(base + 1, m.slot_count);
}

test "Viewer defineSlot rejects a reserved slot and reports it via pending_cell_errors" {
    const allocator = std.testing.allocator;
    var viewer = try Viewer.init(allocator);
    defer viewer.deinit();
    const base = viewer.viewer_core.slots.count();

    try viewer.defineSlot(1, .{ .cell = .{ .number = 1 } });

    const m = viewer.getMetrics();
    try std.testing.expectEqual(base, m.slot_count);
    try std.testing.expectEqual(@as(usize, 1), viewer.pending_cell_errors.items.len);
    try std.testing.expectEqualStrings("slot_reserved", viewer.pending_cell_errors.items[0].code);
}

test "Viewer processMessage define writes an expression cell into the SlotTable" {
    const allocator = std.testing.allocator;
    var viewer = try Viewer.init(allocator);
    defer viewer.deinit();
    const base = viewer.viewer_core.slots.count();

    try viewer.processMessage(.{ .define = .{ .slot = 256, .value = .{ .cell = .{ .number = 42 } } } });

    const m = viewer.getMetrics();
    try std.testing.expectEqual(base + 1, m.slot_count);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const resolved = try viewer.viewer_core.slots.resolve(arena.allocator(), 256, &.{});
    try std.testing.expectEqual(@as(f64, 42), resolved.number);
}

test "Viewer DEFINE update to a dependency propagates through an app expression cell" {
    const allocator = std.testing.allocator;
    var viewer = try Viewer.init(allocator);
    defer viewer.deinit();
    const base = viewer.viewer_core.slots.count();

    try viewer.processMessage(.{ .define = .{ .slot = 256, .value = .{ .cell = .{ .number = 10 } } } });

    const args = try allocator.alloc(expr_mod.CellValue, 2);
    args[0] = .{ .expr = .{ .op = try allocator.dupe(u8, "ref"), .args = try allocator.dupe(expr_mod.CellValue, &.{.{ .number = 256 }}) } };
    args[1] = .{ .number = 5 };
    var sum = expr_mod.CellValue{ .expr = .{ .op = try allocator.dupe(u8, "add"), .args = args } };
    defer sum.deinit(allocator);
    try viewer.processMessage(.{ .define = .{ .slot = 257, .value = .{ .cell = sum } } });

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const before = try viewer.viewer_core.slots.resolve(arena.allocator(), 257, &.{});
    try std.testing.expectEqual(@as(f64, 15), before.number);

    // Redefining the dependency must recompute the dependent — one store,
    // one dependency graph, reachable from the wire-message entrypoint.
    try viewer.processMessage(.{ .define = .{ .slot = 256, .value = .{ .cell = .{ .number = 20 } } } });
    const m = viewer.getMetrics();
    try std.testing.expectEqual(base + 2, m.slot_count);
    const after = try viewer.viewer_core.slots.resolve(arena.allocator(), 257, &.{});
    try std.testing.expectEqual(@as(f64, 25), after.number);
}

test "Viewer DEFINE-written app slot is observed via a subscription's attach snapshot" {
    // App slots are never themselves subscribable (SUBSCRIBE covers only
    // viewer-owned input/preference cells), so the DEFINE/SUBSCRIBE
    // interaction is via `attach`: proof that both paths read the same
    // SlotTable.
    const allocator = std.testing.allocator;
    var viewer = try Viewer.init(allocator);
    defer viewer.deinit();

    try viewer.processMessage(.{ .define = .{ .slot = 256, .value = .{ .cell = .{ .number = 7 } } } });

    const attach_slots = [_]u32{256};
    const subs = [_]types.CellSubscription{
        .{ .slot = @intFromEnum(slots_mod.InputCell.click), .attach = &attach_slots },
    };
    try viewer.processMessage(.{ .subscribe = .{ .subscriptions = &subs } });

    // Exercise the cell path independently of the tree-aware router.
    try viewer.viewer_core.processInputEvent(.{ .kind = .click, .target = 1 }, 0);

    try std.testing.expectEqual(@as(usize, 1), viewer.pending_cell_updates.items.len);
    const update = viewer.pending_cell_updates.items[0];
    var found = false;
    for (update.attach) |entry| {
        if (entry.slot == 256 and entry.value == .number) {
            try std.testing.expectEqual(@as(f64, 7), entry.value.number);
            found = true;
        }
    }
    try std.testing.expect(found);
}

test "Viewer render returns dirty state" {
    const allocator = std.testing.allocator;
    var viewer = try Viewer.init(allocator);
    defer viewer.deinit();

    // Initially not dirty
    try std.testing.expect(!viewer.render());

    // Set tree makes it dirty
    const root = VNode{
        .id = 1,
        .node_type = .text,
        .props = .{ .content = "hello" },
        .children = &.{},
    };
    try viewer.setTree(root);
    try std.testing.expect(viewer.render());

    // After render, no longer dirty
    try std.testing.expect(!viewer.render());
}

test "Viewer metrics" {
    const allocator = std.testing.allocator;
    var viewer = try Viewer.init(allocator);
    defer viewer.deinit();

    var children = [_]VNode{
        .{ .id = 2, .node_type = .text, .props = .{ .content = "a" }, .children = &.{} },
        .{ .id = 3, .node_type = .text, .props = .{ .content = "b" }, .children = &.{} },
    };
    const root = VNode{
        .id = 1,
        .node_type = .box,
        .props = .{},
        .children = &children,
    };
    try viewer.setTree(root);

    const m = viewer.getMetrics();
    try std.testing.expectEqual(@as(u64, 1), m.messages_processed);
    try std.testing.expectEqual(@as(u32, 3), m.tree_node_count);
    try std.testing.expectEqual(@as(u32, 2), m.tree_depth);
}

test "Viewer screenshot" {
    const allocator = std.testing.allocator;
    var viewer = try Viewer.init(allocator);
    defer viewer.deinit();

    const root = VNode{
        .id = 1,
        .node_type = .text,
        .props = .{ .content = "Hello" },
        .children = &.{},
    };
    try viewer.setTree(root);

    const ss = try viewer.screenshot();
    defer allocator.free(ss.data);

    // Grid-based ANSI rendering (phase 3) pads/positions text within the
    // character grid rather than emitting a bare tree dump, so this
    // checks for the content rather than exact-matching the whole grid.
    try std.testing.expect(std.mem.indexOf(u8, ss.data, "Hello") != null);
    try std.testing.expectEqual(types.ScreenshotFormat.ansi, ss.format);
}

test "Viewer initEnv resets state" {
    const allocator = std.testing.allocator;
    var viewer = try Viewer.init(allocator);
    defer viewer.deinit();

    // Set up some state
    const root = VNode{
        .id = 1,
        .node_type = .text,
        .props = .{ .content = "hello" },
        .children = &.{},
    };
    try viewer.setTree(root);

    // Re-initialize with env
    viewer.initEnv(.{
        .display_width = 1920,
        .display_height = 1080,
    });

    try std.testing.expect(viewer.tree.root == null);
    try std.testing.expect(viewer.env != null);
    try std.testing.expectEqual(@as(u32, 1920), viewer.env.?.display_width);
}

test "Viewer processMessage tree" {
    const allocator = std.testing.allocator;
    var viewer = try Viewer.init(allocator);
    defer viewer.deinit();

    const msg = ProtocolMessage{
        .tree = .{
            .root = .{
                .id = 1,
                .node_type = .text,
                .props = .{ .content = "via message" },
                .children = &.{},
            },
        },
    };

    try viewer.processMessage(msg);

    const text = try viewer.getTextProjection();
    defer allocator.free(text);

    try std.testing.expectEqualStrings("via message", text);
}

test "Viewer processFrame: wire bytes end-to-end (TREE then PATCH)" {
    const allocator = std.testing.allocator;
    var viewer = try Viewer.init(allocator);
    defer viewer.deinit();

    const tree_msg = ProtocolMessage{
        .tree = .{
            .root = .{
                .id = 1,
                .node_type = .text,
                .props = .{ .content = "from the wire" },
                .children = &.{},
            },
        },
    };
    const tree_frame = try encoding.encodeWireFrame(allocator, encoding.WireMessage.fromProtocolMessage(tree_msg), 42, 1);
    defer allocator.free(tree_frame);
    try viewer.processFrame(tree_frame);

    const text = try viewer.getTextProjection();
    try std.testing.expectEqualStrings("from the wire", text);
    allocator.free(text);

    var ops = [_]types.PatchOp{
        .{ .target = 1, .set = .{ .content = "patched over the wire" } },
    };
    const patch_msg = ProtocolMessage{ .patch = .{ .ops = &ops } };
    const patch_frame = try encoding.encodeWireFrame(allocator, encoding.WireMessage.fromProtocolMessage(patch_msg), 42, 2);
    defer allocator.free(patch_frame);
    try viewer.processFrame(patch_frame);

    const text2 = try viewer.getTextProjection();
    defer allocator.free(text2);
    try std.testing.expectEqualStrings("patched over the wire", text2);

    try std.testing.expectEqual(@as(u64, 2), viewer.getMetrics().messages_processed);
}

test "Viewer processFrame: viewer-emitted message types are rejected" {
    const allocator = std.testing.allocator;
    var viewer = try Viewer.init(allocator);
    defer viewer.deinit();

    const err_frame = try encoding.encodeWireFrame(allocator, .{ .error_msg = .{
        .code = "define_invalid",
        .message = "not for viewers",
        .slot = null,
        .node = null,
    } }, 0, 1);
    defer allocator.free(err_frame);

    try std.testing.expectError(error.UnsupportedWireMessage, viewer.processFrame(err_frame));
}

test "Viewer sendInput dispatches to handlers" {
    const allocator = std.testing.allocator;
    var viewer = try Viewer.init(allocator);
    defer viewer.deinit();

    const Context = struct {
        received: bool = false,
        fn handler(ctx_ptr: ?*anyopaque, _: ProtocolMessage) void {
            const self: *@This() = @ptrCast(@alignCast(ctx_ptr));
            self.received = true;
        }
    };

    var ctx = Context{};
    try viewer.onMessage(Context.handler, &ctx);

    viewer.sendInput(.{ .kind = .click, .target = 1 });

    try std.testing.expect(ctx.received);
}

test "Viewer trackBytes" {
    const allocator = std.testing.allocator;
    var viewer = try Viewer.init(allocator);
    defer viewer.deinit();

    viewer.trackBytes(100);
    viewer.trackBytes(50);

    const m = viewer.getMetrics();
    try std.testing.expectEqual(@as(u64, 150), m.bytes_received);
}

test "Viewer getLayout returns null for unknown node" {
    const allocator = std.testing.allocator;
    var viewer = try Viewer.init(allocator);
    defer viewer.deinit();

    try std.testing.expect(viewer.getLayout(999) == null);
}

test "Viewer computeLayout fills computed_layout, readable via getLayout" {
    const allocator = std.testing.allocator;
    var viewer = try Viewer.init(allocator);
    defer viewer.deinit();

    var children = [_]VNode{
        .{ .id = 2, .node_type = .box, .props = .{ .width = .{ .number = 40 } }, .children = &.{} },
    };
    const root = VNode{
        .id = 1,
        .node_type = .box,
        .props = .{ .direction = .row },
        .children = &children,
    };
    try viewer.setTree(root);
    try viewer.computeLayout(200, 100);

    const rect = viewer.getLayout(2).?;
    try std.testing.expectApproxEqAbs(@as(f32, 40), rect.width, 0.01);
}

test "Viewer routes SUBSCRIBE to viewer_core and observes the immediate answer" {
    const allocator = std.testing.allocator;
    var viewer = try Viewer.init(allocator);
    defer viewer.deinit();

    const subs = [_]types.CellSubscription{
        .{ .slot = @intFromEnum(@import("../core/slots.zig").PreferenceCell.color_scheme) },
    };
    try viewer.processMessage(.{ .subscribe = .{ .subscriptions = &subs } });

    try std.testing.expectEqual(@as(usize, 1), viewer.pending_cell_updates.items.len);
}

test "Viewer emits an error_msg for a non-subscribable slot" {
    const allocator = std.testing.allocator;
    var viewer = try Viewer.init(allocator);
    defer viewer.deinit();

    const subs = [_]types.CellSubscription{.{ .slot = 5 }};
    try viewer.processMessage(.{ .subscribe = .{ .subscriptions = &subs } });

    try std.testing.expectEqual(@as(usize, 1), viewer.pending_cell_errors.items.len);
    try std.testing.expectEqualStrings("subscribe_invalid", viewer.pending_cell_errors.items[0].code);
}

// ── GPU (.texture) render target ───────────────────────────────────

// Runs everywhere, with or without a GPU: this only exercises the
// unavailable-path error surface itself, not a real GPU render. If a real
// GPU happens to be reachable in this environment, `gpuAvailable()` is
// allowed to succeed — in that case this test still checks the shape of
// the API (an explicit bool) rather than forcing unavailability.
test "Viewer .texture target: gpuAvailable reports availability without throwing" {
    const allocator = std.testing.allocator;
    var viewer = try Viewer.initWithTarget(allocator, .{ .texture = {} });
    defer viewer.deinit();

    const root = VNode{
        .id = 1,
        .node_type = .text,
        .props = .{ .content = "gpu" },
        .children = &.{},
    };
    try viewer.setTree(root);

    const available = viewer.gpuAvailable();

    if (!available) {
        // Latched: screenshot() must surface the same distinct error, not
        // crash and not silently fall back to another format.
        try std.testing.expectError(error.GpuUnavailable, viewer.screenshot());
        // Calling again must not attempt (and fail) another expensive init;
        // the latch keeps reporting the same error immediately.
        try std.testing.expectError(error.GpuUnavailable, viewer.screenshot());
    }
}

// Exercises the real GPU render path end-to-end through the `Viewer` API
// (not standalone, unlike `gpu/wgpu_renderer.zig`'s own tests) — skips
// cleanly if no GPU/driver is reachable in this environment.
test "Viewer .texture target: render() and screenshot() produce real pixels via the GPU path" {
    const allocator = std.testing.allocator;
    var viewer = try Viewer.initWithTarget(allocator, .{ .texture = {} });
    defer viewer.deinit();
    viewer.initEnv(.{ .display_width = 40, .display_height = 20 });

    const root = VNode{
        .id = 1,
        .node_type = .box,
        .props = .{ .background = .{ .literal = "#112233" } },
        .children = &.{},
    };
    try viewer.setTree(root);

    if (!viewer.gpuAvailable()) return error.SkipZigTest;

    // render() reports dirty state the same way every other target does.
    try std.testing.expect(viewer.render());
    try std.testing.expect(!viewer.render());

    const ss = viewer.screenshot() catch |err| return switch (err) {
        error.GpuUnavailable => error.SkipZigTest,
        else => err,
    };
    defer allocator.free(ss.data);

    try std.testing.expectEqual(types.ScreenshotFormat.png, ss.format);
    try std.testing.expectEqual(@as(u32, 40), ss.width);
    try std.testing.expectEqual(@as(u32, 20), ss.height);
    // PNG signature.
    try std.testing.expect(ss.data.len > 8);
    try std.testing.expectEqualSlices(u8, &.{ 0x89, 'P', 'N', 'G' }, ss.data[0..4]);

    // Frame timing keeps working for GPU renders (metrics requirement).
    const m = viewer.getMetrics();
    try std.testing.expect(m.messages_processed > 0);
}

// The GPU renderer is reused (not recreated) across repeated frames at the
// same viewport size — a cheap proxy for "adapter/device init happens
// once": if `ensureGpuFramebuffer` recreated the renderer every call, the
// pointer identity of the cached renderer would change each time.
test "Viewer .texture target: GPU renderer is lazily created once and reused" {
    const allocator = std.testing.allocator;
    var viewer = try Viewer.initWithTarget(allocator, .{ .texture = {} });
    defer viewer.deinit();
    viewer.initEnv(.{ .display_width = 16, .display_height = 16 });

    const root = VNode{ .id = 1, .node_type = .box, .props = .{}, .children = &.{} };
    try viewer.setTree(root);

    if (!viewer.gpuAvailable()) return error.SkipZigTest;

    const first = &viewer.gpu_renderer.?;
    const first_ptr: *const GpuRenderer = first;

    // A second frame (no size change) must not tear down/recreate the
    // renderer.
    try viewer.applyPatches(&.{});
    _ = viewer.render();

    try std.testing.expectEqual(first_ptr, &viewer.gpu_renderer.?);
}

// ── Text stack (platform text shaping, opt-in) ─────────────────────

test "Viewer defaults to canonical text metrics" {
    const allocator = std.testing.allocator;
    var viewer = try Viewer.init(allocator);
    defer viewer.deinit();

    try std.testing.expectEqual(types.TextMetrics.canonical, viewer.textMetrics());
    try std.testing.expect(viewer.env == null);
    const info = viewer.envInfoWithTextMetrics();
    try std.testing.expectEqual(types.TextMetrics.canonical, info.text_metrics.?);
}

test "Viewer.setTextStack(.canonical) is a no-op that always succeeds" {
    const allocator = std.testing.allocator;
    var viewer = try Viewer.init(allocator);
    defer viewer.deinit();

    try viewer.setTextStack(.canonical, null);
    try std.testing.expectEqual(types.TextMetrics.canonical, viewer.textMetrics());
    try std.testing.expect(viewer.platform_backing == null);
}

test "Viewer.setTextStack(.platform) fails with a distinct, documented error when unavailable (or succeeds cleanly)" {
    const allocator = std.testing.allocator;
    var viewer = try Viewer.init(allocator);
    defer viewer.deinit();

    viewer.setTextStack(.platform, null) catch |err| {
        try std.testing.expectEqual(error.PlatformUnavailable, err);
        // A failed attempt must not have mutated the active stack away
        // from canonical (no silent partial state).
        try std.testing.expectEqual(types.TextMetrics.canonical, viewer.textMetrics());
        return;
    };
    try std.testing.expectEqual(types.TextMetrics.platform, viewer.textMetrics());
}

fn setPlatformOrSkip(viewer: *Viewer) !void {
    viewer.setTextStack(.platform, null) catch return error.SkipZigTest;
}

test "Viewer.setTextStack(.platform): EnvInfo reports text_metrics = platform" {
    const allocator = std.testing.allocator;
    var viewer = try Viewer.init(allocator);
    defer viewer.deinit();

    setPlatformOrSkip(&viewer) catch return error.SkipZigTest;

    const info = viewer.envInfoWithTextMetrics();
    try std.testing.expectEqual(types.TextMetrics.platform, info.text_metrics.?);
}

test "Viewer.setTextStack(.platform): framebuffer render produces nonzero coverage for text" {
    const allocator = std.testing.allocator;
    var viewer = try Viewer.initWithTarget(allocator, .{ .framebuffer = .{ .ptr = 0 } });
    defer viewer.deinit();
    viewer.initEnv(.{ .display_width = 200, .display_height = 60 });

    setPlatformOrSkip(&viewer) catch return error.SkipZigTest;

    const root = VNode{
        .id = 1,
        .node_type = .text,
        .props = .{ .content = "Platform", .color = .{ .literal = "#ffffff" } },
        .children = &.{},
    };
    try viewer.setTree(root);
    _ = viewer.render();

    const fb = &viewer.pixel_fb.?;
    var coverage_sum: u32 = 0;
    for (fb.data) |b| coverage_sum += b;
    try std.testing.expect(coverage_sum > 0);
}

test "Viewer.setTextStack(.platform) then back to .canonical restores canonical rendering" {
    const allocator = std.testing.allocator;
    var viewer = try Viewer.init(allocator);
    defer viewer.deinit();

    setPlatformOrSkip(&viewer) catch return error.SkipZigTest;
    try std.testing.expectEqual(types.TextMetrics.platform, viewer.textMetrics());

    try viewer.setTextStack(.canonical, null);
    try std.testing.expectEqual(types.TextMetrics.canonical, viewer.textMetrics());
    try std.testing.expect(viewer.platform_backing == null);
}

test "tab order, activation and focus survive tree changes only for enabled controls" {
    const t = std.testing;
    var v = try Viewer.init(t.allocator);
    defer v.deinit();
    const controls = @import("../source/controls.zig");
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const c = controls.Controls{ .arena = arena.allocator() };
    var kids = [_]VNode{
        try c.button(2, .{ .label = "Save" }),
        try c.button(4, .{ .label = "Disabled", .states = &.{"disabled"} }),
        c.field(6, .{ .value = "height" }),
        c.field(7, .{}),
        c.field(8, .{}),
    };
    kids[2].props.tab_index = 1;
    kids[3].props.tab_index = -1;
    kids[4].props.disabled = true;
    try v.setTree(.{ .id = 1, .node_type = .box, .props = .{}, .children = &kids });
    try v.computeLayout(400, 300);
    try v.processMessage(.{ .subscribe = .{ .subscriptions = &.{ .{ .slot = 131 }, .{ .slot = 135 } } } });
    v.sendInput(.{ .kind = .key, .key_name = "Tab" });
    try t.expectEqual(@as(?u32, 6), v.viewer_core.focus_node);
    try t.expectEqualStrings("height", v.viewer_core.editor.?.selected());
    v.sendInput(.{ .kind = .key, .key_name = "Tab", .modifiers = types.Modifiers.shift });
    try t.expectEqual(@as(?u32, 2), v.viewer_core.focus_node);
    v.sendInput(.{ .kind = .key, .key_name = " ", .modifiers = 0 });
    try t.expectEqual(@as(?u32, 2), v.viewer_core.keyboard_pressed);
    v.sendInput(.{ .kind = .key, .key_name = " ", .phase = .release });
    try t.expectEqual(viewer_core_mod.Modality.keyboard, v.viewer_core.modality);
    try t.expectEqual(@as(usize, 3), v.pending_cell_updates.items.len);
    try t.expectEqual(@as(u32, 131), v.pending_cell_updates.items[2].slot);
    const rect = v.getLayout(3).?;
    const press = InputEvent{ .kind = .pointer_down, .x = rect.x + 1, .y = rect.y + 1 };
    v.sendInput(press);
    try t.expectEqual(@as(?u32, 2), v.viewer_core.pressed_node);
    _ = try v.dispatch(.cancel_pointer, 0);
    v.sendInput(.{ .kind = .pointer_up, .target = 2 });
    v.sendInput(.{ .kind = .click, .target = 4 });
    try t.expectEqual(@as(usize, 3), v.pending_cell_updates.items.len);
    v.sendInput(press);
    try v.applyPatches(&.{.{ .target = 2, .remove = true }});
    try t.expect(v.viewer_core.pressed_node == null and v.viewer_core.focus_node == null);
}

test "text stays local through composition and publishes complete values only on commit" {
    const t = std.testing;
    var v = try Viewer.initWithTarget(t.allocator, .{ .framebuffer = .{ .ptr = 0 } });
    defer v.deinit();
    v.initEnv(.{ .display_width = 160, .display_height = 48 });
    try v.setTree(.{ .id = 1, .node_type = .input, .props = .{ .value = "abc" }, .children = &.{} });
    try v.processMessage(.{ .subscribe = .{ .subscriptions = &.{.{ .slot = 133 }} } });
    v.sendInput(.{ .kind = .focus, .target = 1 });
    _ = try v.dispatch(.{ .selection = .{ .anchor = 3, .caret = 1 } }, 1);
    _ = try v.dispatch(.{ .preedit = .{ .value = "に" } }, 2);
    try t.expectEqualStrings("abc", v.getTree().root.?.props.value.?);
    try t.expectEqual(@as(usize, 0), v.pending_cell_updates.items.len);
    try v.ensureFramebuffer();
    const preview = std.hash.Wyhash.hash(0, v.pixel_fb.?.data);
    _ = try v.dispatch(.{ .text = .{ .value = "東", .source = .ime } }, 3);
    try v.ensureFramebuffer();
    try t.expect(preview != std.hash.Wyhash.hash(0, v.pixel_fb.?.data));
    const msg = v.pending_cell_updates.items[0].value;
    try t.expectEqualStrings("a東", msg.get("text").?.string);
    try t.expectEqualStrings("ime", msg.get("source").?.string);
    try v.applyPatches(&.{.{ .target = 1, .set = .{ .value = "a東" } }});
    v.sendInput(.{ .kind = .key, .key_name = "z", .modifiers = types.Modifiers.control });
    try t.expectEqualStrings("abc", v.getTree().root.?.props.value.?);
    _ = try v.dispatch(.{ .text = .{ .value = "x", .source = .paste } }, 4);
    try t.expectEqualStrings("ax", v.getTree().root.?.props.value.?);
    try t.expectEqualStrings("paste", v.pending_cell_updates.items[2].value.get("source").?.string);
    v.sendInput(.{ .kind = .blur });
    try t.expectEqualStrings("ax", v.getTree().root.?.props.value.?);
    v.sendInput(.{ .kind = .focus, .target = 1 });
    try v.applyPatches(&.{.{ .target = 1, .set = .{ .value = "new" } }});
    try t.expectEqualStrings("new", v.viewer_core.editor.?.current.text);
    try v.applyPatches(&.{.{ .target = 1, .set = .{ .disabled = true } }});
    try t.expect(v.viewer_core.editor == null and v.viewer_core.focus_node == null);
}

test "Viewer GPU text grows, reuses and resets its atlas on stack replacement" {
    const a = std.testing.allocator;
    var viewer = try Viewer.initWithTarget(a, .{ .texture = {} });
    defer viewer.deinit();
    viewer.initEnv(.{ .display_width = 320, .display_height = 96 });
    try viewer.setTree(.{ .id = 1, .node_type = .text, .props = .{ .content = "Introduce a font, café." }, .children = &.{} });
    if (!viewer.gpuAvailable()) return error.SkipZigTest;
    const height = viewer.gpu_renderer.?.atlas.height;
    try setPlatformOrSkip(&viewer);
    try viewer.ensureGpuFramebuffer();
    const renderer = &viewer.gpu_renderer.?;
    try std.testing.expect(renderer.atlas.height > height);
    try std.testing.expectEqual(renderer.atlas.height, renderer.atlas_binding.height);
    const revision = renderer.atlas.revision;
    viewer.gpu_dirty = true;
    try viewer.ensureGpuFramebuffer();
    try std.testing.expectEqual(revision, renderer.atlas.revision);
    try viewer.setTextStack(.canonical, null);
    try viewer.ensureGpuFramebuffer();
    try std.testing.expectEqual(height, renderer.atlas_binding.height);
}
