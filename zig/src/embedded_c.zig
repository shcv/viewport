//! C adapter for an embedded Viewport viewer. The public header is also
//! the source of the C descriptor layouts and flag values.
const std = @import("std");
const vp = @import("viewport");
const c = @cImport({
    @cInclude("viewport.h");
});
const Allocator = std.mem.Allocator;
const alloc = if (@import("builtin").cpu.arch.isWasm()) std.heap.wasm_allocator else std.heap.c_allocator;
const Arena = std.heap.ArenaAllocator;
const VNode = vp.VNode;
const Frame = vp.embedded.Frame;
const Controls = vp.controls.Controls;
const Rule = vp.types.SizeRule;
const Look = vp.types.Look;
const Token = vp.slots.TokenSlot;
const SPECIAL: u32 = 0x8000_0000;

const Presentation = extern struct { scene: vp.embedded.DrawList, state: c.VpBytes, data: c.VpBytes, same: u32 = 0 };

comptime {
    for (.{ .{ Presentation, c.VpFrame }, .{ vp.embedded.DrawList, c.VpDrawList }, .{ vp.pictures.Picture, c.VpPicture }, .{ vp.effects.Source, c.VpEffectSource }, .{ vp.effects.Paint, c.VpPaint }, .{ vp.shared_text.Table, c.VpTextTable }, .{ vp.text_stack.Span, c.VpSpan }, .{ vp.text_stack.WeightRun, c.VpWeightRun } }) |pair| {
        if (@sizeOf(pair[0]) != @sizeOf(pair[1]) or @alignOf(pair[0]) != @alignOf(pair[1])) @compileError("Viewport C ABI mismatch");
        for (std.meta.fields(pair[0])) |field| {
            if (@offsetOf(pair[0], field.name) != @offsetOf(pair[1], field.name)) @compileError("Viewport C ABI mismatch at " ++ field.name);
        }
    }
}

const LOOK_FLAGS: u32 = c.VP_BOLD | c.VP_ITALIC | c.VP_WRAP_ROW;

/// The fields of a `VpNode` that decide its look.
const Style = struct {
    from: ?*const Look,
    bits: [12]u32,
    /// Those of the motion and the effect come last, and may be negative.
    numbers: [21 + 14 + 8]f32,
    colors: [4]?[]const u8,

    fn of(n: *const c.VpNode, node_type: ?vp.types.NodeType, from: ?*const Look) Style {
        const simple = node_type != null;
        const m: c.VpMotion = if (n.motion != null) n.motion[0] else std.mem.zeroes(c.VpMotion);
        const e: c.VpEffect = if (n.effect != null) n.effect[0] else std.mem.zeroes(c.VpEffect);
        return .{
            .from = from,
            .bits = .{
                if (simple) n.kind else 0,
                n.flags & (LOOK_FLAGS | @as(u32, if (simple) c.VP_CENTER | c.VP_BASELINE else 0)),
                n.text_overflow,
                @intFromBool(simple and n.parent == 0),
                n.weight,
                n.cursor,
                @intFromBool(n.motion != null),
                m.easing << 1 | @intFromBool(m.glide != 0),
                n.fit,
                n.corners,
                e.id,
                e.part,
            },
            .numbers = .{ n.width, n.height, n.flex, n.gap, n.padding_x, n.padding_y, n.size, n.radius, n.min_width, n.max_width, n.min_height, n.max_height, n.line_height, n.min_text_size, n.border_width[0], n.border_width[1], n.border_width[2], n.border_width[3], n.shadow_x, n.shadow_y, n.shadow_blur } ++ parts(m.pose) ++ parts(m.enter) ++ parts(m.exit) ++ .{ m.duration, m.delay } ++ e.values,
            .colors = .{ text(n.foreground), text(n.background), text(n.border), text(n.shadow) },
        };
    }

    fn parts(p: c.VpPose) [4]f32 {
        return .{ p.fade, p.x, p.y, p.scale };
    }

    fn text(ptr: [*c]const u8) ?[]const u8 {
        return if (ptr == null) null else std.mem.span(ptr);
    }

    /// It asks for nothing.
    fn plain(self: *const Style) bool {
        for (self.bits) |v| if (v != 0) return false;
        for (self.numbers) |v| if (v != 0) return false;
        for (self.colors) |v| if (v != null) return false;
        return true;
    }

    fn hash(self: *const Style) u64 {
        var h = std.hash.Wyhash.init(@intFromPtr(self.from));
        h.update(std.mem.asBytes(&self.bits));
        h.update(std.mem.asBytes(&self.numbers));
        for (self.colors) |v| h.update(v orelse "-");
        return h.final();
    }

    fn eql(self: *const Style, other: *const Style) bool {
        if (self.from != other.from or !std.meta.eql(self.bits, other.bits) or !std.meta.eql(self.numbers, other.numbers)) return false;
        for (self.colors, other.colors) |x, y| {
            if ((x == null) != (y == null) or !std.mem.eql(u8, x orelse "", y orelse "")) return false;
        }
        return true;
    }
};

