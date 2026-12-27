//! The component core (specs/app-framework.md §10).
//!
//! A component is a plain function which adds elements to a `Ui`, keeps any
//! private state there, and asks about events on the elements it just made:
//!
//!     if (widgets.button(ui, "add", .{ .label = "Add" })) app.count += 1;
//!
//! Elements go straight into the frame's tree. There is no second tree to
//! convert or compare, and no component object. An app drives it with a loop:
//!
//!     try host.begin(view, event);
//!     while (try host.next()) |ui| build(ui, &app);
//!     // Draw on surfaces here, now that their sizes are known.
//!     const frame = try host.finish();
//!
//! The loop runs once, or twice if a component used the event, so that every
//! element shows the data after the change. Layout follows the last run. If a
//! component asked for a size that layout then changed, there is one more run.
const std = @import("std");
pub const keys = @import("keys.zig");
pub const files = @import("files.zig");
const Allocator = std.mem.Allocator;
const types = @import("../core/types.zig");
const styles = @import("style.zig");
const Path = @import("path.zig").Path;
const embedded = @import("../viewer/embedded.zig");
const interaction = @import("../viewer/interaction.zig");
const semantics = @import("../viewer/semantics.zig");
const layout = @import("../viewer/layout.zig");
const TextStack = @import("../viewer/text_stack.zig").TextStack;
pub const Node = types.RenderNode;

/// Elements without a key are numbered per frame from here. Keyed ones have
/// lower IDs, which stay the same for as long as the element exists.
pub const UNKEYED: u32 = 0x4000_0000;
const MAX_DEPTH = 256;

pub const View = struct {
    width: f32,
    height: f32,
    stack: ?*const TextStack = null,
    /// The time in milliseconds, from any starting point. Without it nothing
    /// animates, and all changes show at once.
    time: ?f64 = null,
    /// The user prefers less motion.
    still: bool = false,
    /// What "mod" is in shortcuts. A viewer on a Mac says Command.
    main: keys.Main = .control,
    /// How far beyond what shows to build long lists. A viewer on a slow
    /// connection can then scroll before the app answers. See `Ui.ahead`.
    ahead: f32 = 0,
    clock: Clock = .{},
};

/// How the user reads times. See `Ui.clock`.
pub const Clock = struct {
    /// Such as "Europe/Berlin". Borrowed.
    zone: []const u8 = "UTC",
    /// Minutes ahead of UTC, now. Other days may have another one.
    offset: i32 = 0,
    /// Hours from 1 to 12, with AM and PM.
    twelve: bool = false,
};

pub const Event = union(enum) {
    /// Build again, for example after a resize or new app data.
    none,
    /// Time has passed (see `Host.wait`). Components run only if one of them
    /// asked to. Otherwise the frame on screen is to be drawn again.
    frame,
    input: interaction.Event,
    /// Move the scroll area under the pointer by this much, x then y.
    scroll: [2]f32,
    /// The window is in use, or no longer.
    active: bool,
    /// The user asks for a menu about what is at this point, or about an
    /// element. See `Ui.menuAsked`.
    menu: struct { at: [2]f32, target: ?u32 = null },
    /// The middle or right button.
    button: Button,
    /// Two fingers moved and spread, or a wheel turned with Control held.
    pinch: Pinch,
    /// Run a control by its action name, for a menu, shortcut or agent.
    action: []const u8,
    /// The host answers `Ui.openFile` or `Ui.saveFile`.
    file: struct { id: u32, answer: files.Answer },
    /// The user wants to close the window. See `Ui.unsaved`.
    close,
};

/// See `Ui.otherButton`. `at` is from the top left of the window here.
pub const Button = struct { which: enum { middle, right }, down: bool, at: [2]f32 };

/// Where the middle of the fingers is, how far it moved, and the ratio of the
/// distance between them to what it was.
pub const Pinch = struct { at: [2]f32, by: [2]f32, zoom: f32 };

/// An event as windows and pages send it. See `Host.read`. Lengths are in
/// layout units, and what `a` and `b` are depends on the kind.
pub const Message = struct {
    kind: []const u8,
    text: []const u8 = "",
    x: f32 = 0,
    y: f32 = 0,
    /// Zero for what is under the point.
    target: u32 = 0,
    modifiers: u32 = 0,
    a: u32 = 0,
    b: u32 = 0,
    /// Only for a gesture.
    dx: f32 = 0,
    dy: f32 = 0,
    zoom: f32 = 1,
    /// Only for a file: its contents. `target` is the ID of the request, `a`
    /// is 0 for a file, 1 if the user canceled and 2 if it failed, and `b` is
    /// 1 if more files follow. `text` is the place, or what went wrong. A
    /// place without a "/" is only a name. For "move" while the state says
    /// "trail": the points since the last one, each as three 32-bit floats, x,
    /// y and how many milliseconds ago. For "key", "repeat" and "release": the
    /// text that the key types, and `a` is its character without modifiers.
    data: []const u8 = "",

    pub const Kind = enum { layout, down, move, up, click, cancel, focus, blur, key, repeat, release, text, paste, ime, preedit, select, replace, cut, adjust, blink, scroll, menu, button, gesture, active, inactive, action, frame, file, close };
};

const Entry = struct {
    id: u32,
    /// The last build that used it.
    pass: u64 = 0,
    state: ?[]align(16) u8 = null,
    kind: ?*const anyopaque = null,
    /// The state that keeps this one, while it is not built itself.
    keeper: ?u64 = null,
};

/// See `Ui.keystroke`.
pub const Keystroke = struct {
    /// Its name, such as "a" or "ArrowUp". Empty for text from an input method
    /// or the clipboard.
    key: []const u8 = "",
    /// What it types, if anything. Borrowed until the end of the event.
    text: []const u8 = "",
    /// The character on the key without modifiers, or zero if unknown.
    plain: u21 = 0,
    modifiers: u32 = 0,
    phase: types.KeyPhase = .press,
    pasted: bool = false,
};

/// The only character of `name`, in lower case if that is known.
fn lower(name: []const u8) u21 {
    const c = std.unicode.utf8Decode(name) catch return 0;
    return if (c < 128) std.ascii.toLower(@intCast(c)) else c;
}

/// See `Ui.flaw`.
pub const Flaw = struct { id: u32, message: []const u8 };

const Level = struct { node: *Node, scope: u64, first: usize };

/// What a build asked of the pointer. Other motion does not run the app.
const Interest = struct {
    id: u32,
    what: What,
    const What = enum { hover, drag, motion };
};

const Stroke = struct { id: u32, every: f64 };

/// The points since the last build, while something with a `stroke` is held.
pub const Trail = struct {
    /// `time` is in milliseconds, as in `View`.
    pub const Point = extern struct { at: [2]f32, time: f64 };

    points: std.ArrayList(Point) = .empty,
    /// When the last point was kept, and one after it that came too soon.
    last: f64 = 0,
    spare: ?Point = null,

    fn add(self: *Trail, a: Allocator, p: Point, every: f64) !void {
        // Half a millisecond for the clock of a device of the same rate.
        if (every > 0 and p.time - self.last < every - 0.5) {
            self.spare = p;
            return;
        }
        self.spare = null;
        self.last = p.time;
        try self.points.append(a, p);
    }
};

/// What the event did, in terms of the frame that was on screen.
const Input = struct {
    /// What a host did. See `Ui.fileAnswer` and `Ui.closeAsked`.
    reply: ?files.Reply = null,
    closing: bool = false,
    result: interaction.Result = .{},
    value: []const u8 = "",
    key: ?[]const u8 = null,
    /// For the focused element, if it takes all keys.
    typed: ?Keystroke = null,
    /// That key, after those that began a sequence. For `shortcut`.
    pressed: []const keys.Press = &.{},
    modifiers: u32 = 0,
    /// The focused element and everything around it, for `pressed`.
    path: []const u32 = &.{},
    scroll: [2]f32 = .{ 0, 0 },
    /// Everything under the pointer, for `scrolled`.
    under: []const u32 = &.{},
    /// Where the user asks for a menu, and what is there.
    menu: ?struct { at: [2]f32, path: []const u32 } = null,
    button: ?struct { now: Button, path: []const u32 } = null,
    /// The key is held down, and this is not the first time.
    repeat: bool = false,
    /// Something was asked for by name, and no element has that action.
    asked: ?[]const u8 = null,
    pinch: ?struct { now: Pinch, path: []const u32 } = null,
    /// What the pointer drags, and how far it has moved since it was pressed.
    drag: ?struct { id: u32, by: [2]f32 } = null,
    /// Layers that the pointer was pressed away from.
    away: []const u32 = &.{},
    /// The layer that Escape closes.
    top: ?u32 = null,
};

