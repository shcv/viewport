//! The screen of a terminal: what libghostty-vt made of a program's output,
//! kept in rows of runs that are quick to draw. Only rows that changed are read
//! again. It answers keys, the pointer and pastes with what the program expects.
//!
//! What a program prints can only show something. It cannot read files or the
//! clipboard, or have the terminal type for it, beyond the fixed answers to
//! questions such as where the cursor is. What it asks for, such as to fill the
//! clipboard, waits in `asks` for the app to decide.
const std = @import("std");
pub const c = @cImport({
    @cInclude("ghostty/vt.h");
});
const Allocator = std.mem.Allocator;
const links = @import("links.zig");
const marks = @import("viewport").marks;
const Results = @import("results.zig").Results;
pub const Theme = @import("config.zig").Theme;

pub const Color = [3]u8;

pub const Run = struct {
    col: u16,
    cols: u16,
    color: Color,
    text: []const u8 = "",
    /// A box or block character, which has to meet its neighbors exactly.
    drawn: u21 = 0,
    bold: bool = false,
    italic: bool = false,
};
pub const Span = struct { col: u16, cols: u16, color: Color };
pub const Line = struct { span: Span, kind: enum { under, twice, through, over } };

pub const Row = struct {
    arena: std.heap.ArenaAllocator,
    backs: std.ArrayList(Span) = .empty,
    runs: std.ArrayList(Run) = .empty,
    lines: std.ArrayList(Line) = .empty,
    chosen: ?[2]u16 = null,
    /// The line goes on in the next row.
    wraps: bool = false,
    /// It has links that the program made.
    linked: bool = false,
};

/// What a program asked for since the app last looked. Only the last of each,
/// so that a flood of them costs nothing.
pub const Asks = struct {
    rang: bool = false,
    notice: ?Notice = null,
    /// For the clipboard, or for what was last selected.
    clip: ?struct { text: []const u8, selection: bool } = null,
    /// A command ended, with this result and after this many seconds.
    ended: ?struct { code: ?i32, after: f64 } = null,

    pub const Notice = struct { title: []const u8, body: []const u8 };
};

pub const Progress = struct { state: enum { normal, failed, unknown, paused }, percent: ?u7 = null };

/// An address, and the cells that show it.
pub const Link = struct {
    address: []const u8,
    /// Made by the program, so what it shows can be something else.
    hidden: bool,
    /// The row and the columns, for each row it is in.
    spans: []const struct { row: u16, col: u16, cols: u16 },

    pub fn covers(l: *const Link, x: u16, y: u16) bool {
        return for (l.spans) |s| {
            if (s.row == y and x >= s.col and x < s.col + s.cols) break true;
        } else false;
    }
};

/// A picture that the program put here, in cells from the top left.
pub const Image = struct {
    id: u32,
    generation: u64,
    layer: enum { back, under, over },
    z: i32,
    col: i32,
    row: i32,
    offset: [2]u32,
    size: [2]u32,
    source: [4]u32,
};

pub const Options = struct {
    scrollback: usize = 20 << 20,
    images: u64 = 128 << 20,
    contrast: f32 = 1,
    cursor: @import("config.zig").Config.Cursor = .block,
    blink: bool = true,
};

