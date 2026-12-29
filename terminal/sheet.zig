//! What an app wants, and what it gets instead or as well: one row for each
//! want, with everything that satisfies its interface to choose from. It only
//! holds the choices. Whoever shows it says when they count.
const std = @import("std");
const vp = @import("viewport");
const package = @import("package.zig");
const grants = @import("grants.zig");
const Allocator = std.mem.Allocator;
const Provider = grants.Provider;
const Tag = std.meta.Tag(Provider);
const Ui = vp.ui.Ui;
const w = vp.widgets;
const forms = vp.forms;

const Choice = struct { tag: Tag, label: []const u8, write: bool = false };

fn choicesOf(of: grants.Interface) []const Choice {
    return switch (of) {
        .files => &.{
            .{ .tag = .own, .label = "A folder of its own, which is kept" },
            .{ .tag = .temporary, .label = "An empty folder, deleted afterwards" },
            .{ .tag = .folder, .label = "One of my folders, only to read" },
            .{ .tag = .folder, .label = "One of my folders, to read and change", .write = true },
            .{ .tag = .none, .label = "Nothing" },
        },
        .camera => &.{
            .{ .tag = .none, .label = "Nothing" },
            .{ .tag = .color, .label = "A color" },
            .{ .tag = .file, .label = "A picture or video" },
            .{ .tag = .device, .label = "A real camera" },
            .{ .tag = .command, .label = "What a command writes" },
        },
        .net => &.{
            .{ .tag = .none, .label = "Nothing" },
            .{ .tag = .server, .label = "Only the server it is from" },
            .{ .tag = .hosts, .label = "Only some servers" },
            .{ .tag = .internet, .label = "The whole internet" },
            .{ .tag = .replies, .label = "Recorded answers from a folder" },
        },
        .program => &.{
            .{ .tag = .offered, .label = "The program that offered it" },
            .{ .tag = .command, .label = "A command of mine" },
            .{ .tag = .none, .label = "Nothing" },
        },
        .content => &.{
            .{ .tag = .given, .label = "The file that I named" },
            .{ .tag = .file, .label = "Another file" },
            .{ .tag = .none, .label = "Nothing" },
        },
    };
}

const Row = struct {
    want: *const package.Want,
    of: ?grants.Interface,
    tag: Tag = .none,
    write: bool = false,
    color: [3]u8 = .{ 70, 110, 160 },
    /// A path, command or list of servers for each kind.
    text: std.EnumArray(Tag, []const u8) = .initFill(""),
};

const Entry = struct { name: []const u8, folder: bool };

/// Looking for a path.
const Look = struct {
    row: usize,
    /// Or else a file.
    folder: bool,
    path: []const u8,
    entries: []const Entry = &.{},
    problem: []const u8 = "",
    arena: std.heap.ArenaAllocator,
};

