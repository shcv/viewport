# A component app and its viewer in two processes

**Status: proposed.** Built in Zig, and waiting for the owner's decisions.

A component app (`zig/src/source/ui.zig`) runs in one process and its viewer in another. They talk in
the messages of [protocol.md](./protocol.md). No message type or property was added.

| File (under `zig/src/`) | What it does |
|---|---|
| `source/remote.zig` | `Sender` turns frames into TREE and PATCH. `Session` runs an app from what a viewer sends. |
| `viewer/remote.zig` | `Screen` applies, lays out, handles input, and reports it. |
| `core/transport.zig` | Frames over a Unix socket. |
| `source/remote_app.zig` | The app used to try it: buttons, a form, a dialog, a table of 100,000 rows. |

```bash
cd zig
zig build test
zig build remote-demo                              # two processes and a scripted user
zig build remote-bench -Doptimize=ReleaseFast      # the numbers below
```

## Decisions

### The viewer is a viewer, and the app decides what controls do

The viewer lays out with the same engine and fonts as the app. It runs hit testing, hover, press,
focus and text editing, as protocol.md §6 asks. The app's `Host` decides what a press or a keystroke
means. So the hover look, the press look, the caret and typed text need no round trip.

Rejected: a viewer that only draws what it is sent and forwards raw events. Every keystroke would
wait for the app.

### Input is UPDATE of the standard cells

The app subscribes to the focus, pointer, click, key, text, scroll and modifier cells, and to the
two preference cells. One user event is one UPDATE, and the app reads it as a whole:

- A click with a pointer or key write is that event's consequence, which the app's own `Host` works
  out. It only supplies the click count. A click alone (assistive technology, an agent) is pressed.
- A key with a text write was used by the viewer's editor, and is skipped. So are Backspace, Delete,
  undo and redo while a field is being edited, since the app's caret is not the viewer's.
- The app hit-tests the pointer's x and y itself. A press whose target is not what the viewer named
  lands nowhere, so a click on a stale screen cannot press something else.
- Scrolling reports the position asked for (cell 134). The viewer counts from what it already
  asked, so turns of the wheel are not lost while answers are on the way.

Rejected: reviving INPUT (retired); sending `Host.Message` values (not in the protocol); sending only
what controls mean (the app could not then decide it).

### Size and text metrics travel in ENV

The viewer sends its size in ENV and declares canonical text metrics. Both sides must measure text
alike. Platform fonts would need both to have the same font files, which the protocol cannot name
(open question). Theme is the viewer's. The app learns it from the preference cell.

### The app sends the tree it declared

`Sender` puts layers back among their siblings, where the app declared them, and the viewer arranges
them again. This needed two lines in `interaction.zig` and `embedded.zig` (`Layer.at`), because layout
depends on the declared order.

Elements without a key get new IDs every frame. On the wire they keep the ID of the element at the
same place among those of their type under the same parent.

PATCH only sets. An element that loses a property is removed and inserted again. That is wrong for a
field: the reinserted value is older than what the user has typed, and the two sides stay apart. A
test showed it with a hint that goes away (`app "abcd"`, viewer `"ab"`). `description` and `states`,
the ones that come and go while typing, are now set empty instead, which means absent. Other
properties still cause reinsertion, so the hazard remains for them (see Needs).

### The sender remembers what the viewer holds

When the viewer reports a field's text, the sender records it as the viewer's value. A PATCH then sets
the value only when the app's differs, for instance when it refuses a character. The app's echo never
overwrites newer typing. If the app rewrites text (upper case, a mask) while more is being typed, the
rewrite can replace those later characters. PATCH cannot say which input it answers.

### Limits on what arrives

Frames are at most 8 MiB, and the size is checked before memory is taken. The viewer takes at most
100,000 elements, 16,384 looks and slots, 256 levels of nesting, and finite numbers up to 1e9. The app
takes at most 64 writes in one UPDATE. An error ends the connection. The socket is readable by its
owner only. There is no other authentication.

A viewer that connects again gets DEFINE, SUBSCRIBE and a full TREE. The app's data is as it was. The
new viewer does not get the focus back.

## Needs that the protocol does not meet

Nothing below was added.

1. **The app cannot move the focus.** `ui.focus` and `focusEnd` do nothing across a connection. In
   the scripted session this shows once: a click on a table row should focus the table. Menus,
   selects, table cell editing and the confirm dialog ask for focus too, and are untested here.
   `Screen.focus` exists and only tests call it. A message with an element ID and whether to select
   all would do. design-decisions.md already lists this as open.
2. **PATCH cannot unset a property.** A list of property numbers to unset would do.
3. **No answer is tied to an input.** A PATCH that says which input sequence number it reflects would
   let a viewer keep newer typing and predict safely.
4. **Small ones.** A press carries no click count (the click that follows supplies it). Pointer type
   is not carried. There is no cell for a slider adjusted by assistive technology. Pointer position is
   a continuous cell, so rate limiting it could merge a press away. The app sets no limit.

Also missing, by choice or not yet: pictures and app-drawn surfaces (designed separately), DATA and
SCHEMA in this viewer (component apps send none), platform text shaping, and a window (the demo's
viewer has no screen).