pub const Screen = struct {
    gpa: Allocator,
    terminal: c.GhosttyTerminal = null,
    render: c.GhosttyRenderState = null,
    rows_at: c.GhosttyRenderStateRowIterator = null,
    cells: c.GhosttyRenderStateRowCells = null,
    keys: c.GhosttyKeyEncoder = null,
    key: c.GhosttyKeyEvent = null,
    mice: c.GhosttyMouseEncoder = null,
    mouse: c.GhosttyMouseEvent = null,
    rows: std.ArrayList(Row) = .empty,
    cols: u16,
    cell: [2]u32 = .{ 1, 1 },
    colors: c.GhosttyRenderStateColors = undefined,
    cursor: c.GhosttyRenderStateCursor = undefined,
    /// For the program. The owner sends it and empties it.
    out: std.ArrayList(u8) = .empty,
    images: c.GhosttyRenderStateImageIterator = null,
    search: c.GhosttySearch = null,
    asks: Asks = .{},
    /// What to do when a program wants to fill the clipboard.
    clipboard: enum { ask, allow, deny } = .ask,
    progress: ?Progress = null,
    contrast: f32 = 1,
    dark: bool = true,
    /// When the program that runs in the shell began.
    began: ?f64 = null,
    /// Since when the program wants nothing new to show.
    holding: ?f64 = null,
    /// Where a drag began, counted from the first line that is kept.
    anchor: ?[2]u32 = null,
    turned: f32 = 0,
    finder: marks.Finder,
    /// Pictures that a program prints as they are.
    raw: @import("raw.zig").Raw,
    /// When it last printed something.
    fed: f64 = 0,
    results: Results,
    /// Of apps that the program offers. The owner takes them.
    heard: @import("offers.zig").Heard = .{},
    /// The height of a line, in the units of the page.
    line: f32 = 18,

    pub fn create(gpa: Allocator, cols: u16, rows: u16, theme: *const Theme, o: Options) !*Screen {
        const s = try gpa.create(Screen);
        s.* = .{ .gpa = gpa, .cols = cols, .finder = .{ .gpa = gpa }, .raw = .{ .gpa = gpa }, .results = .{ .gpa = gpa } };
        errdefer s.destroy();
        try ok(c.ghostty_terminal_new(null, &s.terminal, cols, rows));
        try ok(c.ghostty_render_state_new(null, &s.render));
        try ok(c.ghostty_render_state_row_iterator_new(null, &s.rows_at));
        try ok(c.ghostty_render_state_row_cells_new(null, &s.cells));
        try ok(c.ghostty_key_encoder_new(null, &s.keys));
        try ok(c.ghostty_key_event_new(null, &s.key));
        try ok(c.ghostty_mouse_encoder_new(null, &s.mice));
        try ok(c.ghostty_mouse_event_new(null, &s.mouse));
        try ok(c.ghostty_terminal_set(s.terminal, c.GHOSTTY_TERMINAL_OPT_USERDATA, s));
        try ok(c.ghostty_terminal_set(s.terminal, c.GHOSTTY_TERMINAL_OPT_WRITE_PTY, @ptrCast(&answer)));
        inline for (.{
            .{ c.GHOSTTY_TERMINAL_OPT_BELL, &rang },
            .{ c.GHOSTTY_TERMINAL_OPT_XTVERSION, &version },
            .{ c.GHOSTTY_TERMINAL_OPT_COLOR_SCHEME, &scheme },
            .{ c.GHOSTTY_TERMINAL_OPT_CLIPBOARD_WRITE, &clip },
            .{ c.GHOSTTY_TERMINAL_OPT_DESKTOP_NOTIFICATION, &notice },
            .{ c.GHOSTTY_TERMINAL_OPT_PROGRESS_REPORT, &report },
            .{ c.GHOSTTY_TERMINAL_OPT_SEMANTIC_PROMPT, &prompt },
            .{ c.GHOSTTY_TERMINAL_OPT_RENDER_HOLD, &hold },
        }) |e| try ok(c.ghostty_terminal_set(s.terminal, e[0], @ptrCast(e[1])));
        try ok(c.ghostty_render_state_image_iterator_new(null, &s.images));
        // Emoji of several characters are one, as most programs expect by now.
        const joined: c.GhosttyTerminalModeConfig = .{ .mode = c.ghostty_mode_new(2027, false), .value = true };
        _ = c.ghostty_terminal_set(s.terminal, c.GHOSTTY_TERMINAL_OPT_MODE_DEFAULT, &joined);
        try s.set(o);
        try s.paint(theme);
        return s;
    }

    /// Take on settings.
    pub fn set(s: *Screen, o: Options) !void {
        _ = c.ghostty_terminal_set(s.terminal, c.GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_STORAGE_LIMIT, &o.images);
        try ok(c.ghostty_terminal_set(s.terminal, c.GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES, &o.scrollback));
        const style: c.GhosttyCursorStyle = switch (o.cursor) {
            .bar => c.GHOSTTY_CURSOR_STYLE_BAR,
            .underline => c.GHOSTTY_CURSOR_STYLE_UNDERLINE,
            .block => c.GHOSTTY_CURSOR_STYLE_BLOCK,
            .block_hollow => c.GHOSTTY_CURSOR_STYLE_BLOCK_HOLLOW,
        };
        _ = c.ghostty_terminal_set(s.terminal, c.GHOSTTY_TERMINAL_OPT_DEFAULT_CURSOR_STYLE, &style);
        _ = c.ghostty_terminal_set(s.terminal, c.GHOSTTY_TERMINAL_OPT_DEFAULT_CURSOR_BLINK, &o.blink);
        s.contrast = o.contrast;
    }

    pub fn destroy(s: *Screen) void {
        s.forget();
        c.ghostty_search_free(s.search);
        c.ghostty_render_state_image_iterator_free(s.images);
        c.ghostty_mouse_event_free(s.mouse);
        c.ghostty_mouse_encoder_free(s.mice);
        c.ghostty_key_event_free(s.key);
        c.ghostty_key_encoder_free(s.keys);
        c.ghostty_render_state_row_cells_free(s.cells);
        c.ghostty_render_state_row_iterator_free(s.rows_at);
        c.ghostty_render_state_free(s.render);
        c.ghostty_terminal_free(s.terminal);
        for (s.rows.items) |*row| row.arena.deinit();
        s.rows.deinit(s.gpa);
        s.out.deinit(s.gpa);
        s.finder.deinit();
        s.raw.deinit();
        s.results.deinit();
        s.heard.deinit();
        s.gpa.destroy(s);
    }

    /// The app has seen what the program asked for.
    pub fn forget(s: *Screen) void {
        if (s.asks.notice) |n| for ([_][]const u8{ n.title, n.body }) |v| s.gpa.free(v);
        if (s.asks.clip) |v| s.gpa.free(v.text);
        s.asks = .{};
    }

    pub fn paint(s: *Screen, theme: *const Theme) !void {
        const fg = rgb(theme.fg);
        const bg = rgb(theme.bg);
        try ok(c.ghostty_terminal_set(s.terminal, c.GHOSTTY_TERMINAL_OPT_COLOR_FOREGROUND, &fg));
        try ok(c.ghostty_terminal_set(s.terminal, c.GHOSTTY_TERMINAL_OPT_COLOR_BACKGROUND, &bg));
        const cursor: ?c.GhosttyColorRgb = if (theme.cursor) |v| rgb(v) else null;
        try ok(c.ghostty_terminal_set(s.terminal, c.GHOSTTY_TERMINAL_OPT_COLOR_CURSOR, if (cursor) |*v| v else null));
        try ok(c.ghostty_terminal_set(s.terminal, c.GHOSTTY_TERMINAL_OPT_COLOR_PALETTE, null));
        var palette: [256]c.GhosttyColorRgb = undefined;
        try ok(c.ghostty_terminal_get(s.terminal, c.GHOSTTY_TERMINAL_DATA_COLOR_PALETTE_DEFAULT, &palette));
        for (&palette, theme.palette) |*to, from| if (from) |v| {
            to.* = rgb(v);
        };
        try ok(c.ghostty_terminal_set(s.terminal, c.GHOSTTY_TERMINAL_OPT_COLOR_PALETTE, &palette));
        const dark = brightness(theme.bg) < brightness(theme.fg);
        if (dark == s.dark) return;
        s.dark = dark;
        // For programs that asked to be told.
        if (!s.mode(2031)) return;
        var buffer: [32]u8 = undefined;
        var n: usize = 0;
        if (c.ghostty_color_scheme_report_encode(if (dark) c.GHOSTTY_COLOR_SCHEME_DARK else c.GHOSTTY_COLOR_SCHEME_LIGHT, &buffer, buffer.len, &n) == c.GHOSTTY_SUCCESS) try s.out.appendSlice(s.gpa, buffer[0..n]);
    }

    fn mode(s: *const Screen, number: u16) bool {
        var v: c.GhosttyTerminalModeConfig = .{ .mode = c.ghostty_mode_new(number, false), .value = false };
        return c.ghostty_terminal_get(s.terminal, c.GHOSTTY_TERMINAL_DATA_MODE, &v) == c.GHOSTTY_SUCCESS and v.value;
    }

    /// The keyboard goes to this terminal from now on, or no longer.
    pub fn attend(s: *Screen, here: bool) !void {
        if (!s.mode(1004)) return;
        try s.out.appendSlice(s.gpa, if (here) "\x1b[I" else "\x1b[O");
    }

    // ── What programs ask for ─────────────────────────────────────────

    fn of(user: ?*anyopaque) *Screen {
        return @ptrCast(@alignCast(user.?));
    }

    fn rang(_: c.GhosttyTerminal, user: ?*anyopaque) callconv(.c) void {
        of(user).asks.rang = true;
    }

    fn version(_: c.GhosttyTerminal, _: ?*anyopaque) callconv(.c) c.GhosttyString {
        return .{ .ptr = "viewport 0.1", .len = 12 };
    }

    fn scheme(_: c.GhosttyTerminal, user: ?*anyopaque, to: [*c]c.GhosttyColorScheme) callconv(.c) bool {
        to.* = if (of(user).dark) c.GHOSTTY_COLOR_SCHEME_DARK else c.GHOSTTY_COLOR_SCHEME_LIGHT;
        return true;
    }

    fn hold(_: c.GhosttyTerminal, user: ?*anyopaque, held: bool) callconv(.c) void {
        of(user).holding = if (held) clock() else null;
    }

    fn notice(_: c.GhosttyTerminal, user: ?*anyopaque, n: [*c]const c.GhosttyTerminalDesktopNotification) callconv(.c) void {
        const s = of(user);
        const title_text = s.legible(n.*.title, 200) orelse return;
        const body = s.legible(n.*.body, 1000) orelse return s.gpa.free(title_text);
        if (s.asks.notice) |old| for ([_][]const u8{ old.title, old.body }) |v| s.gpa.free(v);
        s.asks.notice = .{ .title = title_text, .body = body };
    }

    /// A copy of text that someone will read, without control characters.
    fn legible(s: *Screen, v: c.GhosttyString, most: usize) ?[]const u8 {
        var text: []const u8 = if (v.len > 0) v.ptr[0..v.len] else "";
        if (!std.unicode.utf8ValidateSlice(text)) text = "";
        var end = @min(text.len, most);
        while (end < text.len and end > 0 and text[end] & 0xC0 == 0x80) end -= 1;
        const own = s.gpa.dupe(u8, text[0..end]) catch return null;
        for (own) |*b| if (b.* < ' ' or b.* == 127) {
            b.* = ' ';
        };
        return own;
    }

    fn report(_: c.GhosttyTerminal, user: ?*anyopaque, r: [*c]const c.GhosttyTerminalProgressReport) callconv(.c) void {
        of(user).progress = .{
            .state = switch (@as(c_int, @intCast(r.*.state))) {
                c.GHOSTTY_TERMINAL_PROGRESS_STATE_SET => .normal,
                c.GHOSTTY_TERMINAL_PROGRESS_STATE_ERROR => .failed,
                c.GHOSTTY_TERMINAL_PROGRESS_STATE_INDETERMINATE => .unknown,
                c.GHOSTTY_TERMINAL_PROGRESS_STATE_PAUSE => .paused,
                else => {
                    of(user).progress = null;
                    return;
                },
            },
            .percent = if (r.*.progress >= 0) @intCast(@min(100, r.*.progress)) else null,
        };
    }

    fn prompt(_: c.GhosttyTerminal, user: ?*anyopaque, e: [*c]const c.GhosttyTerminalSemanticPrompt) callconv(.c) void {
        const s = of(user);
        switch (@as(c_int, @intCast(e.*.kind))) {
            c.GHOSTTY_SEMANTIC_PROMPT_OUTPUT_START => s.began = clock(),
            c.GHOSTTY_SEMANTIC_PROMPT_COMMAND_END => if (s.began) |from| {
                s.asks.ended = .{ .code = if (e.*.has_exit_code) e.*.exit_code else null, .after = clock() - from };
                s.began = null;
                s.progress = null;
            },
            else => {},
        }
    }

    fn clip(_: c.GhosttyTerminal, user: ?*anyopaque, w: [*c]const c.GhosttyClipboardWrite) callconv(.c) void {
        const s = of(user);
        var reply = std.mem.zeroes(c.GhosttyClipboardWriteReply);
        reply.size = @sizeOf(c.GhosttyClipboardWriteReply);
        reply.result = result: {
            if (s.clipboard == .deny) break :result c.GHOSTTY_CLIPBOARD_WRITE_RESULT_DENIED;
            const text = for (w.*.contents[0..w.*.contents_len]) |part| {
                const mime = part.mime.ptr[0..part.mime.len];
                if (mime.len == 0 or std.mem.startsWith(u8, mime, "text/plain")) break if (part.data.len > 0) part.data.ptr[0..part.data.len] else "";
            } else break :result c.GHOSTTY_CLIPBOARD_WRITE_RESULT_UNSUPPORTED;
            if (!std.unicode.utf8ValidateSlice(text)) break :result c.GHOSTTY_CLIPBOARD_WRITE_RESULT_INVALID_DATA;
            const own = s.gpa.dupe(u8, text) catch break :result c.GHOSTTY_CLIPBOARD_WRITE_RESULT_IO_ERROR;
            if (s.asks.clip) |old| s.gpa.free(old.text);
            s.asks.clip = .{ .text = own, .selection = w.*.location != c.GHOSTTY_CLIPBOARD_LOCATION_STANDARD };
            // The user has yet to say whether it may.
            break :result if (s.clipboard == .allow) c.GHOSTTY_CLIPBOARD_WRITE_RESULT_SUCCESS else c.GHOSTTY_CLIPBOARD_WRITE_RESULT_BUSY;
        };
        w.*.reply.?(w, &reply);
    }

    fn answer(_: c.GhosttyTerminal, user: ?*anyopaque, data: [*c]const u8, len: usize) callconv(.c) void {
        const s: *Screen = @ptrCast(@alignCast(user.?));
        if (len > 0) s.out.appendSlice(s.gpa, data[0..len]) catch {};
    }

    /// What the program printed.
    pub fn feed(s: *Screen, data: []const u8) void {
        if (data.len == 0) return;
        s.fed = clock();
        // An editor draws over everything, and may use other encodings.
        if (s.raw.holds() or !s.alone()) s.raw.feed(data, Printed{ .s = s }) catch {} else s.finder.feed(data, Printed{ .s = s }) catch {};
        if (s.search != null) _ = c.ghostty_search_feed(s.search);
    }

    /// What could be a picture and does not go on is text after all. Returns
    /// how long there is to wait for more, in milliseconds.
    pub fn settle(s: *Screen) ?f64 {
        if (!s.raw.holds()) return null;
        const left = (if (s.raw.state == .start) @as(f64, 0.05) else 2) - (clock() - s.fed);
        if (left > 0) return left * 1000;
        s.raw.release(Printed{ .s = s }) catch {};
        return null;
    }

    const Printed = struct {
        s: *Screen,

        pub fn text(p: Printed, bytes: []const u8) !void {
            try p.s.finder.feed(bytes, p);
        }

        pub fn picture(p: Printed, kind: []const u8, bytes: []const u8) !bool {
            return p.s.results.add(p.s, .{ .kind = kind, .bytes = bytes }, p.s.line);
        }

        pub fn print(p: Printed, said: []const u8) !void {
            p.s.heard.text();
            p.s.write(said);
        }

        pub fn mark(p: Printed, m: marks.Mark) !bool {
            switch (m) {
                .text => unreachable,
                .ask => try p.s.out.appendSlice(p.s.gpa, marks.START ++ "1" ++ marks.STOP),
                .show => |show| return p.s.results.add(p.s, show, p.s.line),
                .add, .set => |show| return p.s.results.change(show, m == .add),
                .app => |app| try p.s.heard.mark(app),
            }
            return true;
        }
    };

    /// Text and sequences for the terminal alone, without marks.
    pub fn write(s: *Screen, text: []const u8) void {
        if (text.len > 0) c.ghostty_terminal_vt_write(s.terminal, text.ptr, text.len);
    }

    pub fn rowCount(s: *const Screen) u16 {
        return s.get(u16, c.GHOSTTY_TERMINAL_DATA_ROWS) orelse 0;
    }

    /// Where the cursor is.
    pub fn column(s: *const Screen) u16 {
        return s.get(u16, c.GHOSTTY_TERMINAL_DATA_CURSOR_X) orelse 0;
    }

    pub fn resize(s: *Screen, cols: u16, rows: u16, cell: [2]u32) !void {
        s.cols = cols;
        s.cell = cell;
        try ok(c.ghostty_terminal_resize(s.terminal, cols, rows, cell[0], cell[1]));
    }

    fn get(s: *const Screen, comptime T: type, what: c_int) ?T {
        var v: T = undefined;
        return if (c.ghostty_terminal_get(s.terminal, @intCast(what), @ptrCast(&v)) == c.GHOSTTY_SUCCESS) v else null;
    }

    /// Set by the program. Borrowed until the next output.
    pub fn title(s: *const Screen) []const u8 {
        const v = s.get(c.GhosttyString, c.GHOSTTY_TERMINAL_DATA_TITLE) orelse return "";
        return if (v.len > 0) v.ptr[0..v.len] else "";
    }

    pub fn place(s: *const Screen) c.GhosttyTerminalScrollbar {
        return s.get(c.GhosttyTerminalScrollbar, c.GHOSTTY_TERMINAL_DATA_SCROLLBAR) orelse .{ .total = 0, .offset = 0, .len = 0 };
    }

    // ── Reading what is shown ─────────────────────────────────────────

    /// Bring `rows`, `cursor` and `colors` up to date.
    pub fn update(s: *Screen) !void {
        try ok(c.ghostty_render_state_update(s.render, s.terminal));
        s.colors.size = @sizeOf(c.GhosttyRenderStateColors);
        try ok(c.ghostty_render_state_get(s.render, c.GHOSTTY_RENDER_STATE_DATA_COLORS, @ptrCast(&s.colors)));
        s.cursor.size = @sizeOf(c.GhosttyRenderStateCursor);
        try ok(c.ghostty_render_state_get(s.render, c.GHOSTTY_RENDER_STATE_DATA_CURSOR, @ptrCast(&s.cursor)));
        var count: u16 = 0;
        try ok(c.ghostty_render_state_get(s.render, c.GHOSTTY_RENDER_STATE_DATA_ROWS, @ptrCast(&count)));
        while (s.rows.items.len > count) {
            var row = s.rows.pop().?;
            row.arena.deinit();
        }
        while (s.rows.items.len < count) try s.rows.append(s.gpa, .{ .arena = .init(s.gpa) });
        try ok(c.ghostty_render_state_get(s.render, c.GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR, @ptrCast(&s.rows_at)));
        var y: u16 = 0;
        while (c.ghostty_render_state_row_iterator_next_dirty(s.rows_at, &y)) {
            if (y < count) try s.readRow(&s.rows.items[y]);
        }
        try ok(c.ghostty_render_state_clean(s.render));
    }

    fn cellGet(s: *Screen, what: c_int, to: *anyopaque) bool {
        return c.ghostty_render_state_row_cells_get(s.cells, @intCast(what), to) == c.GHOSTTY_SUCCESS;
    }

    fn readRow(s: *Screen, row: *Row) !void {
        _ = row.arena.reset(.retain_capacity);
        const a = row.arena.allocator();
        row.backs = .empty;
        row.runs = .empty;
        row.lines = .empty;
        row.chosen = null;
        var chosen: c.GhosttyRenderStateRowSelection = undefined;
        chosen.size = @sizeOf(@TypeOf(chosen));
        if (c.ghostty_render_state_row_get(s.rows_at, c.GHOSTTY_RENDER_STATE_ROW_DATA_SELECTION, @ptrCast(&chosen)) == c.GHOSTTY_SUCCESS) row.chosen = .{ chosen.start_x, chosen.end_x };
        try ok(c.ghostty_render_state_row_get(s.rows_at, c.GHOSTTY_RENDER_STATE_ROW_DATA_CELLS, @ptrCast(&s.cells)));
        var raw: c.GhosttyRow = undefined;
        try ok(c.ghostty_render_state_row_get(s.rows_at, c.GHOSTTY_RENDER_STATE_ROW_DATA_RAW, @ptrCast(&raw)));
        row.wraps = false;
        row.linked = false;
        _ = c.ghostty_row_get(raw, c.GHOSTTY_ROW_DATA_WRAP, &row.wraps);
        _ = c.ghostty_row_get(raw, c.GHOSTTY_ROW_DATA_HYPERLINK, &row.linked);

        const plain_fg = color(s.colors.foreground);
        const plain_bg = color(s.colors.background);
        // The run being put together, which only plain letters join.
        var text: std.ArrayList(u8) = .empty;
        var open: Run = undefined;
        var x: u16 = 0;
        while (c.ghostty_render_state_row_cells_next(s.cells)) : (x += 1) {
            var bytes: [64]u8 = undefined;
            var got: c.GhosttyBuffer = .{ .ptr = &bytes, .cap = bytes.len, .len = 0 };
            // What does not fit is no real character.
            if (!s.cellGet(c.GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_UTF8, @ptrCast(&got))) got.len = 0;
            var v: c.GhosttyColorRgb = undefined;
            var fg = if (s.cellGet(c.GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_FG_COLOR, @ptrCast(&v))) color(v) else plain_fg;
            var bg: ?Color = if (s.cellGet(c.GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_BG_COLOR, @ptrCast(&v))) color(v) else null;
            var styled = false;
            _ = s.cellGet(c.GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_HAS_STYLING, @ptrCast(&styled));
            var style = std.mem.zeroes(c.GhosttyStyle);
            if (styled) _ = s.cellGet(c.GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_STYLE, @ptrCast(&style));
            const flags = style.flags;
            if (flags & (1 << 4) != 0) { // Inverse
                const old = fg;
                fg = bg orelse plain_bg;
                bg = old;
            }
            if (flags & (1 << 2) != 0) fg = half(fg, bg orelse plain_bg); // Faint
            if (s.contrast > 1) fg = readable(fg, bg orelse plain_bg, s.contrast);
            if (bg) |b| try extend(a, &row.backs, x, b);
            const under = flags >> 8 & 7;
            if (under != 0) try line(a, row, x, if (style.underline_color.tag == c.GHOSTTY_STYLE_COLOR_NONE) fg else s.styleColor(style.underline_color, fg), if (under == 2) .twice else .under);
            if (flags & (1 << 6) != 0) try line(a, row, x, fg, .through);
            if (flags & (1 << 7) != 0) try line(a, row, x, fg, .over);

            const letters = bytes[0..got.len];
            const bold = flags & 1 != 0;
            const italic = flags & 2 != 0;
            if (letters.len == 0 or letters[0] == ' ' and letters.len == 1 or flags & (1 << 5) != 0) continue;
            const first = std.unicode.utf8Decode(letters[0 .. std.unicode.utf8ByteSequenceLength(letters[0]) catch continue]) catch continue;
            const simple = letters.len == 1 and first > ' ' and first < 127;
            if (simple and text.items.len > 0 and x - (open.col + open.cols) < 4 and std.mem.eql(u8, &open.color, &fg) and open.bold == bold and open.italic == italic) {
                try text.appendNTimes(a, ' ', x - (open.col + open.cols));
                try text.append(a, letters[0]);
                open.cols = x + 1 - open.col;
                continue;
            }
            if (text.items.len > 0) {
                open.text = text.items;
                try row.runs.append(a, open);
                text = .empty;
            }
            open = .{ .col = x, .cols = 1, .color = fg, .bold = bold, .italic = italic };
            if (simple) {
                try text.append(a, letters[0]);
            } else {
                open.text = try a.dupe(u8, letters);
                if (boxes.known(first)) open.drawn = first;
                try row.runs.append(a, open);
            }
        }
        if (text.items.len > 0) {
            open.text = text.items;
            try row.runs.append(a, open);
        }
    }

    fn styleColor(s: *const Screen, v: c.GhosttyStyleColor, otherwise: Color) Color {
        return switch (@as(c_int, v.tag)) {
            c.GHOSTTY_STYLE_COLOR_RGB => color(v.value.rgb),
            c.GHOSTTY_STYLE_COLOR_PALETTE => color(s.colors.palette[v.value.palette]),
            else => otherwise,
        };
    }

    /// All that is shown, for a screen reader or an agent.
    pub fn words(s: *const Screen, a: Allocator) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        var kept: usize = 0;
        for (s.rows.items) |row| {
            var x: usize = 0;
            for (row.runs.items) |run| {
                if (run.col > x) try out.appendNTimes(a, ' ', run.col - x);
                try out.appendSlice(a, run.text);
                x = run.col + run.cols;
            }
            if (x > 0) kept = out.items.len;
            try out.append(a, '\n');
        }
        return out.items[0..kept];
    }

    /// The program that is on the screen has it to itself, such as an editor.
    pub fn alone(s: *const Screen) bool {
        return s.get(c.GhosttyTerminalScreen, c.GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN) == @as(c.GhosttyTerminalScreen, c.GHOSTTY_TERMINAL_SCREEN_ALTERNATE);
    }

    /// The pointer that the program wants.
    pub fn shape(s: *const Screen) c_int {
        return @intCast(s.get(c.GhosttyMouseShape, c.GHOSTTY_TERMINAL_DATA_MOUSE_SHAPE) orelse c.GHOSTTY_MOUSE_SHAPE_TEXT);
    }

    // ── Pictures ──────────────────────────────────────────────────────

    /// Those in sight, as of the last `update`, from back to front.
    pub fn shown(s: *Screen, a: Allocator) ![]Image {
        var out: std.ArrayList(Image) = .empty;
        if (c.ghostty_render_state_get(s.render, c.GHOSTTY_RENDER_STATE_DATA_IMAGE_ITERATOR, @ptrCast(&s.images)) != c.GHOSTTY_SUCCESS) return &.{};
        const D = c;
        while (c.ghostty_render_state_image_iterator_next(s.images)) {
            var i: Image = undefined;
            var layer: c.GhosttyImageLayer = undefined;
            const fields = .{
                .{ D.GHOSTTY_RENDER_STATE_IMAGE_DATA_IMAGE_ID, &i.id },             .{ D.GHOSTTY_RENDER_STATE_IMAGE_DATA_IMAGE_GENERATION, &i.generation },
                .{ D.GHOSTTY_RENDER_STATE_IMAGE_DATA_LAYER, &layer },               .{ D.GHOSTTY_RENDER_STATE_IMAGE_DATA_Z, &i.z },
                .{ D.GHOSTTY_RENDER_STATE_IMAGE_DATA_VIEWPORT_COL, &i.col },        .{ D.GHOSTTY_RENDER_STATE_IMAGE_DATA_VIEWPORT_ROW, &i.row },
                .{ D.GHOSTTY_RENDER_STATE_IMAGE_DATA_CELL_OFFSET_X, &i.offset[0] }, .{ D.GHOSTTY_RENDER_STATE_IMAGE_DATA_CELL_OFFSET_Y, &i.offset[1] },
                .{ D.GHOSTTY_RENDER_STATE_IMAGE_DATA_PIXEL_WIDTH, &i.size[0] },     .{ D.GHOSTTY_RENDER_STATE_IMAGE_DATA_PIXEL_HEIGHT, &i.size[1] },
                .{ D.GHOSTTY_RENDER_STATE_IMAGE_DATA_SOURCE_X, &i.source[0] },      .{ D.GHOSTTY_RENDER_STATE_IMAGE_DATA_SOURCE_Y, &i.source[1] },
                .{ D.GHOSTTY_RENDER_STATE_IMAGE_DATA_SOURCE_WIDTH, &i.source[2] },  .{ D.GHOSTTY_RENDER_STATE_IMAGE_DATA_SOURCE_HEIGHT, &i.source[3] },
            };
            const all = inline for (fields) |f| {
                if (c.ghostty_render_state_image_get(s.images, f[0], @ptrCast(f[1])) != c.GHOSTTY_SUCCESS) break false;
            } else true;
            if (!all) continue;
            i.layer = switch (@as(c_int, @intCast(layer))) {
                c.GHOSTTY_IMAGE_LAYER_BELOW_BACKGROUND => .back,
                c.GHOSTTY_IMAGE_LAYER_BELOW_TEXT => .under,
                else => .over,
            };
            try out.append(a, i);
        }
        std.mem.sort(Image, out.items, {}, struct {
            fn before(_: void, x: Image, y: Image) bool {
                return if (x.layer != y.layer) @intFromEnum(x.layer) < @intFromEnum(y.layer) else x.z < y.z;
            }
        }.before);
        return out.items;
    }

    /// The part of a picture that shows, as red, green, blue and opacity.
    pub fn pixels(s: *Screen, a: Allocator, i: Image) !?struct { size: [2]u32, rgba: []const u8 } {
        const image = c.ghostty_kitty_graphics_image(s.get(c.GhosttyKittyGraphics, c.GHOSTTY_TERMINAL_DATA_KITTY_GRAPHICS) orelse return null, i.id) orelse return null;
        var w: u32 = 0;
        var h: u32 = 0;
        var format: c.GhosttyKittyImageFormat = undefined;
        var data: c.GhosttyString = undefined;
        try ok(c.ghostty_kitty_graphics_image_get(image, c.GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_WIDTH, &w));
        try ok(c.ghostty_kitty_graphics_image_get(image, c.GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_HEIGHT, &h));
        try ok(c.ghostty_kitty_graphics_image_get(image, c.GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_FORMAT, @ptrCast(&format)));
        if (c.ghostty_kitty_graphics_image_get(image, c.GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_PIXELS, &data) != c.GHOSTTY_SUCCESS) return null;
        const each: usize = switch (@as(c_int, @intCast(format))) {
            c.GHOSTTY_KITTY_IMAGE_FORMAT_RGB => 3,
            c.GHOSTTY_KITTY_IMAGE_FORMAT_GRAY_ALPHA => 2,
            c.GHOSTTY_KITTY_IMAGE_FORMAT_GRAY => 1,
            else => 4,
        };
        if (data.len != each * w * h) return null;
        const x0 = @min(i.source[0], w);
        const y0 = @min(i.source[1], h);
        const size = [2]u32{ @min(i.source[2], w - x0), @min(i.source[3], h - y0) };
        if (size[0] == 0 or size[1] == 0) return null;
        const out = try a.alloc(u8, @as(usize, size[0]) * size[1] * 4);
        for (0..size[1]) |y| {
            const from = data.ptr[((y0 + y) * w + x0) * each ..][0 .. size[0] * each];
            const to = out[y * size[0] * 4 ..][0 .. size[0] * 4];
            if (each == 4) @memcpy(to, from) else for (0..size[0]) |x| {
                const p = from[x * each ..];
                to[x * 4 ..][0..4].* = switch (each) {
                    3 => .{ p[0], p[1], p[2], 255 },
                    2 => .{ p[0], p[0], p[0], p[1] },
                    else => .{ p[0], p[0], p[0], 255 },
                };
            }
        }
        return .{ .size = size, .rgba = out };
    }

    /// Moving pictures go on. Returns in how many milliseconds they change next.
    pub fn animate(s: *Screen, now: f64) ?f64 {
        const graphics = s.get(c.GhosttyKittyGraphics, c.GHOSTTY_TERMINAL_DATA_KITTY_GRAPHICS) orelse return null;
        var next: u64 = 0;
        if (c.ghostty_kitty_graphics_animation_tick(graphics, @intFromFloat(@max(0, now)), &next) != c.GHOSTTY_SUCCESS) return null;
        return @max(10, @as(f64, @floatFromInt(next)) - now);
    }

    // ── Links ─────────────────────────────────────────────────────────

    /// All that are in sight, from the top.
    pub fn addresses(s: *Screen, a: Allocator) ![]Link {
        const Spans = std.ArrayList(@typeInfo(@FieldType(Link, "spans")).pointer.child);
        var out: std.ArrayList(Link) = .empty;
        var text: std.ArrayList(u8) = .empty;
        // Where each byte is.
        var at: std.ArrayList([2]u16) = .empty;
        for (s.rows.items, 0..) |*row, y| {
            if (row.linked) {
                var x: u16 = 0;
                var spans: Spans = .empty;
                var open: []const u8 = "";
                while (x <= s.cols) : (x += 1) {
                    const there = if (x < s.cols) try s.linkAt(a, x, @intCast(y)) else "";
                    const address = if (s.results.owns(there)) "" else there;
                    if (open.len > 0 and !std.mem.eql(u8, open, address)) {
                        try out.append(a, .{ .address = open, .hidden = true, .spans = spans.items });
                        spans = .empty;
                    }
                    if (address.len > 0) {
                        if (spans.items.len > 0) spans.items[0].cols += 1 else try spans.append(a, .{ .row = @intCast(y), .col = x, .cols = 1 });
                    }
                    open = address;
                }
            }
            var x: usize = 0;
            for (row.runs.items) |run| {
                for (x..run.col) |gap| {
                    try text.append(a, ' ');
                    try at.append(a, .{ @intCast(y), @intCast(gap) });
                }
                for (run.text, 0..) |b, i| {
                    try text.append(a, b);
                    try at.append(a, .{ @intCast(y), run.col + @as(u16, @intCast(if (run.text.len == run.cols) i else 0)) });
                }
                x = run.col + run.cols;
            }
            if (row.wraps and y + 1 < s.rows.items.len) continue;
            var from: usize = 0;
            while (links.next(text.items, from)) |part| : (from = part[1]) {
                var spans: Spans = .empty;
                for (at.items[part[0]..part[1]]) |p| {
                    const last = if (spans.items.len > 0) &spans.items[spans.items.len - 1] else null;
                    if (last != null and last.?.row == p[0]) last.?.cols = p[1] + 1 - last.?.col else try spans.append(a, .{ .row = p[0], .col = p[1], .cols = 1 });
                }
                const covered = for (out.items) |l| {
                    if (l.hidden and l.covers(spans.items[0].col, spans.items[0].row)) break true;
                } else false;
                if (!covered) try out.append(a, .{ .address = try a.dupe(u8, text.items[part[0]..part[1]]), .hidden = false, .spans = spans.items });
            }
            text.clearRetainingCapacity();
            at.clearRetainingCapacity();
        }
        std.mem.sort(Link, out.items, {}, struct {
            fn before(_: void, x: Link, y: Link) bool {
                const p = x.spans[0];
                const q = y.spans[0];
                return if (p.row != q.row) p.row < q.row else p.col < q.col;
            }
        }.before);
        return out.items;
    }

    pub fn linkAt(s: *Screen, a: Allocator, x: u16, y: u16) ![]const u8 {
        const r = s.refIn(c.GHOSTTY_POINT_TAG_VIEWPORT, .{ x, y }) orelse return "";
        var n: usize = 0;
        if (c.ghostty_grid_ref_hyperlink_uri(&r, null, 0, &n) != c.GHOSTTY_OUT_OF_SPACE) return "";
        const out = try a.alloc(u8, n);
        try ok(c.ghostty_grid_ref_hyperlink_uri(&r, out.ptr, out.len, &n));
        return if (std.unicode.utf8ValidateSlice(out)) out else "";
    }

    // ── Searching ─────────────────────────────────────────────────────

    pub const Found = struct { count: usize, at: ?usize };

    /// Look for this in everything that is kept. Nothing ends it.
    pub fn find(s: *Screen, text: []const u8) !void {
        if (text.len == 0) {
            c.ghostty_search_free(s.search);
            s.search = null;
            return;
        }
        if (s.search == null) try ok(c.ghostty_search_new(null, &s.search, s.terminal));
        const needle: c.GhosttyString = .{ .ptr = text.ptr, .len = text.len };
        try ok(c.ghostty_search_set(s.search, c.GHOSTTY_SEARCH_OPT_NEEDLE, &needle));
    }

    /// Search for at most this many milliseconds. Returns whether it is done.
    pub fn searchOn(s: *Screen, most: f64) bool {
        if (s.search == null) return true;
        const from = clock();
        while (true) {
            var status: c.GhosttySearchStatus = undefined;
            if (c.ghostty_search_tick(s.search, &status) != c.GHOSTTY_SUCCESS) return true;
            switch (@as(c_int, @intCast(status))) {
                c.GHOSTTY_SEARCH_STATUS_COMPLETE => return true,
                c.GHOSTTY_SEARCH_STATUS_FEED_REQUIRED => if (c.ghostty_search_feed(s.search) != c.GHOSTTY_SUCCESS) return true,
                else => {},
            }
            if ((clock() - from) * 1000 > most) return false;
        }
    }

    pub fn found(s: *Screen) Found {
        var out: Found = .{ .count = 0, .at = null };
        if (s.search == null) return out;
        _ = c.ghostty_search_get(s.search, c.GHOSTTY_SEARCH_DATA_TOTAL_MATCHES, &out.count);
        var at: usize = 0;
        if (c.ghostty_search_get(s.search, c.GHOSTTY_SEARCH_DATA_SELECTED_INDEX, &at) == c.GHOSTTY_SUCCESS) out.at = at;
        return out;
    }

    /// To the next match, upwards as it is older, or back down.
    pub fn seek(s: *Screen, up: bool) void {
        if (s.search == null) return;
        _ = if (up) c.ghostty_search_select_next(s.search) else c.ghostty_search_select_prev(s.search);
    }

    pub const Match = struct { row: u16, col: u16, cols: u16, current: bool };

    /// Those in sight.
    pub fn matches(s: *Screen, a: Allocator) ![]const Match {
        if (s.search == null) return &.{};
        var list: c.GhosttySelectionBuffer = .{ .ptr = null, .cap = 0, .len = 0 };
        if (c.ghostty_search_get(s.search, c.GHOSTTY_SEARCH_DATA_VIEWPORT_MATCHES, &list) != c.GHOSTTY_OUT_OF_SPACE) return &.{};
        const all = try a.alloc(c.GhosttySelection, list.len);
        list = .{ .ptr = all.ptr, .cap = all.len, .len = 0 };
        if (c.ghostty_search_get(s.search, c.GHOSTTY_SEARCH_DATA_VIEWPORT_MATCHES, &list) != c.GHOSTTY_SUCCESS) return &.{};
        var current: c.GhosttySelection = undefined;
        const chosen = if (c.ghostty_search_get(s.search, c.GHOSTTY_SEARCH_DATA_SELECTED_MATCH, &current) == c.GHOSTTY_SUCCESS) s.where(&current.start) else null;
        var out: std.ArrayList(Match) = .empty;
        const top: i64 = @intCast(s.place().offset);
        for (all[0..list.len]) |*m| {
            const from = s.where(&m.start) orelse continue;
            const to = s.where(&m.end) orelse continue;
            var y = from[1];
            while (y <= to[1]) : (y += 1) {
                const row = @as(i64, y) - top;
                if (row < 0 or row >= s.rows.items.len) continue;
                const x0 = if (y == from[1]) from[0] else 0;
                const x1 = if (y == to[1]) to[0] else s.cols - 1;
                try out.append(a, .{ .row = @intCast(row), .col = @intCast(x0), .cols = @intCast(x1 + 1 -| x0), .current = if (chosen) |v| std.mem.eql(u32, &v, &from) else false });
            }
        }
        return out.items;
    }

    fn where(s: *Screen, r: *const c.GhosttyGridRef) ?[2]u32 {
        var p: c.GhosttyPointCoordinate = undefined;
        return if (c.ghostty_terminal_point_from_grid_ref(s.terminal, r, c.GHOSTTY_POINT_TAG_SCREEN, &p) == c.GHOSTTY_SUCCESS) .{ p.x, p.y } else null;
    }

    // ── What the user does ────────────────────────────────────────────

    pub const Press = struct { name: []const u8, text: []const u8, plain: u21, shift: bool, control: bool, alt: bool, meta: bool, phase: enum { press, repeat, release } };

    pub fn press(s: *Screen, k: Press) !void {
        // The library sends these three in a form that tells them from Tab, Enter
        // and Escape. Programs that never asked for it show that as text.
        if (k.control and !k.shift and !k.alt and !k.meta and k.phase != .release and (s.get(u8, c.GHOSTTY_TERMINAL_DATA_KITTY_KEYBOARD_FLAGS) orelse 0) == 0) {
            const old: u8 = switch (k.plain) {
                'i' => '\t',
                'm' => '\r',
                '[' => 0x1b,
                else => 0,
            };
            if (old != 0) return s.say(&.{old});
        }
        const e = s.key;
        try ok(c.ghostty_key_event_set_action(e, switch (k.phase) {
            .press => c.GHOSTTY_KEY_ACTION_PRESS,
            .repeat => c.GHOSTTY_KEY_ACTION_REPEAT,
            .release => c.GHOSTTY_KEY_ACTION_RELEASE,
        }));
        try ok(c.ghostty_key_event_set_key(e, @intCast(keyOf(k.name, k.plain))));
        var mods: u16 = 0;
        if (k.shift) mods |= c.GHOSTTY_MODS_SHIFT;
        if (k.control) mods |= c.GHOSTTY_MODS_CTRL;
        if (k.alt) mods |= c.GHOSTTY_MODS_ALT;
        if (k.meta) mods |= c.GHOSTTY_MODS_SUPER;
        try ok(c.ghostty_key_event_set_mods(e, @intCast(mods)));
        // Shift already made the "A".
        try ok(c.ghostty_key_event_set_consumed_mods(e, if (k.shift and k.text.len > 0) c.GHOSTTY_MODS_SHIFT else 0));
        try ok(c.ghostty_key_event_set_utf8(e, .{ .ptr = k.text.ptr, .len = k.text.len }));
        try ok(c.ghostty_key_event_set_unshifted_codepoint(e, k.plain));
        try ok(c.ghostty_key_encoder_set_from_terminal(s.keys, s.terminal));
        var buffer: [256]u8 = undefined;
        var n: usize = 0;
        if (c.ghostty_key_encoder_encode(s.keys, e, &buffer, buffer.len, &n) != c.GHOSTTY_SUCCESS or n == 0) return;
        try s.out.appendSlice(s.gpa, buffer[0..n]);
        s.follow();
    }

    /// From an input method.
    pub fn say(s: *Screen, text: []const u8) !void {
        try s.out.appendSlice(s.gpa, text);
        s.follow();
    }

    /// False if the text could run something by itself, unless `sure`.
    pub fn paste(s: *Screen, text: []const u8, sure: bool) !bool {
        var given = text;
        const mime: c.GhosttyString = .{ .ptr = "text/plain", .len = 10 };
        var p = std.mem.zeroes(c.GhosttyPaste);
        p.size = @sizeOf(c.GhosttyPaste);
        p.source = c.GHOSTTY_PASTE_SOURCE_TEXT;
        p.mimes = &mime;
        p.mimes_len = 1;
        p.reader = .{ .read = &give, .userdata = @ptrCast(&given) };
        p.allow_unsafe = sure;
        const result = c.ghostty_terminal_paste(s.terminal, &p, null);
        if (result == c.GHOSTTY_REJECTED) return false;
        try ok(result);
        s.follow();
        return true;
    }

    fn give(user: ?*anyopaque, _: c.GhosttyString, to: c.GhosttyWriter) callconv(.c) bool {
        const text: *const []const u8 = @ptrCast(@alignCast(user.?));
        return to.write.?(to.userdata, text.ptr, text.len);
    }

    /// Back to where the program writes.
    fn follow(s: *Screen) void {
        s.choose(null);
        s.scroll(c.GHOSTTY_TERMINAL_SCROLL_VIEWPORT_BOTTOM, 0);
    }

    fn scroll(s: *Screen, tag: c_int, by: isize) void {
        var to = std.mem.zeroes(c.GhosttyTerminalScrollViewport);
        to.tag = @intCast(tag);
        switch (tag) {
            c.GHOSTTY_TERMINAL_SCROLL_VIEWPORT_DELTA => to.value.delta = by,
            c.GHOSTTY_TERMINAL_SCROLL_VIEWPORT_DELTA_PROMPT => to.value.delta_prompt = by,
            c.GHOSTTY_TERMINAL_SCROLL_VIEWPORT_ROW => to.value.row = @intCast(by),
            else => {},
        }
        _ = c.ghostty_terminal_scroll_viewport(s.terminal, to);
    }

    pub fn page(s: *Screen, down: bool) void {
        const n: isize = @intCast(@max(1, s.rows.items.len -| 1));
        s.scroll(c.GHOSTTY_TERMINAL_SCROLL_VIEWPORT_DELTA, if (down) n else -n);
    }

    pub fn lines(s: *Screen, by: isize) void {
        s.scroll(c.GHOSTTY_TERMINAL_SCROLL_VIEWPORT_DELTA, by);
    }

    pub fn edge(s: *Screen, bottom: bool) void {
        s.scroll(if (bottom) c.GHOSTTY_TERMINAL_SCROLL_VIEWPORT_BOTTOM else c.GHOSTTY_TERMINAL_SCROLL_VIEWPORT_TOP, 0);
    }

    /// Show this line, counted from the first one that is kept, at the top.
    pub fn scrollTo(s: *Screen, first: usize) void {
        s.scroll(c.GHOSTTY_TERMINAL_SCROLL_VIEWPORT_ROW, @intCast(first));
    }

    /// To where a command was typed, if the shell tells.
    pub fn prompts(s: *Screen, by: isize) void {
        s.scroll(c.GHOSTTY_TERMINAL_SCROLL_VIEWPORT_DELTA_PROMPT, by);
    }

    /// The program wants to know what the pointer does.
    pub fn watched(s: *const Screen) bool {
        return s.get(bool, c.GHOSTTY_TERMINAL_DATA_MOUSE_TRACKING) orelse false;
    }

    /// Turn the wheel by this many rows, down if positive.
    pub fn wheel(s: *Screen, rows: f32, at: [2]f32) !void {
        s.turned += rows;
        const whole: i32 = @intFromFloat(std.math.clamp(@trunc(s.turned), -1000, 1000));
        s.turned -= @floatFromInt(whole);
        if (whole == 0) return;
        const down = whole > 0;
        if (s.watched()) {
            for (0..@min(@abs(whole), 40)) |_| try s.point(.press, if (down) c.GHOSTTY_MOUSE_BUTTON_FIVE else c.GHOSTTY_MOUSE_BUTTON_FOUR, at, false);
        } else if (s.alone()) {
            // Programs such as less, that do not know wheels.
            for (0..@min(@abs(whole), 40)) |_| try s.press(.{ .name = if (down) "ArrowDown" else "ArrowUp", .text = "", .plain = 0, .shift = false, .control = false, .alt = false, .meta = false, .phase = .press });
        } else s.scroll(c.GHOSTTY_TERMINAL_SCROLL_VIEWPORT_DELTA, whole);
    }

    /// Tell the program about the pointer, at this place in pixels.
    pub fn point(s: *Screen, what: enum { press, release, motion }, button: c_int, at: [2]f32, held: bool) !void {
        const e = s.mouse;
        try ok(c.ghostty_mouse_event_set_action(e, switch (what) {
            .press => c.GHOSTTY_MOUSE_ACTION_PRESS,
            .release => c.GHOSTTY_MOUSE_ACTION_RELEASE,
            .motion => c.GHOSTTY_MOUSE_ACTION_MOTION,
        }));
        if (button != 0) try ok(c.ghostty_mouse_event_set_button(e, @intCast(button))) else try ok(c.ghostty_mouse_event_clear_button(e));
        try ok(c.ghostty_mouse_event_set_position(e, .{ .x = at[0], .y = at[1] }));
        var size = std.mem.zeroes(c.GhosttyMouseEncoderSize);
        size.size = @sizeOf(@TypeOf(size));
        size.cell_width = s.cell[0];
        size.cell_height = s.cell[1];
        size.screen_width = s.cell[0] * s.cols;
        size.screen_height = s.cell[1] * @as(u32, @intCast(s.rows.items.len));
        try ok(c.ghostty_mouse_encoder_set(s.mice, c.GHOSTTY_MOUSE_ENCODER_OPT_SIZE, &size));
        try ok(c.ghostty_mouse_encoder_set(s.mice, c.GHOSTTY_MOUSE_ENCODER_OPT_ANY_BUTTON_PRESSED, &held));
        try ok(c.ghostty_mouse_encoder_set_from_terminal(s.mice, s.terminal));
        var buffer: [128]u8 = undefined;
        var n: usize = 0;
        if (c.ghostty_mouse_encoder_encode(s.mice, e, &buffer, buffer.len, &n) == c.GHOSTTY_SUCCESS) try s.out.appendSlice(s.gpa, buffer[0..n]);
    }

    fn ref(s: *Screen, at: [2]u32) ?c.GhosttyGridRef {
        return s.refIn(c.GHOSTTY_POINT_TAG_SCREEN, at);
    }

    fn refIn(s: *Screen, space: c_int, at: [2]u32) ?c.GhosttyGridRef {
        var p = std.mem.zeroes(c.GhosttyPoint);
        p.tag = @intCast(space);
        p.value.coordinate = .{ .x = @intCast(at[0]), .y = at[1] };
        var r = std.mem.zeroes(c.GhosttyGridRef);
        return if (c.ghostty_terminal_grid_ref(s.terminal, p, &r) == c.GHOSTTY_SUCCESS) r else null;
    }

    fn choose(s: *Screen, selection: ?*const c.GhosttySelection) void {
        _ = c.ghostty_terminal_set(s.terminal, c.GHOSTTY_TERMINAL_OPT_SELECTION, selection);
    }

    /// Select from here, a cell on the screen: with two clicks a word and with
    /// three a line.
    pub fn select(s: *Screen, x: u16, y: u16, clicks: u32) void {
        const at = [2]u32{ x, y + @as(u32, @intCast(s.place().offset)) };
        s.anchor = at;
        s.choose(null);
        if (clicks < 2) return;
        const r = s.ref(at) orelse return;
        var chosen = std.mem.zeroes(c.GhosttySelection);
        const result = if (clicks == 2) word: {
            var o = std.mem.zeroes(c.GhosttyTerminalSelectWordOptions);
            o.size = @sizeOf(@TypeOf(o));
            o.ref = r;
            break :word c.ghostty_terminal_select_word(s.terminal, &o, &chosen);
        } else line: {
            var o = std.mem.zeroes(c.GhosttyTerminalSelectLineOptions);
            o.size = @sizeOf(@TypeOf(o));
            o.ref = r;
            break :line c.ghostty_terminal_select_line(s.terminal, &o, &chosen);
        };
        if (result == c.GHOSTTY_SUCCESS) s.choose(&chosen);
        s.anchor = null;
    }

    /// With `square`, only the columns between both.
    pub fn selectTo(s: *Screen, x: u16, y: u16, square: bool) void {
        const from = s.anchor orelse return;
        const to = [2]u32{ x, y + @as(u32, @intCast(s.place().offset)) };
        var chosen = std.mem.zeroes(c.GhosttySelection);
        chosen.start = s.ref(from) orelse return;
        chosen.end = s.ref(to) orelse return;
        chosen.rectangle = square;
        s.choose(&chosen);
    }

    pub fn selecting(s: *const Screen) bool {
        return s.get(c.GhosttySelection, c.GHOSTTY_TERMINAL_DATA_SELECTION) != null;
    }

    pub fn selectAll(s: *Screen) void {
        var chosen = std.mem.zeroes(c.GhosttySelection);
        if (c.ghostty_terminal_select_all(s.terminal, &chosen) == c.GHOSTTY_SUCCESS) s.choose(&chosen);
    }

    /// What the last command printed, or the one that still runs. Needs a shell
    /// that tells where prompts are.
    pub fn output(s: *Screen, a: Allocator, styled: bool) !?[]const u8 {
        const rows = s.get(u16, c.GHOSTTY_TERMINAL_DATA_ROWS) orelse return null;
        const cursor = s.get(u16, c.GHOSTTY_TERMINAL_DATA_CURSOR_Y) orelse return null;
        var y: i64 = @as(i64, @intCast(s.place().total)) - rows + cursor;
        var known = false;
        while (y >= 0) : (y -= 1) {
            const r = s.ref(.{ 0, @intCast(y) }) orelse return null;
            var row: c.GhosttyRow = undefined;
            try ok(c.ghostty_grid_ref_row(&r, &row));
            var kind: c.GhosttyRowSemanticPrompt = undefined;
            try ok(c.ghostty_row_get(row, c.GHOSTTY_ROW_DATA_SEMANTIC_PROMPT, @ptrCast(&kind)));
            if (kind != c.GHOSTTY_ROW_SEMANTIC_NONE) {
                known = true;
                // A command that has printed nothing yet.
                continue;
            }
            // Without a prompt below, it is one that runs, or no shell that tells.
            if (!known and s.began == null) continue;
            var chosen = std.mem.zeroes(c.GhosttySelection);
            if (c.ghostty_terminal_select_output(s.terminal, &r, &chosen) != c.GHOSTTY_SUCCESS) continue;
            return try s.formatted(a, &chosen, styled);
        }
        return null;
    }

    /// Everything that is kept, with its colors.
    pub fn everything(s: *Screen, a: Allocator) !?[]const u8 {
        return s.formatted(a, null, true);
    }

    /// The selected text, without the spaces at the ends of lines.
    pub fn selected(s: *Screen, a: Allocator) !?[]const u8 {
        const chosen = s.get(c.GhosttySelection, c.GHOSTTY_TERMINAL_DATA_SELECTION) orelse return null;
        return s.formatted(a, &chosen, false);
    }

    fn formatted(s: *Screen, a: Allocator, part: ?*const c.GhosttySelection, styled: bool) !?[]const u8 {
        var f: c.GhosttyFormatter = null;
        try ok(c.ghostty_formatter_terminal_new(null, &f, s.terminal));
        defer c.ghostty_formatter_free(f);
        const yes = true;
        try ok(c.ghostty_formatter_set(f, c.GHOSTTY_FORMATTER_OPT_UNWRAP, &yes));
        try ok(c.ghostty_formatter_set(f, c.GHOSTTY_FORMATTER_OPT_SELECTION, part));
        const kind: c.GhosttyFormatterFormat = if (styled) c.GHOSTTY_FORMATTER_FORMAT_VT else c.GHOSTTY_FORMATTER_FORMAT_PLAIN;
        try ok(c.ghostty_formatter_set(f, c.GHOSTTY_FORMATTER_OPT_EMIT, &kind));
        var ptr: [*c]u8 = null;
        var len: usize = 0;
        try ok(c.ghostty_formatter_format_alloc(f, null, &ptr, &len));
        if (len == 0) return null;
        defer c.ghostty_free(null, ptr, len);
        const all = try a.dupe(u8, ptr[0..len]);
        return if (styled and s.results.all.items.len > 0) s.unlinked(all) else all;
    }

    /// Without the links that only mean something here.
    fn unlinked(s: *const Screen, text: []u8) []u8 {
        var to: usize = 0;
        var i: usize = 0;
        while (i < text.len) {
            if (std.mem.startsWith(u8, text[i..], "\x1b]8;")) if (std.mem.indexOfAnyPos(u8, text, i + 4, "\x1b\x07")) |end| {
                if (std.mem.indexOf(u8, text[i..end], &s.results.secret) != null) {
                    i = end + @as(usize, if (text[end] == 0x1b) 2 else 1);
                    continue;
                }
            };
            text[to] = text[i];
            to += 1;
            i += 1;
        }
        return text[0..to];
    }
};