pub const Ui = struct {
    /// Freed after the next frame. For labels made while building.
    arena: Allocator,
    host: *Host,
    index: std.AutoHashMap(u32, *Node),
    root: *Node,
    levels: [MAX_DEPTH]Level = undefined,
    depth: usize = 0,
    /// Children of the open elements, innermost last.
    pending: std.ArrayList(*Node) = .empty,
    input: Input = .{},
    used: bool = false,
    /// Some element may have a layer or place.
    lifted: bool = false,
    /// What asked whether it was `dismissed`.
    closers: std.ArrayList(u32) = .empty,
    interests: std.ArrayList(Interest) = .empty,
    strokes: std.ArrayList(Stroke) = .empty,
    unkeyed: u32 = UNKEYED,
    /// What components reported so far. See `flaw`.
    flaws: std.ArrayList(Flaw) = .empty,
    /// Show all of them, also in fields that the user is still working on.
    strict: bool = false,
    /// See `keep`.
    keeper: ?u64 = null,
    /// How the standard controls look. Set it before building them, also for
    /// one part of the window, and set it back after that. See style.zig.
    style: *const styles.Style = &styles.standard,
    /// See `follow`.
    areas: std.ArrayList(struct { node: *Node, offset: *f64 }) = .empty,
    /// The first problem. Building goes on with a spare element, so components
    /// need no error handling, and `Host.next` reports it.
    problem: ?anyerror = null,
    spare: Node = undefined,
    spare_look: types.Look = .{},
    spare_extra: types.Extra = .{},

    // ── Elements ──────────────────────────────────────────────────────

    /// Add an element without children. The key is a string or number that is
    /// unique within the nearest keyed element. An element needs one, not
    /// null, to receive events or hold state.
    ///
    /// `fixed` holds the properties that never vary. The compiler turns it into
    /// a template, whose look all elements made here share. Set what belongs
    /// to this element on the result. To change its look, use `look`.
    pub fn add(ui: *Ui, key: anytype, kind: types.NodeType, comptime fixed: types.NodeProps) *Node {
        return ui.make(ui.hash(key), kind, template(fixed));
    }

    /// Add an element and put what follows inside it, until `end`.
    pub fn begin(ui: *Ui, key: anytype, kind: types.NodeType, comptime fixed: types.NodeProps) *Node {
        return ui.beginFrom(key, kind, template(fixed));
    }

    /// `add` and `begin` with a template chosen at run time.
    pub fn addFrom(ui: *Ui, key: anytype, kind: types.NodeType, from: *const Template) *Node {
        return ui.make(ui.hash(key), kind, from);
    }

    pub fn beginFrom(ui: *Ui, key: anytype, kind: types.NodeType, from: *const Template) *Node {
        const path = ui.hash(key);
        const node = ui.make(path, kind, from);
        ui.push(node, path orelse ui.scope());
        return node;
    }

    /// An element's look, to change for this element alone. The first call
    /// copies it, so prefer choosing between templates for common variations.
    pub fn look(ui: *Ui, node: *Node) *types.Look {
        return node.editLook() catch |err| {
            ui.fail(err);
            ui.spare_look = .{};
            return &ui.spare_look;
        };
    }

    /// Begin an outline for `shape`.
    pub fn outline(ui: *Ui) Path {
        return .{ .arena = ui.arena };
    }

    /// Draw an element with this outline in place of its box: its background
    /// fills it and its border runs along it. With a `size`, which it was drawn
    /// for, it is made to fit the element. Without one, its points are in units
    /// from the top left of the element, and the element needs a size.
    pub fn shape(ui: *Ui, node: *Node, drawing: *const Path, drawn_for: ?[2]f32) void {
        const done = drawing.done(drawn_for) catch |err| return ui.fail(err);
        const rare = node.editExtra() catch |err| return ui.fail(err);
        rare.shape = done;
    }

    /// Give a new element the look of this part of a control. For components
    /// that should follow the app's style.
    pub fn dress(ui: *Ui, node: *Node, part: styles.Part) void {
        node.look = ui.style.get(part);
        if (ui.style.finish) |finish| finish(ui, node, part);
    }

    /// The same for its rare properties.
    pub fn extra(ui: *Ui, node: *Node) *types.Extra {
        ui.lifted = true;
        return node.editExtra() catch |err| {
            ui.fail(err);
            ui.spare_extra = .{};
            return &ui.spare_extra;
        };
    }

    pub fn end(ui: *Ui) void {
        if (ui.depth <= 1) return ui.fail(error.UnexpectedEnd);
        ui.pop();
    }

    /// `end`, but leave the element out. What is in it ran, so it could report
    /// its flaws. Call `refresh` too, because something may want its focus.
    pub fn discard(ui: *Ui) void {
        const level = if (ui.depth == 0 or ui.depth > MAX_DEPTH) return ui.fail(error.UnexpectedEnd) else ui.levels[ui.depth - 1];
        ui.end();
        if (level.first == std.math.maxInt(usize) or ui.pending.items.len == 0) return ui.fail(error.UnexpectedEnd);
        ui.forget(ui.pending.pop().?);
    }

    /// The element that was added or closed last. For components that return a
    /// value, such as `widgets.select`, to change their look or focus them.
    pub fn last(ui: *Ui) *Node {
        return ui.pending.getLastOrNull() orelse {
            ui.fail(error.NoElement);
            return ui.root;
        };
    }

    /// An element that is not in anything yet. Append it to the children of
    /// one that is closed. For trees that were not made with `Ui`, whose
    /// nesting has nothing to do with keys (see proxy.zig).
    pub fn loose(ui: *Ui, key: anytype, kind: types.NodeType) *Node {
        const before = ui.pending.items.len;
        const node = ui.add(key, kind, .{});
        ui.pending.shrinkRetainingCapacity(before);
        ui.lifted = true;
        return node;
    }

    fn forget(ui: *Ui, node: *const Node) void {
        _ = ui.index.remove(node.id);
        for (node.children.items) |child| ui.forget(child);
    }

    /// Give everything until `endGroup` its own keys, without an element. Use
    /// this around each row of a list, with the row's own ID.
    pub fn group(ui: *Ui, key: anytype) void {
        const top = ui.levels[@min(ui.depth, MAX_DEPTH) - 1];
        ui.push(top.node, ui.hash(key) orelse top.scope);
        ui.levels[@min(ui.depth, MAX_DEPTH) - 1].first = std.math.maxInt(usize);
    }

    pub fn endGroup(ui: *Ui) void {
        ui.end();
    }

    /// Add a ready-made element with everything inside it.
    pub fn put(ui: *Ui, key: anytype, tree: types.VNode) *Node {
        const node = ui.beginWith(key, tree);
        ui.end();
        return node;
    }

    /// The same, but leave it open for more elements.
    pub fn beginWith(ui: *Ui, key: anytype, tree: types.VNode) *Node {
        const node = ui.beginFrom(key, tree.node_type, template(.{}));
        ui.lifted = ui.lifted or tree.props.place != null or tree.props.layer != null;
        node.merge(&tree.props) catch |err| ui.fail(err);
        for (tree.children) |child| _ = ui.put(null, child);
        return node;
    }

    /// The element that is open now.
    pub fn parent(ui: *const Ui) ?*Node {
        return if (ui.depth == 0 or ui.depth > MAX_DEPTH) null else ui.levels[ui.depth - 1].node;
    }

    // ── Events ────────────────────────────────────────────────────────

    /// The element was clicked, or activated by keyboard, screen reader or name.
    pub fn clicked(ui: *Ui, node: *const Node) bool {
        return ui.take(ui.input.result.activated == node.id);
    }

    /// The same for an object on a surface, by its `Host.objectId`.
    pub fn chosen(ui: *Ui, id: u32) bool {
        return ui.take(ui.input.result.activated == id);
    }

    /// The new text of an input. Copy it into app data.
    pub fn edited(ui: *Ui, node: *const Node) ?[]const u8 {
        return if (ui.take(ui.input.result.edited == node.id)) ui.input.value else null;
    }

    /// Enter was pressed in an input.
    pub fn submitted(ui: *Ui, node: *const Node) bool {
        return ui.take(ui.input.result.submitted == node.id);
    }

    /// The new value of a slider or divider.
    pub fn adjusted(ui: *Ui, node: *const Node) ?f32 {
        const change = ui.input.result.adjusted orelse return null;
        return if (ui.take(change.id == node.id)) change.value else null;
    }

    /// A key that no control used was pressed while the focus was on this
    /// element or inside it. The first component to ask gets it, so ask
    /// after building the children.
    pub fn pressed(ui: *Ui, node: *const Node, name: []const u8) bool {
        const name_now = ui.input.key orelse return false;
        if (!std.ascii.eqlIgnoreCase(name_now, name) or std.mem.indexOfScalar(u32, ui.input.path, node.id) == null) return false;
        ui.input.key = null;
        ui.input.pressed = &.{};
        return ui.take(true);
    }

    /// A key, or text from an input method or a paste, while this element with
    /// the flag `keys` has the focus. Ask for the shortcuts of the app first,
    /// since this takes whatever is left. Keys also come when released.
    pub fn keystroke(ui: *Ui, node: *const Node) ?Keystroke {
        const t = ui.input.typed orelse return null;
        if (ui.host.viewer.core.focus_node != node.id) return null;
        if (t.phase != .release and t.key.len > 0 and ui.input.key == null) return null;
        ui.input.typed = null;
        ui.input.key = null;
        ui.input.pressed = &.{};
        _ = ui.take(true);
        return t;
    }

    /// Put this text on the clipboard. Only when the user asks for it.
    pub fn copy(ui: *Ui, text: []const u8) void {
        ui.host.files.ask("", .{ .what = .copy }, text) catch |err| ui.fail(err);
    }

    /// Ask for the text on the clipboard. It comes as if the user pasted it: to
    /// the field with the focus, or through `keystroke`.
    pub fn paste(ui: *Ui) void {
        ui.host.files.ask("", .{ .what = .paste }, "") catch |err| ui.fail(err);
    }

    /// The same for what was last selected with the pointer, where the system
    /// has that. The middle button pastes it.
    pub fn copySelected(ui: *Ui, content: []const u8) void {
        ui.host.files.ask("", .{ .what = .select }, content) catch |err| ui.fail(err);
    }

    pub fn pasteSelected(ui: *Ui) void {
        ui.host.files.ask("", .{ .what = .selected }, "") catch |err| ui.fail(err);
    }

    /// Open an address, such as "https://example.org", in the user's browser.
    /// Other kinds of addresses can start any program, so ask before those.
    pub fn openLink(ui: *Ui, address: []const u8) void {
        ui.host.files.ask("", .{ .what = .link }, address) catch |err| ui.fail(err);
    }

    /// Tell the user something outside the window.
    pub fn notify(ui: *Ui, title: []const u8, content: []const u8) void {
        ui.host.files.ask("", .{ .what = .notify, .title = title }, content) catch |err| ui.fail(err);
    }

    /// The user works in this window, not in another one.
    pub fn active(ui: *const Ui) bool {
        return ui.host.active;
    }

    /// Mark the window for the user, if it is not the one in use.
    pub fn attention(ui: *Ui) void {
        ui.host.files.ask("", .{ .what = .attention }, "") catch |err| ui.fail(err);
    }

    /// Name the window. Only a change is sent.
    pub fn windowTitle(ui: *Ui, content: []const u8) void {
        const host = ui.host;
        if (std.mem.eql(u8, host.titled.items, content)) return;
        host.titled.clearRetainingCapacity();
        host.titled.appendSlice(host.allocator, content) catch |err| return ui.fail(err);
        host.files.ask("", .{ .what = .title }, content) catch |err| ui.fail(err);
    }

    /// Fill the screen, or stop that.
    pub fn fullscreen(ui: *Ui) void {
        ui.host.files.ask("", .{ .what = .fullscreen }, "") catch |err| ui.fail(err);
    }

    /// What an input method is putting together for this element, which takes
    /// all keys. Show it at the caret. It is not typed yet: that comes through
    /// `keystroke`.
    pub fn composed(ui: *const Ui, node: *const Node) []const u8 {
        return if (ui.host.viewer.core.focus_node == node.id) ui.host.composed.items else "";
    }

    /// Where text goes in an element that takes all keys, from the top left of
    /// the window. Input methods show their choices there. Only after layout
    /// or with the place from the last frame.
    pub fn caret(ui: *Ui, at: types.ComputedLayout) void {
        ui.host.caret = at;
    }

    /// Keys that no control used, such as "mod+shift+z", "Delete" or
    /// "ctrl+x ctrl+s" (see keys.zig). The focus can be anywhere, but while a
    /// dialog is open only what is in it gets any. The first to ask gets them,
    /// so ask for those of the whole window last. Keys that type something do
    /// nothing while the user is in a field. Prefer `command`, which the user
    /// can give other keys.
    pub fn shortcut(ui: *Ui, wanted: []const u8) bool {
        const host = ui.host;
        const main = host.mainKey();
        if (ui.input.pressed.len == 0) return false;
        const is = keys.compare(wanted, ui.input.pressed, main) orelse {
            ui.fail(error.InvalidShortcut);
            return false;
        };
        if (is == .no or !host.keys.free(wanted, main)) return false;
        if (keys.types(ui.input.pressed[0]) and host.viewer.core.editor != null) return false;
        if (!ui.reachable()) return false;
        if (is == .begins) host.waitFor(ui.input.pressed);
        ui.input.key = null;
        ui.input.pressed = &.{};
        return ui.take(true) and is == .same;
    }

    /// The user wants this command: by the keys suggested here, or because the
    /// keymap or an agent asked for it by name and no element has it as its
    /// `action`. `Host.commands` lists every command that a frame has.
    pub fn command(ui: *Ui, name: ?[]const u8, suggested: ?[]const u8) bool {
        if (name) |n| {
            for (ui.host.commands.items) |known| {
                if (std.mem.eql(u8, known.name, n)) break;
            } else ui.host.commands.append(ui.arena, .{ .name = n, .keys = ui.keysFor(n, suggested) }) catch |err| ui.fail(err);
            if (ui.input.asked) |asked_for| if (std.mem.eql(u8, asked_for, n) and ui.reachable()) {
                ui.input.asked = null;
                return ui.take(true);
            };
        }
        return if (suggested) |k| ui.shortcut(k) else false;
    }

    /// The keys that a command has now, to show beside it.
    pub fn keysFor(ui: *const Ui, name: ?[]const u8, suggested: ?[]const u8) ?[]const u8 {
        return ui.host.keys.keysFor(name, suggested, ui.host.mainKey());
    }

    /// Let the user choose a file. Say so in answer to a click or key: a
    /// browser refuses otherwise. Ask `fileAnswer` for the same name in every
    /// build. The window goes on while the user chooses.
    pub fn openFile(ui: *Ui, name: []const u8, o: files.Open) void {
        ui.request(name, .{ .what = .open, .title = o.title, .kinds = o.kinds, .many = o.many, .unread = o.unread }, "");
    }

    /// Write a file, to a place the user chooses or an earlier one. The data
    /// is copied. If a browser cannot let the user choose, it is a download,
    /// and nobody knows whether the user kept it.
    pub fn saveFile(ui: *Ui, name: []const u8, o: files.Save) void {
        ui.request(name, .{ .what = .save, .title = o.title, .kinds = o.kinds, .name = o.name, .place = o.place, .ask = o.ask }, o.data);
    }

    pub fn fileAnswer(ui: *Ui, name: []const u8) ?files.Answer {
        const reply = ui.input.reply orelse return null;
        if (!std.mem.eql(u8, reply.name, name)) return null;
        ui.input.reply = null;
        ui.used = true;
        return reply.answer;
    }

    fn request(ui: *Ui, name: []const u8, r: files.Request, data: []const u8) void {
        const host = ui.host;
        if (host.files.able) return host.files.ask(name, r, data) catch |err| ui.fail(err);
        const known = host.frame.?.arena.dupe(u8, name) catch |err| return ui.fail(err);
        host.follow = .{ .reply = .{ .name = known, .answer = .{ .failed = "There are no files here" } } };
        ui.used = true;
    }

    /// Closing the window now would lose something. Say so in every build for
    /// as long as it is true. The window then stays open, and `closeAsked` is
    /// true once. A browser asks the user itself, in its own words.
    pub fn unsaved(ui: *Ui) void {
        ui.host.unsaved = true;
    }

    /// The user tried to close the window. Ask what to do, such as with
    /// `forms.confirm`, and then `close` it or not.
    pub fn closeAsked(ui: *Ui) bool {
        const wanted = ui.input.closing;
        ui.input.closing = false;
        return ui.take(wanted);
    }

    /// Close the window. A page in a browser stays.
    pub fn close(ui: *Ui) void {
        ui.host.files.ask("", .{ .what = .close }, "") catch |err| ui.fail(err);
    }

    /// No dialog is open, or this is in it.
    fn reachable(ui: *const Ui) bool {
        const id = ui.host.frame.?.scope orelse return true;
        return for (ui.levels[0..@min(ui.depth, MAX_DEPTH)]) |level| {
            if (level.node.id == id) break true;
        } else false;
    }

    /// The user asked for a menu here or on something inside: with the right
    /// button, a long press, or the menu key. Returns where to open it, from
    /// the top left of this element. The first to ask gets it, so ask after
    /// building the children. `widgets.contextMenu` does the rest.
    pub fn menuAsked(ui: *Ui, node: *const Node) ?[2]f32 {
        const menu = ui.input.menu orelse return null;
        if (std.mem.indexOfScalar(u32, menu.path, node.id) == null) return null;
        const r = ui.host.frame.?.bounds(node.id) orelse return null;
        ui.input.menu = null;
        _ = ui.take(true);
        return .{ menu.at[0] - r.x, menu.at[1] - r.y };
    }

    /// The middle or right button was pressed or released here. A right button
    /// that nobody takes asks for a menu, see `menuAsked`. `at` is from the top
    /// left of this element.
    pub fn otherButton(ui: *Ui, node: *const Node) ?Button {
        const b = ui.input.button orelse return null;
        if (std.mem.indexOfScalar(u32, b.path, node.id) == null) return null;
        const r = ui.host.frame.?.bounds(node.id) orelse return null;
        ui.input.button = null;
        _ = ui.take(true);
        var out = b.now;
        out.at = .{ out.at[0] - r.x, out.at[1] - r.y };
        return out;
    }

    /// The modifier keys held during this event. See `types.Modifiers`.
    pub fn modifiers(ui: *const Ui) u32 {
        return ui.input.modifiers;
    }

    /// 2 when the click is the second of a double click, and so on.
    pub fn clicks(ui: *const Ui) u32 {
        return ui.host.clicks;
    }

    /// How far the pointer has moved, in x and y, since it was pressed on this
    /// element. Keep what is dragged as it was then, and add this to it.
    /// Its first call is with zeros.
    pub fn dragged(ui: *Ui, node: *const Node) ?[2]f32 {
        ui.listen(node, .drag);
        const drag = ui.input.drag orelse return null;
        return if (ui.take(drag.id == node.id)) drag.by else null;
    }

    /// Where the pointer went while held down on this element, since the last
    /// build, from its top left. For drawing by hand: `dragged` has only the
    /// last point. Starts with where it was pressed. Empty while nothing moved.
    pub fn stroke(ui: *Ui, node: *const Node, o: struct {
        /// The most points in a second. Zero takes all that the device reports.
        rate: f32 = 0,
    }) []const Trail.Point {
        const host = ui.host;
        const every: f64 = if (o.rate > 0) 1000 / @as(f64, o.rate) else 0;
        ui.strokes.append(ui.arena, .{ .id = node.id, .every = every }) catch |err| ui.fail(err);
        const trail = &host.trail;
        if (trail.points.items.len == 0 or host.grabbed.id != node.id) return &.{};
        const box = (if (host.frame) |*f| f.bounds(node.id) else null) orelse return &.{};
        const out = ui.arena.alloc(Trail.Point, trail.points.items.len) catch |err| {
            ui.fail(err);
            return &.{};
        };
        for (out, trail.points.items) |*to, p| to.* = .{ .at = .{ p.at[0] - box.x, p.at[1] - box.y }, .time = p.time };
        trail.points.clearRetainingCapacity();
        _ = ui.take(true);
        return out;
    }

    /// Build again when this may have changed. Without it, moving the pointer
    /// draws the last frame again.
    fn listen(ui: *Ui, node: *const Node, what: Interest.What) void {
        ui.interests.append(ui.arena, .{ .id = node.id, .what = what }) catch |err| ui.fail(err);
    }

    /// The pointer is still held down on this element. A drag is over once it
    /// is not. If `dragged` says nothing then, it was cancelled.
    pub fn held(ui: *const Ui, node: *const Node) bool {
        return ui.host.viewer.core.pressed_node == node.id;
    }

    /// Take no more from this press, such as when Escape cancels a drag.
    pub fn release(ui: *Ui) void {
        ui.host.viewer.core.cancelPress();
        ui.used = true;
    }

    /// The key that was pressed is held down, and this is not the first time.
    pub fn repeated(ui: *const Ui) bool {
        return ui.input.repeat;
    }

    /// An agent or a script asked for this action by name. Elements with that
    /// `action` are clicked, so this is for what has no element now. Like
    /// `shortcut`, it is not for the window behind a dialog.
    pub fn asked(ui: *Ui) ?[]const u8 {
        const name = ui.input.asked orelse return null;
        return if (ui.host.frame.?.scope == null) name else null;
    }

    /// Where the pointer is, from the top left of a keyed element as it is on
    /// screen. Null if it is not over it. After asking, each frame in which the
    /// pointer moved over it is built again.
    pub fn pointerIn(ui: *Ui, node: *const Node) ?[2]f32 {
        ui.listen(node, .motion);
        const f = if (ui.host.frame) |*f| f else return null;
        const r = f.bounds(node.id) orelse return null;
        const x = ui.host.pointer[0] - r.x;
        const y = ui.host.pointer[1] - r.y;
        return if (x >= 0 and y >= 0 and x < r.width and y < r.height) .{ x, y } else null;
    }

    /// Move `offset`, between 0 and `limit`, if the user scrolled down or up
    /// over this element. Ask after building the children. An area that can
    /// go no further leaves the rest to the one around it.
    pub fn scrolled(ui: *Ui, node: *const Node, offset: *f64, limit: f64) bool {
        if (std.mem.indexOfScalar(u32, ui.input.under, node.id) == null) return false;
        return ui.scrolledBy(offset, 1, limit);
    }

    /// The same for scrolling sideways. An area that does both asks twice.
    pub fn scrolledAcross(ui: *Ui, node: *const Node, offset: *f64, limit: f64) bool {
        if (std.mem.indexOfScalar(u32, ui.input.under, node.id) == null) return false;
        return ui.scrolledBy(offset, 0, limit);
    }

    fn scrolledBy(ui: *Ui, offset: *f64, axis: usize, limit: f64) bool {
        const to = std.math.clamp(offset.* + ui.input.scroll[axis], 0, @max(0, limit));
        if (to == offset.*) return false;
        offset.* = to;
        ui.input.scroll[axis] = 0;
        return ui.take(true);
    }

    /// How much to build beyond what a scroll area shows, before and after it.
    /// For components that build only a part of what is in it. Takes its ID.
    pub fn ahead(ui: *const Ui, area: u32, axis: enum { across, down }) [2]f32 {
        const least = ui.host.view.ahead;
        const reach = ui.host.reach;
        if (reach.id != area) return .{ least, least };
        const wanted = reach.ahead[@intFromEnum(axis)];
        return .{ @max(least, wanted[0]), @max(least, wanted[1]) };
    }

    /// How far the wheel turned over this element, across and down. For areas
    /// that zoom or move by themselves. Lists and pages use `scrolled`.
    pub fn wheel(ui: *Ui, node: *const Node) ?[2]f32 {
        const by = ui.input.scroll;
        if ((by[0] == 0 and by[1] == 0) or std.mem.indexOfScalar(u32, ui.input.under, node.id) == null) return null;
        ui.input.scroll = .{ 0, 0 };
        _ = ui.take(true);
        return by;
    }

    /// The user pinches this element. `at` is from its top left.
    pub fn pinched(ui: *Ui, node: *const Node) ?Pinch {
        const pinch = ui.input.pinch orelse return null;
        if (std.mem.indexOfScalar(u32, pinch.path, node.id) == null) return null;
        const r = ui.host.frame.?.bounds(node.id) orelse return null;
        ui.input.pinch = null;
        _ = ui.take(true);
        var now = pinch.now;
        now.at = .{ now.at[0] - r.x, now.at[1] - r.y };
        return now;
    }

    /// The user wants this layer closed: they pressed somewhere else, or Escape
    /// while nothing used it. Stop building it then. Ask each time it is built:
    /// Escape goes to the highest layer that asks.
    ///
    ///     if (ui.clicked(button)) open = !open;
    ///     if (open) {
    ///         const menu = ui.begin("menu", .box, .{ .layer = 20, .place = .{} });
    ///         defer ui.end();
    ///         ...
    ///         if (ui.dismissed(menu)) open = false;
    ///     }
    pub fn dismissed(ui: *Ui, layer: *const Node) bool {
        ui.closers.append(ui.arena, layer.id) catch |err| ui.fail(err);
        if (std.mem.indexOfScalar(u32, ui.input.away, layer.id) != null) return ui.take(true);
        const name = ui.input.key orelse return false;
        if (ui.input.top != layer.id or !std.ascii.eqlIgnoreCase(name, "Escape")) return false;
        ui.input.key = null;
        return ui.take(true);
    }

    /// The pointer is over this element, and not over something inside it that
    /// takes input itself. After asking, the app is built again when this
    /// changes. Colors for "hover" need no question: the viewer sets them.
    pub fn hovered(ui: *Ui, node: *const Node) bool {
        ui.listen(node, .hover);
        return ui.host.viewer.core.hover_node == node.id;
    }

    /// The character just typed, if no control used it and the focus was on
    /// this element or inside it.
    pub fn typed(ui: *Ui, node: *const Node) ?[]const u8 {
        const name = ui.input.key orelse return null;
        if (ui.input.modifiers & ~@as(u32, types.Modifiers.shift) != 0 or (std.unicode.utf8CountCodepoints(name) catch 0) != 1) return null;
        return if (ui.pressed(node, name)) name else null;
    }

    /// The focus is on this element or inside it, not counting other layers.
    pub fn holdsFocus(ui: *const Ui, node: *const Node) bool {
        return interaction.inScope(node, ui.host.viewer.core.focus_node orelse return false);
    }

    // ── Time ──────────────────────────────────────────────────────────

    /// The time in milliseconds, or null if the host gives none.
    pub fn time(ui: *const Ui) ?f64 {
        return ui.host.view.time;
    }

    /// The user's zone and way to write hours. A viewer elsewhere is asked for
    /// it when an app first calls this, and the page is built again once it
    /// answers. Rows of data (`vp.data`) need none of this: the viewer writes
    /// their times itself.
    pub fn clock(ui: *Ui) Clock {
        ui.host.clocked = true;
        return ui.host.view.clock;
    }

    /// Supply the picture that image elements with this slot show, or replace
    /// it. The pixels are copied: straight RGBA, 4 * width * height bytes.
    /// Call it when they change, not in every frame.
    pub fn picture(ui: *Ui, slot: u32, width: u32, height: u32, rgba: []const u8) void {
        ui.host.viewer.pictures.set(slot, width, height, rgba) catch |err| ui.fail(err);
    }

    /// Supply the effect that elements with this slot use, or replace it: a
    /// function in WGSL. See viewer/gpu/effect_input.wgsl. The same source
    /// again costs nothing but comparing it.
    pub fn effect(ui: *Ui, slot: u32, source: []const u8) void {
        ui.host.viewer.effects.set(slot, source) catch |err| ui.fail(err);
    }

    /// Build again after this many milliseconds, if nothing else happens first.
    pub fn wake(ui: *Ui, after: f64) void {
        const at = (ui.time() orelse return) + @max(0, after);
        ui.host.due = @min(ui.host.due orelse at, at);
    }

    /// A number that moves to `target` over time, such as the height of a
    /// section that opens. Everything is built again for each step, so prefer
    /// the `transition` of an element for its colors and pose.
    pub fn animate(ui: *Ui, name: anytype, target: f32, how: types.Transition) f32 {
        const Move = struct { from: f32, to: f32, speed: f32 = 0, start: f64 = 0, how: types.Transition = .{ .duration = 0 } };
        const move = ui.state(name, Move, .{ .from = target, .to = target });
        const now = ui.time() orelse {
            move.* = .{ .from = target, .to = target };
            return target;
        };
        if (ui.host.view.still) move.* = .{ .from = target, .to = target };
        const s = move.how.step(now - move.start);
        const value = move.to + (move.from - move.to) * s.away + move.speed * s.drift;
        if (move.to != target) {
            const speed = (move.from - move.to) * s.pull + move.speed * s.keep;
            move.* = .{ .from = value, .to = target, .speed = if (how.easing == .spring) speed else 0, .start = now, .how = how };
        }
        if (move.how.progress(now - move.start) >= 1) {
            move.* = .{ .from = target, .to = target };
            return target;
        }
        ui.wake(0);
        return value;
    }

    /// What the user just pressed. If that was in a menu, which is gone by now,
    /// it is what the menu opened from. Give it as the `source` of what opens.
    pub fn opener(ui: *const Ui) ?u32 {
        return ui.host.opener;
    }

    /// The width and height of a keyed element, or zeros while unknown. This
    /// is from the last layout. If the next one differs, the interface is
    /// built once more, so what is shown always used the right size. Ask only
    /// about elements whose size does not depend on the answer.
    pub fn size(ui: *Ui, node: *const Node) [2]f32 {
        const slot = ui.host.sizes.getOrPut(ui.host.allocator, node.id) catch |err| {
            ui.fail(err);
            return .{ 0, 0 };
        };
        if (!slot.found_existing) slot.value_ptr.* = .{ .value = .{ 0, 0 } };
        slot.value_ptr.pass = ui.host.pass;
        return slot.value_ptr.value;
    }

    pub fn focused(ui: *const Ui, node: *const Node) bool {
        return ui.host.viewer.core.focus_node == node.id;
    }

    /// Move the keyboard focus once this frame is laid out. All text in an
    /// input is then selected.
    pub fn focus(ui: *Ui, node: *const Node) void {
        ui.host.blur_after = false;
        ui.host.focus_after = node.id;
        ui.host.select_after = true;
    }

    /// The same, but with the caret behind the text, to go on typing.
    pub fn focusEnd(ui: *Ui, node: *const Node) void {
        ui.host.focus_after = node.id;
        ui.host.select_after = false;
    }

    /// Take the keyboard focus from everything, such as after Enter in the only
    /// field, or to close the keyboard of a phone.
    pub fn blur(ui: *Ui) void {
        ui.host.focus_after = null;
        ui.host.blur_after = true;
    }

    /// Type this into the field that has the focus, as a key would. For keys on
    /// screen: give them `flags.preserve_focus`. The field reports the edit
    /// when it is built next.
    pub fn insert(ui: *Ui, content: []const u8) void {
        const f = if (ui.host.frame) |*f| f else return;
        const result = f.router(0).dispatch(.{ .text = .{ .value = content } }) catch |err| return ui.fail(err);
        ui.host.follow = .{ .result = .{ .handled = result.handled, .edited = result.edited } };
        if (result.edited) |id| ui.host.follow.?.value = f.tree.node_index.get(id).?.props.value orelse "";
        ui.used = true;
    }

    /// Select everything in the field that has the focus.
    pub fn selectAll(ui: *Ui) void {
        if (ui.host.viewer.core.editor) |*ed| ed.selectAll();
        ui.used = true;
    }

    /// The width of a line of text, in the font of the interface.
    pub fn measure(ui: *const Ui, content: []const u8, weight: ?types.FontWeight) f32 {
        const stack = ui.host.view.stack orelse return layout.textWidth(content, layout.scaleFor(null));
        return @ceil(stack.measureLine(content, layout.lookOptions(stack, &.{ .weight = weight })).width);
    }

    /// Something is wrong with what this element holds. A form shows it, and
    /// asks for it to be put right before it is done.
    pub fn flaw(ui: *Ui, node: *const Node, message: []const u8) void {
        ui.flaws.append(ui.arena, .{ .id = node.id, .message = message }) catch |err| ui.fail(err);
    }

    /// Scroll this area by changing `offset` when something in it gets the
    /// focus and is out of sight. `offset` must be `state`.
    pub fn follow(ui: *Ui, area: *Node, offset: *f64) void {
        ui.areas.append(ui.arena, .{ .node = area, .offset = offset }) catch |err| ui.fail(err);
    }

    /// Build once more before showing this frame, because data that is
    /// already on it has changed.
    pub fn refresh(ui: *Ui) void {
        ui.used = true;
    }

    fn take(ui: *Ui, yes: bool) bool {
        if (yes) ui.used = true;
        return yes;
    }

    // ── State ─────────────────────────────────────────────────────────

    /// Private data of a component, kept between frames until a frame is built
    /// without asking for it. The key is separate from those of elements.
    pub fn state(ui: *Ui, name: anytype, comptime T: type, initial: T) *T {
        comptime std.debug.assert(@alignOf(T) <= 16);
        const bytes = ui.memory(name, @sizeOf(T), kindOf(T)) catch |err| {
            ui.fail(err);
            const spare = ui.arena.create(T) catch return @constCast(&initial);
            spare.* = initial;
            return spare;
        };
        const value: *T = @ptrCast(@alignCast(bytes.data.ptr));
        if (bytes.new) value.* = initial;
        return value;
    }

    /// Keep the state of everything built from here on, until this is called
    /// with the result, for as long as the open element is built. So what is
    /// in a hidden tab does not forget what was typed.
    pub fn keep(ui: *Ui) ?u64 {
        const before = ui.keeper;
        _ = ui.state("keeper", u8, 0);
        ui.keeper = ui.statePath("keeper");
        return before;
    }

    fn statePath(ui: *Ui, name: anytype) ?u64 {
        return std.hash.int((ui.hash(name) orelse return null) ^ 0x5747_4154_4553);
    }

    pub const Memory = struct { data: []align(16) u8, new: bool };

    /// Untyped `state`, for other languages. New memory is zero.
    pub fn memory(ui: *Ui, name: anytype, len: usize, kind: ?*const anyopaque) !Memory {
        const path = ui.statePath(name) orelse return error.MissingKey;
        const entry = try ui.host.entry(path);
        entry.pass = ui.host.pass;
        entry.keeper = ui.keeper;
        if (entry.state) |old| {
            if (entry.kind != kind or old.len != len) return error.StateTypeChanged;
            return .{ .data = old, .new = false };
        }
        const data = try ui.host.allocator.alignedAlloc(u8, .@"16", len);
        @memset(data, 0);
        entry.state = data;
        entry.kind = kind;
        return .{ .data = data, .new = true };
    }

    // ── Internals ─────────────────────────────────────────────────────

    pub fn fail(ui: *Ui, err: anyerror) void {
        if (ui.problem == null) ui.problem = err;
    }

    fn scope(ui: *const Ui) u64 {
        return if (ui.depth == 0) 0 else ui.levels[@min(ui.depth, MAX_DEPTH) - 1].scope;
    }

    fn hash(ui: *const Ui, name: anytype) ?u64 {
        const T = @TypeOf(name);
        const seed = ui.scope();
        switch (@typeInfo(T)) {
            .null => return null,
            .optional => return ui.hash(name orelse return null),
            .int, .comptime_int => return std.hash.int(std.hash.int(@as(u64, @intCast(name))) +% seed),
            .@"enum" => return ui.hash(@as([]const u8, @tagName(name))),
            else => return std.hash.Wyhash.hash(seed, name),
        }
    }

    fn make(ui: *Ui, path: ?u64, kind: types.NodeType, from: *const Template) *Node {
        return ui.tryMake(path, kind, from) catch |err| {
            ui.fail(err);
            ui.spare = .{ .id = 0, .node_type = kind, .props = from.own, .look = from.look, .extra = from.extra, .children = .empty, .computed_layout = null, .allocator = ui.arena };
            return &ui.spare;
        };
    }

    fn tryMake(ui: *Ui, path: ?u64, kind: types.NodeType, from: *const Template) !*Node {
        var id = ui.unkeyed;
        if (path) |p| {
            const entry = try ui.host.entry(p);
            if (entry.pass == ui.host.pass) return error.DuplicateKey;
            entry.pass = ui.host.pass;
            id = entry.id;
        } else ui.unkeyed += 1;
        const node = try ui.arena.create(Node);
        node.* = .{ .id = id, .node_type = kind, .props = from.own, .look = from.look, .extra = from.extra, .children = .empty, .computed_layout = null, .allocator = ui.arena };
        if (from.extra.place != null or from.extra.layer != null) ui.lifted = true;
        try ui.index.put(id, node);
        try ui.pending.append(ui.arena, node);
        return node;
    }

    fn push(ui: *Ui, node: *Node, path: u64) void {
        if (ui.depth < MAX_DEPTH) {
            ui.levels[ui.depth] = .{ .node = node, .scope = path, .first = ui.pending.items.len };
        } else ui.fail(error.TreeTooDeep);
        ui.depth += 1;
    }

    fn pop(ui: *Ui) void {
        ui.depth -= 1;
        if (ui.depth >= MAX_DEPTH) return;
        const level = ui.levels[ui.depth];
        if (level.first == std.math.maxInt(usize)) return;
        level.node.children = .fromOwnedSlice(ui.arena.dupe(*Node, ui.pending.items[level.first..]) catch |err| return ui.fail(err));
        ui.pending.shrinkRetainingCapacity(level.first);
    }
};