const App = struct {
    host: vp.ui.Host,
    /// Looks made so far in this frame. One that loses its place is made again.
    looks: [64]?struct { style: Style, look: *const Look } = @splat(null),
    table: ?vp.shared_text.Table = null,
    stack: ?vp.text_stack.TextStack = null,
    arena: Arena = .init(alloc),
    scratch: Arena = .init(alloc),
    /// The app's own style, once it has one.
    style_set: bool = false,
    look_of: vp.style.Style = undefined,
    /// Its colors by day and by night.
    colors: [2]std.EnumArray(Token, ?[]const u8) = @splat(.initFill(null)),
    color_lists: [2][std.enums.values(Token).len]vp.embedded.Viewer.Colors.Color = undefined,
    /// Colors in use. The frame on screen may still have old ones.
    names: std.StringHashMapUnmanaged(void) = .empty,
    names_memory: Arena = .init(alloc),
    /// The user's keymap.
    keys: Arena = .init(alloc),
    frame: ?Frame = null,
    scale: f32 = 1,
    next: u32 = SPECIAL,
    building: ?*vp.ui.Ui = null,
    /// The frame was made with vp_begin and vp_next.
    components: bool = false,
    last: [*:0]const u8 = "",

    fn keepName(self: *App, name: []const u8) ![]const u8 {
        const slot = try self.names.getOrPut(alloc, name);
        errdefer if (!slot.found_existing) self.names.removeByPtr(slot.key_ptr);
        if (!slot.found_existing) slot.key_ptr.* = try self.names_memory.allocator().dupe(u8, name);
        return slot.key_ptr.*;
    }

    fn setLook(self: *App, part: u32, n: *const c.VpNode) !void {
        const which = std.enums.fromInt(vp.style.Part, part) orelse return error.InvalidPart;
        var scratch: Arena = .init(alloc);
        defer scratch.deinit();
        var next = if (self.style_set) self.look_of.get(which).* else vp.style.standard.get(which).*;
        try style(scratch.allocator(), n, &next);
        const refs = [_]?*vp.types.ColorRef{
            if (next.color) |*r| r else null,
            if (next.background) |*r| r else null,
            if (next.border) |*b| (if (b.color) |*r| r else null) else null,
            if (next.shadow) |*s| &s.color else null,
        };
        for (refs) |ref| if (ref) |r| if (r.* == .literal) {
            r.literal = try self.keepName(r.literal);
        };
        if (next.effect) |*e| e.values = try self.names_memory.allocator().dupe(f32, e.values);
        if (!self.style_set) self.look_of = vp.style.standard;
        self.style_set = true;
        self.look_of.look(which).* = next;
    }

    fn setColor(self: *App, name: [*c]const u8, both: [2][*c]const u8) !void {
        const token = std.meta.stringToEnum(Token, if (name == null) "" else std.mem.span(name)) orelse return error.UnknownColor;
        var kept: [2]?[]const u8 = @splat(null);
        for (both, &kept) |from, *to| if (from != null) {
            const s = std.mem.span(from);
            if (vp.color.parseColor(s) == null) return error.UnknownColor;
            to.* = try self.keepName(s);
        };
        var lists: [2][]const vp.embedded.Viewer.Colors.Color = undefined;
        for (&self.colors, &self.color_lists, kept, &lists) |*all, *list, one, *out| {
            all.set(token, one);
            var n: usize = 0;
            for (std.enums.values(Token)) |t| if (all.get(t)) |s| {
                list[n] = .{ t, s };
                n += 1;
            };
            out.* = list[0..n];
        }
        try self.host.viewer.setColors(.{ .light = lists[0], .dark = lists[1] });
    }

    fn fail(self: *App, err: anyerror) i32 {
        self.last = @errorName(err);
        return -1;
    }

    /// Whether what the app draws on its surfaces is still there.
    fn drawn(self: *const App) bool {
        return self.components and self.host.replayed;
    }

    fn getFrame(self: *App) !*Frame {
        return if (self.frame) |*f| f else error.MissingLayout;
    }

    fn build(self: *App, nodes: []const c.VpNode) !VNode {
        const a = self.arena.allocator();
        var ids: std.AutoHashMapUnmanaged(u32, usize) = .empty;
        const entries = try a.alloc(VNode, nodes.len);
        const counts = try a.alloc(usize, nodes.len);
        @memset(counts, 0);
        const depth = try a.alloc(usize, nodes.len);
        const f = try self.getFrame();
        for (nodes, 0..) |*n, i| {
            if (n.id == 0 or n.id >= SPECIAL or f.tree.node_index.contains(n.id) or ids.contains(n.id)) return error.InvalidId;
            if (i == 0) {
                if (n.parent != 0) return error.InvalidRoot;
                depth[i] = 0;
            } else {
                const parent = ids.get(n.parent) orelse return error.UnknownParent;
                switch (nodes[parent].kind) {
                    c.VP_COLUMN, c.VP_ROW, c.VP_SCROLL, c.VP_DIALOG, c.VP_LISTBOX => {},
                    else => return error.InvalidParent,
                }
                counts[parent] += 1;
                depth[i] = depth[parent] + 1;
                if (depth[i] > 256) return error.TreeTooDeep;
            }
            try ids.put(a, n.id, i);
        }
        for (nodes, entries, counts) |*n, *out, count| {
            out.* = try self.makeNode(a, n);
            if (count != 0) out.children = try a.alloc(VNode, count);
        }
        @memset(counts, 0);
        // A VNode borrows its child slice, so the copies made here share
        // the storage reserved above, even for non-contiguous siblings.
        for (nodes[1..], 1..) |*n, i| {
            const parent = ids.get(n.parent).?;
            entries[parent].children[counts[parent]] = entries[i];
            counts[parent] += 1;
        }
        return entries[0];
    }

    fn makeNode(self: *App, a: Allocator, n: *const c.VpNode) !VNode {
        const ctrl = Controls{ .arena = a };
        if (simple(n.kind)) |node_type| {
            var v: VNode = .{ .id = n.id, .node_type = node_type, .children = &.{}, .props = .{} };
            baseStyle(n, node_type, &v.props);
            try own(a, n, node_type, &v.props);
            try style(a, n, &v.props);
            try rare(a, n, &v.props);
            return v;
        }
        const label = try copy(a, n.label) orelse "";
        const value = try copy(a, n.value) orelse "";
        const action = try copy(a, n.action);
        const disabled = n.flags & c.VP_DISABLED != 0;
        const states = statesOf(n.flags);
        const id = n.id;
        var v: VNode = switch (n.kind) {
            c.VP_BUTTON => try ctrl.button(id, .{ .label = label, .action = action, .primary = n.flags & c.VP_PRIMARY != 0, .states = states }),
            c.VP_CHECKBOX => try ctrl.checkbox(id, .{ .label = label, .action = action, .checked = n.flags & c.VP_CHECKED != 0, .disabled = disabled }),
            c.VP_COMBOBOX => try ctrl.combo(id, .{ .name = label, .value = value, .action = action, .expanded = n.flags & c.VP_EXPANDED != 0, .disabled = disabled }),
            c.VP_OPTION => try ctrl.listItem(id, .{ .label = label, .states = states }),
            c.VP_SPLITTER => try ctrl.splitter(id, n.parent, .{
                .name = label,
                .percent = n.range_value,
                .min = n.range_min,
                .max = if (n.range_max > 0) n.range_max else 100,
                .stacked = n.flags & c.VP_STACKED != 0,
            }),
            c.VP_SLIDER => try ctrl.slider(id, .{
                .name = label,
                .label = if (value.len == 0) null else value,
                .disabled = disabled,
                .action = action,
                .range = .{ .min = n.range_min, .max = n.range_max, .step = if (n.range_step == 0) 1 else n.range_step, .value = n.range_value },
            }),
            else => return error.UnknownNodeKind,
        };
        if (v.node_type == .box) v.props.states = states;
        // Reserve private child IDs independently of the app's numbering.
        try self.numberChildren(v.children);
        try adjust(a, n, &v.props);
        try style(a, n, &v.props);
        try rare(a, n, &v.props);
        return v;
    }

    /// Kinds that are one element without parts of their own.
    fn simple(kind: u32) ?vp.types.NodeType {
        return switch (kind) {
            c.VP_COLUMN, c.VP_ROW, c.VP_DIALOG, c.VP_LISTBOX => .box,
            c.VP_SCROLL => .scroll,
            c.VP_TEXT, c.VP_HEADING, c.VP_STATUS => .text,
            c.VP_FIELD => .input,
            c.VP_SURFACE => .canvas,
            c.VP_SEPARATOR => .separator,
            c.VP_PICTURE => .image,
            else => null,
        };
    }

    /// An element without parts of its own: what belongs to it, then what any
    /// kind can have. `p` is a `types.Own`, or the full property set, which has
    /// the same names. So are the arguments of `style` and `rare`.
    fn own(a: Allocator, n: *const c.VpNode, node_type: vp.types.NodeType, p: anytype) !void {
        const label = try copy(a, n.label) orelse "";
        switch (node_type) {
            .box, .scroll => {
                p.scroll_top = n.scroll_top;
                p.role = switch (n.kind) {
                    c.VP_DIALOG => .dialog,
                    c.VP_LISTBOX => .listbox,
                    else => if (label.len > 0) .group else null,
                };
                p.name = label;
                p.states = statesOf(n.flags);
            },
            .image => {
                p.picture = .{ .slot = n.picture };
                if (label.len > 0) p.name = label;
                p.states = statesOf(n.flags);
            },
            .text => {
                p.content = label;
                p.role = switch (n.kind) {
                    c.VP_HEADING => .heading,
                    c.VP_STATUS => .status,
                    else => null,
                };
                p.states = statesOf(n.flags);
            },
            .input => {
                p.role = .textbox;
                p.name = label;
                p.value = try copy(a, n.value) orelse "";
                p.placeholder = try copy(a, n.placeholder) orelse "";
                p.states = statesOf(n.flags);
            },
            .canvas => {
                p.name = label;
                p.role = .img;
                p.interactive = .focusable;
            },
            else => {},
        }
        try adjust(a, n, p);
    }

    fn adjust(a: Allocator, n: *const c.VpNode, p: anytype) !void {
        p.action = try copy(a, n.action);
        p.description = try copy(a, n.description);
        p.flags = .{
            .modal = n.flags & c.VP_MODAL != 0,
            .pass_through = n.flags & c.VP_PASS_THROUGH != 0,
            .toggle = n.flags & c.VP_TOGGLE != 0,
            .multiline = n.flags & c.VP_MULTILINE != 0,
            .secret = n.flags & c.VP_SECRET != 0,
            .preserve_focus = n.flags & c.VP_KEEP_FOCUS != 0,
            .keys = n.flags & c.VP_ALL_KEYS != 0,
        };
        if (n.flags & c.VP_KEEP_FOCUS != 0) p.tab_index = -1;
        if (n.flags & c.VP_ACTIVATABLE != 0) {
            p.interactive = .clickable;
            if (p.role == .group) p.role = .button;
        }
        if (n.flags & c.VP_FOCUSABLE != 0 and p.interactive == null) p.interactive = .focusable;
        if (n.flags & c.VP_SKIP_TAB != 0) p.tab_index = -1;
        if (n.collection != null) p.role = switch (n.collection[0].role) {
            c.VP_ROLE_AUTO => p.role,
            c.VP_ROLE_GRID => .grid,
            c.VP_ROLE_ROWGROUP => .rowgroup,
            c.VP_ROLE_ROW => .row,
            c.VP_ROLE_COLUMNHEADER => .columnheader,
            c.VP_ROLE_ROWHEADER => .rowheader,
            c.VP_ROLE_GRIDCELL => .gridcell,
            c.VP_ROLE_TREE => .tree,
            c.VP_ROLE_TREEITEM => .treeitem,
            c.VP_ROLE_LIST => .list,
            c.VP_ROLE_LISTITEM => .listitem,
            c.VP_ROLE_MENU => .menu,
            c.VP_ROLE_MENUITEM => .menuitem,
            c.VP_ROLE_TOOLTIP => .tooltip,
            else => return error.InvalidRole,
        };
        if (n.max_length != 0) p.max_length = n.max_length;
        if (n.input_mode > c.VP_KEYS_URL) return error.InvalidInputMode;
        if (n.input_mode != 0) p.input_mode = @enumFromInt(n.input_mode);
        if (n.scroll_left > 0) p.scroll_left = n.scroll_left;
    }

    fn rare(a: Allocator, n: *const c.VpNode, p: anytype) !void {
        if (n.collection != null) {
            const info = n.collection[0];
            p.collection = .{
                .rows = info.rows,
                .columns = info.columns,
                .row = info.row,
                .column = info.column,
                .level = info.level,
                .position = info.position,
                .size = info.size,
                .active = info.active,
                .controls = info.controls,
                .branch = n.flags & c.VP_BRANCH != 0,
                .sort = switch (info.sort) {
                    c.VP_UNSORTED => null,
                    c.VP_ASCENDING => .ascending,
                    c.VP_DESCENDING => .descending,
                    else => return error.InvalidSort,
                },
            };
        }
        if (n.content_width != 0 or n.content_height != 0) {
            for ([_]f32{ n.content_width, n.content_height, n.content_x, n.content_y }) |v| if (!std.math.isFinite(v) or v < 0) return error.InvalidSize;
            p.extent = .{ .width = n.content_width, .height = n.content_height, .x = n.content_x, .y = n.content_y };
        }
        if (n.shape != null) {
            const s = n.shape[0];
            for ([_]f32{ s.width, s.height }) |v| if (!std.math.isFinite(v) or v < 0 or v > 1e7) return error.InvalidSize;
            const steps = try a.alloc(vp.types.Shape.Step, s.step_count);
            for (steps, 0..) |*step, i| step.* = std.enums.fromInt(vp.types.Shape.Step, s.steps[i]) orelse return error.InvalidStep;
            p.shape = .{
                .points = if (s.point_count == 0) &.{} else try a.dupe(f32, s.points[0 .. s.point_count * 2]),
                .steps = steps,
                .width = s.width,
                .height = s.height,
            };
        }
        if (n.layer > 255) return error.InvalidLayer;
        if (n.layer != 0) p.layer = @intCast(n.layer);
        if (n.motion != null and n.motion[0].source != 0) p.source = n.motion[0].source;
        if (n.place != null) {
            const o = n.place[0];
            if (o.side > c.VP_OVER or o.@"align" > c.VP_FILL or o.align_y > c.VP_FILL) return error.InvalidPlace;
            for ([_]f32{ o.x, o.y, o.gap }) |v| if (!std.math.isFinite(v) or @abs(v) > 1e7) return error.InvalidSize;
            p.place = .{
                .side = @enumFromInt(o.side),
                .@"align" = @enumFromInt(o.@"align"),
                .align_y = @enumFromInt(o.align_y),
                .gap = o.gap,
                .anchor = switch (o.anchor) {
                    0 => null,
                    c.VP_THE_WINDOW => vp.types.Place.WINDOW,
                    else => |id| id,
                },
                .x = if (o.at_point != 0) o.x else null,
                .y = if (o.at_point != 0) o.y else null,
            };
        }
        if (n.rule_count != 0) {
            if (n.rules == null or n.rule_count > 65535) return error.InvalidRules;
            const rules = try a.alloc(Rule, n.rule_count);
            for (rules, n.rules[0..n.rule_count]) |*to, r| {
                if (r.axis > c.VP_HEIGHT or r.bound > c.VP_EQUAL) return error.InvalidRule;
                to.* = .{
                    .axis = if (r.axis == c.VP_WIDTH) .width else .height,
                    .source = switch (r.source) {
                        c.VP_UNITS => .{ .units = r.value },
                        c.VP_NATURAL => .{ .natural_of = r.other_id },
                        c.VP_FINAL => if (r.axis == c.VP_WIDTH) .{ .width_of = r.other_id } else .{ .height_of = r.other_id },
                        else => return error.InvalidRule,
                    },
                    .bound = @enumFromInt(r.bound),
                    .scale = if (r.scale == 0) 1 else r.scale,
                    .add = r.offset,
                };
            }
            p.rules = rules;
        }
    }

    /// The look of a simple kind, before what the app asks for.
    fn baseStyle(n: *const c.VpNode, node_type: vp.types.NodeType, p: anytype) void {
        switch (node_type) {
            .box, .scroll => {
                p.direction = if (n.kind == c.VP_ROW) .row else .column;
                p.@"align" = if (n.flags & c.VP_CENTER != 0) .center else if (n.flags & c.VP_BASELINE != 0) .baseline else .stretch;
                if (n.parent == 0) p.background = .token(Token.surface);
            },
            .text => {
                p.color = .token(Token.text_primary);
                if (n.kind == c.VP_HEADING) p.weight = .bold;
                p.text_align = if (n.flags & c.VP_CENTER != 0) .center else .left;
            },
            .input => inline for (std.meta.fields(vp.types.Look)) |f| {
                @field(p, f.name) = @field(vp.style.standard.get(.field), f.name);
            },
            else => {},
        }
    }

    fn style(a: Allocator, n: *const c.VpNode, p: anytype) !void {
        const numbers = Style.of(n, null, null).numbers;
        // A shadow may move up or left.
        for (numbers, 0..) |v, i| if (!std.math.isFinite(v) or v > 1e7 or v < @as(f32, if (i == 18 or i == 19 or i > 20) -1e7 else 0)) return error.InvalidSize;
        if (n.motion != null) {
            const m = n.motion[0];
            if (m.easing > c.VP_SPRING) return error.InvalidEasing;
            p.pose = pose(m.pose);
            p.enter = pose(m.enter);
            p.exit = pose(m.exit);
            p.transition = .{ .duration = if (m.duration > 0) m.duration else 150, .delay = m.delay, .easing = @enumFromInt(m.easing), .glide = m.glide != 0 };
        }
        if (n.effect != null and n.effect[0].id != 0) {
            const e = &n.effect[0];
            if (e.part > c.VP_ON_TEXT) return error.InvalidEffect;
            p.effect = .{ .slot = e.id, .on = @enumFromInt(e.part), .values = try a.dupe(f32, &e.values) };
        }
        if (n.flags & c.VP_BOLD != 0) p.weight = .bold;
        if (n.weight != 0) {
            if (n.weight < 100 or n.weight > 900) return error.InvalidWeight;
            p.weight = @enumFromInt(n.weight);
        }
        if (n.flags & c.VP_ITALIC != 0) p.italic = true;
        if (n.flags & c.VP_WRAP_ROW != 0) p.wrap = true;
        if (n.cursor > c.VP_CURSOR_NONE) return error.InvalidCursor;
        if (n.cursor != 0) p.cursor = @enumFromInt(n.cursor - 1);
        if (n.width > 0) p.width = .{ .number = n.width };
        if (n.height > 0) p.height = .{ .number = n.height };
        if (n.min_width > 0) p.min_width = n.min_width;
        if (n.max_width > 0) p.max_width = n.max_width;
        if (n.min_height > 0) p.min_height = n.min_height;
        if (n.max_height > 0) p.max_height = n.max_height;
        if (n.flex > 0) p.flex = n.flex;
        if (n.gap > 0) p.gap = n.gap;
        if (n.padding_x > 0 or n.padding_y > 0) p.padding = .{ .axis = .{ n.padding_y, n.padding_x } };
        if (n.size > 0) p.size = n.size;
        if (n.min_text_size > 0) p.min_text_size = n.min_text_size;
        if (n.line_height > 0) p.line_height = n.line_height;
        if (n.text_overflow > c.VP_SCROLL_TEXT) return error.InvalidTextOverflow;
        if (n.text_overflow != 0) p.text_overflow = @enumFromInt(n.text_overflow);
        if (n.radius > 0) p.border_radius = n.radius;
        if (n.corners > 0xff) return error.InvalidCorner;
        if (n.corners != 0) p.corners = @bitCast(@as(u8, @intCast(n.corners)));
        if (n.fit > c.VP_STRETCH) return error.InvalidFit;
        if (n.fit != 0) p.fit = @enumFromInt(n.fit);
        if (try paintColor(a, n.foreground)) |color| p.color = color;
        if (try paintColor(a, n.background)) |color| p.background = color;
        if (try paintColor(a, n.border)) |color| p.border = .{
            .width = if (std.meta.eql(n.border_width, @splat(0))) .{ .uniform = 1 } else .{ .sides = n.border_width },
            .color = color,
        };
        if (try paintColor(a, n.shadow)) |color| p.shadow = .{ .x = n.shadow_x, .y = n.shadow_y, .blur = n.shadow_blur, .color = color };
    }

    fn pose(p: c.VpPose) ?vp.types.Pose {
        if (std.meta.eql(p, std.mem.zeroes(c.VpPose))) return null;
        return .{ .opacity = 1 - p.fade, .x = p.x, .y = p.y, .scale = if (p.scale == 0) 1 else p.scale };
    }

    /// The look for `n`, shared with the frame's earlier elements that asked
    /// for the same one. `node_type` is null for a standard control, which
    /// starts from its own look.
    fn look(self: *App, a: Allocator, n: *const c.VpNode, node_type: ?vp.types.NodeType, from: *const Look) !*const Look {
        for ([_]f32{ n.scroll_top, n.scroll_left }) |v| if (!std.math.isFinite(v) or v < 0 or v > 1e7) return error.InvalidSize;
        const key = Style.of(n, node_type, from);
        if (node_type == null and key.plain()) return from;
        const slot = &self.looks[@intCast(key.hash() % self.looks.len)];
        if (slot.*) |known| if (known.style.eql(&key)) return known.look;
        const made = try a.create(Look);
        made.* = from.*;
        if (node_type) |t| baseStyle(n, t, made);
        try style(a, n, made);
        var kept = key;
        for (&kept.colors) |*color| color.* = if (color.*) |v| try a.dupe(u8, v) else null;
        slot.* = .{ .style = kept, .look = made };
        return made;
    }

    fn dress(self: *App, a: Allocator, n: *const c.VpNode, node_type: ?vp.types.NodeType, node: *vp.types.RenderNode) !void {
        if (node_type) |t| try own(a, n, t, &node.props) else try adjust(a, n, &node.props);
        node.look = try self.look(a, n, node_type, node.look);
        if (n.collection != null or n.rule_count != 0 or n.content_width != 0 or n.content_height != 0 or n.place != null or n.layer != 0 or n.motion != null or n.shape != null) try rare(a, n, try node.editExtra());
    }

    fn numberChildren(self: *App, children: []VNode) !void {
        for (children) |*child| {
            child.id = self.next;
            self.next = std.math.add(u32, self.next, 1) catch return error.TooManyElements;
            try self.numberChildren(child.children);
        }
    }

    fn present(self: *App, out: *Presentation) !void {
        _ = self.scratch.reset(.retain_capacity);
        if (self.components) {
            self.host.frame = (try self.getFrame()).*;
            _ = try self.host.finish();
        }
        if (self.components and self.host.same) {
            out.* = std.mem.zeroes(Presentation);
            out.same = 1;
            return;
        }
        var f = (try self.getFrame()).*;
        f.arena = self.scratch.allocator();
        try f.router(0).reconcile();
        const scene = try f.drawList(self.scale);
        const state = if (self.components) try self.host.state(f.arena, &f) else try std.json.Stringify.valueAlloc(f.arena, .{ .ui = try f.snapshot(), .cursor = f.router(0).cursor().name(), .issues = f.issues.items }, .{});
        out.* = .{ .scene = scene, .state = bytes(state), .data = bytes(self.host.files.data.items) };
    }
};

