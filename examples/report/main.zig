//! A command that reports in its own layout. In a terminal that shows data it
//! sends the rows once, with a layout that says where their fields go. In
//! others, and into files, it is plain text.
const std = @import("std");
const vp = @import("viewport");
const Token = vp.slots.TokenSlot;

const RESULTS =
    \\[{"suite":"wire","result":"passed","tests":112,"took":0.8,"note":""},
    \\ {"suite":"layout","result":"failed","tests":64,"took":2.1,"note":"a row of three is one pixel too wide"},
    \\ {"suite":"text","result":"passed","tests":231,"took":4.6,"note":""},
    \\ {"suite":"input","result":"skipped","tests":18,"took":0,"note":"needs a pointer"}]
;

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    var d = try vp.data.read(a, .json, RESULTS);
    var buffer: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    if (vp.marks.supported()) {
        d.view = try vp.design.encode(a, try layout(&d));
        const bytes = try vp.data.snapshot(a, &d);
        try vp.marks.write(&out.interface, .{ .format = .isoform, .name = "Test report", .bytes = bytes }, "The report cannot be shown here.\r\n");
    } else try vp.data.write(a, &out.interface, &d, .{});
    try out.interface.flush();
}

fn layout(d: *const vp.data.Data) !vp.design.Design {
    const id = struct {
        fn id(all: *const vp.data.Data, name: []const u8) u32 {
            return all.fields[all.field(name).?].id;
        }
    }.id;
    const Choice = vp.design.Bind.Choice;
    const colors = [_]Choice{
        .{ .when = "passed", .color = .token(Token.success), .icon = .check },
        .{ .when = "failed", .color = .token(Token.error_token), .icon = .close },
        .{ .when = "skipped", .color = .token(Token.text_secondary), .icon = .minus },
    };
    const muted: vp.types.ColorRef = .token(Token.text_secondary);
    const S = struct {
        var words = [_]vp.VNode{
            .{ .id = 5, .node_type = .text, .props = .{ .weight = .bold }, .children = &.{} },
            .{ .id = 6, .node_type = .text, .props = .{ .size = 12, .text_overflow = .ellipsis }, .children = &.{} },
        };
        var numbers = [_]vp.VNode{
            .{ .id = 8, .node_type = .text, .props = .{ .text_align = .right, .width = .{ .number = 40 } }, .children = &.{} },
            .{ .id = 9, .node_type = .text, .props = .{ .content = "tests", .color = .token(Token.text_secondary) }, .children = &.{} },
        };
        var track = [_]vp.VNode{.{ .id = 11, .node_type = .box, .props = .{ .height = .{ .number = 6 }, .border_radius = 3, .background = .token(Token.accent) }, .children = &.{} }};
        var parts = [_]vp.VNode{
            .{ .id = 2, .node_type = .box, .props = .{ .width = .{ .number = 4 }, .height = .{ .number = 32 }, .border_radius = 2 }, .children = &.{} },
            .{ .id = 3, .node_type = .image, .props = .{ .width = .{ .number = 18 }, .height = .{ .number = 18 } }, .children = &.{} },
            .{ .id = 4, .node_type = .box, .props = .{ .direction = .column, .flex = 1, .gap = 1 }, .children = &words },
            .{ .id = 7, .node_type = .box, .props = .{ .direction = .row, .gap = 6 }, .children = &numbers },
            .{ .id = 10, .node_type = .box, .props = .{ .width = .{ .number = 120 }, .height = .{ .number = 6 }, .border_radius = 3, .background = .token(Token.border) }, .children = &track },
        };
    };
    S.words[1].props.color = muted;
    return .{
        .height = 46,
        .root = .{ .id = 1, .node_type = .box, .props = .{ .direction = .row, .@"align" = .center, .gap = 12, .height = .{ .number = 46 }, .padding = .{ .axis = .{ 0, 12 } } }, .children = &S.parts },
        .binds = try d.arena.child_allocator.dupe(vp.design.Bind, &.{
            .{ .node = 2, .to = .background, .field = id(d, "result"), .choices = try d.arena.child_allocator.dupe(Choice, &colors) },
            .{ .node = 3, .to = .color, .field = id(d, "result"), .choices = try d.arena.child_allocator.dupe(Choice, &colors) },
            .{ .node = 3, .to = .icon, .field = id(d, "result"), .choices = try d.arena.child_allocator.dupe(Choice, &colors) },
            .{ .node = 5, .to = .content, .field = id(d, "suite") },
            .{ .node = 6, .to = .content, .field = id(d, "note") },
            .{ .node = 8, .to = .content, .field = id(d, "tests") },
            .{ .node = 11, .to = .width, .field = id(d, "took"), .high = 120 },
        }),
    };
}
