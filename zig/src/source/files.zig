//! Asking the host for what only it can do: files, the clipboard, links,
//! notifications and the window itself. The app
//! says what it wants while it builds, under a name of its choice, and gets the
//! answer in a later event under the same name. See `Ui.openFile`.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// Such as "Pictures", with "png" and "jpg".
pub const Kind = struct { name: []const u8, extensions: []const []const u8 };

pub const Open = struct {
    title: []const u8 = "",
    kinds: []const Kind = &.{},
    /// The user can choose several. Each comes in an answer of its own.
    many: bool = false,
    /// Only the place, for an app that reads the file itself. A page in a
    /// browser cannot do that, and gets the contents too.
    unread: bool = false,
};

pub const Save = struct {
    data: []const u8,
    title: []const u8 = "",
    kinds: []const Kind = &.{},
    /// Suggested to the user.
    name: []const u8 = "",
    /// From an earlier answer. The file there is replaced without a question.
    place: []const u8 = "",
    /// Ask the user in any case, beginning at `place`.
    ask: bool = false,
};

pub const File = struct {
    /// Where to save it again. A path on a desktop. In a browser it means
    /// something only to this page, and is empty if the page cannot write there.
    place: []const u8,
    name: []const u8,
    /// Empty after saving. Borrowed until the end of the event.
    data: []const u8 = "",
    /// No more come from the same question.
    last: bool = true,
};

pub const Answer = union(enum) {
    file: File,
    canceled,
    /// What went wrong, from the system.
    failed: []const u8,
};

/// What the host is to do. It answers with `Message` "file" and this ID.
pub const Request = struct {
    id: u32 = 0,
    /// `copy` puts its data on the clipboard, as text. `paste` answers with
    /// `Message` "paste", if there is text.
    /// `select` and `selected` are the same for what was last selected with
    /// the pointer, on systems that have this besides the clipboard. The data
    /// of `link` is an address, of `notify` a text under `title`, and of
    /// `title` the title of the window. `attention` marks the window in the
    /// taskbar, and `fullscreen` begins or ends that.
    what: enum { open, save, close, copy, paste, select, selected, link, notify, title, attention, fullscreen },
    title: []const u8 = "",
    kinds: []const Kind = &.{},
    many: bool = false,
    unread: bool = false,
    name: []const u8 = "",
    place: []const u8 = "",
    ask: bool = false,
    /// How much of `Files.data` is for this one, after those before it.
    size: usize = 0,
};

pub const Reply = struct { name: []const u8, answer: Answer };

pub const Files = struct {
    /// The host said that it does this. Otherwise every question fails.
    able: bool = false,
    /// For the requests, which outlast the build that made them.
    arena: std.heap.ArenaAllocator,
    requests: std.ArrayList(Request) = .empty,
    data: std.ArrayList(u8) = .empty,
    waiting: std.ArrayList(struct { id: u32, name: []const u8 }) = .empty,
    next_id: u32 = 1,

    pub fn init(allocator: Allocator) Files {
        return .{ .arena = .init(allocator) };
    }

    pub fn deinit(self: *Files) void {
        const allocator = self.arena.child_allocator;
        for (self.waiting.items) |w| allocator.free(w.name);
        self.waiting.deinit(allocator);
        self.arena.deinit();
    }

    /// The host has them. Before the next event.
    pub fn sent(self: *Files) void {
        self.requests = .empty;
        self.data = .empty;
        _ = self.arena.reset(.{ .retain_with_limit = 1 << 16 });
    }

    pub fn ask(self: *Files, name: []const u8, request: Request, data: []const u8) !void {
        const a = self.arena.allocator();
        const allocator = self.arena.child_allocator;
        var r = request;
        r.id = self.next_id;
        r.size = data.len;
        r.title = try a.dupe(u8, r.title);
        r.name = try a.dupe(u8, r.name);
        r.place = try a.dupe(u8, r.place);
        const kinds = try a.alloc(Kind, r.kinds.len);
        for (kinds, r.kinds) |*to, from| {
            const extensions = try a.alloc([]const u8, from.extensions.len);
            for (extensions, from.extensions) |*x, e| x.* = try a.dupe(u8, e);
            to.* = .{ .name = try a.dupe(u8, from.name), .extensions = extensions };
        }
        r.kinds = kinds;
        try self.data.appendSlice(a, data);
        try self.requests.append(a, r);
        if (r.what == .open or r.what == .save) {
            const known = try allocator.dupe(u8, name);
            errdefer allocator.free(known);
            try self.waiting.append(allocator, .{ .id = r.id, .name = known });
        }
        self.next_id += 1;
    }

    /// The name of the question that this answers. `arena` keeps it.
    pub fn answered(self: *Files, arena: Allocator, id: u32, last: bool) !?[]const u8 {
        for (self.waiting.items, 0..) |w, i| if (w.id == id) {
            const name = try arena.dupe(u8, w.name);
            if (last) {
                self.arena.child_allocator.free(w.name);
                _ = self.waiting.orderedRemove(i);
            }
            return name;
        };
        return null;
    }
};

/// The last part of a path, on any system.
pub fn nameOf(place: []const u8) []const u8 {
    const windows = std.mem.startsWith(u8, place, "\\\\") or (place.len > 2 and place[1] == ':' and place[2] == '\\');
    const at = std.mem.lastIndexOfAny(u8, place, if (windows) "/\\" else "/") orelse return place;
    return place[at + 1 ..];
}