fn statesOf(flags: u32) []const []const u8 {
    return vp.ui.states(.{
        .selected = flags & c.VP_SELECTED != 0,
        .disabled = flags & c.VP_DISABLED != 0,
        .invalid = flags & c.VP_INVALID != 0,
        .@"read-only" = flags & c.VP_READ_ONLY != 0,
        .checked = flags & c.VP_CHECKED != 0,
        .expanded = flags & c.VP_EXPANDED != 0,
    });
}

/// A literal color, or "@name" for one that follows the theme and state.
fn paintColor(a: Allocator, ptr: [*c]const u8) !?vp.types.ColorRef {
    const name = try copy(a, ptr) orelse return null;
    if (name.len == 0 or name[0] != '@') return .{ .literal = name };
    if (std.meta.stringToEnum(vp.controls.Style, name[1..])) |style| return (Controls{ .arena = a }).color(style);
    if (std.meta.stringToEnum(Token, name[1..])) |token| return .token(token);
    return error.UnknownColor;
}

fn copy(a: Allocator, ptr: [*c]const u8) !?[]const u8 {
    if (ptr == null) return null;
    const s = std.mem.span(ptr);
    if (!std.unicode.utf8ValidateSlice(s)) return error.InvalidUtf8;
    return try a.dupe(u8, s);
}

