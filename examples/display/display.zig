//! Large text for a screen that others look at, sent by something else while it
//! runs. It shows one page as large as it fits, and what comes next. `main.zig`
//! gets the pages from its input, and in a browser the page around it sends them.
const std = @import("std");
const vp = @import("viewport");
const Ui = vp.ui.Ui;
const Token = vp.slots.TokenSlot;
const w = vp.widgets;
pub const c = @cImport({
    @cInclude("viewport_runtime.h");
});
const gpa = if (@import("builtin").cpu.arch.isWasm()) std.heap.wasm_allocator else std.heap.c_allocator;

pub const Display = struct {
    host: vp.ui.Host,
    fonts: vp.shared_text.Table,
    arena: std.heap.ArenaAllocator = .init(gpa),
    /// All pages, with an empty line between them.
    text: std.ArrayList(u8) = .empty,
    pages: std.ArrayList([]const u8) = .empty,
    at: usize = 0,
    /// How many of the next pages show.
    ahead: usize = 2,

    pub fn create(fonts: *const c.VpTextTable) !*Display {
        const d = try gpa.create(Display);
        errdefer gpa.destroy(d);
        d.* = .{ .host = try .init(gpa), .fonts = @as(*const vp.shared_text.Table, @ptrCast(@alignCast(fonts))).* };
        return d;
    }

    pub fn destroy(d: *Display) void {
        d.host.deinit();
        d.arena.deinit();
        d.text.deinit(gpa);
        d.pages.deinit(gpa);
        gpa.destroy(d);
    }

    /// `@N` goes to a page, counted from 1. Anything else is all pages anew.
    /// Only on the thread of the window.
    pub fn receive(d: *Display, message: []const u8) !void {
        if (!std.unicode.utf8ValidateSlice(message)) return;
        if (message.len > 0 and message[0] == '@') {
            d.go(std.math.sub(usize, std.fmt.parseInt(usize, std.mem.trim(u8, message[1..], " \r\n"), 10) catch return, 1) catch 0);
            return;
        }
        d.pages.clearRetainingCapacity();
        d.text.clearRetainingCapacity();
        try d.text.appendSlice(gpa, message);
        var parts = std.mem.splitSequence(u8, d.text.items, "\n\n");
        while (parts.next()) |part| {
            const page = std.mem.trim(u8, part, "\r\n");
            if (page.len > 0) try d.pages.append(gpa, page);
        }
        d.go(d.at);
    }

    fn go(d: *Display, page: usize) void {
        d.at = @min(page, d.pages.items.len -| 1);
    }

    fn build(d: *Display, ui: *Ui) void {
        const top = ui.parent().?;
        ui.look(top).background = .{ .literal = "#000000" };
        ui.look(top).padding = .{ .uniform = 32 };
        ui.look(top).gap = 24;
        if (ui.shortcut("ArrowRight") or ui.shortcut("Space")) d.go(d.at + 1);
        if (ui.shortcut("ArrowLeft")) d.go(d.at -| 1);
        if (ui.shortcut("f")) ui.fullscreen();
        if (d.pages.items.len == 0) {
            _ = large(ui, "empty", "Nothing to show yet", 24, .{ .literal = "#808080" });
            return;
        }
        const width = ui.host.view.width - 64;
        const height = ui.host.view.height - 64;
        const next = d.pages.items[d.at + 1 ..][0..@min(d.ahead, d.pages.items.len - d.at - 1)];
        // What is next gets a third of the height, also when there is nothing,
        // so that the size of the page does not depend on it.
        {
            const now = ui.begin("now", .box, .{ .direction = .column, .justify = .center, .flex = 2 });
            defer ui.end();
            _ = now;
            const page = d.pages.items[d.at];
            const node = large(ui, d.at, page, fit(ui, page, width, height * 2 / 3 - 24, 160), .{ .literal = "#ffffff" });
            // A page that is new comes in. One with the same key stays as it is.
            ui.look(node).transition = .{ .duration = 150 };
            ui.look(node).enter = .{ .opacity = 0 };
        }
        const below = ui.begin("next", .box, .{ .direction = .row, .gap = 24, .flex = 1 });
        defer ui.end();
        below.props.name = "Next";
        const share = (width - 24 * @as(f32, @floatFromInt(d.ahead -| 1))) / @as(f32, @floatFromInt(@max(1, d.ahead)));
        for (next, d.at + 1..) |page, i| {
            const node = large(ui, i, page, fit(ui, page, share, height / 3, 48), .{ .literal = "#e8b84a" });
            ui.look(node).width = .{ .number = share };
        }
    }

    /// One event: change the data, build, and hand over what to draw.
    fn update(d: *Display, view: *const c.VpView, e: *const c.VpEvent, out: *c.VpFrame) !bool {
        const host = &d.host;
        const kind = slice(e.kind);
        // An event of our own, for the page around a browser build. For the
        // framework it is as if data had changed.
        const ours = std.mem.eql(u8, kind, "app:pages");
        if (ours) try d.receive(slice(e.text));
        _ = d.arena.reset(.retain_capacity);
        const a = d.arena.allocator();
        var stack = d.fonts.asTextStack();
        const event = try host.read(.{ .kind = if (ours) "layout" else kind, .text = slice(e.text), .x = e.x, .y = e.y, .target = e.target, .modifiers = e.modifiers, .a = e.a, .b = e.b, .dx = e.dx, .dy = e.dy, .zoom = e.zoom, .data = slice(e.data) });
        try host.begin(.{ .width = view.width, .height = view.height, .stack = &stack, .time = if (e.time > 0) e.time else null, .still = e.less_motion != 0 }, event);
        while (try host.next()) |ui| d.build(ui);
        const frame = try host.finish();
        out.same = @intFromBool(host.same);
        if (host.same) return host.handled;
        // The frame may be drawn many times, so not in its own memory.
        var shown = frame.*;
        shown.arena = a;
        out.scene = @bitCast(try shown.drawList(view.scale));
        const state = try host.state(a, frame);
        const data = host.files.data.items;
        out.state = .{ .ptr = state.ptr, .len = state.len };
        out.data = .{ .ptr = data.ptr, .len = data.len };
        frame.stack = null;
        return host.handled;
    }
};

