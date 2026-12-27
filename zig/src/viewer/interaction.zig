//! Tree-aware input. The viewer owns focus, text and pointer capture.
//! Cell delivery remains in ViewerCore. Embedded apps can consume the
//! same result synchronously, without subscribing or translating keys.
const std = @import("std");
const types = @import("../core/types.zig");
const layout = @import("layout.zig");
const core_mod = @import("viewer_core.zig");
const editing = @import("editor.zig");
const field = @import("field.zig");
const Node = types.RenderNode;
const Mod = types.Modifiers;
const TextStack = @import("text_stack.zig").TextStack;

pub const Event = union(enum) {
    input: types.InputEvent,
    /// Replace the current selection. For an IME this is the final text.
    text: struct { value: []const u8, source: types.TextSource = .keyboard },
    /// Transient replacement, never delivered to an app. Empty cancels.
    preedit: struct { value: []const u8, caret: ?usize = null },
    /// Host selection and replacement use UTF-8 byte offsets.
    selection: editing.Selection,
    replace: struct { value: []const u8, selection: editing.Selection, source: types.TextSource = .autocomplete },
    adjust: struct { id: u32, value: f32 },
    cut,
    cancel_pointer,
    /// The window lost the keyboard. Focus stays for when it returns.
    deactivate,
};

pub const Result = struct {
    handled: bool = false,
    activated: ?u32 = null,
    edited: ?u32 = null,
    submitted: ?u32 = null,
    adjusted: ?struct { id: u32, value: f32 } = null,

    fn activation(id: u32) Result {
        return .{ .handled = true, .activated = id };
    }
};

const handled: Result = .{ .handled = true };

/// The shape an element gives the pointer, unless its children do.
fn ownCursor(n: *const Node) ?types.Cursor {
    if (n.look.cursor) |c| return c;
    if (disabled(n)) return .default;
    if (n.node_type == .input) return .text;
    if (n.extra.range) |r| return if (r.split != null and r.split.?.stacked) .ns_resize else .ew_resize;
    return if (n.props.interactive == .clickable) .pointer else null;
}

fn cursorAt(root: ?*const Node, x: f32, y: f32) ?types.Cursor {
    const node = root orelse return null;
    const box = node.computed_layout orelse return null;
    if (node.flags().pass_through) return null;
    const over = touches(node, box, x, y);
    if (!over and (node.node_type == .scroll or node.node_type == .canvas)) return null;
    if (layout.scrollBarAt(node, x, y) != null) return .default;
    if (!disabled(node)) {
        var i = node.children.items.len;
        while (i > 0) {
            i -= 1;
            if (cursorAt(node.children.items[i], x, y)) |c| return c;
        }
    }
    return if (over) ownCursor(node) else null;
}

pub fn hasState(node: *const Node, state: []const u8) bool {
    for (node.props.states orelse &.{}) |name| {
        if (std.mem.eql(u8, name, state)) return true;
    }
    return false;
}

pub fn disabled(node: *const Node) bool {
    return hasState(node, "disabled");
}

pub fn focusable(node: *const Node) bool {
    return !disabled(node) and (node.node_type == .input or node.props.interactive != null or node.props.tab_index != null);
}

fn inside(r: types.ComputedLayout, x: f32, y: f32) bool {
    return x >= r.x and x < r.x + r.width and y >= r.y and y < r.y + r.height;
}

/// Where an element has a shape, only what is drawn of it counts.
fn touches(node: *const Node, box: types.ComputedLayout, x: f32, y: f32) bool {
    const shape = node.extra.shape orelse return inside(box, x, y);
    const line = if (node.look.border) |b| b.along() else null;
    return @import("shape.zig").hit(shape, box.width, box.height, node.look.background != null, line, x - box.x, y - box.y);
}