/// How big to make a control, if not as its style and content say.
pub const Size = struct {
    width: ?f32 = null,
    height: ?f32 = null,
    /// A share of the space left over in the row or column.
    flex: ?f32 = null,

    pub fn set(size: Size, ui: *Ui, node: *Node) void {
        if (size.width == null and size.height == null and size.flex == null) return;
        const look = ui.look(node);
        if (size.width) |w| look.width = .{ .number = w };
        if (size.height) |h| look.height = .{ .number = h };
        if (size.flex) |f| look.flex = f;
    }
};

/// What elements of one kind start with. They share its look.
pub const Template = struct {
    own: types.Own = .{},
    look: *const types.Look = &types.no_look,
    extra: *const types.Extra = &types.no_extra,
};

/// Made by the compiler, once for each set of properties.
pub fn template(comptime fixed: types.NodeProps) *const Template {
    return &struct {
        const shared_look = types.part(types.Look, &fixed);
        const shared_extra = types.part(types.Extra, &fixed);
        const it: Template = .{
            .own = types.part(types.Own, &fixed),
            .look = if (types.sets(types.Look, &fixed)) &shared_look else &types.no_look,
            .extra = if (types.sets(types.Extra, &fixed)) &shared_extra else &types.no_extra,
        };
    }.it;
}

