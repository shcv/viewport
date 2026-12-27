// main.zig — Root module for the Viewport protocol library (Zig).
//
// This module re-exports all public symbols so downstream consumers
// can do:
//
//     const viewport = @import("viewport");
//     var viewer = viewport.Viewer.init(allocator);
//
// The library is organized into:
//   core/    — shared types, wire format, tree ops, text projection
//   source/  — source-side local state (pending/published/flush)
//   viewer/  — viewer-side implementation

/// Files, environment and clock, for the demos and hosts.
pub const platform = @import("core/platform.zig");
pub const types = @import("core/types.zig");
pub const wire = @import("core/wire.zig");
pub const encoding = @import("core/encoding.zig");
pub const props = @import("core/props.zig");
pub const tree = @import("core/tree.zig");
pub const text_projection = @import("core/text_projection.zig");
pub const text_runs = @import("core/text_runs.zig");
pub const slots = @import("core/slots.zig");
pub const color = @import("core/color.zig");
pub const expr = @import("core/expr.zig");
pub const slot_table = @import("core/slot_table.zig");
pub const viewer_mod = @import("viewer/viewer.zig");
pub const viewer_core = @import("viewer/viewer_core.zig");
pub const interaction = @import("viewer/interaction.zig");
pub const embedded = @import("viewer/embedded.zig");
pub const pictures = @import("viewer/pictures.zig");
pub const effects = @import("viewer/effects.zig");
pub const Surface = @import("viewer/surface.zig").Surface;
pub const semantics = @import("viewer/semantics.zig");
pub const icons = @import("viewer/icons.zig");
pub const editor = @import("viewer/editor.zig");
pub const field = @import("viewer/field.zig");
pub const layout = @import("viewer/layout.zig");
pub const constraints = @import("viewer/constraints.zig");
pub const font = @import("viewer/font.zig");
pub const raster = @import("viewer/raster.zig");
pub const png = @import("viewer/png.zig");
pub const paint = @import("viewer/paint.zig");
pub const ansi_render = @import("viewer/ansi_render.zig");
pub const source = @import("source/source.zig");
pub const Navigation = @import("source/navigation.zig").Navigation;
pub const collection = @import("source/collection.zig");
pub const controls = @import("source/controls.zig");
pub const style = @import("source/style.zig");
pub const ui = @import("source/ui.zig");
pub const widgets = @import("source/widgets.zig");
pub const forms = @import("source/forms.zig");
pub const keys = @import("source/keys.zig");
pub const files = @import("source/files.zig");
pub const table = @import("source/table.zig");
pub const data = @import("core/data.zig");
pub const present = @import("source/present.zig");
pub const design = @import("source/design.zig");
pub const marks = @import("source/marks.zig");
pub const local_time = @import("source/local_time.zig");
pub const module = @import("source/module.zig");
pub const connected = @import("source/connected.zig");
pub const offer = @import("source/offer.zig");
/// An app and its viewer in two processes (specs/remote.md).
pub const remote = @import("source/remote.zig");
pub const remote_viewer = @import("viewer/remote.zig");
pub const remote_app = @import("source/remote_app.zig");
pub const proxy = @import("source/proxy.zig");
pub const transport = @import("core/transport.zig");
pub const Path = @import("source/path.zig").Path;
pub const gpu_scene = @import("viewer/gpu/scene.zig");
pub const gpu_atlas = @import("viewer/gpu/atlas.zig");
pub const ft_hb = @import("viewer/ft_hb.zig");
pub const text_stack = @import("viewer/text_stack.zig");
pub const widths = @import("viewer/widths.zig");
pub const faces = @import("viewer/faces.zig");
pub const shared_text = @import("viewer/shared_text.zig");

// ── Convenience re-exports ─────────────────────────────────────────

pub const Viewer = viewer_mod.Viewer;