fn bytes(s: []const u8) c.VpBytes {
    return .{ .ptr = s.ptr, .len = s.len };
}

fn slice(s: c.VpBytes) ![]const u8 {
    if (s.len == 0) return "";
    if (s.ptr == null or !std.unicode.utf8ValidateSlice(s.ptr[0..s.len])) return error.InvalidUtf8;
    return s.ptr[0..s.len];
}

fn bounds(r: c.VpRect) !vp.ComputedLayout {
    for ([_]f32{ r.x, r.y, r.width, r.height }) |v| if (!std.math.isFinite(v) or @abs(v) > 1e7) return error.InvalidSize;
    if (r.width < 0 or r.height < 0) return error.InvalidSize;
    return .{ .x = r.x, .y = r.y, .width = r.width, .height = r.height };
}

export fn vp_ui_new(version: u32, text: ?*const vp.shared_text.Table) ?*App {
    if (version != c.VP_ABI_VERSION) return null;
    const app = alloc.create(App) catch return null;
    const host = vp.ui.Host.init(alloc) catch {
        alloc.destroy(app);
        return null;
    };
    app.* = .{ .host = host };
    app.host.files.able = true;
    if (text) |table| {
        app.table = table.*;
        app.stack = app.table.?.asTextStack();
    }
    return app;
}

export fn vp_picture(app: *App, id: u32, width: u32, height: u32, pixels: [*c]const u8) i32 {
    const all = &app.host.viewer.pictures;
    if (pixels == null) {
        all.remove(id);
        return 0;
    }
    const size = std.math.mul(usize, @as(usize, width) * 4, height) catch return app.fail(error.InvalidSize);
    all.set(id, width, height, pixels[0..size]) catch |err| return app.fail(err);
    return 0;
}

export fn vp_effect(app: *App, id: u32, source: [*c]const u8) i32 {
    const all = &app.host.viewer.effects;
    if (source == null) {
        all.remove(id);
        return 0;
    }
    all.set(id, std.mem.span(source)) catch |err| return app.fail(err);
    return 0;
}

export fn vp_ui_free(maybe: ?*App) void {
    const app = maybe orelse return;
    app.host.deinit();
    app.arena.deinit();
    app.scratch.deinit();
    app.keys.deinit();
    app.names.deinit(alloc);
    app.names_memory.deinit();
    alloc.destroy(app);
}

export fn vp_ui_error(app: *const App) [*:0]const u8 {
    return app.last;
}

export fn vp_ui_layout(app: *App, ptr: ?[*]const c.VpNode, count: usize, width: f32, height: f32, scale: f32, dark: u32) i32 {
    if (ptr == null or count == 0 or count > 1_000_000) return app.fail(error.InvalidTree);
    _ = bounds(.{ .x = 0, .y = 0, .width = width, .height = height }) catch |err| return app.fail(err);
    if (!std.math.isFinite(scale) or scale <= 0 or scale > 16) return app.fail(error.InvalidScale);
    app.frame = null;
    _ = app.arena.reset(.retain_capacity);
    app.next = SPECIAL;
    app.components = false;
    app.scale = scale;
    app.host.viewer.setDark(dark != 0) catch |err| return app.fail(err);
    app.frame = app.host.viewer.begin(app.arena.allocator(), if (app.stack) |*s| s else null, width, height);
    const root = app.build(ptr.?[0..count]) catch |err| return app.fail(err);
    app.frame.?.layoutRoot(root) catch |err| return app.fail(err);
    return 0;
}

export fn vp_ui_overlay(app: *App, ptr: ?[*]const c.VpNode, count: usize, box: c.VpRect, modal: u32) i32 {
    if (ptr == null or count == 0 or count > 1_000_000) return app.fail(error.InvalidTree);
    const rect = bounds(box) catch |err| return app.fail(err);
    const frame = app.getFrame() catch |err| return app.fail(err);
    const root = app.build(ptr.?[0..count]) catch |err| return app.fail(err);
    frame.overlay(root, rect, modal != 0) catch |err| return app.fail(err);
    return 0;
}

export fn vp_ui_bounds(app: *const App, id: u32, out: *c.VpRect) i32 {
    const frame = if (app.frame) |*f| f else return -1;
    const r = frame.bounds(id) orelse return -1;
    out.* = .{ .x = r.x, .y = r.y, .width = r.width, .height = r.height };
    return 0;
}

export fn vp_ui_draw(app: *App, id: u32, box: c.VpRect, tint: [*c]const u8, label: [*c]const u8, size: f32) i32 {
    if (app.drawn()) return 0;
    const frame = app.getFrame() catch |err| return app.fail(err);
    const area = vp.Surface.get(&frame.tree, id) orelse return app.fail(error.UnknownSurface);
    const rect = bounds(box) catch |err| return app.fail(err);
    if (!std.math.isFinite(size) or size < 0) return app.fail(error.InvalidSize);
    const color = (paintColor(frame.arena, tint) catch |err| return app.fail(err)) orelse return app.fail(error.MissingColor);
    const value = copy(frame.arena, label) catch |err| return app.fail(err);
    if (value) |content| {
        area.draw(.text, rect, .{ .content = content, .color = color, .size = if (size > 0) size else null }) catch |err| return app.fail(err);
    } else {
        area.draw(.box, rect, .{ .background = color, .border_radius = size }) catch |err| return app.fail(err);
    }
    return 0;
}

fn addObject(app: *App, id: u32, box: c.VpRect, n: *const c.VpNode) !void {
    const frame = try app.getFrame();
    const a = frame.arena;
    const area = vp.Surface.get(&frame.tree, id) orelse return error.UnknownSurface;
    if (n.id == 0 or n.id >= SPECIAL) return error.InvalidId;
    var states: std.ArrayList([]const u8) = .empty;
    inline for (.{ c.VP_SELECTED, c.VP_DISABLED, c.VP_CHECKED }, .{ "selected", "disabled", "checked" }) |flag, name| {
        if (n.flags & flag != 0) try states.append(a, name);
    }
    try area.object(n.id, try bounds(box), .{
        .name = (try copy(a, n.label)) orelse return error.MissingName,
        .description = try copy(a, n.description),
        .action = try copy(a, n.action),
        .states = states.items,
        .role = switch (n.kind) {
            c.VP_SURFACE => .img,
            c.VP_BUTTON => .button,
            c.VP_CHECKBOX => .checkbox,
            c.VP_OPTION => .option,
            c.VP_HEADING => .heading,
            else => return error.InvalidRole,
        },
        .toggle = n.flags & c.VP_TOGGLE != 0,
        .tab_index = if (n.flags & c.VP_SKIP_TAB != 0) -1 else null,
        .hit_test = n.flags & c.VP_PRECISE_HIT == 0,
    });
}

export fn vp_ui_object(app: *App, id: u32, box: c.VpRect, n: ?*const c.VpNode) i32 {
    if (app.drawn()) return 0;
    addObject(app, id, box, n orelse return app.fail(error.InvalidNode)) catch |err| return app.fail(err);
    return 0;
}

export fn vp_ui_line(app: *App, id: u32, x0: f32, y0: f32, x1: f32, y1: f32, width: f32, tint: [*c]const u8) i32 {
    if (app.drawn()) return 0;
    const frame = app.getFrame() catch |err| return app.fail(err);
    const area = vp.Surface.get(&frame.tree, id) orelse return app.fail(error.UnknownSurface);
    const color = (paintColor(frame.arena, tint) catch |err| return app.fail(err)) orelse return app.fail(error.MissingColor);
    area.line(.{ x0, y0 }, .{ x1, y1 }, width, color) catch |err| return app.fail(err);
    return 0;
}

