# A component app and its viewer in two processes

**Status: proposed.** Built in Zig, and waiting for the owner's decisions.

A component app (`zig/src/source/ui.zig`) runs in one process and its viewer in another. They talk in
the messages of [protocol.md](./protocol.md). What was added to it: `answers` in PATCH, `aheadTop` and `aheadLeft` in the
scroll cell, and the properties `scrollLeftWith` and `scrollTopWith`.

| File (under `zig/src/`) | What it does |
|---|---|
| `source/remote.zig` | `Sender` turns frames into TREE and PATCH. `Session` runs an app from what a viewer sends. |
| `viewer/remote.zig` | `Screen` applies, lays out, handles input, and reports it. |
| `core/transport.zig` | Frames over a Unix socket. |
| `source/proxy.zig` | `Source` and `Proxy`: other apps inside one, and one app for several viewers. |
| `viewer/mirror.zig`, `viewer/outbox.zig` | What `Screen` and `Source` share: the app's tree, checked, and what goes back. |
| `source/remote_app.zig` | The app used to try it: buttons, a form, a dialog, a table of 100,000 rows. |

```bash
cd zig
zig build test
zig build remote-demo                              # two processes and a scripted user
zig build proxy-demo -Doptimize=ReleaseFast        # two apps, a proxy, two viewers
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
  asked, so turns of the wheel are not lost while answers are on the way. See the next section.

Rejected: reviving INPUT (retired); sending `Host.Message` values (not in the protocol); sending only
what controls mean (the app could not then decide it).

### The viewer scrolls first (built 2026-12-26)

The viewer moves what it holds at once, and the app's answer replaces the guess. Components need no code for it, and rows
can hold any control. Six parts:

1. **Lists build more than what shows.** `Ui.ahead` says how far, before and after, down and across. In process it is
   nothing. Over a connection it is 256 units each way, or more if the viewer asks. `table` (rows and columns) and `list`
   use it, and so can an app's own.
2. **The viewer says how much it wants.** The scroll cell has `aheadTop` and `aheadLeft`: how far beyond the new position,
   negative for up and left. That is the speed times the measured round trip, and half as much again. The app gives at
   most four windows. Only the viewer sees both numbers, so an app needs no knowledge of the connection.
3. **A PATCH says what it answers.** `answers` is the sequence number of the last viewer message it takes into account.
   The app must answer ENV and each write of the scroll cell, with an empty PATCH if nothing changed. Otherwise a viewer
   could not tell "not yet" from "no", for example while a cell being edited holds the table in place. A viewer that has
   never seen `answers` does not guess.
4. **What moves together says so.** A table's header has `scrollLeftWith` naming its rows, so the viewer moves both.
   Columns that stay in place beside the rows would use `scrollTopWith`.
5. **Rows that are not here yet get placeholders.** `extent` is the evidence that they exist. The viewer copies the
   nearest row it has: its boxes and backgrounds, with bars for what they hold. The height is the average of the rows that
   are here. They have no role, name or behavior, so nobody can press them or hear them read out. This needs a list of at
   least two rows.
6. **Otherwise a guess stops at what is built.** So does scrolling sideways beyond the columns that are here: they differ
   from each other, so there is nothing to copy.

Rejected: matching the app's position against those asked for (it cannot see a refusal, and rows added by a running log
look like one); a fixed large margin (three windows of rows in every frame, and still too little for a fast flick); a
row template from the app (more for every app to do, and the rows show it already).

### Size and text metrics travel in ENV

The viewer sends its size in ENV, and says there whether its text has the canonical metrics. If it has fonts of its own, it tells the
app how wide their letters are (preference 203, protocol.md §6.4). The app lays out with those, which is right to about a letter.
So a press is for the element that the viewer names, wherever the app has it in its own layout. Theme is the viewer's. The app learns it from the preference cell.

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
rewrite can replace those later characters. `answers` could prevent that, and is not used for it yet.

### Limits on what arrives

Frames are at most 64 MiB (8 until 2026-12-28, which was less than a photo), and the size is checked before memory is taken. The viewer takes at most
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
3. **Typing does not use `answers` yet.** With it, a viewer could keep newer typing when the app rewrites text.
4. **Small ones.** A press carries no click count (the click that follows supplies it). Pointer type
   is not carried. There is no cell for a slider adjusted by assistive technology. Pointer position is
   a continuous cell, so rate limiting it could merge a press away. The app sets no limit.

Pictures were added on 2026-12-27 (protocol.md §2.2). Also missing, by choice or not yet: app-drawn surfaces (designed separately), DATA and
SCHEMA in this viewer (component apps send none), platform text shaping, and a window (the demo's
viewer has no screen).

## Measurements

ReleaseFast, one thread, bytes passed by hand, so no socket or scheduling time. The app shows a 800×600
window with 13 table rows. Times are microseconds, median / p99. "Remote" is from the viewer's input
to its draw list, without the app's decoding of the UPDATE. "Local" is the same app in process. Bytes
are medians and include headers.

| Case | n | Up B | Down B | Messages | Remote | Local | Whole tree: down B | Whole tree: remote |
|---|---|---|---|---|---|---|---|---|
| idle frame | 2000 | 0 | 0 | 0 | 55 / 98 | 27 / 50 | 3381 | 168 / 179 |
| keystroke | 2000 | 175 | 52 | 2 | 128 / 163 | 33 / 41 | 3389 | 208 / 220 |
| hover | 2000 | 100 | 0 | 1 | 56 / 59 | 28 / 30 | 3381 | 169 / 178 |
| button press | 1000 | 333 | 51 | 3 | 141 / 145 | 47 / 50 | 6722 | 332 / 358 |
| dialog open | 500 | 336 | 323 | 3 | 166 / 175 | 55 / 61 | 7267 | 355 / 372 |
| scroll a row | 2000 | 117 | 193 | 2 | 215 / 225 | 37 / 41 | 4332 | 318 / 330 |
| scroll a page | 1000 | 117 | 1571 | 2 | 286 / 301 | 40 / 44 | 4334 | 326 / 337 |
| sort 100,000 rows | 100 | 298 | 2648 | 3 | 1442 / 1462 | 1219 / 1235 | 7179 | 1520 / 1534 |
| first frame | 500 | 0 | 5174 | 12 | 208 / 220 | 60 / 63 | 5174 | 210 / 308 |

Messages count both ways. By stage, medians:

| Case | Viewer input | App build | Diff | Encode | Decode | Apply | Layout | Draw list |
|---|---|---|---|---|---|---|---|---|
| idle frame | 0 | 18 | 22 | 0 | 0 | 0 | 0 | 14 |
| keystroke | 16 | 25 | 23 | 1 | 1 | 17 | 30 | 15 |
| button press | 3 | 42 | 47 | 1 | 1 | 17 | 15 | 15 |
| scroll a page | 40 | 38 | 54 | 8 | 29 | 39 | 61 | 17 |
| sort 100,000 rows | 3 | 1213 | 86 | 13 | 45 | 44 | 19 | 19 |

- The spare rows cost 10 to 30 microseconds a frame, and 700 bytes once. Guessing lays the tree out up to three more
  times for each turn of the wheel, about 20 microseconds each: "remote" for a scrolled row was 94 before. What the
  user waits for is only the first 40.
- Against the whole tree, patches take 15 to over 100 times fewer bytes for typing, pressing,
  opening a dialog and scrolling a row, and about 3 times fewer for sorting and scrolling a page.
- Sorting is the app's `std.mem.sort` of 100,000 rows, and costs the same in process.
- Diff costs about as much as building, around 160 ns an element: it copies every property each frame
  and compares them. Keeping copies between frames would remove most of it, at the cost of ownership
  per element. Left, since it is about 0.1% of a 16 ms frame.
- Apply includes copying the whole tree out of the message after each patch, which keeps memory
  bounded.

In the two-process demo, all steps pass over a real socket.

## A slow connection

Simulated, with processing not counted, typing 30 characters a second and turning the wheel a row
every 16 ms.

| Round trip | 20 ms | 50 ms | 100 ms |
|---|---|---|---|
| Typed text, caret, hover look, press look | at once | at once | at once |
| What the app makes of it (text elsewhere, a count, a tooltip) | 20 ms | 50 ms | 100 ms |

The wheel at 2000 units a second was up to 1, 3 and 6 rows behind before the viewer scrolled first. Now no movement is ever
behind. What can be missing is the content of rows, for which placeholders show. In frames of 16 ms, and the most
placeholders at once, of about 13 rows on screen:

| Round trip | 20 ms | 50 ms | 100 ms | From the app |
|---|---|---|---|---|
| Wheel, 2000 units a second, either way | none | none | none | 11 kB |
| Flick from 6000 units a second, slowing down | none | 5 of 90, 4 rows | 8 of 90, 11 rows | 12 kB |
| Flick from 12,000 units a second | 6 of 90, 4 rows | 6 of 90, 13 rows | 9 of 90, 13 rows | 20 kB |

Without `aheadTop` the last row would be 6, 21 and 34 of 90, for the same bytes. Nothing typed or scrolled was lost. A fast
flick from rest runs out of rows until the first answer is here. Simulated, so no lost packets or uneven delays. Not
tried with a real network or by hand.

## The proxy (built 2026-12-26)

```
app ──── Source ┐            ┌ Proxy ──── viewer
                ├─ the shell ┤