/// Characters that are drawn as boxes, so that they meet without gaps.
pub const boxes = struct {
    pub fn known(p: u21) bool {
        return arms(p) != null or block(p) != null;
    }

    /// How heavy the lines to the top, right, bottom and left are, 0 to 2.
    pub fn arms(p: u21) ?[4]u2 {
        return switch (p) {
            0x2500, 0x2504, 0x2508, 0x254C => .{ 0, 1, 0, 1 },
            0x2501, 0x2505, 0x2509, 0x254D => .{ 0, 2, 0, 2 },
            0x2502, 0x2506, 0x250A, 0x254E => .{ 1, 0, 1, 0 },
            0x2503, 0x2507, 0x250B, 0x254F => .{ 2, 0, 2, 0 },
            0x250C, 0x256D => .{ 0, 1, 1, 0 },
            0x250F => .{ 0, 2, 2, 0 },
            0x2510, 0x256E => .{ 0, 0, 1, 1 },
            0x2513 => .{ 0, 0, 2, 2 },
            0x2514, 0x2570 => .{ 1, 1, 0, 0 },
            0x2517 => .{ 2, 2, 0, 0 },
            0x2518, 0x256F => .{ 1, 0, 0, 1 },
            0x251B => .{ 2, 0, 0, 2 },
            0x251C => .{ 1, 1, 1, 0 },
            0x2523 => .{ 2, 2, 2, 0 },
            0x2524 => .{ 1, 0, 1, 1 },
            0x252B => .{ 2, 0, 2, 2 },
            0x252C => .{ 0, 1, 1, 1 },
            0x2533 => .{ 0, 2, 2, 2 },
            0x2534 => .{ 1, 1, 0, 1 },
            0x253B => .{ 2, 2, 0, 2 },
            0x253C => .{ 1, 1, 1, 1 },
            0x254B => .{ 2, 2, 2, 2 },
            0x2574 => .{ 0, 0, 0, 1 },
            0x2575 => .{ 1, 0, 0, 0 },
            0x2576 => .{ 0, 1, 0, 0 },
            0x2577 => .{ 0, 0, 1, 0 },
            else => null,
        };
    }

    /// Left, top, right and bottom of a filled part, in eighths of the cell.
    pub fn block(p: u21) ?[4]u8 {
        return switch (p) {
            0x2580 => .{ 0, 0, 8, 4 },
            0x2581...0x2588 => .{ 0, @intCast(0x2588 - p), 8, 8 },
            0x2589...0x258F => .{ 0, 0, @intCast(0x2590 - p), 8 },
            0x2590 => .{ 4, 0, 8, 8 },
            0x2594 => .{ 0, 0, 8, 1 },
            0x2595 => .{ 7, 0, 8, 8 },
            0x2596 => .{ 0, 4, 4, 8 },
            0x2597 => .{ 4, 4, 8, 8 },
            0x2598 => .{ 0, 0, 4, 4 },
            0x259D => .{ 4, 0, 8, 4 },
            else => null,
        };
    }
};