pub const VNode = types.VNode;
pub const RenderNode = types.RenderNode;
pub const RenderTree = types.RenderTree;
pub const NodeType = types.NodeType;
pub const NodeProps = types.NodeProps;
pub const ComputedLayout = types.ComputedLayout;
pub const PatchOp = types.PatchOp;
pub const InputEvent = types.InputEvent;
pub const InputKind = types.InputKind;
pub const SlotValue = types.SlotValue;
pub const EnvInfo = types.EnvInfo;
pub const ProtocolMessage = types.ProtocolMessage;
pub const MessageType = types.MessageType;
pub const ViewerMetrics = types.ViewerMetrics;
pub const RenderTarget = types.RenderTarget;
pub const ScreenshotResult = types.ScreenshotResult;
pub const FrameHeader = types.FrameHeader;

pub const MAGIC = types.MAGIC;
pub const PROTOCOL_VERSION = types.PROTOCOL_VERSION;
pub const SESSION_NONE = types.SESSION_NONE;
pub const HEADER_SIZE = wire.HEADER_SIZE;

// Wire format functions
pub const encodeHeader = wire.encodeHeader;
pub const decodeHeader = wire.decodeHeader;
pub const encodeFrame = wire.encodeFrame;
pub const decodeFrame = wire.decodeFrame;
pub const FrameReader = wire.FrameReader;

pub const WireMessage = encoding.WireMessage;
pub const Encoder = encoding.Encoder;
pub const Decoder = encoding.Decoder;

// Tree functions
pub const createRenderTree = tree.createRenderTree;
pub const setTreeRoot = tree.setTreeRoot;
pub const countNodes = tree.countNodes;
pub const treeDepth = tree.treeDepth;
pub const walkTree = tree.walkTree;
pub const walkTreeCtx = tree.walkTreeCtx;
pub const findById = tree.findById;
pub const findByText = tree.findByText;

// Text projection functions
pub const textProjection = text_projection.textProjection;
pub const textProjectionWithOptions = text_projection.textProjectionWithOptions;
pub const TextProjectionOptions = text_projection.TextProjectionOptions;

// Source-side state
pub const SourceState = source.SourceState;

// ── Tests ──────────────────────────────────────────────────────────

test {
    // Reference all sub-modules so their tests are included.
    // (refAllDeclsRecursive would descend into std.ArrayList and trip its
    // Writer-interface compile error for non-u8 element types.)
    _ = types;
    _ = wire;
    _ = encoding;
    _ = tree;
    _ = text_projection;
    _ = text_runs;
    _ = slots;
    _ = color;
    _ = expr;
    _ = slot_table;
    _ = viewer_mod;
    _ = viewer_core;
    _ = interaction;
    _ = editor;
    _ = field;
    _ = embedded;
    _ = offer;
    _ = @import("viewer/place.zig");
    _ = @import("viewer/shape.zig");
    _ = @import("source/path.zig");
    _ = @import("source/layer_test.zig");
    _ = @import("source/shape_test.zig");
    _ = @import("source/effect_test.zig");
    _ = @import("source/forms.zig");
    _ = @import("source/form_test.zig");
    _ = @import("source/table.zig");
    _ = @import("source/table_test.zig");
    _ = semantics;
    _ = icons;
    _ = layout;
    _ = font;
    _ = raster;
    _ = png;
    _ = paint;
    _ = ansi_render;
    _ = source;
    _ = Navigation;
    _ = collection;
    _ = controls;
    _ = style;
    _ = ui;
    _ = widgets;
    _ = @import("source/ui_test.zig");
    _ = @import("source/present_test.zig");
    _ = @import("core/data.zig");
    _ = @import("source/marks.zig");
    _ = local_time;
    _ = widths;
    _ = @import("viewer/look_test.zig");
    _ = transport;
    _ = @import("source/remote_test.zig");
    _ = @import("source/proxy_test.zig");
    _ = gpu_scene;
    _ = gpu_atlas;
    _ = ft_hb;
    _ = text_stack;
    _ = @import("core/golden.zig");
    _ = encoding;
    _ = @import("viewer/golden_pixels.zig");
}