app ──── Source ┘            └ Proxy ──── viewer that looks on
```

- **A `Source` is a viewer to its app. A `Proxy` is an app to its viewer.** Neither side can tell. Both use the same code as
  a direct connection, so the same limits and checks hold.
- **The shell between them is an ordinary component app** with one more call, `proxy.mount(ui, key, source, .{})`. Where
  apps go, titles, dividers and tabs are its business. This adds no notion of a pane or tab to the protocol. *Rejected:*
  a proxy that joins trees by itself, which would have needed its own layout options.
- **`mount` copies the tree into the shell's frame** with other numbers for elements and slots, and `Sender` finds what
  changed as always. *Rejected:* rewriting each message as it passes. It is faster, but it has to handle every way in which
  the shell and a source change at the same time.
- **Slots.** A color that is the same as the shell's own keeps its number. All others get new ones.
- **Input** goes to the owner of its target, with positions counted from its own corner. A press stays with the app where
  it began. Keys go to what has the focus, or else to the app used last. A key that the shell uses goes no further.
- **Focus.** Tab goes on from one app to the next. The viewer decides where, and each app is told only about itself.
- **`answers`.** The viewer's message counts as answered when all apps that got a part of it have answered. An app that
  hangs therefore holds up the end of guesses in the others, until its connection is closed.
- **Subscriptions** are the app's own, with its rates. Only the nine cells that `Session` subscribes to can arrive.
- **A source that breaks the rules or ends** keeps its last picture, without controls. The shell decides what to do.

### Several viewers

Two ways, and an app can use both:

1. **Each viewer has a `Host` and `Session` in the app**, over the same data. Each has its own scroll positions, dialogs and
   size, and `ctx` says which one is being built, so content can be split over displays. After a change the app calls
   `step(.none)` on the others.
2. **Each viewer has a `Proxy` over the same `Source`.** The app knows nothing of it. All see the same, at the size of the one
   who drives. Another viewer takes over with `proxy.take(source)`.

**View only** is decided on the side of the app or proxy, never by asking the viewer: `Session.view_only`, or
`.{ .watch = true }` for one mounted app. Controls lose what makes them work, fields can only be read, a password is sent as
its length, and all input is dropped whatever the viewer sends. Everything else in the tree does reach that person. A
`filter` on `mount` leaves elements out before they are sent, or changes them.

### In the app's own window (built 2026-12-27)

`Proxy.attach(gpa, host)` puts other apps inside a component app that is itself on the screen, with no viewer between. The terminal shows
apps in its panes this way. Call `listen` before the host reads an event, `heard` after `begin`, and `settle` after `finish`.

### What it costs

One machine, Unix sockets, ReleaseFast, two apps of the demo and two viewers: a click takes 0.9 ms until it shows, and 0.2 ms
without a proxy (median of 200). The proxy builds and compares its frame after each message, for each viewer. That grows
with what is on screen. Nothing has been done about it, as it is well below a frame.

### Not done

- App-drawn surfaces and DATA do not go through, as they do not go over a connection at all yet.
- An app cannot move the focus, as without a proxy.
- A viewer that looks on with less room scrolls up and down, but not sideways.
- `attach` in a subscription is ignored.
- Tried with the Zig apps and hand-written messages only: no TypeScript app, no real network, no visible window.

## Next: state in the proxy, then predictions

The layers are in design-decisions.md, *Latency compensation*. Anything a control decides (a checkbox's mark, a tab, a menu
opening) still waits for the app.

## Open questions

- Should the focus message (need 1) and unsetting (need 2) be added? Both are small, and both change
  what works today.
- How is a platform font named, so that text in named fonts has the right width on both sides?
- `viewer/viewer.zig`, the other wire viewer, does not arrange layers or placed elements, and keeps
  every decoded message for its lifetime. Should it become `Screen` with a window?