fn keyOf(name: []const u8, plain: u21) c_int {
    const names = std.StaticStringMap(c_int).initComptime(.{
        .{ "Enter", c.GHOSTTY_KEY_ENTER },              .{ "Tab", c.GHOSTTY_KEY_TAB },
        .{ "Backspace", c.GHOSTTY_KEY_BACKSPACE },      .{ "Escape", c.GHOSTTY_KEY_ESCAPE },
        .{ "Delete", c.GHOSTTY_KEY_DELETE },            .{ "Insert", c.GHOSTTY_KEY_INSERT },
        .{ "Home", c.GHOSTTY_KEY_HOME },                .{ "End", c.GHOSTTY_KEY_END },
        .{ "PageUp", c.GHOSTTY_KEY_PAGE_UP },           .{ "PageDown", c.GHOSTTY_KEY_PAGE_DOWN },
        .{ "ArrowUp", c.GHOSTTY_KEY_ARROW_UP },         .{ "ArrowDown", c.GHOSTTY_KEY_ARROW_DOWN },
        .{ "ArrowLeft", c.GHOSTTY_KEY_ARROW_LEFT },     .{ "ArrowRight", c.GHOSTTY_KEY_ARROW_RIGHT },
        .{ "Shift", c.GHOSTTY_KEY_SHIFT_LEFT },         .{ "Control", c.GHOSTTY_KEY_CONTROL_LEFT },
        .{ "Alt", c.GHOSTTY_KEY_ALT_LEFT },             .{ "Super", c.GHOSTTY_KEY_META_LEFT },
        .{ "ContextMenu", c.GHOSTTY_KEY_CONTEXT_MENU },
    });
    if (names.get(name)) |k| return k;
    if (name.len > 1 and name[0] == 'F') if (std.fmt.parseInt(u8, name[1..], 10)) |n| {
        if (n >= 1 and n <= 25) return c.GHOSTTY_KEY_F1 + @as(c_int, n) - 1;
    } else |_| {};
    return switch (plain) {
        'a'...'z' => c.GHOSTTY_KEY_A + @as(c_int, plain - 'a'),
        '0'...'9' => c.GHOSTTY_KEY_DIGIT_0 + @as(c_int, plain - '0'),
        ' ' => c.GHOSTTY_KEY_SPACE,
        '`' => c.GHOSTTY_KEY_BACKQUOTE,
        '\\' => c.GHOSTTY_KEY_BACKSLASH,
        '[' => c.GHOSTTY_KEY_BRACKET_LEFT,
        ']' => c.GHOSTTY_KEY_BRACKET_RIGHT,
        ',' => c.GHOSTTY_KEY_COMMA,
        '=' => c.GHOSTTY_KEY_EQUAL,
        '-' => c.GHOSTTY_KEY_MINUS,
        '.' => c.GHOSTTY_KEY_PERIOD,
        '\'' => c.GHOSTTY_KEY_QUOTE,
        ';' => c.GHOSTTY_KEY_SEMICOLON,
        '/' => c.GHOSTTY_KEY_SLASH,
        else => c.GHOSTTY_KEY_UNIDENTIFIED,
    };
}