export fn vp_ui_frame(app: *App, out: *Presentation) i32 {
    app.present(out) catch |err| return app.fail(err);
    return 0;
}

fn translate(app: *App, e: *const c.VpEvent) !vp.ui.Event {
    return app.host.read(.{ .kind = try slice(e.kind), .text = try slice(e.text), .x = e.x, .y = e.y, .target = e.target, .modifiers = e.modifiers, .a = e.a, .b = e.b, .dx = e.dx, .dy = e.dy, .zoom = e.zoom, .data = if (e.data.len == 0) "" else e.data.ptr[0..e.data.len] });
}

fn event(app: *App, e: *const c.VpEvent) !vp.interaction.Result {
    const f = try app.getFrame();
    return switch (try translate(app, e)) {
        .none, .frame => .{ .handled = std.mem.eql(u8, try slice(e.kind), "blink") },
        .input => |ev| try f.router(0).dispatch(ev),
        .scroll, .menu, .button, .pinch => .{},
        .active => |on| if (on) .{} else try f.router(0).dispatch(.deactivate),
        .action, .file, .close => error.UnknownEvent,
    };
}

export fn vp_ui_event(app: *App, e: *const c.VpEvent, out: *c.VpResult) i32 {
    const result = event(app, e) catch |err| return app.fail(err);
    const index = &app.frame.?.tree.node_index;
    const adjusted = if (result.adjusted) |v| v.id else 0;
    const action = if (index.get(result.activated orelse adjusted)) |n| n.props.action orelse "" else "";
    const value = if (index.get(result.edited orelse result.submitted orelse 0)) |n| n.props.value orelse "" else "";
    out.* = .{
        .handled = @intFromBool(result.handled),
        .activated = result.activated orelse 0,
        .edited = result.edited orelse 0,
        .submitted = result.submitted orelse 0,
        .adjusted = adjusted,
        .number = if (result.adjusted) |v| v.value else 0,
        .focus = app.host.viewer.core.focus_node orelse 0,
        .action = bytes(action),
        .value = bytes(value),
    };
    return 0;
}

// ── Components ───────────────────────────────────────────────────────

const widgets = vp.widgets;
const forms = vp.forms;

export fn vp_begin(app: *App, e: ?*const c.VpEvent, width: f32, height: f32, scale: f32, dark: u32) i32 {
    startBuild(app, e, width, height, scale, dark) catch |err| return app.fail(err);
    return 0;
}

fn startBuild(app: *App, e: ?*const c.VpEvent, width: f32, height: f32, scale: f32, dark: u32) !void {
    _ = try bounds(.{ .x = 0, .y = 0, .width = width, .height = height });
    if (!std.math.isFinite(scale) or scale <= 0 or scale > 16) return error.InvalidScale;
    // Drawing on surfaces may have grown this copy of the frame.
    if (app.frame) |f| app.host.frame = f;
    app.building = null;
    app.components = true;
    app.scale = scale;
    const ev: vp.ui.Event = if (e == null or app.host.frame == null) .none else try translate(app, e.?);
    try app.host.viewer.setDark(dark != 0);
    const time: ?f64 = if (e) |v| (if (v.time > 0 and std.math.isFinite(v.time)) v.time else null) else null;
    try app.host.begin(.{
        .width = width,
        .height = height,
        .stack = if (app.stack) |*s| s else null,
        .time = time,
        .still = if (e) |v| v.less_motion != 0 else false,
        .main = if (e) |v| (if (v.command_key != 0) .command else .control) else .control,
    }, ev);
}

/// 1 while there is something to build, 0 once the frame is ready.
export fn vp_next(app: *App) i32 {
    app.building = null;
    const ui = app.host.next() catch |err| return app.fail(err);
    app.building = ui;
    // They are in the frame's memory, which starts afresh.
    app.looks = @splat(null);
    if (ui) |u| {
        u.look(u.root).background = .token(Token.surface);
        if (app.style_set) u.style = &app.look_of;
    } else app.frame = app.host.frame;
    return @intFromBool(ui != null);
}

export fn vp_handled(app: *const App) i32 {
    return @intFromBool(app.host.handled);
}

fn build(app: *App) ?*vp.ui.Ui {
    if (app.building == null) _ = app.fail(error.NotBuilding);
    return app.building;
}

fn str(ui: *vp.ui.Ui, ptr: [*c]const u8) []const u8 {
    return (copy(ui.arena, ptr) catch |err| {
        ui.fail(err);
        return "";
    }) orelse "";
}

fn keyOf(ptr: [*c]const u8) ?[]const u8 {
    return if (ptr == null) null else std.mem.span(ptr);
}

fn place(app: *App, key: [*c]const u8, n: ?*const c.VpNode, open: bool) u32 {
    const ui = build(app) orelse return 0;
    if (n) |it| ui.lifted = ui.lifted or it.place != null or it.layer != 0;
    var spec = (n orelse {
        ui.fail(error.InvalidNode);
        return 0;
    }).*;
    // A splitter measures itself against the element it is in.
    spec.parent = if (ui.parent()) |p| p.id else 0;
    if (App.simple(spec.kind)) |node_type| {
        const node = if (open) ui.begin(keyOf(key), node_type, .{}) else ui.add(keyOf(key), node_type, .{});
        app.dress(ui.arena, &spec, node_type, node) catch |err| ui.fail(err);
        return node.id;
    }
    if (!open and (spec.kind == c.VP_BUTTON or spec.kind == c.VP_CHECKBOX)) {
        const disabled = spec.flags & c.VP_DISABLED != 0;
        const node = if (spec.kind == c.VP_BUTTON) widgets.buttonNode(ui, keyOf(key), .{
            .label = str(ui, spec.label),
            .primary = spec.flags & c.VP_PRIMARY != 0,
            .selected = spec.flags & c.VP_SELECTED != 0,
            .disabled = disabled,
        }) else widgets.checkboxNode(ui, keyOf(key), .{
            .label = str(ui, spec.label),
            .checked = spec.flags & c.VP_CHECKED != 0,
            .disabled = disabled,
        });
        node.props.states = statesOf(spec.flags);
        app.dress(ui.arena, &spec, null, node) catch |err| ui.fail(err);
        return node.id;
    }
    const v = app.makeNode(ui.arena, &spec) catch |err| blk: {
        ui.fail(err);
        break :blk VNode{ .id = 0, .node_type = .box, .props = .{}, .children = &.{} };
    };
    return (if (open) ui.beginWith(keyOf(key), v) else ui.put(keyOf(key), v)).id;
}

export fn vp_add(app: *App, key: [*c]const u8, n: ?*const c.VpNode) u32 {
    return place(app, key, n, false);
}

export fn vp_open(app: *App, key: [*c]const u8, n: ?*const c.VpNode) u32 {
    return place(app, key, n, true);
}

export fn vp_close(app: *App) void {
    if (build(app)) |ui| ui.end();
}

export fn vp_group(app: *App, key: u64) void {
    if (build(app)) |ui| ui.group(key);
}

export fn vp_clicked(app: *App, id: u32) i32 {
    const ui = build(app) orelse return 0;
    return @intFromBool(id != 0 and ui.chosen(id));
}

fn nodeOf(app: *App, id: u32) ?struct { *vp.ui.Ui, *const vp.RenderNode } {
    const ui = build(app) orelse return null;
    return .{ ui, ui.index.get(id) orelse return null };
}

export fn vp_edited(app: *App, id: u32, out: *c.VpBytes) i32 {
    const ui, const node = nodeOf(app, id) orelse return 0;
    out.* = bytes(ui.edited(node) orelse return 0);
    return 1;
}

export fn vp_submitted(app: *App, id: u32) i32 {
    const ui, const node = nodeOf(app, id) orelse return 0;
    return @intFromBool(ui.submitted(node));
}

export fn vp_adjusted(app: *App, id: u32, out: *f32) i32 {
    const ui, const node = nodeOf(app, id) orelse return 0;
    out.* = ui.adjusted(node) orelse return 0;
    return 1;
}

export fn vp_pressed(app: *App, id: u32, name: [*c]const u8) i32 {
    const ui, const node = nodeOf(app, id) orelse return 0;
    return @intFromBool(ui.pressed(node, keyOf(name) orelse return 0));
}

export fn vp_shortcut(app: *App, keys: [*c]const u8) i32 {
    const ui = build(app) orelse return 0;
    return @intFromBool(ui.shortcut(keyOf(keys) orelse return 0));
}

export fn vp_command(app: *App, name: [*c]const u8, keys: [*c]const u8) i32 {
    const ui = build(app) orelse return 0;
    return @intFromBool(ui.command(str(ui, name), if (keys == null) null else str(ui, keys)));
}

export fn vp_set_keys(app: *App, text: [*c]const u8) i32 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    var line: usize = 0;
    const layers = readKeys(arena.allocator(), if (text == null) "" else std.mem.span(text), &line) catch {
        arena.deinit();
        return std.math.cast(i32, @max(1, line)) orelse 1;
    };
    app.keys.deinit();
    app.keys = arena;
    app.host.keys.layers = layers;
    return 0;
}