pub const Sheet = struct {
    /// Holds what is typed. All of it is small.
    arena: std.heap.ArenaAllocator,
    io: std.Io,
    from: []const u8,
    /// Where the program is that offered it, if one did.
    via: []const u8,
    rows: []Row,
    look: ?Look = null,

    pub fn init(gpa: Allocator, io: std.Io, wants: []const package.Want, from: []const u8, via: []const u8, now: []const Provider) !Sheet {
        var s: Sheet = .{ .arena = .init(gpa), .io = io, .from = from, .via = via, .rows = undefined };
        errdefer s.arena.deinit();
        s.rows = try s.arena.allocator().alloc(Row, wants.len);
        for (s.rows, wants, now) |*r, *want, p| {
            r.* = .{ .want = want, .of = grants.interfaceOf(want), .tag = p };
            switch (p) {
                .folder => |f| {
                    r.write = f.write;
                    r.text.set(.folder, try s.arena.allocator().dupe(u8, f.path));
                },
                .color => |c| r.color = c,
                inline .file, .device, .command, .hosts, .replies => |v, tag| r.text.set(tag, try s.arena.allocator().dupe(u8, v)),
                else => {},
            }
        }
        return s;
    }

    pub fn deinit(s: *Sheet) void {
        if (s.look) |*l| l.arena.deinit();
        s.arena.deinit();
    }

    /// What is chosen in a row, or an error if something is missing.
    pub fn provider(s: *const Sheet, a: Allocator, i: usize) !Provider {
        const r = &s.rows[i];
        const of = r.of orelse return .none;
        return switch (r.tag) {
            .color => .{ .color = r.color },
            .folder => .{ .folder = .{ .path = try grants.absolute(a, r.text.get(.folder)), .write = r.write } },
            .file, .device, .command, .hosts, .replies => grants.read(a, of, try std.fmt.allocPrint(a, "{t}:{s}", .{ r.tag, r.text.get(r.tag) })),
            .none => .none,
            .own => .own,
            .temporary => .temporary,
            .server => .server,
            .internet => .internet,
            .offered => .offered,
            .given => .given,
        };
    }

    /// The rows, inside a form.
    pub fn build(s: *Sheet, ui: *Ui, form: *forms.Form) !void {
        const a = ui.arena;
        for (s.rows, 0..) |*r, i| {
            // Each on its own line, since what it is for says more than a name.
            const box = ui.begin(r.want.name, .box, .{ .direction = .column, .gap = 4, .padding = .{ .sides = .{ 10, 12, 10, 12 } }, .border = .{ .width = .{ .uniform = 1 }, .color = .token(vp.slots.TokenSlot.border) }, .border_radius = 8, .role = .group });
            box.props.name = r.want.name;
            defer ui.end();
            const title = w.text(ui, if (r.of) |of| try std.fmt.allocPrint(a, "{s}: {s}", .{ switch (of) {
                .files => "Files",
                .camera => "Camera",
                .net => "Network",
                .program => "Program",
                .content => "File to show",
            }, r.want.name }) else r.want.interface);
            ui.look(title).weight = .semibold;
            if (r.want.why.len > 0) quiet(ui, try std.fmt.allocPrint(a, "“{s}”", .{r.want.why}));
            const of = r.of orelse {
                quiet(ui, "This version of vp has nothing for this, so it gets nothing.");
                continue;
            };
            const all = choicesOf(of);
            const labels = try a.alloc([]const u8, all.len);
            var selected: usize = 0;
            for (all, labels, 0..) |c, *label, n| {
                label.* = if (c.tag == .server) (if (s.from.len > 0) try std.fmt.allocPrint(a, "Only {s}, where it is from", .{s.from}) else "Only the server it is from (none)") else if (c.tag == .offered and s.via.len == 0) "The program that offered it (none)" else c.label;
                if (c.tag == r.tag and c.write == r.write) selected = n;
            }
            form.row("It gets", .{ .key = r.want.name });
            if (w.select(ui, "choice", .{ .name = try std.fmt.allocPrint(a, "What {s} gets", .{r.want.name}), .labels = labels, .selected = selected })) |n| {
                r.tag = all[n].tag;
                r.write = all[n].write;
                if (r.tag == .device and r.text.get(.device).len == 0) r.text.set(.device, "/dev/video0");
                ui.refresh();
            }
            switch (r.tag) {
                .color => {
                    if (forms.color(ui, "color", .{ .name = "Color", .value = .{ r.color[0], r.color[1], r.color[2], 255 } })) |c| r.color = c[0..3].*;
                },
                .folder, .file, .replies, .device, .command, .hosts => {
                    _ = w.row(ui, 6);
                    const node = w.fieldNode(ui, "text", .{
                        .name = switch (r.tag) {
                            .command => "Command",
                            .hosts => "Servers",
                            else => "Path",
                        },
                        .value = r.text.get(r.tag),
                        .placeholder = switch (r.tag) {
                            .command => if (of == .program) "Reads and writes messages" else "Writes raw RGBA, {width} by {height}",
                            .hosts => "one.example, two.example",
                            else => "/path",
                        },
                    });
                    ui.look(node).flex = 1;
                    if (ui.edited(node)) |v| r.text.set(r.tag, try s.arena.allocator().dupe(u8, v));
                    if (r.tag != .command and r.tag != .hosts) if (w.button(ui, "find", .{ .label = "Choose…" })) try s.find(i);
                    ui.end();
                    if (s.provider(a, i)) |p| {
                        if (missing(a, p)) form.flaw("There is no such thing");
                    } else |err| form.flaw(switch (err) {
                        error.BadHost => "Not the names of servers",
                        else => "Something is missing",
                    });
                },
                else => {},
            }
            form.endRow();
        }
    }

    /// What the choices mean together: one of them may read what another can
    /// send away. Null if there is nothing to say.
    pub fn risk(s: *const Sheet, a: Allocator) !?[]const u8 {
        var seen: std.ArrayList([]const u8) = .empty;
        var told: std.ArrayList([]const u8) = .empty;
        for (0..s.rows.len) |i| {
            const p = s.provider(a, i) catch continue;
            if (try p.reveals(a)) |v| try seen.append(a, v);
            if (try p.reaches(a, s.from, s.via)) |v| try told.append(a, v);
        }
        if (seen.items.len == 0 or told.items.len == 0) return null;
        return try std.fmt.allocPrint(a, "Together this lets it send {s} to {s}.", .{ try std.mem.join(a, " and ", seen.items), try std.mem.join(a, " and ", told.items) });
    }

    // ── Finding a path ────────────────────────────────────────────────

    fn find(s: *Sheet, i: usize) !void {
        const r = &s.rows[i];
        var arena: std.heap.ArenaAllocator = .init(s.arena.child_allocator);
        errdefer arena.deinit();
        const folder = r.tag == .folder or r.tag == .replies;
        const text = r.text.get(r.tag);
        const known = if (text.len > 0) grants.absolute(arena.allocator(), text) catch null else null;
        const path = if (known) |p| (if (folder) p else std.fs.path.dirname(p) orelse "/") else if (r.tag == .device) "/dev" else grants.absolute(arena.allocator(), "~") catch "/";
        s.look = .{ .row = i, .folder = folder, .path = path, .arena = arena };
        s.fill(path) catch {
            const home = grants.absolute(s.look.?.arena.allocator(), "~") catch "/";
            try s.fill(home);
        };
    }

    fn fill(s: *Sheet, path: []const u8) !void {
        const l = &s.look.?;
        const a = l.arena.allocator();
        var dir = try std.Io.Dir.cwd().openDir(s.io, path, .{ .iterate = true });
        defer dir.close(s.io);
        var out: std.ArrayList(Entry) = .empty;
        var it = dir.iterate();
        while (try it.next(s.io)) |e| {
            if (e.name[0] == '.' or !std.unicode.utf8ValidateSlice(e.name)) continue;
            const kind = if (e.kind == .sym_link) (dir.statFile(s.io, e.name, .{}) catch continue).kind else e.kind;
            const cameras = s.rows[l.row].tag == .device;
            if (cameras and !std.mem.startsWith(u8, e.name, "video")) continue;
            if (kind != .directory and l.folder) continue;
            try out.append(a, .{ .name = try a.dupe(u8, e.name), .folder = kind == .directory });
        }
        std.mem.sort(Entry, out.items, {}, struct {
            fn before(_: void, x: Entry, y: Entry) bool {
                if (x.folder != y.folder) return x.folder;
                return std.ascii.lessThanIgnoreCase(x.name, y.name);
            }
        }.before);
        l.entries = out.items;
        l.path = try a.dupe(u8, path);
        l.problem = "";
    }

    /// The dialog for that, if it is open. Build it outside the form.
    pub fn browse(s: *Sheet, ui: *Ui) !void {
        const l = if (s.look) |*l| l else return;
        const d = w.dialog(ui, "look", if (l.folder) "Choose a folder" else "Choose a file", 460);
        var go: ?[]const u8 = null;
        var pick: ?[]const u8 = null;
        {
            _ = w.row(ui, 8);
            defer ui.end();
            if (w.button(ui, "up", .{ .label = "Up", .disabled = l.path.len <= 1 })) go = std.fs.path.dirname(l.path) orelse "/";
            const at = w.text(ui, l.path);
            ui.look(at).flex = 1;
        }
        {
            const frame = ui.begin("frame", .box, .{ .direction = .column, .height = .{ .number = 280 } });
            _ = frame;
            defer ui.end();
            const rows = w.list(ui, "entries", .{ .name = "What is there", .count = l.entries.len, .row_height = 32 });
            defer rows.close();
            for (rows.first..rows.end) |i| {
                const e = l.entries[i];
                _ = rows.row(i, i);
                defer ui.end();
                const b = w.buttonNode(ui, "open", .{ .label = if (e.folder) try std.fmt.allocPrint(ui.arena, "{s}/", .{e.name}) else e.name, .flat = true });
                if (!ui.clicked(b)) continue;
                const path = try std.fs.path.join(l.arena.allocator(), &.{ l.path, e.name });
                if (e.folder) go = path else pick = path;
            }
        }
        if (l.entries.len == 0) quiet(ui, "Nothing to choose here.");
        if (l.problem.len > 0) quiet(ui, l.problem);
        var done = ui.dismissed(d);
        {
            _ = ui.begin(null, .box, .{ .direction = .row, .justify = .end, .gap = 8 });
            defer ui.end();
            if (w.button(ui, "cancel", .{ .label = "Cancel" })) done = true;
            if (l.folder and w.button(ui, "use", .{ .label = "Use this folder", .primary = true })) pick = l.path;
        }
        ui.end();
        if (pick) |path| {
            const r = &s.rows[l.row];
            r.text.set(r.tag, try s.arena.allocator().dupe(u8, path));
            done = true;
        } else if (go) |path| {
            s.fill(path) catch {
                l.problem = "This folder cannot be opened.";
            };
            ui.refresh();
        }
        if (done) {
            l.arena.deinit();
            s.look = null;
            ui.refresh();
        }
    }
};