fn extend(a: Allocator, spans: *std.ArrayList(Span), x: u16, v: Color) !void {
    if (spans.items.len > 0) {
        const last = &spans.items[spans.items.len - 1];
        if (last.col + last.cols == x and std.mem.eql(u8, &last.color, &v)) {
            last.cols += 1;
            return;
        }
    }
    try spans.append(a, .{ .col = x, .cols = 1, .color = v });
}

fn line(a: Allocator, row: *Row, x: u16, v: Color, kind: @FieldType(Line, "kind")) !void {
    var i = row.lines.items.len;
    while (i > 0) {
        i -= 1;
        const last = &row.lines.items[i];
        if (last.kind == kind) {
            if (last.span.col + last.span.cols != x or !std.mem.eql(u8, &last.span.color, &v)) break;
            last.span.cols += 1;
            return;
        }
    }
    try row.lines.append(a, .{ .span = .{ .col = x, .cols = 1, .color = v }, .kind = kind });
}

fn half(a: Color, b: Color) Color {
    var out: Color = undefined;
    for (&out, a, b) |*to, x, y| to.* = @intCast((@as(u16, x) * 3 + @as(u16, y) * 2) / 5);
    return out;
}

/// In seconds, from any starting point.
pub fn clock() f64 {
    var v: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &v);
    return @as(f64, @floatFromInt(v.sec)) + @as(f64, @floatFromInt(v.nsec)) / 1e9;
}