fn kindOf(comptime T: type) *const anyopaque {
    return @ptrCast(&struct {
        const name: [:0]const u8 = @typeName(T);
    }.name);
}

/// The layers that the controls in widgets.zig use, and two for apps. Change
/// `Host.layers` to put others between them, or in another order.
pub const Layers = struct {
    /// What is being dragged, or stays in view.
    raised: u8 = 10,
    /// Menus and lists that open.
    floating: u8 = 20,
    dialog: u8 = 30,
    /// Messages that a dialog should not hide.
    notice: u8 = 40,
    /// Tooltips.
    hint: u8 = 50,
};

pub const Host = struct {
    allocator: Allocator,
    viewer: embedded.Viewer,
    /// One holds the frame on screen, and the other the one being built.
    arenas: [2]std.heap.ArenaAllocator,
    current: u1 = 0,
    /// Null until the first frame. Valid until the next `begin`.
    frame: ?embedded.Frame = null,
    /// The event was used by the viewer or a component.
    handled: bool = false,
    /// A component used it.
    taken: bool = false,
    known: std.AutoHashMapUnmanaged(u64, Entry) = .empty,
    next_id: u32 = 1,
    pass: u64 = 0,
    /// The build now on screen.
    shown: u64 = 0,
    focus_after: ?u32 = null,
    select_after: bool = true,
    blur_after: bool = false,
    /// What the next build gets as its event. See `Ui.insert`.
    follow: ?Input = null,
    /// Where the pointer was pressed, and on what.
    grabbed: struct { id: ?u32 = null, at: [2]f32 = .{ 0, 0 } } = .{},
    clicks: u32 = 0,
    /// The scroll bar being dragged, and where on it.
    bar: ?struct { id: u32, axis: u1, grip: f32 } = null,
    /// The layers that a dialog, a menu and so on belong in.
    layers: Layers = .{},
    /// The user's keys, and the app's own changes to them. Borrowed.
    keys: keys.Keymap = .{},
    /// Every `Ui.command` in the frame on screen, to list or to search.
    /// `keys` is null if it has none. In the frame's memory.
    commands: std.ArrayList(struct { name: []const u8, keys: ?[]const u8 }) = .empty,
    /// The keys pressed so far of a sequence. See `begun`.
    prefix: struct { len: usize = 0, at: [keys.MOST]struct { name: [24]u8, len: usize, modifiers: u32, plain: u21 } = undefined } = .{},
    /// See `Ui.opener`.
    opener: ?u32 = null,
    /// What asked for `Ui.dismissed` in the frame on screen.
    closers: []const u32 = &.{},
    /// The layers on screen that take input, and what had the focus when each opened.
    opened: std.ArrayList(struct { id: u32, before: ?u32 }) = .empty,
    /// Sizes that components asked for.
    sizes: std.AutoHashMapUnmanaged(u32, struct { value: [2]f32, pass: u64 = 0 }) = .empty,
    pointer: [2]f32 = .{ -1, -1 },
    /// The scroll area that its viewer wants more of. See `Ui.ahead`.
    reach: struct { id: ?u32 = null, ahead: [2][2]f32 = @splat(.{ 0, 0 }) } = .{},
    /// When a component wants to be built again.
    due: ?f64 = null,
    files: files.Files,
    /// The frame on screen has something that closing the window would lose.
    unsaved: bool = false,
    /// See `Ui.caret`.
    caret: ?types.ComputedLayout = null,
    /// What the key of this event types.
    typing: Keystroke = .{},
    /// The frame on screen is drawn again as it is, so do not add to what is
    /// on its surfaces.
    replayed: bool = false,
    /// Nothing at all changed. What was last drawn and said about it holds.
    same: bool = false,
    /// What the frame on screen asked of the pointer, in its memory.
    interests: []const Interest = &.{},
    strokes: []const Stroke = &.{},
    trail: Trail = .{},
    /// What `state` last said about the elements, as JSON, and in which build.
    said: struct { pass: u64 = 0, nodes: std.ArrayList(u8) = .empty } = .{},
    composed: std.ArrayList(u8) = .empty,
    /// The user works in this window, not in another one.
    active: bool = true,
    titled: std.ArrayList(u8) = .empty,
    /// The points in between of the event last read.
    between: std.ArrayList([3]f32) = .empty,
    ui: Ui = undefined,
    view: View = .{ .width = 0, .height = 0 },
    phase: enum { idle, ready, first, again, settle } = .idle,
    rounds: u8 = 0,
    settled: u8 = 0,
    /// Something asked how the user reads times.
    clocked: bool = false,
    /// What had the focus when areas last scrolled to it.
    seen: ?u32 = null,

    pub fn init(allocator: Allocator) !Host {
        return .{
            .allocator = allocator,
            .viewer = try embedded.Viewer.init(allocator),
            .arenas = .{ .init(allocator), .init(allocator) },
            .files = .init(allocator),
        };
    }

    pub fn deinit(self: *Host) void {
        var it = self.known.valueIterator();
        while (it.next()) |e| if (e.state) |s| self.allocator.free(s);
        self.known.deinit(self.allocator);
        self.sizes.deinit(self.allocator);
        self.opened.deinit(self.allocator);
        self.trail.points.deinit(self.allocator);
        self.between.deinit(self.allocator);
        self.composed.deinit(self.allocator);
        self.titled.deinit(self.allocator);
        self.said.nodes.deinit(self.allocator);
        for (&self.arenas) |*a| a.deinit();
        self.files.deinit();
        self.viewer.deinit();
    }

    /// What a message means for the frame on screen.
    pub fn read(self: *Host, m: Message) !Event {
        const kind = std.meta.stringToEnum(Message.Kind, m.kind) orelse return error.UnknownEvent;
        const core = &self.viewer.core;
        const target: ?u32 = if (m.target != 0) m.target else null;
        self.between.clearRetainingCapacity();
        self.typing = switch (kind) {
            .key, .repeat, .release => .{
                // A browser names a key by what it types.
                .text = if (m.data.len == 0 and m.modifiers & (types.Modifiers.control | types.Modifiers.meta) == 0 and keys.single(m.text)) m.text else m.data,
                .plain = if (m.a != 0) std.math.cast(u21, m.a) orelse 0 else if (keys.single(m.text)) lower(m.text) else 0,
            },
            else => .{},
        };
        if (self.typing.text.len > 0 and !std.unicode.utf8ValidateSlice(self.typing.text)) return error.InvalidUtf8;
        if (kind == .move) {
            if (m.data.len % 12 != 0) return error.InvalidPoint;
            try self.between.resize(self.allocator, m.data.len / 12);
            @memcpy(std.mem.sliceAsBytes(self.between.items), m.data);
            for (self.between.items) |p| for (p) |v| if (!std.math.isFinite(v)) return error.InvalidPoint;
        }
        if (!std.math.isFinite(m.x) or !std.math.isFinite(m.y)) return error.InvalidPoint;
        const selection: @import("../viewer/editor.zig").Selection = .{ .anchor = m.a, .caret = m.b };
        const ev: interaction.Event = switch (kind) {
            .layout => return .none,
            .gesture => {
                for ([_]f32{ m.dx, m.dy, m.zoom }) |v| if (!std.math.isFinite(v)) return error.InvalidPoint;
                return .{ .pinch = .{ .at = .{ m.x, m.y }, .by = .{ m.dx, m.dy }, .zoom = if (m.zoom > 0) m.zoom else 1 } };
            },
            .frame => return .frame,
            .scroll => return .{ .scroll = .{ m.x, m.y } },
            .menu => return .{ .menu = .{ .at = .{ m.x, m.y }, .target = target } },
            .active, .inactive => return .{ .active = kind == .active },
            .button => return .{ .button = .{ .which = if (m.a == 2) .middle else .right, .down = m.b != 0, .at = .{ m.x, m.y } } },
            .action => return .{ .action = m.text },
            .close => return .close,
            .file => return .{ .file = .{ .id = m.target, .answer = switch (m.a) {
                0 => file: {
                    const name = files.nameOf(m.text);
                    break :file .{ .file = .{ .place = if (name.len == m.text.len) "" else m.text, .name = name, .data = m.data, .last = m.b == 0 } };
                },
                1 => .canceled,
                else => .{ .failed = m.text },
            } } },
            .adjust => return .{ .input = .{ .adjust = .{ .id = m.target, .value = m.x } } },
            .down, .move, .up, .click => .{ .input = .{
                .kind = switch (kind) {
                    .down => .pointer_down,
                    .up => .pointer_up,
                    .click => .click,
                    else => .pointer_move,
                },
                .target = target,
                .x = m.x,
                .y = m.y,
                .buttons = if (kind == .down or (kind == .move and core.pressed_node != null)) 1 else 0,
                .modifiers = m.modifiers,
                .click_count = @max(1, m.a),
                .pointer_type = switch (m.b) {
                    1 => .touch,
                    2 => .pen,
                    else => .mouse,
                },
            } },
            .focus, .blur => .{ .input = .{ .kind = if (kind == .focus) .focus else .blur, .target = target } },
            .cancel => .cancel_pointer,
            .key, .repeat, .release => .{ .input = .{
                .kind = .key,
                .key_name = m.text,
                .modifiers = m.modifiers,
                .phase = switch (kind) {
                    .release => .release,
                    .repeat => .repeat,
                    else => .press,
                },
            } },
            .blink => {
                const ed = if (core.editor) |*ed| ed else return .frame;
                ed.caret_visible = m.a != 0;
                return .none;
            },
            .preedit => .{ .preedit = .{ .value = m.text, .caret = if (m.a == std.math.maxInt(u32)) null else m.a } },
            .text, .paste, .ime => .{ .text = .{ .value = m.text, .source = switch (kind) {
                .ime => .ime,
                .paste => .paste,
                else => .keyboard,
            } } },
            .select => .{ .selection = selection },
            .replace => .{ .replace = .{ .value = m.text, .selection = selection } },
            .cut => .cut,
        };
        if (ev != .input and target != null and core.focus_node != target) return .none;
        return .{ .input = ev };
    }

    pub fn mainKey(self: *const Host) keys.Main {
        return self.keys.main orelse self.view.main;
    }

    fn waitFor(self: *Host, pressed: []const keys.Press) void {
        self.prefix.len = 0;
        for (pressed) |p| {
            const to = &self.prefix.at[self.prefix.len];
            if (p.key.len > to.name.len) return;
            to.* = .{ .name = undefined, .len = p.key.len, .modifiers = p.modifiers, .plain = p.plain };
            @memcpy(to.name[0..p.key.len], p.key);
            self.prefix.len += 1;
        }
    }

    /// The keys that wait for more, such as the first of "ctrl+x ctrl+s". Show
    /// them, so that the user knows. Usually empty.
    pub fn begun(self: *const Host, arena: Allocator) ![]const keys.Press {
        const out = try arena.alloc(keys.Press, self.prefix.len);
        for (out, self.prefix.at[0..self.prefix.len]) |*p, *from| p.* = .{ .key = try arena.dupe(u8, from.name[0..from.len]), .modifiers = from.modifiers, .plain = from.plain };
        return out;
    }

    /// What a key means to the keymap. Null if it is an ordinary one.
    fn keyed(self: *Host, f: *embedded.Frame, e: *types.InputEvent, last: *[]const keys.Press) anyerror!?Input {
        const name = e.key_name orelse return null;
        const core = &self.viewer.core;
        const press = self.keys.translated(.{ .key = name, .modifiers = e.modifiers orelse core.modifiers, .plain = self.typing.plain });
        e.key_name = press.key;
        e.modifiers = press.modifiers;
        if (e.phase == .release or keys.modifierOnly(press.key)) return null;
        const before = try self.begun(f.arena);
        const all = try std.mem.concat(f.arena, keys.Press, &.{ before, &.{press} });
        last.* = all;
        self.prefix.len = 0;
        var in: Input = .{ .result = .{ .handled = true }, .modifiers = press.modifiers };
        // Letters are text in a field.
        if (core.editor == null or !keys.types(all[0])) switch (self.keys.find(all, self.mainKey())) {
            .nothing => {},
            .more => {
                self.waitFor(all);
                self.handled = true;
                return in;
            },
            .command => |to| if (to.len > 0) {
                in = try self.dispatch(f, .{ .action = to });
                self.handled = true;
                return in;
            },
        };
        if (before.len == 0) return null;
        // The rest of a sequence is for no field or control, whatever it is.
        core.modifiers = press.modifiers;
        in.pressed = all;
        var path: std.ArrayList(u32) = .empty;
        if (core.focus_node) |id| try around(f.arena, f, id, &path);
        in.path = path.items;
        self.handled = true;
        return in;
    }

    /// Give an event to the frame on screen and get ready to build the next.
    pub fn begin(self: *Host, view: View, event: Event) !void {
        const same = view.width == self.view.width and view.height == self.view.height and view.stack == self.view.stack;
        self.phase = .idle;
        // A phone's keyboard takes half the window once a field has the focus.
        if (view.width != self.view.width or view.height != self.view.height) self.seen = null;
        self.view = view;
        self.viewer.animator.now = view.time;
        self.viewer.animator.still = view.still;
        self.focus_after = null;
        self.blur_after = false;
        self.follow = null;
        self.handled = false;
        self.taken = false;
        self.files.sent();
        self.same = false;
        const early = self.frame != null and same and (self.due == null or (view.time orelse 0) < self.due.?);
        self.replayed = event == .frame and early;
        if (self.replayed) {
            self.frame.?.stack = view.stack;
            return;
        }
        const before = self.pointing();
        const from = self.pointer;
        const input: Input = if (self.frame) |*f| try self.dispatch(f, event) else .{};
        try self.follows(event);
        if (early and event == .input and event.input == .input and event.input.input.kind == .pointer_move and !self.concerns(&input, before.hover, from)) {
            self.replayed = true;
            self.handled = input.result.handled;
            self.same = std.meta.eql(before, self.pointing()) and before.pressed == null and !self.viewer.animator.busy and !self.viewer.effects.follows;
            return;
        }
        self.ui.input = input;
        self.phase = .ready;
    }

    /// What motion can change by itself.
    fn pointing(self: *Host) struct { hover: ?u32, pressed: ?u32, focus: ?u32, cursor: types.Cursor, modifiers: u32, dark: bool } {
        const core = &self.viewer.core;
        return .{
            .hover = core.hover_node,
            .pressed = core.pressed_node,
            .focus = core.focus_node,
            .cursor = if (self.frame) |*f| f.router(0).cursor() else .default,
            .modifiers = core.modifiers,
            .dark = core.theme_is_dark,
        };
    }

    /// Whether the app asked about something that this motion changed.
    fn concerns(self: *Host, in: *const Input, over: ?u32, from: [2]f32) bool {
        const r = in.result;
        if (self.bar != null or r.activated != null or r.edited != null or r.adjusted != null or r.submitted != null) return true;
        if (self.trail.points.items.len > 0) return true;
        const now = self.viewer.core.hover_node;
        for (self.interests) |i| switch (i.what) {
            .hover => if (over != now and (i.id == over or i.id == now)) return true,
            .drag => if (in.drag) |d| if (d.id == i.id) return true,
            .motion => if (self.frame.?.bounds(i.id)) |b| for ([_][2]f32{ from, self.pointer }) |p| {
                if (p[0] >= b.x and p[1] >= b.y and p[0] < b.x + b.width and p[1] < b.y + b.height) return true;
            },
        };
        return false;
    }

    /// Whether to send every point of the pointer, not one for each frame.
    /// They are the data of a "move": x, y and how many milliseconds ago.
    pub fn trailing(self: *const Host) bool {
        return self.stroked() != null and self.viewer.core.pressed_node != null;
    }

    fn stroked(self: *const Host) ?Stroke {
        const id = self.grabbed.id orelse return null;
        for (self.strokes) |s| if (s.id == id) return s;
        return null;
    }

    /// Note where a stroke went.
    fn follows(self: *Host, event: Event) !void {
        if (event != .input or event.input != .input) return;
        const trail = &self.trail;
        const now = self.view.time orelse 0;
        const kind = event.input.input.kind;
        if (kind == .pointer_down or kind == .click) {
            trail.points.clearRetainingCapacity();
            trail.last = -std.math.inf(f64);
            trail.spare = null;
        }
        const s = self.stroked() orelse return;
        switch (kind) {
            .pointer_down => try trail.add(self.allocator, .{ .at = self.pointer, .time = now }, 0),
            .pointer_move => if (self.viewer.core.pressed_node == s.id) {
                for (self.between.items) |p| try trail.add(self.allocator, .{ .at = .{ p[0], p[1] }, .time = now - @max(0, p[2]) }, s.every);
                if (self.between.items.len == 0) try trail.add(self.allocator, .{ .at = self.pointer, .time = now }, s.every);
            },
            // The end counts, however soon it comes.
            .pointer_up => if (trail.spare) |p| try trail.add(self.allocator, p, 0),
            else => {},
        }
    }

    fn dispatch(self: *Host, f: *embedded.Frame, event: Event) !Input {
        f.stack = self.view.stack;
        const core = &self.viewer.core;
        var in: Input = .{};
        switch (event) {
            .none, .frame => return in,
            .scroll => |by| {
                in.scroll = by;
                const x, const y = self.pointer;
                var under: std.ArrayList(u32) = .empty;
                if (f.router(0).layerAt(x, y)) |i| try beneath(f.arena, f.layers.items[i].root, x, y, &under);
                in.under = under.items;
            },
            .pinch => |now| {
                var path: std.ArrayList(u32) = .empty;
                if (f.router(0).layerAt(now.at[0], now.at[1])) |i| try beneath(f.arena, f.layers.items[i].root, now.at[0], now.at[1], &path);
                in.pinch = .{ .now = now, .path = path.items };
            },
            .menu => |m| {
                const router = f.router(0);
                var at = m.at;
                var path: std.ArrayList(u32) = .empty;
                const layer = if (m.target) |id| router.layerOf(id) else router.layerAt(at[0], at[1]);
                if (m.target) |id| {
                    if (f.bounds(id)) |r| at = .{ r.x, r.y + r.height };
                    try around(f.arena, f, id, &path);
                } else {
                    self.pointer = at;
                    if (layer) |i| try beneath(f.arena, f.layers.items[i].root, at[0], at[1], &path);
                }
                try self.leave(f, layer, if (m.target == null) at else null, &in);
                core.cancelPress();
                // Like a press, it goes to a control under it.
                if (if (m.target) |id| f.tree.node_index.get(id) else router.hit(at[0], at[1])) |n| {
                    if (!n.flags().preserve_focus) try router.focus(n.id, false);
                }
                in.menu = .{ .at = at, .path = path.items };
            },
            .active => |on| {
                self.active = on;
                if (!on) in.result = try f.router(0).dispatch(.deactivate);
            },
            .button => |b| {
                var path: std.ArrayList(u32) = .empty;
                if (f.router(0).layerAt(b.at[0], b.at[1])) |i| try beneath(f.arena, f.layers.items[i].root, b.at[0], b.at[1], &path);
                self.pointer = b.at;
                in.button = .{ .now = b, .path = path.items };
            },
            .file => |given| {
                const last = given.answer != .file or given.answer.file.last;
                const name = try self.files.answered(f.arena, given.id, last) orelse return in;
                in.reply = .{ .name = name, .answer = given.answer };
                self.handled = true;
                return in;
            },
            .close => {
                in.closing = true;
                self.handled = true;
                return in;
            },
            .action => |name| {
                const router = f.router(0);
                var i = f.layers.items.len;
                while (i > 0) {
                    i -= 1;
                    if (!router.reachable(i)) continue;
                    if (named(f.layers.items[i].root, name)) |n| {
                        in.result = .{ .handled = true, .activated = n.id };
                        break;
                    }
                } else in.asked = name;
            },
            .input => |given| {
                var e = given;
                var pressed: []const keys.Press = &.{};
                if (e == .input and e.input.kind == .key) if (try self.keyed(f, &e.input, &pressed)) |done| return done;
                if (e == .input) switch (e.input.kind) {
                    .pointer_down, .pointer_move, .pointer_up => self.pointer = .{ e.input.x orelse -1, e.input.y orelse -1 },
                    else => {},
                };
                const router = f.router(0);
                if (e == .input and (e.input.kind == .pointer_down or e.input.kind == .click)) self.prefix.len = 0;
                in.top = router.top(self.closers);
                if (e == .input and (e.input.kind == .pointer_down or e.input.kind == .click)) {
                    const point: ?[2]f32 = if (e.input.target == null) .{ e.input.x orelse -1, e.input.y orelse -1 } else null;
                    const at = if (point) |p| router.layerAt(p[0], p[1]) else router.layerOf(e.input.target.?);
                    try self.leave(f, at, point, &in);
                    if (e.input.kind == .pointer_down and e.input.pointer_type != .touch and point != null) if (at) |i| {
                        self.bar = barUnder(f.layers.items[i].root, point.?);
                    };
                }
                if (self.bar != null) {
                    self.dragBar(f, e, &in);
                    in.result.handled = true;
                    self.handled = true;
                    return in;
                }
                const held = core.pressed_node;
                in.result = try router.dispatch(e);
                in.modifiers = core.modifiers;
                if (e == .input) switch (e.input.kind) {
                    .pointer_down, .click => {
                        self.clicks = @max(1, e.input.click_count);
                        self.grabbed = .{ .id = core.pressed_node, .at = self.pointer };
                        if (core.pressed_node) |id| in.drag = .{ .id = id, .by = .{ 0, 0 } };
                    },
                    .key => self.clicks = 0,
                    .pointer_move, .pointer_up => if (held) |id| {
                        if (id == self.grabbed.id) in.drag = .{ .id = id, .by = .{ self.pointer[0] - self.grabbed.at[0], self.pointer[1] - self.grabbed.at[1] } };
                    },
                    else => {},
                };
                const all_keys = if (core.focus_node) |id| if (f.tree.node_index.get(id)) |n| n.flags().keys and router.reachable(router.layerOf(id) orelse 0) else false else false;
                if (all_keys) switch (e) {
                    .input => |key| if (key.kind == .key) {
                        in.typed = .{ .key = key.key_name orelse "", .text = self.typing.text, .plain = self.typing.plain, .modifiers = core.modifiers, .phase = key.phase orelse .press };
                    },
                    .text => |text| {
                        in.typed = .{ .text = text.value, .pasted = text.source == .paste };
                        self.composed.clearRetainingCapacity();
                    },
                    .preedit => |p| if (p.value.len > 0 or self.composed.items.len > 0) {
                        self.composed.clearRetainingCapacity();
                        try self.composed.appendSlice(self.allocator, p.value);
                        in.result.handled = true;
                    },
                    else => {},
                } else self.composed.clearRetainingCapacity();
                if (e == .input and e.input.kind == .key and e.input.phase != .release and !in.result.handled) {
                    in.key = e.input.key_name;
                    in.pressed = pressed;
                    in.repeat = e.input.phase == .repeat;
                    var path: std.ArrayList(u32) = .empty;
                    if (core.focus_node) |id| try around(f.arena, f, id, &path);
                    in.path = path.items;
                    const shift = core.modifiers & types.Modifiers.shift != 0;
                    if (!all_keys and (std.ascii.eqlIgnoreCase(in.key.?, "ContextMenu") or (shift and std.ascii.eqlIgnoreCase(in.key.?, "F10")))) {
                        if (core.focus_node) |id| if (f.bounds(id)) |r| {
                            in.menu = .{ .at = .{ r.x, r.y + r.height }, .path = in.path };
                        };
                    }
                }
            },
        }
        const began = event == .action or event == .menu or (event == .input and event.input == .input and switch (event.input.input.kind) {
            .pointer_down, .click => true,
            .key => event.input.input.phase != .release,
            else => false,
        });
        if (began) self.opener = null;
        if (in.result.activated) |id| self.opener = cause(f, id);
        if (in.result.edited) |id| in.value = f.tree.node_index.get(id).?.props.value orelse "";
        self.handled = in.result.handled;
        return in;
    }

    /// Which layers the user pressed away from.
    fn leave(self: *const Host, f: *embedded.Frame, at: ?usize, point: ?[2]f32, in: *Input) !void {
        if (self.closers.len == 0) return;
        const router = f.router(0);
        in.top = router.top(self.closers);
        var ids: std.ArrayList(u32) = .empty;
        for (f.layers.items, 0..) |layer, i| if (router.away(i, at, point)) try ids.append(f.arena, layer.root.id);
        in.away = ids.items;
    }

    fn dragBar(self: *Host, f: *embedded.Frame, e: interaction.Event, in: *Input) void {
        const bar = self.bar.?;
        const kind = if (e == .input) e.input.kind else {
            if (e == .cancel_pointer or e == .deactivate) self.bar = null;
            return;
        };
        if (kind == .pointer_up) self.bar = null;
        if (kind != .pointer_move and kind != .pointer_up) return;
        const node = f.tree.node_index.get(bar.id) orelse return;
        const r = node.computed_layout orelse return;
        const to = if (bar.axis == 0) self.pointer[1] - r.y else self.pointer[0] - r.x;
        in.scroll[1 - @as(usize, bar.axis)] = @floatCast(layout.scrollFor(node, bar.axis, to - bar.grip));
        in.under = f.arena.dupe(u32, &.{bar.id}) catch &.{};
    }

    /// `id`, or what the menus around it opened from.
    fn cause(f: *const embedded.Frame, id: u32) u32 {
        const layers = f.layers.items;
        var i = f.router(0).layerOf(id) orelse return id;
        var from = id;
        while (layers[i].owner) |owner| : (i = layers[i].base) {
            if (layers[i].root.extra.place == null or layers[i].root.flags().modal) break;
            from = owner.id;
        }
        return from;
    }

    /// How many milliseconds from now to send `Event.frame`, or null if nothing
    /// changes by itself. Zero means with the next refresh of the screen. Ask
    /// after `Frame.drawList`.
    pub fn wait(self: *const Host) ?f64 {
        if (self.viewer.animator.busy) return 0;
        return @max(0, (self.due orelse return null) - (self.view.time orelse return null));
    }

    /// What a window or page of ours needs to know about a frame, as JSON:
    /// `ui`, `cursor`, `wake`, `issues`, `unsaved` and `requests`. Call it after
    /// `Frame.drawList`. What `files.data` holds goes with the requests.
    pub fn state(self: *Host, arena: Allocator, frame: *embedded.Frame) ![]u8 {
        // Drawing a frame again says nothing new about its elements.
        const caret = if (frame.router(0).core.focus_node) |id| if (frame.tree.node_index.get(id)) |n| if (n.flags().keys) self.caret else null else null else null;
        var now = if (self.replayed and self.said.pass == self.shown) try frame.snapshotOf(&.{}, self.said.nodes.items) else try frame.snapshot();
        if (caret) |at| {
            now.caret = at;
            now.composing = self.composed.items.len > 0;
        }
        if (now.encoded == null) {
            now.encoded = try semantics.encode(arena, now.nodes);
            self.said.pass = 0;
            self.said.nodes.clearRetainingCapacity();
            try self.said.nodes.appendSlice(self.allocator, now.encoded.?);
            self.said.pass = self.shown;
        }
        return std.json.Stringify.valueAlloc(arena, .{
            .ui = now,
            .cursor = frame.router(0).cursor().name(),
            .wake = self.wait(),
            .issues = frame.issues.items,
            .unsaved = self.unsaved,
            .trail = self.trailing(),
            .requests = self.files.requests.items,
        }, .{});
    }

    /// The `Ui` to build with, or null once the frame is ready.
    pub fn next(self: *Host) !?*Ui {
        switch (self.phase) {
            .idle => return null,
            .ready => return try self.start(.first),
            .first, .again, .settle => {},
        }
        const ui = &self.ui;
        const phase = self.phase;
        self.phase = .idle;
        ui.pop();
        if (ui.problem) |err| return err;
        if (ui.depth != 0) return error.MissingEnd;
        // Changing data may need another round, such as for a form that checks
        // its hidden pages first. Something that never settles is shown as it is.
        self.rounds += 1;
        if (ui.used) self.taken = true;
        const rebuild = phase != .settle and ui.used and self.rounds < 5;
        if (rebuild) self.handled = true;
        // A size can change what is built, such as labels above their fields,
        // and that another size.
        if (phase == .settle) self.settled += 1;
        if (!rebuild and try self.show(self.settled >= 3)) return null;
        ui.input = self.follow orelse .{};
        self.follow = null;
        return try self.start(if (rebuild) .again else .settle);
    }

    fn start(self: *Host, phase: @TypeOf(@as(Host, undefined).phase)) !*Ui {
        const arena = &self.arenas[self.current +% 1];
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        const expected = if (self.frame) |f| f.tree.node_index.count() else 0;
        if (phase == .first) {
            self.sweep();
            self.rounds = 0;
            self.settled = 0;
        }
        self.pass += 1;
        self.due = null;
        self.unsaved = false;
        self.caret = null;
        self.commands = .empty;
        const ui = &self.ui;
        ui.* = .{ .arena = a, .host = self, .index = .init(a), .root = undefined, .input = ui.input };
        try ui.index.ensureTotalCapacity(expected + 16);
        ui.root = try ui.tryMake(ui.hash("root"), .box, template(.{}));
        ui.pending.clearRetainingCapacity();
        ui.push(ui.root, 1);
        self.phase = phase;
        return ui;
    }

    /// Lay out what was built and make it the current frame, unless a
    /// component used a size that turned out different.
    fn show(self: *Host, final: bool) !bool {
        var f = self.viewer.begin(self.ui.arena, self.view.stack, self.view.width, self.view.height);
        f.tree.root = self.ui.root;
        f.tree.node_index = self.ui.index;
        f.lifted = self.ui.lifted;
        try f.arrange(self.ui.root, f.size);
        var same = true;
        var it = self.sizes.iterator();
        while (it.next()) |e| {
            const box = if (e.value_ptr.pass == self.pass) f.bounds(e.key_ptr.*) else null;
            const now: [2]f32 = if (box) |b| .{ b.width, b.height } else {
                self.sizes.removeByPtr(e.key_ptr);
                continue;
            };
            if (std.mem.eql(f32, &now, &e.value_ptr.value)) continue;
            e.value_ptr.value = now;
            same = false;
        }
        if (!final and self.reveal(&f)) same = false;
        if (!same and !final) return false;
        self.current +%= 1;
        self.frame = f;
        self.closers = self.ui.closers.items;
        self.interests = self.ui.interests.items;
        self.strokes = self.ui.strokes.items;
        self.trail.points.clearRetainingCapacity();
        self.shown = self.pass;
        return true;
    }

    /// Scroll to what got the focus. Returns whether anything moved.
    fn reveal(self: *Host, f: *embedded.Frame) bool {
        const id = self.focus_after orelse self.viewer.core.focus_node;
        if (id == self.seen) return false;
        self.seen = id;
        const box = f.bounds(id orelse return false) orelse return false;
        for (self.ui.areas.items) |area| {
            const r = area.node.computed_layout orelse continue;
            if (area.node.id == id or !interaction.inScope(area.node, id.?)) continue;
            const above = box.y - 8 - r.y;
            const below = box.y + box.height + 8 - r.y - r.height;
            const by = if (above < 0) above else if (below > 0) @min(below, above) else continue;
            area.offset.* = @max(0, area.offset.* + by);
            return true;
        }
        return false;
    }

    /// Bring focus, presses and text editing in line with the new frame. This
    /// drops them for elements that are gone, so call it after drawing on
    /// surfaces: objects there can have the focus too.
    pub fn finish(self: *Host) !*embedded.Frame {
        if (self.phase != .idle or self.frame == null) return error.NotReady;
        const f = &self.frame.?;
        const router = f.router(0);
        const core = &self.viewer.core;
        const before = core.focus_node;
        // Closing a layer that had the focus gives it back.
        var restore: ?u32 = null;
        var i = self.opened.items.len;
        while (i > 0) {
            i -= 1;
            const old = self.opened.items[i];
            for (f.layers.items) |layer| {
                if (layer.owner != null and layer.root.id == old.id) break;
            } else {
                restore = old.before;
                _ = self.opened.orderedRemove(i);
            }
        }
        if (before != null and f.tree.node_index.contains(before.?)) restore = null;
        try router.reconcile();
        if (restore) |id| if (f.tree.node_index.contains(id)) try router.focus(id, core.modality == .keyboard);
        for (f.layers.items, 0..) |layer, at| {
            if (layer.owner == null or layer.root.flags().pass_through) continue;
            for (self.opened.items) |old| {
                if (old.id == layer.root.id) break;
            } else {
                try self.opened.append(self.allocator, .{ .id = layer.root.id, .before = restore orelse before });
                if (router.enters(at, before)) try router.enter(layer.root.id);
            }
        }
        if (self.blur_after and self.focus_after == null) try router.focus(null, false);
        self.blur_after = false;
        // The element may have been built only in the first of two runs.
        if (self.focus_after) |id| if (f.tree.node_index.contains(id)) {
            self.focus_after = null;
            try router.focus(id, self.viewer.core.modality == .keyboard);
            if (self.viewer.core.editorFor(id)) |ed| {
                if (self.select_after) ed.selectAll() else ed.select(ed.current.text.len, ed.current.text.len);
            }
        };
        return f;
    }

    /// The ID for something drawn on a surface after the frame is ready. It
    /// lasts for as long as each frame asks for it. Give it to
    /// `Surface.object`, and to `Ui.chosen` while building the next frame.
    pub fn objectId(self: *Host, surface: u32, number: u64) !u32 {
        const e = try self.entry(std.hash.int(std.hash.int(number) +% surface));
        e.pass = @max(e.pass, self.shown);
        return e.id;
    }

    /// Forget what the frame on screen no longer has.
    fn sweep(self: *Host) void {
        var it = self.known.iterator();
        while (it.next()) |e| {
            if (self.kept(e.value_ptr.*, 0)) continue;
            if (e.value_ptr.state) |s| self.allocator.free(s);
            e.value_ptr.state = null;
            // While it is still leaving the screen, it may come back.
            if (!self.viewer.animator.tracks.contains(e.value_ptr.id)) self.known.removeByPtr(e.key_ptr);
        }
    }

    fn kept(self: *const Host, e: Entry, depth: u8) bool {
        if (e.pass >= self.shown) return true;
        return depth < 8 and self.kept(self.known.get(e.keeper orelse return false) orelse return false, depth + 1);
    }

    fn entry(self: *Host, path: u64) !*Entry {
        const slot = try self.known.getOrPut(self.allocator, path);
        if (!slot.found_existing) {
            slot.value_ptr.* = .{ .id = self.next_id };
            self.next_id += 1;
            if (self.next_id == UNKEYED) self.next_id = 1;
        }
        return slot.value_ptr;
    }
};