fn readKeys(a: std.mem.Allocator, text: []const u8, line: *usize) ![]const []const vp.keys.Binding {
    const layers = try a.alloc([]const vp.keys.Binding, 1);
    layers[0] = try vp.keys.parse(a, try a.dupe(u8, text), line);
    return layers;
}

export fn vp_focus(app: *App, id: u32) void {
    const ui, const node = nodeOf(app, id) orelse return;
    ui.focus(node);
}

export fn vp_keystroke(app: *App, id: u32, out: *c.VpKeystroke) i32 {
    const ui, const node = nodeOf(app, id) orelse return 0;
    const typed = ui.keystroke(node) orelse return 0;
    out.* = .{
        .key = bytes(typed.key),
        .text = bytes(typed.text),
        .plain = typed.plain,
        .modifiers = typed.modifiers,
        .released = @intFromBool(typed.phase == .release),
        .repeated = @intFromBool(typed.phase == .repeat),
        .pasted = @intFromBool(typed.pasted),
    };
    return 1;
}

export fn vp_caret(app: *App, at: c.VpRect) void {
    app.host.caret = .{ .x = at.x, .y = at.y, .width = at.width, .height = at.height };
}

export fn vp_copy(app: *App, text: [*c]const u8, size: usize) void {
    const ui = build(app) orelse return;
    if (text != null) ui.copy(text[0..size]);
}

export fn vp_paste(app: *App) void {
    const ui = build(app) orelse return;
    ui.paste();
}

export fn vp_composed(app: *App, id: u32) c.VpBytes {
    const ui, const node = nodeOf(app, id) orelse return bytes("");
    return bytes(ui.composed(node));
}

export fn vp_other_button(app: *App, id: u32, at: *[2]f32, down: *i32) i32 {
    const ui, const node = nodeOf(app, id) orelse return 0;
    const b = ui.otherButton(node) orelse return 0;
    at.* = b.at;
    down.* = @intFromBool(b.down);
    return if (b.which == .middle) 2 else 3;
}

export fn vp_open_link(app: *App, address: [*c]const u8, size: usize) void {
    const ui = build(app) orelse return;
    if (address != null) ui.openLink(address[0..size]);
}

export fn vp_notify(app: *App, title: [*c]const u8, content: [*c]const u8) void {
    const ui = build(app) orelse return;
    if (title != null and content != null) ui.notify(std.mem.span(title), std.mem.span(content));
}

export fn vp_window_title(app: *App, title: [*c]const u8) void {
    const ui = build(app) orelse return;
    if (title != null) ui.windowTitle(std.mem.span(title));
}

export fn vp_fullscreen(app: *App) void {
    const ui = build(app) orelse return;
    ui.fullscreen();
}

export fn vp_hovered(app: *App, id: u32) i32 {
    const ui, const node = nodeOf(app, id) orelse return 0;
    return @intFromBool(ui.hovered(node));
}

export fn vp_pointer_in(app: *App, id: u32, at: *[2]f32) i32 {
    const ui, const node = nodeOf(app, id) orelse return 0;
    at.* = ui.pointerIn(node) orelse return 0;
    return 1;
}

export fn vp_dragged(app: *App, id: u32, by: *[2]f32) i32 {
    const ui, const node = nodeOf(app, id) orelse return 0;
    by.* = ui.dragged(node) orelse return 0;
    return 1;
}

comptime {
    std.debug.assert(@sizeOf(c.VpPoint) == @sizeOf(vp.ui.Trail.Point) and @offsetOf(c.VpPoint, "time") == @offsetOf(vp.ui.Trail.Point, "time"));
}

export fn vp_stroke(app: *App, id: u32, rate: f32, points: *?[*]const c.VpPoint) usize {
    points.* = null;
    const ui, const node = nodeOf(app, id) orelse return 0;
    const all = ui.stroke(node, .{ .rate = if (std.math.isFinite(rate)) rate else 0 });
    points.* = @ptrCast(all.ptr);
    return all.len;
}

export fn vp_dismissed(app: *App, id: u32) i32 {
    const ui, const node = nodeOf(app, id) orelse return 0;
    return @intFromBool(ui.dismissed(node));
}

export fn vp_wheel(app: *App, id: u32, by: *[2]f32) i32 {
    const ui = build(app) orelse return 0;
    by.* = ui.wheel(ui.index.get(id) orelse return 0) orelse return 0;
    return 1;
}

export fn vp_pinched(app: *App, id: u32, out: *c.VpPinch) i32 {
    const ui = build(app) orelse return 0;
    const p = ui.pinched(ui.index.get(id) orelse return 0) orelse return 0;
    out.* = .{ .x = p.at[0], .y = p.at[1], .dx = p.by[0], .dy = p.by[1], .zoom = p.zoom };
    return 1;
}

export fn vp_wake(app: *App, after: f64) void {
    if (build(app)) |ui| ui.wake(after);
}

export fn vp_shape_svg(app: *App, d: [*c]const u8, width: f32, height: f32) ?*const c.VpShape {
    const ui = build(app) orelse return null;
    var path = ui.outline();
    path.svg(std.mem.span(d orelse return null));
    return shapeOf(ui, &path, width, height);
}

export fn vp_shape_smooth(app: *App, xy: [*c]const f32, count: usize, closed: u32) ?*const c.VpShape {
    const ui = build(app) orelse return null;
    var path = ui.outline();
    if (count > 0) path.smooth(@as([*]const [2]f32, @ptrCast(xy))[0..count], closed != 0);
    return shapeOf(ui, &path, 0, 0);
}

fn shapeOf(ui: *vp.ui.Ui, path: *const vp.Path, width: f32, height: f32) ?*const c.VpShape {
    const s = path.done(.{ width, height }) catch |err| {
        if (err != error.InvalidPath) ui.fail(err);
        return null;
    };
    const out = ui.arena.create(c.VpShape) catch |err| {
        ui.fail(err);
        return null;
    };
    out.* = .{ .points = s.points.ptr, .steps = @ptrCast(s.steps.ptr), .point_count = s.points.len / 2, .step_count = s.steps.len, .width = width, .height = height };
    return out;
}

export fn vp_opener(app: *App) u32 {
    const ui = build(app) orelse return 0;
    return ui.opener() orelse 0;
}

export fn vp_animate(app: *App, key: [*c]const u8, target: f32, duration: f32) f32 {
    const ui = build(app) orelse return target;
    return ui.animate(keyOf(key), target, .{ .duration = duration, .easing = .spring });
}

export fn vp_state(app: *App, key: [*c]const u8, size: usize) ?*anyopaque {
    const ui = build(app) orelse return null;
    const m = ui.memory(keyOf(key), size, null) catch |err| {
        ui.fail(err);
        return null;
    };
    return m.data.ptr;
}

export fn vp_object_id(app: *App, surface: u32, number_: u64) u32 {
    return app.host.objectId(surface, number_) catch 0;
}

export fn vp_tabs(app: *App, key: [*c]const u8, name: [*c]const u8, labels: ?[*]const [*c]const u8, count: usize, selected: usize) usize {
    const ui = build(app) orelse return selected;
    return widgets.tabs(ui, keyOf(key), str(ui, name), strings(ui, labels, count), selected) orelse selected;
}

fn strings(ui: *vp.ui.Ui, list: ?[*]const [*c]const u8, count: usize) []const []const u8 {
    const out = ui.arena.alloc([]const u8, if (list == null) 0 else count) catch |err| {
        ui.fail(err);
        return &.{};
    };
    for (out, 0..) |*s, i| s.* = str(ui, list.?[i]);
    return out;
}

export fn vp_select(app: *App, key: [*c]const u8, name: [*c]const u8, labels: ?[*]const [*c]const u8, count: usize, selected: usize) usize {
    const ui = build(app) orelse return selected;
    return widgets.select(ui, keyOf(key), .{ .name = str(ui, name), .labels = strings(ui, labels, count), .selected = selected }) orelse selected;
}

fn menuItems(ui: *vp.ui.Ui, items: ?[*]const c.VpItem, count: usize, depth: u8) []const widgets.Item {
    if (depth > 8) {
        ui.fail(error.TreeTooDeep);
        return &.{};
    }
    const from = items orelse return &.{};
    const list = ui.arena.alloc(widgets.Item, count) catch |err| {
        ui.fail(err);
        return &.{};
    };
    for (list, from[0..count]) |*item, given| item.* = .{
        .label = str(ui, given.label),
        .shortcut = if (given.shortcut != null) str(ui, given.shortcut) else null,
        .action = if (given.action != null) str(ui, given.action) else null,
        .disabled = given.disabled != 0,
        .apart = given.apart != 0,
        .items = menuItems(ui, given.items, given.count, depth + 1),
    };
    return list;
}

export fn vp_menu(app: *App, key: [*c]const u8, label: [*c]const u8, items: ?[*]const c.VpItem, count: usize) usize {
    const ui = build(app) orelse return NONE;
    return widgets.menu(ui, keyOf(key), .{ .label = str(ui, label) }, menuItems(ui, items, count, 0)) orelse NONE;
}

export fn vp_context_menu(app: *App, id: u32, name: [*c]const u8, items: ?[*]const c.VpItem, count: usize) usize {
    const ui, const node = nodeOf(app, id) orelse return NONE;
    return widgets.contextMenu(ui, node, str(ui, name), menuItems(ui, items, count, 0)) orelse NONE;
}