## Measurements

ReleaseFast, one thread, bytes passed by hand, so no socket or scheduling time. The app shows a 800×600
window with 13 table rows. Times are microseconds, median / p99. "Remote" is from the viewer's input
to its draw list, without the app's decoding of the UPDATE. "Local" is the same app in process. Bytes
are medians and include headers.

| Case | n | Up B | Down B | Messages | Remote | Local | Whole tree: down B | Whole tree: remote |
|---|---|---|---|---|---|---|---|---|
| idle frame | 2000 | 0 | 0 | 0 | 44 / 67 | 27 / 41 | 2689 | 127 / 156 |
| keystroke | 2000 | 175 | 47 | 2 | 97 / 115 | 33 / 44 | 2697 | 158 / 211 |
| hover | 2000 | 100 | 0 | 1 | 46 / 65 | 28 / 40 | 2689 | 129 / 154 |
| button press | 1000 | 333 | 46 | 3 | 108 / 147 | 47 / 62 | 5338 | 249 / 342 |
| dialog open | 500 | 336 | 318 | 3 | 135 / 221 | 55 / 84 | 5883 | 271 / 343 |
| scroll a row | 2000 | 104 | 188 | 2 | 94 / 128 | 37 / 48 | 2859 | 142 / 170 |
| scroll a page | 1000 | 104 | 1566 | 2 | 161 / 236 | 38 / 56 | 2862 | 144 / 184 |
| sort 100,000 rows | 100 | 298 | 1758 | 3 | 1363 / 1375 | 1215 / 1222 | 5731 | 1431 / 1687 |
| first frame | 500 | 0 | 4482 | 12 | 161 / 170 | 59 / 64 | 4482 | 162 / 178 |

Messages count both ways. By stage, medians:

| Case | Viewer input | App build | Diff | Encode | Decode | Apply | Layout | Draw list |
|---|---|---|---|---|---|---|---|---|
| idle frame | 0 | 13 | 16 | 0 | 0 | 0 | 0 | 14 |
| keystroke | 12 | 19 | 17 | 1 | 1 | 12 | 22 | 15 |
| button press | 3 | 32 | 33 | 1 | 1 | 13 | 11 | 15 |
| scroll a page | 1 | 23 | 40 | 8 | 29 | 30 | 13 | 17 |
| sort 100,000 rows | 3 | 1196 | 60 | 9 | 31 | 32 | 13 | 19 |

- Against the whole tree, patches take 15 to over 100 times fewer bytes for typing, pressing,
  opening a dialog and scrolling a row, 3 times fewer for sorting, and under 2 times fewer for
  scrolling a page.
- Sorting is the app's `std.mem.sort` of 100,000 rows, and costs the same in process.
- Diff costs about as much as building, around 160 ns an element: it copies every property each frame
  and compares them. Keeping copies between frames would remove most of it, at the cost of ownership
  per element. Left, since it is about 0.1% of a 16 ms frame.
- Apply includes copying the whole tree out of the message after each patch, which keeps memory
  bounded.

In the two-process demo (ReleaseSafe, real socket) each scripted step, of one to six events, took
0.14 to 0.9 ms, and 7.5 ms for two sorts.

## A slow connection

Simulated, with processing not counted, typing 30 characters a second and turning the wheel a row
every 16 ms.

| Round trip | 20 ms | 50 ms | 100 ms |
|---|---|---|---|
| Typed text, caret, hover look, press look | at once | at once | at once |
| What the app makes of it (text elsewhere, a count, a tooltip) | 20 ms | 50 ms | 100 ms |
| Scrolling: furthest behind the wheel | 32 units (1 row) | 96 (3 rows) | 192 (6 rows) |

Nothing typed or scrolled was lost. Scrolling is the one thing a user would notice.

## Proposed: the viewer acts first on scrolling

app-framework.md §4 foresees this. Text editing, hover and press are already local. Not built.

1. The viewer moves what is already built at once, by the wheel's distance, limited to the rows it
   holds, and then asks the app as now. The app's PATCH replaces the guess. `Screen` already keeps
   what it asked, which is what reconciliation needs.
2. The table builds only one row beyond what shows (`window.visible(1)`), so this alone hides one
   row of lag. The overscan has to grow with the round trip, or with the scrolling speed. Six rows
   each way would cover 100 ms at the speed measured. A row is about 120 bytes.
3. Headers and frozen columns are separate areas tied to the body by the app. They would have to move
   together, so the viewer needs to be told which areas are tied, or move only the body and accept
   a late header.

Areas that hold all their content (no `extent`) need none of this: the viewer could scroll them
itself and only report.

Anything a control decides (a checkbox's mark, a tab switch, a menu opening) should wait for the app.

## Open questions

- Should the focus message (need 1) and unsetting (need 2) be added? Both are small, and both change
  what works today.
- Should the input that a PATCH answers be on the wire (need 3)?
- How is a platform font named so both sides measure with it?
- `viewer/viewer.zig`, the other wire viewer, does not arrange layers or placed elements, and keeps
  every decoded message for its lifetime. Should it become `Screen` with a window?