pub fn missing(a: Allocator, p: Provider) bool {
    const path = switch (p) {
        .folder => |f| f.path,
        .file, .device, .replies => |f| f,
        else => return false,
    };
    const name = a.dupeZ(u8, path) catch return false;
    return std.c.access(name, 0) != 0;
}

/// Said where nobody misses it, and read out when it comes up.
pub fn careful(ui: *Ui, key: []const u8, content: []const u8) void {
    const node = ui.add(key, .text, .{ .role = .status });
    node.props.content = content;
    ui.look(node).color = .token(vp.slots.TokenSlot.error_token);
    ui.look(node).weight = .semibold;
}

pub fn quiet(ui: *Ui, content: []const u8) void {
    const node = w.text(ui, content);
    ui.look(node).color = .token(vp.slots.TokenSlot.text_secondary);
}

test "what the choices mean together" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const wants = [_]package.Want{ .{ .name = "notes", .interface = "files" }, .{ .name = "web", .interface = "net" } };
    var s: Sheet = try .init(t.allocator, t.io, &wants, "a.example", "", &.{ .{ .folder = .{ .path = "/tmp/notes" } }, .server });
    defer s.deinit();
    try t.expectEqualStrings("Together this lets it send everything in /tmp/notes to a.example.", (try s.risk(arena.allocator())).?);
    s.rows[1].tag = .none;
    try t.expect(try s.risk(arena.allocator()) == null);
    s.rows[1].tag = .internet;
    s.rows[0].tag = .own;
    try t.expect(try s.risk(arena.allocator()) == null);
}