/// How much light a color gives, from 0 to 1, as WCAG counts it.
fn brightness(v: Color) f32 {
    var out: f32 = 0;
    for (v, [_]f32{ 0.2126, 0.7152, 0.0722 }) |x, part| {
        const s = @as(f32, @floatFromInt(x)) / 255;
        out += part * (if (s <= 0.04045) s / 12.92 else std.math.pow(f32, (s + 0.055) / 1.055, 2.4));
    }
    return out;
}

/// This color, or white or black if it is too close to what is behind it.
fn readable(v: Color, back: Color, least: f32) Color {
    const b = brightness(back) + 0.05;
    const f = brightness(v) + 0.05;
    if (@max(f, b) / @min(f, b) >= least) return v;
    return if (1.05 / b > b / 0.05) .{ 255, 255, 255 } else .{ 0, 0, 0 };
}

pub fn color(v: c.GhosttyColorRgb) Color {
    return .{ v.r, v.g, v.b };
}

fn rgb(v: Color) c.GhosttyColorRgb {
    return .{ .r = v[0], .g = v[1], .b = v[2] };
}

fn ok(result: c.GhosttyResult) !void {
    if (result != c.GHOSTTY_SUCCESS) return error.Terminal;
}

// ── Tests ─────────────────────────────────────────────────────────────