export fn vp_dialog(app: *App, key: [*c]const u8, title: [*c]const u8, width: f32) u32 {
    const ui = build(app) orelse return 0;
    if (!std.math.isFinite(width) or width < 0) ui.fail(error.InvalidSize);
    return widgets.dialog(ui, keyOf(key), str(ui, title), width).id;
}

export fn vp_radio(app: *App, key: [*c]const u8, name: [*c]const u8, labels: ?[*]const [*c]const u8, count: usize, selected: usize, disabled: u32) usize {
    const ui = build(app) orelse return selected;
    return widgets.radio(ui, keyOf(key), .{ .name = str(ui, name), .labels = strings(ui, labels, count), .selected = selected, .disabled = disabled != 0 }) orelse selected;
}

export fn vp_slider(app: *App, key: [*c]const u8, name: [*c]const u8, value: f64, min: f64, max: f64, step: f64, words: [*c]const u8) f64 {
    const ui = build(app) orelse return value;
    return widgets.slider(ui, keyOf(key), .{ .name = str(ui, name), .value = @floatCast(value), .min = @floatCast(min), .max = @floatCast(max), .step = @floatCast(step), .label = str(ui, words) }) orelse value;
}

export fn vp_color(app: *App, key: [*c]const u8, name: [*c]const u8, rgba: u32, alpha: u32, disabled: u32) u32 {
    const ui = build(app) orelse return rgba;
    var value: [4]u8 = undefined;
    std.mem.writeInt(u32, &value, rgba, .big);
    const next = forms.color(ui, keyOf(key), .{ .name = str(ui, name), .value = value, .alpha = alpha != 0, .disabled = disabled != 0 }) orelse return rgba;
    return std.mem.readInt(u32, &next, .big);
}

export fn vp_number_as(app: *App, key: [*c]const u8, number: *const c.VpNumber) f64 {
    const ui = build(app) orelse return number.value;
    return widgets.number(ui, keyOf(key), numberOf(ui, number)) orelse number.value;
}

fn numberOf(ui: *vp.ui.Ui, number: *const c.VpNumber) widgets.Number {
    const n = number.*;
    const free = n.min == n.max;
    return .{
        .name = str(ui, n.name),
        .value = n.value,
        .min = if (free) -std.math.inf(f64) else n.min,
        .max = if (free) std.math.inf(f64) else n.max,
        .step = n.step,
        .steps = n.step != 0,
        .decimals = @intCast(@min(n.decimals, 12)),
        .placeholder = str(ui, n.placeholder),
        .disabled = n.disabled != 0,
        .format = if (n.format != null) formatOf(ui, n.format) else if (n.unit != null) unit: {
            const kept = ui.arena.create(Unit) catch |err| {
                ui.fail(err);
                break :unit null;
            };
            kept.* = .{ .name = str(ui, n.unit), .decimals = @intCast(@min(n.decimals, 12)) };
            break :unit .{ .context = kept, .write = Unit.write, .read = Unit.read };
        } else null,
    };
}

const Unit = struct {
    name: []const u8,
    decimals: u8,

    fn write(context: ?*const anyopaque, buffer: []u8, value: f64) []const u8 {
        const u: *const Unit = @ptrCast(@alignCast(context));
        return widgets.Format.withUnit(buffer, value, u.name, u.decimals);
    }

    fn read(context: ?*const anyopaque, text: []const u8) ?f64 {
        const u: *const Unit = @ptrCast(@alignCast(context));
        return widgets.Format.readUnit(text, u.name);
    }
};

fn formatOf(ui: *vp.ui.Ui, f: *const c.VpFormat) widgets.Format {
    if (f == &vp_feet_inches) return .feet_inches;
    const Foreign = struct {
        fn write(context: ?*const anyopaque, buffer: []u8, value: f64) []const u8 {
            const own: *const c.VpFormat = @ptrCast(@alignCast(context));
            return buffer[0..@min(buffer.len, own.write.?(own.context, buffer.ptr, buffer.len, value))];
        }
        fn read(context: ?*const anyopaque, text: []const u8) ?f64 {
            const own: *const c.VpFormat = @ptrCast(@alignCast(context));
            var value: f64 = 0;
            return if (own.read.?(own.context, text.ptr, text.len, &value) != 0 and std.math.isFinite(value)) value else null;
        }
    };
    var out: widgets.Format = .{ .context = f, .write = Foreign.write, .read = Foreign.read, .input_mode = .text };
    if (f.write == null or f.read == null) {
        ui.fail(error.InvalidFormat);
        return .feet_inches;
    }
    if (f.problem != null) out.problem = str(ui, f.problem);
    return out;
}

/// Only its address counts, in `formatOf`. The functions are for apps that
/// want to show or read a length themselves.
export const vp_feet_inches: c.VpFormat = .{ .context = null, .write = writeFeet, .read = readFeet, .problem = null };

fn writeFeet(_: ?*const anyopaque, buffer: [*c]u8, size: usize, value: f64) callconv(.c) usize {
    const f: widgets.Format = .feet_inches;
    return f.write(null, buffer[0..size], value).len;
}

fn readFeet(_: ?*const anyopaque, text: [*c]const u8, len: usize, value: [*c]f64) callconv(.c) i32 {
    const f: widgets.Format = .feet_inches;
    value.* = f.read(null, text[0..len]) orelse return 0;
    return 1;
}

export fn vp_area(app: *App, key: [*c]const u8) ?*widgets.Area {
    const ui = build(app) orelse return null;
    return lasting(ui, widgets.area(ui, keyOf(key), 0));
}

export fn vp_area_end(area: ?*widgets.Area) void {
    if (area) |a| a.end();
}

fn lasting(ui: *vp.ui.Ui, value: anytype) ?*@TypeOf(value) {
    const kept = ui.arena.create(@TypeOf(value)) catch |err| {
        ui.fail(err);
        return null;
    };
    kept.* = value;
    return kept;
}

export fn vp_form(app: *App, key: [*c]const u8) ?*forms.Form {
    const ui = build(app) orelse return null;
    return lasting(ui, forms.begin(ui, keyOf(key)));
}

export fn vp_form_tabs(form: ?*forms.Form, name: [*c]const u8, labels: ?[*]const [*c]const u8, count: usize) void {
    if (form) |f| f.tabs(str(f.ui, name), strings(f.ui, labels, count));
}

export fn vp_form_page(form: ?*forms.Form, page: usize) i32 {
    return @intFromBool((form orelse return 0).page(page));
}

export fn vp_form_page_end(form: ?*forms.Form) void {
    if (form) |f| f.endPage();
}

export fn vp_form_row(form: ?*forms.Form, label: [*c]const u8, hint: [*c]const u8, disabled: u32) void {
    if (form) |f| f.row(str(f.ui, label), .{ .hint = str(f.ui, hint), .disabled = disabled != 0 });
}

export fn vp_form_flaw(form: ?*forms.Form, message: [*c]const u8) void {
    if (form) |f| f.flaw(str(f.ui, message));
}

export fn vp_form_row_end(form: ?*forms.Form) void {
    if (form) |f| f.endRow();
}

export fn vp_form_notice(form: ?*forms.Form, message: [*c]const u8) void {
    if (form) |f| f.notice(str(f.ui, message));
}

export fn vp_form_done(form: ?*forms.Form, ok: [*c]const u8, cancel: [*c]const u8) i32 {
    const f = form orelse return 0;
    return @intFromEnum(f.done(.{ .ok = str(f.ui, ok), .cancel = str(f.ui, cancel) }));
}

export fn vp_form_finish(form: ?*forms.Form, wanted: u32) i32 {
    return @intFromBool((form orelse return 0).finish(wanted != 0));
}

export fn vp_confirm(app: *App, key: [*c]const u8, title: [*c]const u8, message: [*c]const u8, ok: [*c]const u8, other: [*c]const u8, cancel: [*c]const u8) i32 {
    const ui = build(app) orelse return 0;
    return @intFromEnum(forms.confirm(ui, keyOf(key), .{ .title = str(ui, title), .message = str(ui, message), .ok = str(ui, ok), .other = str(ui, other), .cancel = str(ui, cancel) }));
}

fn fileKinds(ui: *vp.ui.Ui, o: *const c.VpFileOptions) ![]const vp.ui.files.Kind {
    if (o.kind_count == 0) return &.{};
    const kinds = try ui.arena.alloc(vp.ui.files.Kind, o.kind_count);
    for (kinds, o.kinds[0..o.kind_count]) |*to, from| {
        var extensions: std.ArrayList([]const u8) = .empty;
        var it = std.mem.tokenizeAny(u8, str(ui, from.extensions), ", .");
        while (it.next()) |e| try extensions.append(ui.arena, e);
        to.* = .{ .name = str(ui, from.name), .extensions = extensions.items };
    }
    return kinds;
}

export fn vp_open_file(app: *App, name: [*c]const u8, options: ?*const c.VpFileOptions) void {
    const ui = build(app) orelse return;
    const o = options orelse &std.mem.zeroes(c.VpFileOptions);
    ui.openFile(str(ui, name), .{ .title = str(ui, o.title), .kinds = fileKinds(ui, o) catch |err| return ui.fail(err), .many = o.many != 0, .unread = o.unread != 0 });
}

export fn vp_save_file(app: *App, name: [*c]const u8, data: [*c]const u8, size: usize, options: ?*const c.VpFileOptions) void {
    const ui = build(app) orelse return;
    const o = options orelse &std.mem.zeroes(c.VpFileOptions);
    ui.saveFile(str(ui, name), .{ .data = if (size == 0) "" else data[0..size], .title = str(ui, o.title), .kinds = fileKinds(ui, o) catch |err| return ui.fail(err), .name = str(ui, o.name), .place = str(ui, o.place), .ask = o.ask != 0 });
}