fn named(maybe: ?*Node, name: []const u8) ?*Node {
    const node = maybe orelse return null;
    if (interaction.disabled(node)) return null;
    if (node.props.action) |a| if (node.props.interactive == .clickable and std.mem.eql(u8, a, name)) return node;
    for (node.children.items) |child| if (named(child, name)) |n| return n;
    return null;
}

/// The scroll bar at a point. One around another is drawn over it.
fn barUnder(maybe: ?*Node, at: [2]f32) @FieldType(Host, "bar") {
    const node = maybe orelse return null;
    if (node.node_type == .scroll) {
        const r = node.computed_layout orelse return null;
        if (at[0] < r.x or at[1] < r.y or at[0] >= r.x + r.width or at[1] >= r.y + r.height) return null;
        if (layout.scrollBarAt(node, at[0], at[1])) |axis| {
            const b = layout.scrollBars(node)[axis].?;
            return .{ .id = node.id, .axis = axis, .grip = if (axis == 0) at[1] - b.y else at[0] - b.x };
        }
    }
    if (interaction.disabled(node)) return null;
    var i = node.children.items.len;
    while (i > 0) {
        i -= 1;
        if (barUnder(node.children.items[i], at)) |bar| return bar;
    }
    return null;
}

fn beneath(a: Allocator, maybe: ?*Node, x: f32, y: f32, out: *std.ArrayList(u32)) !void {
    const node = maybe orelse return;
    const r = node.computed_layout orelse return;
    const over = x >= r.x and y >= r.y and x < r.x + r.width and y < r.y + r.height;
    if (over) try out.append(a, node.id) else if (node.node_type == .scroll) return;
    for (node.children.items) |child| try beneath(a, child, x, y, out);
}