/// Reverse paint order. A label hits its interactive ancestor. A clipped
/// scroll child and a disabled subtree cannot receive pointer events.
pub fn targetAt(root: ?*Node, x: f32, y: f32) ?*Node {
    const node = root orelse return null;
    const box = node.computed_layout orelse return null;
    if (disabled(node) or node.flags().pass_through) return null;
    const over = touches(node, box, x, y);
    if (!over and (node.node_type == .scroll or node.node_type == .canvas)) return null;
    var i = node.children.items.len;
    while (i > 0) {
        i -= 1;
        if (targetAt(node.children.items[i], x, y)) |child| return child;
    }
    return if (over and (focusable(node) or node.node_type == .canvas)) node else null;
}

pub fn inScope(node: *const Node, id: u32) bool {
    if (disabled(node)) return false;
    if (node.id == id) return true;
    for (node.children.items) |child| if (inScope(child, id)) return true;
    return false;
}

/// One tree of elements, over the layers before it.
pub const Layer = struct {
    root: *Node,
    /// The element it is declared in, and that element's layer.
    owner: ?*Node = null,
    base: usize = 0,
    /// How many of its owner's children come before it.
    before: usize = 0,
    /// Its place among them as declared, to put the tree back together.
    at: usize = 0,
    /// Something modal in the same window keeps it from the user. For the whole
    /// screen, `Router.scope` says so.
    blocked: bool = false,
};

fn earlier(_: void, x: *Node, y: *Node) bool {
    const a = x.props.tab_index orelse 0;
    const b = y.props.tab_index orelse 0;
    return a > 0 and (b == 0 or a < b);
}

