//! The screen of a terminal: what libghostty-vt made of a program's output,
//! kept in rows of runs that are quick to draw. Only rows that changed are read
//! again. It answers keys, the pointer and pastes with what the program expects.
//!
//! What a program prints can only show something. It cannot read or change the
//! clipboard, read files, or have the terminal type for it, beyond the fixed
//! answers to questions such as where the cursor is.
const std = @import("std");
pub const c = @cImport({
    @cInclude("ghostty/vt.h");
});
const Allocator = std.mem.Allocator;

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
};

pub const Theme = struct { fg: Color, bg: Color };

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
    /// Where a drag began, counted from the first line that is kept.
    anchor: ?[2]u32 = null,
    turned: f32 = 0,

    pub fn create(gpa: Allocator, cols: u16, rows: u16, theme: Theme) !*Screen {
        const s = try gpa.create(Screen);
        s.* = .{ .gpa = gpa, .cols = cols };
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
        // Pictures are not drawn yet, so no program should be told they are.
        const none: u64 = 0;
        _ = c.ghostty_terminal_set(s.terminal, c.GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_STORAGE_LIMIT, &none);
        const kept: usize = 20 << 20;
        try ok(c.ghostty_terminal_set(s.terminal, c.GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES, &kept));
        try s.paint(theme);
        return s;
    }

    pub fn destroy(s: *Screen) void {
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
        s.gpa.destroy(s);
    }

    pub fn paint(s: *Screen, theme: Theme) !void {
        const fg = rgb(theme.fg);
        const bg = rgb(theme.bg);
        try ok(c.ghostty_terminal_set(s.terminal, c.GHOSTTY_TERMINAL_OPT_COLOR_FOREGROUND, &fg));
        try ok(c.ghostty_terminal_set(s.terminal, c.GHOSTTY_TERMINAL_OPT_COLOR_BACKGROUND, &bg));
    }

    fn answer(_: c.GhosttyTerminal, user: ?*anyopaque, data: [*c]const u8, len: usize) callconv(.c) void {
        const s: *Screen = @ptrCast(@alignCast(user.?));
        if (len > 0) s.out.appendSlice(s.gpa, data[0..len]) catch {};
    }

    /// What the program printed.
    pub fn feed(s: *Screen, data: []const u8) void {
        if (data.len > 0) c.ghostty_terminal_vt_write(s.terminal, data.ptr, data.len);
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
        if (tag == c.GHOSTTY_TERMINAL_SCROLL_VIEWPORT_DELTA) to.value.delta = by;
        _ = c.ghostty_terminal_scroll_viewport(s.terminal, to);
    }

    pub fn page(s: *Screen, down: bool) void {
        const n: isize = @intCast(@max(1, s.rows.items.len -| 1));
        s.scroll(c.GHOSTTY_TERMINAL_SCROLL_VIEWPORT_DELTA, if (down) n else -n);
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
        const other = s.get(c.GhosttyTerminalScreen, c.GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN) == @as(c.GhosttyTerminalScreen, c.GHOSTTY_TERMINAL_SCREEN_ALTERNATE);
        if (s.watched()) {
            for (0..@min(@abs(whole), 40)) |_| try s.point(.press, if (down) c.GHOSTTY_MOUSE_BUTTON_FIVE else c.GHOSTTY_MOUSE_BUTTON_FOUR, at, false);
        } else if (other) {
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
        var p = std.mem.zeroes(c.GhosttyPoint);
        p.tag = c.GHOSTTY_POINT_TAG_SCREEN;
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

    pub fn selectTo(s: *Screen, x: u16, y: u16) void {
        const from = s.anchor orelse return;
        const to = [2]u32{ x, y + @as(u32, @intCast(s.place().offset)) };
        var chosen = std.mem.zeroes(c.GhosttySelection);
        chosen.start = s.ref(from) orelse return;
        chosen.end = s.ref(to) orelse return;
        s.choose(&chosen);
    }

    /// The selected text, without the spaces at the ends of lines.
    pub fn selected(s: *Screen, a: Allocator) !?[]const u8 {
        const chosen = s.get(c.GhosttySelection, c.GHOSTTY_TERMINAL_DATA_SELECTION) orelse return null;
        var f: c.GhosttyFormatter = null;
        try ok(c.ghostty_formatter_terminal_new(null, &f, s.terminal));
        defer c.ghostty_formatter_free(f);
        const yes = true;
        try ok(c.ghostty_formatter_set(f, c.GHOSTTY_FORMATTER_OPT_UNWRAP, &yes));
        try ok(c.ghostty_formatter_set(f, c.GHOSTTY_FORMATTER_OPT_SELECTION, &chosen));
        var ptr: [*c]u8 = null;
        var len: usize = 0;
        try ok(c.ghostty_formatter_format_alloc(f, null, &ptr, &len));
        if (len == 0) return null;
        defer c.ghostty_free(null, ptr, len);
        return try a.dupe(u8, ptr[0..len]);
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
const colors: Theme = .{ .fg = .{ 200, 200, 200 }, .bg = .{ 10, 10, 10 } };

fn typing(s: *Screen, k: Screen.Press, wanted: []const u8) !void {
    s.out.clearRetainingCapacity();
    try s.press(k);
    try t.expectEqualStrings(wanted, s.out.items);
}

test "output becomes runs, colors and lines" {
    const s = try Screen.create(t.allocator, 20, 3, colors);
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
    const s = try Screen.create(t.allocator, 20, 3, colors);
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
    const s = try Screen.create(t.allocator, 20, 3, colors);
    defer s.destroy();
    // A title that is asked back, the clipboard, and a file as a picture.
    s.feed("\x1b]2;rm -rf x\x07\x1b[21t\x1b]52;c;?\x07\x1b]52;c;aGk=\x07\x1b_Ga=T,t=f,f=100;L2V0Yy9wYXNzd2Q=\x1b\\");
    try t.expectEqualStrings("", s.out.items);
    try t.expectEqualStrings("rm -rf x", s.title());
    // Where the cursor is may be asked.
    s.feed("\x1b[6n");
    try t.expect(std.mem.startsWith(u8, s.out.items, "\x1b[1;"));
}

test "selecting, scrolling and pasting" {
    const s = try Screen.create(t.allocator, 20, 3, colors);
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
    s.selectTo(1, 1);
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