const t = std.testing;
const colors: Theme = .{ .fg = .{ 200, 200, 200 }, .bg = .{ 10, 10, 10 }, .selection = .{ 1, 2, 3 } };

fn typing(s: *Screen, k: Screen.Press, wanted: []const u8) !void {
    s.out.clearRetainingCapacity();
    try s.press(k);
    try t.expectEqualStrings(wanted, s.out.items);
}

test "output becomes runs, colors and lines" {
    const s = try Screen.create(t.allocator, 20, 3, &colors, .{});
    defer s.destroy();
    s.feed("ab \x1b[31mred\x1b[0m\r\n\x1b[7mx\x1b[0m\x1b[4m__\x1b[0m\r\n\xe2\x94\x80\xe8\xaa\x9e!");
    try s.update();
    const rows = s.rows.items;
    try t.expectEqual(3, rows.len);
    try t.expectEqual(2, rows[0].runs.items.len);
    try t.expectEqualStrings("ab", rows[0].runs.items[0].text);
    try t.expectEqualStrings("red", rows[0].runs.items[1].text);
    try t.expectEqual(3, rows[0].runs.items[1].col);
    try t.expectEqual(colors.fg, rows[1].backs.items[0].color);
    try t.expectEqual(colors.bg, rows[1].runs.items[0].color);
    try t.expectEqual(2, rows[1].lines.items[0].span.cols);
    // A wide character takes two cells.
    try t.expectEqual(0x2500, rows[2].runs.items[0].drawn);
    try t.expectEqual(3, rows[2].runs.items[2].col);
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    try t.expect(std.mem.startsWith(u8, try s.words(arena.allocator()), "ab red\nx__\n"));
}