/// Borrowed for one dispatch. Nothing retains a pointer into a tree across
/// frames, so immediate-mode apps may rebuild their tree with stable IDs.
pub const Router = struct {
    core: *core_mod.ViewerCore,
    tree: *const types.RenderTree,
    stack: ?*const TextStack = null,
    now_ms: i64 = 0,
    /// The root of the highest modal layer. What is below takes no input.
    scope: ?u32 = null,

    /// In paint order. A higher one wins a hit over what is below.
    layers: []const Layer = &.{},

    /// Without layers, the tree is the only one.
    fn count(self: Router) usize {
        return @max(1, self.layers.len);
    }

    /// A layer that takes input now, or null.
    fn active(self: Router, i: usize) ?Layer {
        if (self.layers.len == 0) return .{ .root = (if (self.scope) |id| self.tree.node_index.get(id) else self.tree.root) orelse return null };
        const layer = self.layers[i];
        return if ((layer.owner == null or !layer.root.flags().pass_through) and self.reachable(i)) layer else null;
    }

    /// Whether no modal layer above keeps this one from the user.
    pub fn reachable(self: Router, i: usize) bool {
        return !self.layers[i].blocked and self.uncovered(i);
    }

    /// The same without what is modal only in its own window.
    fn uncovered(self: Router, i: usize) bool {
        const scope = self.scope orelse return true;
        for (self.layers[i..], i..) |layer, at| if (layer.root.id == scope) return at == i;
        return true;
    }

    /// The layer that a point belongs to: the highest one that covers it. The
    /// whole window belongs to the first.
    pub fn layerAt(self: Router, x: f32, y: f32) ?usize {
        var i = self.count();
        while (i > 0) {
            i -= 1;
            const layer = self.active(i) orelse {
                // It takes no input, but nothing below it in the window shows.
                if (i < self.layers.len and self.layers[i].blocked and inside(self.layers[i].root.computed_layout orelse continue, x, y)) return null;
                continue;
            };
            if (i == 0 or inside(layer.root.computed_layout orelse continue, x, y)) return i;
        }
        return null;
    }

    /// The layer that has the element.
    pub fn layerOf(self: Router, id: u32) ?usize {
        for (0..self.count()) |i| if (self.active(i)) |layer| {
            if (inScope(layer.root, id)) return i;
        };
        return null;
    }

    /// The layer with the flag `window` that layer `i` is in, or null for the
    /// whole screen. A window is not in itself.
    pub fn windowOf(self: Router, i: usize) ?usize {
        var at = i;
        while (self.layers[at].owner != null) {
            at = self.layers[at].base;
            if (self.layers[at].owner != null and self.layers[at].root.flags().window) return at;
        }
        return null;
    }

    /// The window that covers a point, also if something modal in it is there or
    /// beside. The app in it is to hear of that.
    pub fn windowAt(self: Router, x: f32, y: f32) ?usize {
        var i = self.layers.len;
        while (i > 0) {
            i -= 1;
            const layer = self.layers[i];
            if (layer.owner == null or layer.root.flags().pass_through or !inside(layer.root.computed_layout orelse continue, x, y)) continue;
            const window = if (layer.root.flags().window) i else self.windowOf(i) orelse return null;
            return if (self.uncovered(window)) window else null;
        }
        return null;
    }

    /// Whether something modal that just opened as layer `i` gets the focus,
    /// which `before` had. In a window of its own, only if the user was in it.
    pub fn enters(self: Router, i: usize, before: ?u32) bool {
        if (!self.layers[i].root.flags().modal) return false;
        const window = self.windowOf(i) orelse return true;
        const id = before orelse return false;
        for (self.layers, 0..) |layer, j| if (inScope(layer.root, id)) return self.within(j, window);
        return false;
    }

    /// Whether a press at a point is in or beside something modal, which keeps
    /// the focus.
    fn holds(self: Router, at: ?[2]f32) bool {
        if (self.scope != null) return true;
        const p = at orelse return false;
        var i = self.layers.len;
        while (i > 0) {
            i -= 1;
            const layer = self.layers[i];
            if (layer.owner == null or layer.root.flags().pass_through or !inside(layer.root.computed_layout orelse continue, p[0], p[1])) continue;
            if (layer.blocked) return true;
            const window = self.windowOf(i) orelse return false;
            while (i != window) : (i = self.layers[i].base) if (self.layers[i].root.flags().modal) return true;
            return false;
        }
        return false;
    }

    /// Whether layer `i` is `outer`, or declared inside it.
    pub fn within(self: Router, i: usize, outer: usize) bool {
        var at = i;
        while (at != outer) at = if (self.layers[at].owner != null) self.layers[at].base else return false;
        return true;
    }

    /// Whether a press at a point, on layer `at`, is a press away from layer
    /// `i`. The element it is placed beside has its own say.
    pub fn away(self: Router, i: usize, at: ?usize, point: ?[2]f32) bool {
        const layer = self.active(i) orelse return false;
        const owner = layer.owner orelse return false;
        if (at) |n| if (self.within(n, i)) return false;
        const place = layer.root.extra.place orelse return true;
        if (place.anchor == types.Place.WINDOW or layer.root.flags().modal or place.x != null) return true;
        const anchor = (if (place.anchor) |id| self.tree.node_index.get(id) else owner) orelse return true;
        const p = point orelse return true;
        return !inside(anchor.computed_layout orelse return true, p[0], p[1]);
    }

    /// The highest of these layers that takes input.
    pub fn top(self: Router, ids: []const u32) ?u32 {
        var i = self.layers.len;
        while (i > 0) {
            i -= 1;
            if (self.active(i)) |layer| if (std.mem.indexOfScalar(u32, ids, layer.root.id) != null) return layer.root.id;
        }
        return null;
    }

    fn lookup(self: Router, id: ?u32) ?*Node {
        const node = self.tree.node_index.get(id orelse return null) orelse return null;
        return if (self.layerOf(node.id) != null) node else null;
    }

    /// The pointer's shape where it is now. An element being dragged keeps
    /// its own.
    pub fn cursor(self: Router) types.Cursor {
        if (self.lookup(self.core.pressed_node)) |n| return ownCursor(n) orelse .default;
        const x, const y = self.core.pointer orelse return .default;
        const layer = self.active(self.layerAt(x, y) orelse return .default).?;
        return cursorAt(layer.root, x, y) orelse .default;
    }

    pub fn hit(self: Router, x: f32, y: f32) ?*Node {
        const layer = self.active(self.layerAt(x, y) orelse return null).?;
        return targetAt(layer.root, x, y);
    }

    fn adjust(self: Router, id: u32, value: f32) Result {
        const n = self.lookup(id) orelse return .{};
        const range = n.extra.range orelse return .{};
        if (!range.valid() or !std.math.isFinite(value) or hasState(n, "read-only")) return .{};
        const next = range.snap(value);
        if (next == range.value) return handled;
        return .{ .handled = true, .adjusted = .{ .id = id, .value = next } };
    }

    fn send(self: Router, event: types.InputEvent) !void {
        try self.core.processInputEvent(event, self.now_ms);
    }

    /// Call after an app patch. Preserve selection and history for an echo
    /// of our value. A different value is an authoritative replacement.
    pub fn reconcile(self: Router) !void {
        // A field that is gone or has a new value must not undo to old text.
        const parked = &self.core.parked;
        var i = parked.items.len;
        while (i > 0) {
            i -= 1;
            const old = &parked.items[i];
            if (self.tree.node_index.get(old.id)) |n| {
                if (n.node_type == .input and std.mem.eql(u8, n.props.value orelse "", old.current.text)) continue;
            }
            var gone = parked.orderedRemove(i);
            gone.deinit();
        }
        if (self.core.pressed_node != null and self.lookup(self.core.pressed_node) == null) self.core.cancelPress();
        if (self.core.hover_node != null and self.lookup(self.core.hover_node) == null) try self.send(.{ .kind = .hover });
        if (self.core.focus_node == null) return;
        if (self.lookup(self.core.focus_node)) |n| {
            if (focusable(n)) return self.syncEditor(n);
        }
        try self.send(.{ .kind = .blur });
    }

    fn syncEditor(self: Router, n: *Node) !void {
        if (n.node_type != .input) return self.core.endEditing();
        const value = n.props.value orelse "";
        const multi = n.flags().multiline and !n.flags().secret;
        if (self.core.editorFor(n.id)) |ed| {
            if (ed.multiline == multi and std.mem.eql(u8, ed.current.text, value)) return;
        }
        const next = self.core.resumeEditing(n.id, value, multi) orelse
            try editing.Editor.init(self.core.allocator, n.id, value, multi);
        if (self.core.editor) |*old| {
            // Same field, new value from the app: the old history is void.
            if (old.id == n.id) {
                old.deinit();
                self.core.editor = null;
            }
        }
        self.core.endEditing();
        self.core.editor = next;
    }

    pub fn focus(self: Router, target: ?u32, keyboard: bool) !void {
        if (keyboard) try self.core.setModality(.keyboard, self.now_ms);
        const node = self.lookup(target);
        if (node) |n| {
            if (focusable(n)) {
                try self.send(.{ .kind = .focus, .target = n.id });
                return self.syncEditor(n);
            }
        }
        if (self.core.focus_node != null) try self.send(.{ .kind = .blur });
    }

    /// What has a place comes after the rest of the element it is declared in.
    /// In a layer without one, it keeps its turn.
    fn tabOrder(self: Router, node: *Node, out: *std.ArrayList(*Node)) error{OutOfMemory}!void {
        if (disabled(node)) return;
        if (focusable(node) and (node.props.tab_index orelse 0) >= 0) try out.append(self.core.allocator, node);
        for (node.children.items, 0..) |child, i| {
            try self.tabLayers(node, i, out);
            if (child.extra.place == null) try self.tabOrder(child, out);
        }
        try self.tabLayers(node, node.children.items.len, out);
        for (node.children.items) |child| if (child.extra.place != null) try self.tabOrder(child, out);
        try self.tabLayers(node, null, out);
    }

    fn tabLayers(self: Router, owner: *Node, before: ?usize, out: *std.ArrayList(*Node)) error{OutOfMemory}!void {
        if (self.layers.len < 2) return;
        for (self.layers, 0..) |layer, i| if (layer.owner == owner) {
            const turn = if (layer.root.extra.place == null) layer.before else null;
            if (turn == before and self.active(i) != null) try self.tabOrder(layer.root, out);
        };
    }

    /// What Tab visits, for the caller to free.
    fn order(self: Router) !std.ArrayList(*Node) {
        var out: std.ArrayList(*Node) = .empty;
        errdefer out.deinit(self.core.allocator);
        for (0..self.count()) |i| if (self.active(i)) |layer| {
            // Others are found from their owners, unless those take no input.
            if (layer.owner == null or self.active(layer.base) == null) try self.tabOrder(layer.root, &out);
        };
        std.mem.sort(*Node, out.items, {}, earlier);
        return out;
    }

    /// Put the focus on the first thing in a layer that just opened.
    pub fn enter(self: Router, id: u32) !void {
        const root = self.lookup(id) orelse return;
        var all: std.ArrayList(*Node) = .empty;
        defer all.deinit(self.core.allocator);
        try self.tabOrder(root, &all);
        std.mem.sort(*Node, all.items, {}, earlier);
        try self.focus(if (all.items.len > 0) all.items[0].id else null, self.core.modality == .keyboard);
    }

    pub fn tab(self: Router, backwards: bool) !void {
        var all = try self.order();
        defer all.deinit(self.core.allocator);
        const len = all.items.len;
        if (len == 0) return self.focus(null, true);
        var next: usize = if (backwards) len - 1 else 0;
        for (all.items, 0..) |n, i| {
            if (n.id == self.core.focus_node) {
                next = (i + (if (backwards) len - 1 else @as(usize, 1))) % len;
                break;
            }
        }
        try self.focus(all.items[next].id, true);
        if (self.core.editor) |*ed| ed.selectAll();
    }

    pub fn dispatch(self: Router, event: Event) !Result {
        if (event == .cancel_pointer) {
            self.core.cancelPress();
            try self.send(.{ .kind = .hover });
            return handled;
        }
        if (event == .deactivate) {
            self.core.deactivate();
            self.core.pointer = null;
            // Keys released in another window are never reported here.
            try self.send(.{ .kind = .hover, .modifiers = 0 });
            return handled;
        }
        if (event == .adjust) return self.adjust(event.adjust.id, event.adjust.value);
        if (event == .input) return self.input(event.input);
        const ed = if (self.core.editor) |*editor| editor else return .{};
        const n = self.lookup(ed.id) orelse return .{};
        if (hasState(n, "read-only") and event != .selection) return handled;
        ed.limit = n.props.max_length;
        switch (event) {
            .selection => |sel| ed.select(sel.anchor, sel.caret),
            .preedit => |p| try ed.compose(p.value, p.caret),
            .text => |t| return self.commit(n, ed, try ed.insert(t.value, t.source), t.source),
            .replace => |r| {
                const changed = try ed.replace(.{ .anchor = 0, .caret = ed.current.text.len }, r.value, false);
                ed.select(r.selection.anchor, r.selection.caret);
                return self.commit(n, ed, changed, r.source);
            },
            .cut => return self.commit(n, ed, try ed.insert("", .keyboard), .keyboard),
            .cancel_pointer, .deactivate, .input, .adjust => unreachable,
        }
        return handled;
    }

    fn commit(self: Router, n: *Node, ed: *editing.Editor, changed: bool, source: types.TextSource) !Result {
        if (!changed) return handled;
        try n.setEditedValue(ed.current.text);
        try self.send(.{ .kind = .value_change, .target = n.id, .value = ed.current.text, .source = source });
        return .{ .handled = true, .edited = n.id };
    }

    fn input(self: Router, event: types.InputEvent) !Result {
        var ev = event;
        switch (ev.kind) {
            .key => {
                try self.send(ev);
                return self.key(ev);
            },
            .focus, .blur => {
                try self.focus(if (ev.kind == .focus) ev.target else null, ev.kind == .focus);
                return handled;
            },
            .pointer_down, .pointer_move, .pointer_up, .hover, .click => {
                if (ev.kind == .hover and ev.target == null) self.core.pointer = null;
                if (ev.x != null and ev.y != null) self.core.pointer = .{ ev.x.?, ev.y.? };
                const node = if (ev.target) |id| self.lookup(id) else if (ev.x != null and ev.y != null) self.hit(ev.x.?, ev.y.?) else null;
                // A disabled/removed target is never a click on the background.
                if (ev.kind == .click and node == null) return .{};
                ev.target = if (node) |n| n.id else null;
                if (ev.kind == .hover) {
                    try self.send(ev);
                    return handled;
                }
                const press = self.core.pressed_node;
                const primary = (ev.button orelse 0) == 0;
                const released = ev.kind == .pointer_up;
                const activated = primary and (ev.kind == .click or (released and press != null and press == ev.target));
                if (!primary and ev.kind != .pointer_move) return .{};
                const hover = if (!released and press != null and press != ev.target) null else ev.target;
                if (hover != self.core.hover_node) try self.send(.{ .kind = .hover, .target = hover });
                try self.send(ev);
                const down = ev.kind == .pointer_down or ev.kind == .click;
                // Beside the controls of a modal layer, the focus stays in it.
                const keep = if (node) |n| n.flags().preserve_focus else self.holds(self.core.pointer);
                if (down and !keep) try self.focus(ev.target, false);
                if (self.lookup(if (down) ev.target else press)) |drag| {
                    if (drag.extra.range) |range| if (ev.x) |x| {
                        const bounds = drag.computed_layout orelse return handled;
                        if (range.split) |split| {
                            const parent = self.lookup(split.track) orelse return handled;
                            const track = parent.computed_layout orelse return handled;
                            if (down) return if (ev.click_count >= 2) self.adjust(drag.id, 50) else handled;
                            // A double click resets the divider on press. A release
                            // by itself should never change the pane ratio.
                            if (released) return handled;
                            const delta = if (split.stacked) (ev.y orelse return handled) - track.y - bounds.height / 2 else x - track.x - bounds.width / 2;
                            const size = if (split.stacked) track.height - bounds.height else track.width - bounds.width;
                            return self.adjust(drag.id, 100 * delta / @max(1, size));
                        }
                        const fraction = (x - bounds.x - 9) / @max(1, bounds.width - 18);
                        return self.adjust(drag.id, range.min + fraction * (range.max - range.min));
                    };
                }
                if (self.core.editor) |*ed| {
                    if (((down and ev.target == ed.id) or (ev.kind == .pointer_move and press == ed.id)) and ev.x != null and ev.y != null) {
                        const n = self.lookup(ed.id) orelse return .{};
                        var scratch = std.heap.ArenaAllocator.init(self.core.allocator);
                        defer scratch.deinit();
                        ed.cancelPreedit();
                        const view = try field.View.build(scratch.allocator(), n, self.stack, ed);
                        view.point(ed, ev.x.?, ev.y.?, !down or self.core.modifiers & Mod.shift != 0, if (down) ev.click_count else 1);
                    }
                }
                if (activated and node != null and node.?.props.interactive == .clickable) return .activation(node.?.id);
                return .{ .handled = node != null or press != null };
            },
            .value_change => {
                const n = self.lookup(ev.target orelse self.core.focus_node) orelse return .{};
                if (n.node_type != .input or hasState(n, "read-only")) return .{};
                const all = ev.value orelse "";
                if (!std.unicode.utf8ValidateSlice(all)) return error.InvalidUtf8;
                const value = if (n.props.max_length) |most| editing.fitting(all, most) else all;
                try n.setEditedValue(value);
                if (self.core.focus_node == n.id) try self.syncEditor(n);
                ev.target = n.id;
                ev.value = n.props.value;
                try self.send(ev);
                return .{ .handled = true, .edited = n.id };
            },
            else => try self.send(ev),
        }
        return .{};
    }

    fn key(self: Router, event: types.InputEvent) !Result {
        const name = event.key_name orelse return .{};
        const phase = event.phase orelse .press;
        const flags = self.core.modifiers;
        const shift = flags & Mod.shift != 0;
        const ctrl = flags & (Mod.control | Mod.meta) != 0;
        const space = eq(name, " ") or eq(name, "Space");
        if (self.lookup(self.core.focus_node)) |own| if (own.flags().keys) return .{};
        if (phase != .release and eq(name, "Tab") and !ctrl and flags & Mod.alt == 0) {
            try self.tab(shift);
            return handled;
        }
        const n = self.lookup(self.core.focus_node) orelse return .{};
        if (n.extra.range) |r| {
            if (phase == .release or ctrl or flags & Mod.alt != 0) return .{};
            const step = r.step * @as(f32, if (shift) 10 else 1);
            if (eq(name, "Home")) return self.adjust(n.id, r.min);
            if (eq(name, "End")) return self.adjust(n.id, r.max);
            if (r.split) |split| {
                if (eq(name, if (split.stacked) "ArrowUp" else "ArrowLeft")) return self.adjust(n.id, r.value - step);
                if (eq(name, if (split.stacked) "ArrowDown" else "ArrowRight")) return self.adjust(n.id, r.value + step);
                if (eq(name, "Enter")) return self.adjust(n.id, 50);
                return .{};
            }
            if (eq(name, "ArrowLeft") or eq(name, "ArrowDown")) return self.adjust(n.id, r.value - step);
            if (eq(name, "ArrowRight") or eq(name, "ArrowUp")) return self.adjust(n.id, r.value + step);
            if (eq(name, "PageUp")) return self.adjust(n.id, r.value + 10 * r.step);
            if (eq(name, "PageDown")) return self.adjust(n.id, r.value - 10 * r.step);
        }
        if (n.props.interactive == .clickable and n.node_type != .input and (space or eq(name, "Enter"))) {
            if (space and phase == .release) {
                if (self.core.keyboard_pressed != n.id) return .{};
                self.core.cancelKeyboardPress();
            } else {
                if (ctrl or flags & Mod.alt != 0) return .{};
                if (phase != .press) return handled;
                if (space) {
                    try self.core.pressKey(n.id);
                    return handled;
                }
            }
            try self.core.activate(n.id, self.now_ms);
            return .activation(n.id);
        }
        if (phase == .release) return .{};
        const ed = self.core.editorFor(n.id) orelse return .{};
        ed.limit = n.props.max_length;
        if (ed.preedit != null) {
            if (eq(name, "Escape")) ed.cancelPreedit();
            return handled;
        }
        if (ctrl and eq(name, "a")) {
            ed.selectAll();
            return handled;
        }
        const read_only = hasState(n, "read-only");
        if (ctrl and (eq(name, "z") or eq(name, "y"))) {
            if (read_only) return handled;
            return self.commit(n, ed, try ed.restore(shift or eq(name, "y")), .keyboard);
        }
        if (eq(name, "Enter")) {
            if (read_only) return handled;
            if (!ed.multiline or ctrl) return .{ .handled = true, .submitted = n.id };
            return self.commit(n, ed, try ed.insert("\n", .keyboard), .keyboard);
        }
        const left = eq(name, "ArrowLeft");
        const right = eq(name, "ArrowRight");
        const del = eq(name, "Delete");
        const back = eq(name, "Backspace");
        const sel = ed.current.selection;
        const value = ed.current.text;
        var scratch = std.heap.ArenaAllocator.init(self.core.allocator);
        defer scratch.deinit();
        const a = scratch.allocator();
        if (left or right or del or back) {
            const spans = try field.caretSpans(a, self.stack, value, layout.baseOptions(self.stack, n));
            const dest = editing.adjacent(value, spans, sel.caret, right or del, ctrl);
            if (back or del) {
                if (read_only) return handled;
                const range = if (sel.empty()) editing.Selection{ .anchor = sel.caret, .caret = dest } else sel;
                return self.commit(n, ed, try ed.replace(range, "", false), .keyboard);
            }
            if (!sel.empty() and !shift and !ctrl) {
                ed.move(if (left) sel.lo() else sel.hi(), false);
            } else ed.move(dest, shift);
            return handled;
        }
        if (eq(name, "Home") or eq(name, "End")) {
            const home = eq(name, "Home");
            if (ctrl or !ed.multiline) {
                ed.move(if (home) 0 else value.len, shift);
            } else {
                const view = try field.View.build(a, n, self.stack, ed);
                const line = view.lines[view.rowOf(sel.caret)];
                ed.move(if (home) line.start else line.end(), shift);
            }
            return handled;
        }
        if (ed.multiline and (eq(name, "ArrowUp") or eq(name, "ArrowDown"))) {
            const view = try field.View.build(a, n, self.stack, ed);
            view.vertical(ed, eq(name, "ArrowDown"), shift);
            return handled;
        }
        return .{};
    }
};

fn eq(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}