fn large(ui: *Ui, key: anytype, content: []const u8, size: f32, color: vp.types.ColorRef) *vp.ui.Node {
    const node = ui.add(key, .text, .{ .weight = .bold, .line_height = 1.2 });
    node.props.content = content;
    ui.look(node).size = size;
    ui.look(node).color = color;
    return node;
}

/// The largest size at which the text fits, with its lines broken where they
/// have to be. All widths grow with the size, so one measurement is enough.
fn fit(ui: *Ui, content: []const u8, width: f32, height: f32, most: f32) f32 {
    const base = 14;
    const space = ui.measure("x x", .bold) - ui.measure("xx", .bold);
    var size = most;
    while (size > 12) : (size *= 0.96) {
        const room = width * base / size;
        var rows: f32 = 0;
        var widest: f32 = 0;
        var lines = std.mem.splitScalar(u8, content, '\n');
        while (lines.next()) |line| {
            rows += 1;
            var x: f32 = 0;
            var words = std.mem.tokenizeAny(u8, line, " \r");
            while (words.next()) |word| {
                const long = ui.measure(word, .bold);
                widest = @max(widest, long);
                if (x > 0 and x + space + long > room) {
                    rows += 1;
                    x = 0;
                }
                x += long + if (x > 0) space else 0;
            }
        }
        if (widest <= room and rows * size * 1.2 <= height) break;
    }
    return size;
}

fn slice(b: c.VpBytes) []const u8 {
    return if (b.len == 0) "" else b.ptr[0..b.len];
}

pub fn onEvent(user: ?*anyopaque, view: [*c]const c.VpView, event: [*c]const c.VpEvent, out: [*c]c.VpFrame) callconv(.c) i32 {
    const d: *Display = @ptrCast(@alignCast(user.?));
    const handled = d.update(view.?, event.?, out.?) catch |err| return -@as(i32, @intFromError(err));
    return @intFromBool(handled);
}

fn onDestroy(user: ?*anyopaque) callconv(.c) void {
    Display.destroy(@ptrCast(@alignCast(user.?)));
}

export fn vp_web_open(fonts: [*c]const c.VpTextTable, out: [*c]c.VpClient) i32 {
    const d = Display.create(fonts) catch return -1;
    out[0].user = d;
    out[0].update = onEvent;
    out[0].destroy = onDestroy;
    return 0;
}