/// The element and everything it is in, also in other layers.
fn around(a: Allocator, f: *const embedded.Frame, id: u32, out: *std.ArrayList(u32)) !void {
    var at = id;
    var i = f.router(0).layerOf(id) orelse return;
    while (true) {
        const layer = f.layers.items[i];
        _ = try trace(a, layer.root, at, out);
        at = (layer.owner orelse return).id;
        i = layer.base;
    }
}

fn trace(a: Allocator, maybe: ?*Node, id: u32, out: *std.ArrayList(u32)) !bool {
    const node = maybe orelse return false;
    if (node.id == id) {
        try out.append(a, id);
        return true;
    }
    for (node.children.items) |child| if (try trace(a, child, id, out)) {
        try out.append(a, node.id);
        return true;
    };
    return false;
}

/// State names for the flags that are set. Every combination is made by the
/// compiler, so this costs nothing at run time:
///     states(.{ .selected = i == at, .disabled = false })
pub fn states(flags: anytype) []const []const u8 {
    const fields = std.meta.fields(@TypeOf(flags));
    const table = comptime build: {
        var all: [1 << fields.len][]const []const u8 = undefined;
        for (&all, 0..) |*list, bits| {
            var names: []const []const u8 = &.{};
            for (fields, 0..) |f, i| if (bits >> i & 1 != 0) {
                names = names ++ [_][]const u8{f.name};
            };
            list.* = names;
        }
        break :build all;
    };
    var bits: usize = 0;
    inline for (fields, 0..) |f, i| bits |= @as(usize, @intFromBool(@field(flags, f.name))) << i;
    return table[bits];
}