export fn vp_file_answer(app: *App, name: [*c]const u8, out: *c.VpFile) i32 {
    out.* = std.mem.zeroes(c.VpFile);
    const ui = build(app) orelse return c.VP_NO_ANSWER;
    fill(ui, name, out) catch |err| ui.fail(err);
    return if (out.problem != null) c.VP_FAILED else if (out.name != null) c.VP_FILE else if (out.last != 0) c.VP_CANCELED else c.VP_NO_ANSWER;
}

fn fill(ui: *vp.ui.Ui, name: [*c]const u8, out: *c.VpFile) !void {
    switch (ui.fileAnswer(str(ui, name)) orelse return) {
        .canceled => out.last = 1,
        .failed => |why| out.* = .{ .last = 1, .problem = try ui.arena.dupeZ(u8, why) },
        .file => |file| out.* = .{ .place = try ui.arena.dupeZ(u8, file.place), .name = try ui.arena.dupeZ(u8, file.name), .data = bytes(file.data), .last = @intFromBool(file.last) },
    }
}

export fn vp_style(app: *App, m: ?*const c.VpMeasures) i32 {
    if (app.building != null) return app.fail(error.Building);
    var b: vp.style.Basics = .{};
    if (m) |from| inline for (std.meta.fields(c.VpMeasures)) |f| {
        const v = @field(from, f.name);
        if (!std.math.isFinite(v) or v > 1e6) return app.fail(error.InvalidSize);
        if (v != 0) @field(b, f.name) = @max(0, v);
    };
    app.look_of = .make(b);
    app.style_set = true;
    return 0;
}

export fn vp_look(app: *App, part: u32, look: ?*const c.VpNode) i32 {
    if (app.building != null) return app.fail(error.Building);
    app.setLook(part, look orelse return app.fail(error.InvalidNode)) catch |err| return app.fail(err);
    return 0;
}

export fn vp_theme_color(app: *App, name: [*c]const u8, light: [*c]const u8, dark: [*c]const u8) i32 {
    app.setColor(name, .{ light, dark }) catch |err| return app.fail(err);
    return 0;
}

comptime {
    // The header names the same parts in the same order.
    @setEvalBranchQuota(20_000);
    for (std.enums.values(vp.style.Part)) |part| {
        var name = @tagName(part)[0..].*;
        for (&name) |*letter| letter.* = std.ascii.toUpper(letter.*);
        if (@field(c, "VP_PART_" ++ name) != @intFromEnum(part)) @compileError("not the same part: " ++ name);
    }
}

export fn vp_unsaved(app: *App) void {
    (build(app) orelse return).unsaved();
}

export fn vp_close_asked(app: *App) i32 {
    return @intFromBool((build(app) orelse return 0).closeAsked());
}

export fn vp_close_window(app: *App) void {
    (build(app) orelse return).close();
}

export fn vp_tooltip(app: *App, id: u32, text: [*c]const u8) void {
    const ui = build(app) orelse return;
    const node = ui.index.get(id) orelse return;
    widgets.tooltip(ui, node, str(ui, text));
}

export fn vp_number(app: *App, key: [*c]const u8, name: [*c]const u8, value: f64, min: f64, max: f64, step: f64, decimals: u32) f64 {
    const ui = build(app) orelse return value;
    return widgets.number(ui, keyOf(key), .{ .name = str(ui, name), .value = value, .min = min, .max = max, .step = step, .decimals = @intCast(@min(decimals, 12)) }) orelse value;
}

const NONE = std.math.maxInt(usize);

fn someOf(i: usize) ?usize {
    return if (i == NONE) null else i;
}

fn tableOf(t: *const c.VpTable) ?*vp.table.Table {
    return @ptrCast(@alignCast(t.state orelse return null));
}

export fn vp_table(app: *App, key: [*c]const u8, out: *c.VpTable) void {
    out.first = 0;
    out.end = 0;
    out.id = 0;
    out.shown = null;
    out.shown_count = 0;
    out.state = null;
    const ui = build(app) orelse return;
    const columns = ui.arena.alloc(vp.table.Column, out.column_count) catch |err| return ui.fail(err);
    for (columns, 0..) |*to, i| {
        const from = out.columns[i];
        to.* = .{
            .title = str(ui, from.title),
            .width = if (from.width > 0) .{ .fixed = from.width } else if (from.flex > 0) .{ .flex = from.flex } else .fit,
            .min = if (from.min > 0) from.min else 48,
            .end = from.flags & c.VP_COLUMN_RIGHT != 0,
            .hidden = from.flags & c.VP_COLUMN_HIDDEN != 0,
            .sorts = from.flags & c.VP_COLUMN_UNSORTED == 0,
        };
    }
    const outline: ?[]vp.table.Outline = if (out.outline == null) null else ui.arena.alloc(vp.table.Outline, out.count) catch |err| return ui.fail(err);
    if (outline) |all| for (all, out.outline[0..out.count]) |*to, from| {
        to.* = .{ .level = std.math.lossyCast(u16, from.level), .branch = from.branch != 0, .open = from.open != 0 };
    };
    const t = vp.table.begin(ui, keyOf(key), .{
        .name = str(ui, out.name),
        .outline = outline,
        .columns = columns,
        .count = out.count,
        .row_height = if (out.row_height > 0) out.row_height else 32,
        .sort = if (someOf(out.sort)) |i| .{ .column = i, .down = out.down != 0 } else null,
        .current = someOf(out.current),
        .multiple = out.multiple != 0,
        .empty = str(ui, out.empty),
        .menu = menuItems(ui, out.menu, out.menu_count, 0),
    });
    out.first = t.first;
    out.end = t.end;
    out.id = t.node.id;
    out.shown = t.shown.ptr;
    out.shown_count = t.shown.len;
    out.state = t;
}

export fn vp_table_row(table: *const c.VpTable, key: u64, index: usize, selected: u32) void {
    _ = (tableOf(table) orelse return).row(key, index, selected != 0);
}

export fn vp_table_row_end(table: *const c.VpTable) void {
    (tableOf(table) orelse return).endRow();
}

export fn vp_cell_text(table: *const c.VpTable, column: usize, text: [*c]const u8) void {
    const t = tableOf(table) orelse return;
    t.text(column, str(t.ui, text));
}

export fn vp_cell_edit(table: *const c.VpTable, column: usize, text: [*c]const u8) [*c]const u8 {
    const t = tableOf(table) orelse return text;
    const now = t.edit(column, str(t.ui, text)) orelse return text;
    return (t.ui.arena.dupeZ(u8, now) catch |err| {
        t.ui.fail(err);
        return text;
    }).ptr;
}

export fn vp_cell_number(table: *const c.VpTable, column: usize, number: *const c.VpNumber) f64 {
    const t = tableOf(table) orelse return number.value;
    return t.number(column, numberOf(t.ui, number)) orelse number.value;
}

export fn vp_cell(table: *const c.VpTable, column: usize) void {
    _ = (tableOf(table) orelse return).cell(column);
}

export fn vp_cell_end(table: *const c.VpTable) void {
    (tableOf(table) orelse return).endCell();
}

export fn vp_cell_editing(table: *const c.VpTable, column: usize) i32 {
    return @intFromBool((tableOf(table) orelse return 0).editing(column));
}

export fn vp_table_done(table: *const c.VpTable, out: *c.VpTableDone) void {
    out.* = .{ .sort = NONE, .command = NONE, .open = NONE, .resized = NONE, .branch = NONE };
    const did = (tableOf(table) orelse return).done();
    if (did.sort) |s| {
        out.sort = s.column;
        out.down = @intFromBool(s.down);
    }
    if (did.pick) |p| {
        out.pick = 1;
        out.toggle = @intFromBool(p.toggle);
        out.first = p.first;
        out.last = p.last;
        out.at = p.at;
    }
    if (did.command) |i| out.command = i;
    if (did.open) |i| out.open = i;
    if (did.resized) |r| {
        out.resized = r.column;
        out.width = r.width;
    }
    if (did.branch) |b| {
        out.branch = b.row;
        out.branch_open = @intFromBool(b.open);
    }
}

export fn vp_list(app: *App, key: [*c]const u8, out: *c.VpList) void {
    out.first = 0;
    out.end = 0;
    out.id = 0;
    out.rows = null;
    const ui = build(app) orelse return;
    const rows = ui.arena.create(widgets.Rows) catch |err| return ui.fail(err);
    rows.* = widgets.list(ui, keyOf(key), .{ .name = str(ui, out.name), .count = out.count, .row_height = out.row_height });
    out.first = rows.first;
    out.end = rows.end;
    out.id = rows.node.id;
    out.rows = rows;
}

export fn vp_list_row(app: *App, list: *const c.VpList, key: u64, index: usize) u32 {
    _ = build(app) orelse return 0;
    const rows: *const widgets.Rows = @ptrCast(@alignCast(list.rows orelse return 0));
    return rows.row(key, index).id;
}

export fn vp_list_close(app: *App, list: *const c.VpList) void {
    _ = build(app) orelse return;
    const rows: *const widgets.Rows = @ptrCast(@alignCast(list.rows orelse return));
    rows.close();
}