test "keys become what programs expect" {
    const s = try Screen.create(t.allocator, 20, 3, &colors, .{});
    defer s.destroy();
    const none: Screen.Press = .{ .name = "", .text = "", .plain = 0, .shift = false, .control = false, .alt = false, .meta = false, .phase = .press };
    var k = none;
    k.name = "A";
    k.text = "A";
    k.plain = 'a';
    k.shift = true;
    try typing(s, k, "A");
    k = none;
    k.name = "c";
    k.plain = 'c';
    k.control = true;
    try typing(s, k, "\x03");
    k.phase = .release;
    try typing(s, k, "");
    k = none;
    k.name = "[";
    k.plain = '[';
    k.control = true;
    try typing(s, k, "\x1b");
    k = none;
    k.name = "b";
    k.text = "b";
    k.plain = 'b';
    k.alt = true;
    try typing(s, k, "\x1bb");
    k = none;
    k.name = "Enter";
    try typing(s, k, "\r");
    k.name = "Backspace";
    try typing(s, k, "\x7f");
    k.name = "Tab";
    k.shift = true;
    try typing(s, k, "\x1b[Z");
    k = none;
    k.name = "ArrowUp";
    try typing(s, k, "\x1b[A");
    s.feed("\x1b[?1h");
    try typing(s, k, "\x1bOA");
}

test "what is printed cannot type or read" {
    const s = try Screen.create(t.allocator, 20, 3, &colors, .{});
    defer s.destroy();
    // A title that is asked back, the clipboard, and a file as a picture.
    s.feed("\x1b]2;rm -rf x\x07\x1b[21t\x1b]52;c;?\x07\x1b]52;c;aGk=\x07\x1b_Ga=T,t=f,f=100;L2V0Yy9wYXNzd2Q=\x1b\\");
    try t.expectEqualStrings("", s.out.items);
    try t.expectEqualStrings("rm -rf x", s.title());
    // It asked for the clipboard, and somebody has to agree.
    try t.expectEqualStrings("hi", s.asks.clip.?.text);
    s.forget();
    s.clipboard = .deny;
    s.feed("\x1b]52;c;aGk=\x07");
    try t.expect(s.asks.clip == null);
    // Where the cursor is may be asked.
    s.feed("\x1b[6n");
    try t.expect(std.mem.startsWith(u8, s.out.items, "\x1b[1;"));
}

test "selecting, scrolling and pasting" {
    const s = try Screen.create(t.allocator, 20, 3, &colors, .{});
    defer s.destroy();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    s.feed("one\r\ntwo\r\nthree words\r\nfour\r\nfive");
    try s.update();
    try t.expectEqual(null, try s.selected(a));
    s.select(7, 0, 2);
    try t.expectEqualStrings("words", (try s.selected(a)).?);
    s.select(2, 0, 1);
    s.selectTo(1, 1, false);
    try t.expectEqualStrings("ree words\nfo", (try s.selected(a)).?);
    try s.update();
    try t.expectEqual([2]u16{ 0, 1 }, s.rows.items[1].chosen.?);
    try s.wheel(-2, .{ 0, 0 });
    try s.update();
    try t.expectEqualStrings("one", s.rows.items[0].runs.items[0].text);
    // More than one line waits for the user, unless the program marks pastes.
    try t.expect(!try s.paste("a\nb", false));
    try t.expectEqualStrings("", s.out.items);
    try t.expect(try s.paste("a\nb", true));
    s.out.clearRetainingCapacity();
    s.feed("\x1b[?2004h");
    try t.expect(try s.paste("a\nb", false));
    try t.expectEqualStrings("\x1b[200~a\nb\x1b[201~", s.out.items);
}

test "links, also over two rows and made by programs" {
    const s = try Screen.create(t.allocator, 20, 4, &colors, .{});
    defer s.destroy();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    s.feed("at https://example.org/long/path.\r\n\x1b]8;;https://example.net/x\x1b\\here\x1b]8;;\x1b\\ it is");
    try s.update();
    const all = try s.addresses(arena.allocator());
    try t.expectEqual(2, all.len);
    try t.expectEqualStrings("https://example.org/long/path", all[0].address);
    try t.expectEqual(2, all[0].spans.len);
    try t.expect(all[0].covers(3, 0) and all[0].covers(0, 1) and !all[0].covers(2, 0));
    try t.expectEqualStrings("https://example.net/x", all[1].address);
    try t.expect(all[1].hidden and all[1].spans[0].cols == 4);
}

test "searching" {
    const s = try Screen.create(t.allocator, 20, 3, &colors, .{});
    defer s.destroy();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    s.feed("one\r\ntwo\r\nthree one\r\nfour\r\nfive one");
    try s.update();
    try s.find("ONE");
    try t.expect(s.searchOn(1000));
    try t.expectEqual(3, s.found().count);
    s.seek(true);
    try s.update();
    var all = try s.matches(arena.allocator());
    try t.expectEqual(2, all.len);
    for (all) |m| try t.expectEqual(m.row == 2, m.current);
    s.seek(true);
    s.seek(true);
    try s.update();
    all = try s.matches(arena.allocator());
    try t.expectEqual(0, s.place().offset);
    try t.expectEqual(Screen.Match{ .row = 0, .col = 0, .cols = 3, .current = true }, for (all) |m| {
        if (m.current) break m;
    } else return error.NotFound);
    s.feed("\r\none");
    try t.expect(s.searchOn(1000));
    try t.expectEqual(4, s.found().count);
    try s.find("");
    try t.expectEqual(0, s.found().count);
}

test "prompts, output, progress and notices" {
    const s = try Screen.create(t.allocator, 20, 4, &colors, .{});
    defer s.destroy();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    s.feed("just text\r\nmore\r\n");
    try t.expectEqual(null, try s.output(a, false));
    for ([_][]const u8{ "first", "second\r\nline" }) |said| {
        s.feed("\x1b]133;A\x07$ \x1b]133;B\x07cmd\r\n\x1b]133;C\x07");
        s.feed(said);
        s.feed("\r\n\x1b]133;D;3\x07");
    }
    s.feed("\x1b]133;A\x07$ \x1b]133;B\x07");
    try t.expectEqual(3, s.asks.ended.?.code.?);
    try t.expectEqualStrings("second\nline", (try s.output(a, false)).?);
    s.prompts(-1);
    try s.update();
    try t.expect(std.mem.startsWith(u8, try s.words(a), "$ cmd\nfirst"));
    s.feed("\x1b]9;4;1;40\x07\x1b]777;notify;Done;All\x1b\\\x07");
    try t.expectEqual(40, s.progress.?.percent.?);
    try t.expectEqualStrings("Done", s.asks.notice.?.title);
    try t.expect(s.asks.rang);
}

test "pictures" {
    const s = try Screen.create(t.allocator, 20, 4, &colors, .{});
    defer s.destroy();
    try s.resize(20, 4, .{ 10, 20 });
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Two pixels, red and green.
    s.feed("x\x1b_Ga=T,f=24,s=2,v=1;/wAAAP8A\x1b\\");
    try s.update();
    const all = try s.shown(a);
    try t.expectEqual(1, all.len);
    try t.expectEqual([2]i32{ 1, 0 }, .{ all[0].col, all[0].row });
    try t.expectEqual([2]u32{ 2, 1 }, all[0].size);
    const p = (try s.pixels(a, all[0])).?;
    try t.expectEqualSlices(u8, &.{ 255, 0, 0, 255, 0, 255, 0, 255 }, p.rgba);
}

test "colors that can be read" {
    try t.expectEqual(Color{ 255, 255, 255 }, readable(.{ 40, 40, 40 }, .{ 20, 20, 20 }, 3));
    try t.expectEqual(Color{ 0, 0, 0 }, readable(.{ 220, 220, 220 }, .{ 255, 255, 255 }, 3));
    try t.expectEqual(Color{ 200, 0, 0 }, readable(.{ 200, 0, 0 }, .{ 255, 255, 255 }, 3));
}
