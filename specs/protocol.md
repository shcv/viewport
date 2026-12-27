# Viewport Protocol Specification

**Status:** Draft v0.3
**Date:** February 2026

---

## 1. Wire Format

### 1.1 Framing

Every message uses a fixed 24-byte binary header followed by an encoded payload
(CBOR today — see §1.3):

```
┌─────────┬─────────┬────────┬─────────────┬──────────────┬──────────────┬──────────────────┐
│ magic   │ version │ type   │ length      │ session      │ seq          │ payload          │
│ 2 bytes │ 1 byte  │ 1 byte │ 4 bytes LE  │ 8 bytes LE   │ 8 bytes LE   │ variable         │
└─────────┴─────────┴────────┴─────────────┴──────────────┴──────────────┴──────────────────┘
```

- **Magic bytes:** `0x5650` (ASCII 'VP'). Detects accidental raw text on the protocol
  channel. Also serves as the delimiter when Tier 1 programs embed structured frames
  in PTY output.
- **Version:** Protocol version (currently `4`; 2 added sessions, 3 the reviewed
  element properties, 4 Isoform).
- **Type byte:** Message type for fast dispatch without deserializing the payload.
- **Length:** Payload size in bytes (little-endian u32, max ~4GB per message).
- **Session:** 64-bit session ID (little-endian). See §1.2.
- **Seq:** 64-bit sequence number (little-endian). See §1.2.

Bytes 0–7 are identical to protocol v1, keeping magic and length at the same
offsets for backward-compatible frame scanning. Session and seq are appended at
bytes 8–23.

### 1.2 Session Framing

Every frame carries a **session ID** and a **sequence number** in the fixed header.

**Session ID** (8 bytes, LE u64): Created by the source (app) at connection time.
Format: 48-bit epoch seconds (upper bits) + 16-bit random (lower bits). This is a
compact ULID-equivalent that uniquely identifies a source's connection to a viewer.

- A viewer with multiple connected sources uses the session ID to distinguish
  interleaved messages without additional multiplexing.
- Session ID `0` (`SESSION_NONE`) is reserved for messages where session context
  is not applicable.

**Sequence number** (8 bytes, LE u64): Monotonically increasing counter within a
session. Incremented by the sender for each state-mutating message. Multiple updates
within a single logical frame may share the same seq.

- Staleness is checked **per-node and per-slot**, not per-frame. Each node, slot,
  schema, and data stream tracks the seq of its last update. A late-arriving message
  only has individual updates skipped where the target's version is already newer —
  updates to other targets in the same message are still applied.
- Enables idempotent delivery through proxies and unreliable transports.
- Currently only the source increments seq (the viewer's INPUT messages back to the
  app use the viewer's own session/seq).

### 1.3 Payload Encoding

The payload is a message in **Isoform's tagged form**. `specs/schema/viewport.json` describes every message and is the
source; `viewport.isf` and `src/protocol/schema.ts` are made from it by `tools/build-schema.sh`. Adopted 2026-12-24 in
place of CBOR; see design-decisions.md → *Payload encoding* for the reasons and measurements.

- A message is a sequence of fields in ascending order of number, each with its size, so every message has exactly one
  encoding and unknown fields can be skipped.
- The schema's top message, `Message`, has one field for each message type of §2, with the same number. It is never sent
  itself: the payload is the content of that field, because the frame header already has the type and the length.
- INPUT, REGION, AUDIO and CANVAS have no field and cannot be sent.
- An empty list is left out. So is `coalesce` when it is `latest`.

**Elements.** TREE and PATCH share one message, `Elements`, that holds elements as columns:

| Field | Holds |
|---|---|
| `looks` | Looks not sent before, each a set of appearance properties |
| `ids` | For each element, the difference between its ID and the one before plus 1, modulo 2^32 |
| `types` | Its type |
| `shown` | The number of its look; 0 is a look with nothing set |
| `children` | How many children it has |
| `own` | What belongs to it alone, such as its text |
| `changes` | The operations of a PATCH |
| `answers` | Only in a PATCH: the last viewer message it takes into account (§4.4) |

Children follow their parent directly. An operation that inserts or replaces takes the next element and all that is in
it; if one does both, the insertion comes first.

**Looks are state of the connection.** They are numbered from 1 in the order sent, and a TREE starts over. So each
direction of a connection needs its own encoder and decoder. If a TREE or PATCH cannot be read, later PATCHes are refused until a TREE
arrives, since their numbers might name other looks.

**Values** of cells and app data use the message `Value`: nothing, a boolean, a number, text, bytes, a list or a map.

- A whole number has one form. Within 2^53 it must be sent as an integer, and a decoder refuses it as a float.
- A map keeps the order it was written in, and no key may occur twice. Order matters: it decides which state of a
  compound value wins. CBOR sorted the keys and so changed the meaning.
- An expression is a list that starts with its name. A compound value is a map with the one key `states`.

**Limits.** 64 MiB for a message, 64 levels in a value, 256 levels of elements.

### 1.4 Changing the Schema

- Fields and enum values are only ever added. A number is never used again.
- **Element properties** that a build does not know, and unknown values of known enums, are kept and sent on unchanged,
  so that a proxy can stand between newer programs. TypeScript keeps them under `` `$unknown:<message>:<field>` ``, Zig in
  `unknown_props`. Setting the property replaces what was kept.
- **Elsewhere** Zig ignores unknown fields; it does not relay other messages. An unknown value of a required enum is an
  error.
- A property with no field in the schema is not sent. The type system prevents this unless it is bypassed.

`tests/golden/payloads.json` has the exact bytes of messages of every type. TypeScript and Zig are both tested against
it, and Isoform's own tool, `isoc`, reads and writes the same bytes.

---

## 2. Message Types

The protocol uses a tree-and-patch model. The primary message flow is: define reusable
values in slots, construct a tree of nodes, then patch the tree incrementally.

| Type byte | Name      | Direction      | Purpose                                    |
|-----------|-----------|----------------|--------------------------------------------|
| 0x01      | DEFINE    | app → viewer   | Create or update a slot in the definition table |
| 0x02      | TREE      | app → viewer   | Send a full render tree (initial or replacement) |
| 0x03      | PATCH     | app → viewer   | Incremental update to the render tree      |
| 0x04      | DATA      | app → viewer   | Structured data record(s)                  |
| 0x05      | INPUT     | —              | **RETIRED** 2026-07-06 (reserved); input rides UPDATE (§6.0) |
| 0x06      | ENV       | viewer → app   | Environment info (dimensions, capabilities) |
| 0x07      | REGION    | bidirectional  | Session/region management                  |
| 0x08      | AUDIO     | app → viewer   | Audio data or playback commands             |
| 0x09      | CANVAS    | bidirectional  | WebGPU/vector drawing commands and input    |
| 0x0A      | SCHEMA    | app → viewer   | Declare a data record schema                |
| 0x0B      | ERROR     | bidirectional  | Protocol-level failure report (see §2.1)   |
| 0x0C      | UPDATE    | viewer → app   | Cell writes for subscribed slots (see §6)  |
| 0x0D      | SUBSCRIBE | app → viewer   | Subscribe to viewer-owned cells (see §6)   |
| 0x0E      | PICTURE   | app → viewer   | The pixels of a picture (see §2.2)         |

### 2.1 ERROR

`ERROR` reports a protocol-level failure to the peer without ever halting
rendering. Payload:

```
ERROR {code: "define_cycle", message: "defining slot 300 would create a
       dependency cycle through slot 301", slot: 300}
```

- `code` — stable machine-readable string. Defined codes so far:
  `define_cycle` (a DEFINE would create an expression dependency cycle),
  `define_invalid` (malformed cell value: unknown opcode, bad arity, nested
  compound, size/depth cap), `slot_reserved` (app DEFINE into the reserved
  range), `subscribe_invalid` (subscription to a non-subscribable slot).
- `message` — human-readable detail. `slot` / `node` — optional references.
- The primary near-term use is **atomic DEFINE failure**: the slot keeps its
  previous value and the app is told why. Version-mismatch and malformed-frame
  behavior remain open (see design-decisions.md → *Handshake*).

### 2.2 PICTURE (2026-12-27)

`PICTURE {slot, width, height, pixels}` gives a picture to the elements that refer to its slot, or replaces it: straight RGBA, 4
bytes for each pixel. A width of 0 removes it. It comes before the patch that needs it. Numbers of pictures are apart from those of
the definition table. A viewer holds at most 4096 pictures and 128 MB of them, and more is an error.

Pixels, and not PNG or a video format: every viewer can show them, and a decoder for data of a stranger is a risk of its own. For
video over a slow network that is too much, and a format for it is open.

---

## 3. Definition Table (Slots)

The definition table is a flat array of slots, indexed by integer. Slots hold reusable
values: styles, data values, configuration, keybindings, theme colors, transition settings.

```
DEFINE slot=12 {kind: "style", color: "#e0e0e0", weight: "bold"}
DEFINE slot=20 {kind: "data", value: 48231}
```

Nodes in the render tree reference slots: `{style: @12}` means "use the style in slot 12."
When a slot is updated, everything referencing it re-renders.

### 3.1 Slot-Space Layout and Standard Slots (adopted 2026-07-06)

The slot table is one flat numeric namespace with reserved ranges. Write
authority follows from the range:

| Range    | Owner  | Contents                                                    |
|----------|--------|-------------------------------------------------------------|
| 0–63     | viewer | Standard theme tokens (viewer theme populates; apps reference) |
| 64–127   | viewer | Standard non-color tokens — type scale, radius, elevation (reserved, not yet specified) |
| 128–191  | viewer | Standard input cells (viewer-written; apps `SUBSCRIBE`)      |
| 192–255  | viewer | Standard preference cells (app-elicited via `SUBSCRIBE`)     |
| 256+     | app    | App slots (`DEFINE`; user may override any slot atomically)  |

An app `DEFINE` into the reserved range (< 256) fails atomically with
`ERROR(slot_reserved)`. The viewer writes only its own ranges.

**Standard theme tokens** (Tier 1 + the status quartet + standard derived
cells; vocabulary adopted from the two survey rounds — see
`specs/research/token-vocabulary-survey.org` and `vocabulary-proposals.org`):

```
slot 0:  surface          slot 6:  error
slot 1:  surface-raised   slot 7:  warning
slot 2:  text-primary     slot 8:  success
slot 3:  text-secondary   slot 9:  info
slot 4:  border           slot 10: text-on-accent  (derived cell)
slot 5:  accent           slot 11: focus-ring      (derived cell)
```

- The status quartet (error/warning/success/info) is standardized **as a
  group**: viewer-owned themes ship accessible defaults for all four at once —
  the structural advantage app-authored token systems lack.
- `text-on-accent` and `focus-ring` ship as **standard derived cells** —
  explicit expressions over `accent` (e.g.
  `["contrast-text", ["ref", 5], "#ffffff", "#000000"]`), inspectable and
  overridable. Overriding `accent` propagates to them; overriding the cell
  pins it.
- Naming rule (adopted): token names describe role/intent, never appearance
  or literal hue — a slot's documented role name never implies a hue
  guarantee.

Applications use tokens via references (`{background: @0, color: @2}`) without
ever seeing the resolved values: standard-slot values are **viewer-private**.
They are populated and resolved locally in the viewer and never cross the wire
in either direction — `DEFINE` remains app→viewer only (§2). A theme change is
a local re-resolve: the viewer updates slot 0 in its own state and everything
referencing @0 re-renders, with no protocol message. This is the
terminal-palette model: apps reference the 16 colors blindly and never see the
user's RGB values — which is also what makes per-slot user overrides invisible
to apps and therefore risk-free.

Standard slots are the protocol's **semantic theming surface** (see
design-decisions.md → *Presentation authority*): the viewer's theme populates
them; apps opt into platform integration per property by referencing them, and
keep full fidelity by writing literal values, which the viewer never rewrites.
Users may override any slot (standard or app-defined) via their viewer as a
total, atomic per-slot substitution — no cascade. An app that genuinely needs
presentation information (color scheme to compute derived colors, reduced
motion to change behavior) does not read slots; it **elicits the preference by
subscribing to the corresponding preference cell** (192–255; see §6.4), and
the viewer answers under user policy.

Keybinding, transition, and text-size standard slots (previously sketched at
32/64/80) move into the reserved 64–127 range; their concrete assignments are
pinned when those subsystems are implemented.

### 3.2 Slot Value Kinds

| Kind         | Purpose                         |
|--------------|----------------------------------|
| `style`      | Reusable visual style properties |
| `color`      | Named color role + value         |
| `keybind`    | Keyboard shortcut definition     |
| `transition` | Animation timing + easing        |
| `text_size`  | Named text size role + value     |
| `schema`     | Data record schema (see §5)      |
| `cell`       | A cell value: literal, expression, or compound (below) |

A **cell value** is one of:

- a **literal** — number, string, or boolean;
- an **expression** — a `[opcode, …args]` tuple (§3.3);
- a **compound** — `{states: {stateKey: cellValue, …}}` (below).

**Compound values (state axis).** A compound value maps state keys to values:
`{states: {hover: …, selected: …, default: …}}`. Nodes carry a set of active
app-set state keys (`states` prop); the viewer merges its own viewer-set
states (hover, focus, pressed, …) and resolves a slot reference by first
matching key in **key order** (the author's declared precedence), falling
back to `default` (the only fallback level — nested compounds are rejected at
DEFINE). One hard rule overrides key order: **`disabled` suppresses `hover`,
`pressed`, and `focus-visible` unconditionally** (the single precedence rule
that is universal across surveyed systems). Entries may themselves be
expressions: `{states: {hover: ["lighten", ["ref", 5], 0.1], default:
["ref", 5]}}`. The state context propagates through the whole resolution
chain — expression refs resolve under the same active states. See
design-decisions.md → *Slot values* and *Standard state vocabulary*.

### 3.3 Active Slots (Expression Cells)

A slot may hold an **expression** instead of a literal: a pure, total function
of other slots, re-evaluated by the viewer when a dependency changes
(spreadsheet-cell / propagator style). Expressions compute **values only** —
never tree structure, children, visibility, or patches.

- **Vocabulary (adopted 2026-07-06; see design-decisions.md → *Expression
  opcode vocabulary* for the full table):**
  - *General:* `add sub mul div mod neg min max clamp round floor ceil abs`,
    comparisons `eq ne lt le gt ge`, `and or not if select`, `concat
    format-num`, scalar/color `mix`.
  - *Color (OKLCH working space):* `lighten darken set-alpha adjust-alpha
    with-lightness with-chroma with-hue rotate-hue saturate desaturate tint
    shade grayscale component to-gamut contrast-ratio contrast-text`.
  - *Semantics:* no implicit coercion (CEL-style; explicit conversions only);
    `if`/`and`/`or`/`select` are lazy; any type error, unknown opcode, or
    division by zero evaluates to a propagating **invalid** sentinel — the
    slot then resolves to its **last-good value** for that state context
    (else unstyled). Evaluation never halts rendering.
  - *Caps:* expression depth ≤ 32, ≤ 512 ops per evaluation (viewer resource
    limits; exact numbers may be tuned at wire freeze).
  - *Contrast algorithm* is a named, swappable parameter (`wcag2` today;
    APCA/WCAG3 addable without changing expressions) — mirroring CSS
    `contrast-color()`'s deliberate hedge.
  No loops, no lambdas, no I/O, no time, no environment beyond the slot
  table: non-termination is impossible by construction, and evaluation is
  deterministic across viewer implementations (golden vectors in the
  conformance corpus). An `apply` opcode (indirect application of a slot-held
  expression) is reserved but deferred. Opcodes are kebab-case strings in the
  CBOR interim encoding; the integer opcode registry lands with the custom
  canonical format.
- **Representation (settled 2026-07-05):** s-expressions — nested
  `[opcode, …args]` tuples in the canonical encoding grammar (§1.3), so
  expressions decode with the same machinery as protocol messages and stay
  directly inspectable. Viewers may compile to internal bytecode; the spec
  defines semantics, not a VM. Structured values reuse the same grammar (maps
  for named children, slot-ID references for shared substructure).
- **Acyclicity:** the dependency graph is a DAG, enforced per `DEFINE`. A
  `DEFINE` that would create a cycle (or fails type/arity checking) **fails
  atomically** — the slot keeps its previous value — and is reported to the app
  via `ERROR`.
- **Dirty propagation:** slot update → dependent cells re-evaluate → nodes
  referencing them re-render; extends the viewer's existing dirty tracking.
- **Standard derived cells:** part of the reserved range, e.g. `text-on-accent`
  defined as an explicit contrast expression over `accent` — inspectable and
  overridable like any slot. Overriding `accent` propagates; overriding the
  cell pins it.

See design-decisions.md → *Active slots: pure expression cells* for rationale
and open sub-decisions.

### 3.4 Standard State Vocabulary (adopted 2026-07-06)

Nodes carry app-set state keys in the `states` prop; viewers maintain
viewer-set states from their input model and merge the two at resolution
time. Viewer-set bits must come from the standard list (the viewer can only
set bits whose meaning it knows); app-set bits are unrestricted — the names
below are the standard ones themes can target.

- **Viewer-set:** `hover`, `focus`, `focus-visible`, `pressed`,
  `window-active`*, `dragged`* (\* = not yet implemented in the reference
  viewer). `pressed` is driven by the pointer phases (§6.2): set on
  `pointer_down` over the node, cleared on `pointer_up` anywhere.
  `focus-visible` is set when focus is acquired while the input modality
  is `keyboard` (the CSS `:focus-visible` heuristic), and cleared on blur.
- **App-set:** `disabled`, `selected`, `current`, `checked`, `expanded`,
  `invalid`, `toggled`, `indeterminate`, `required`, `busy`, `read-only`.
- **Precedence:** key order within the compound value (§3.2), with one hard
  rule — `disabled` unconditionally suppresses `hover`/`pressed`/
  `focus-visible`. Suggested default ordering where axes collide:
  pressed > focus > selected > default (the Android StateListDrawable
  ordering — the one documented real-world precedence list).
- `selected` vs `current` are distinct: a multi-select list has one `current`
  (cursor) row and many `selected` rows. `toggled` is deliberately not named
  "pressed" (ARIA's own collision).
- Pure-keyboard viewers are usable with just
  {focus, pressed, selected, current, disabled}.

---

## 4. Render Tree

### 4.1 Node Types

**Layout:**

- **box** — Flex/grid container. Properties: direction, wrap, justify, align, gap,
  border, padding, background, border-radius, shadow. §4.2a lists every property.
- **scroll** — A box that clips content and is natively scrollable. The viewer handles
  scroll input, inertia, scroll bars. `extent` gives the full size and the
  place of the built part, when the app builds only what is on screen.

**Content:**

- **text** — Face, size, weight, color, decoration, alignment, plus one of:
  - `content: string` — plain, uniformly-styled text (the canonical form for the common
    case), or
  - `runs: TextRun[]` — inline styled spans (layer 1 of the text model, adopted
    2026-07-06 — see §4.1a and design-decisions.md → *Text model layer 1: inline runs*).
    `runs` wins when both are present.

  *(Layer 1 is the inline-run model only. Paragraph/typesetting quality (line-break
  algorithm, justification, hyphenation) and text flow across linked regions remain
  open — see design-decisions.md → Open Questions → Text layout model, layers 2–3.)*
- **image** — A built-in icon, or a picture in a slot. `name` says what it shows.
- **canvas** — An area the app draws itself. `name` says what it shows.

**Interactive behaviors (attached to any box):**

- **clickable** — Reports click/hover/focus events. Viewer handles focus ring, keyboard
  activation, pointer cursor.
- **focusable** — Participates in tab order.
- **input** — Text input field. Viewer manages editing, cursor, selection, IME, clipboard.
  Application gets value-change events.

**Structural:**

- **separator** — Visual divider line.

Interactive behaviors are capabilities attached to boxes, not separate node types. The
only built-in rendered interactive widget is `input`, because text editing (especially
IME composition) is impractical for every application to reimplement.

### 4.1a Text Runs (inline styling, layer 1)

A `TextRun` is a styled span:

```typescript
interface TextRun {
  text: string;
  color?: string | number;   // literal or slot ref — same grammar as text.color
  weight?: number;           // 100–900
  italic?: boolean;
  decoration?: 'none' | 'underline' | 'strikethrough';
}
```

A run only needs to state what differs from its node's own text styling — an omitted
field falls back to the node's `color`/`weight`/`italic`/`decoration`. `runs` concatenate
(`runs.map(r => r.text).join('')`) to the node's plain text for projection purposes
(§7); styling is dropped there, the same as it is for a plain `content` node. Wrapping
and line layout are unchanged: they operate on the joined plain text, and a run is
*sliced* at whichever character offset a line boundary lands on — a run never has to
align to a word or wrap boundary.

```
{id: 5, type: "text", runs: [
  {text: "-old line", color: @6},   // @6 = error token
  {text: "\n"},
  {text: "+new line", color: @8}    // @8 = success token
]}
```

Wire encoding: `runs` is a field of `Own` in the schema, a list of `TextRun` messages.
`PATCH {set: {runs: [...]}}`
replaces the whole array atomically, like any other prop.

### 4.2 Virtual Node (VNode)

The application produces VNodes:

```typescript
interface VNode {
  id: number;
  type: NodeType;
  props: NodeProps;
  children?: VNode[];
  textAlt?: string;    // override text projection
}
```

Node IDs are integers assigned by the application. The application is responsible for
ID uniqueness within its connection. The viewer maintains an ID→node index for O(1)
patch dispatch.

### 4.2a Element Properties (reviewed 2026-12-24)

A property belongs on an element only if the viewer must know it to lay out, draw, handle input locally or inform
assistive technology, and if other elements cannot give the same result. There is one way to say each thing. The
evidence for every property is in `research/property-review.org`.

| Group | Properties |
|---|---|
| Layout | `direction` `wrap` `justify` `align` `gap` `padding` |
| Look | `border` `borderRadius` `corners` `background` `shadow` `effect` |
| Change over time | `pose` `transition` `enter` `exit` (§4.5) |
| Layer and place | `layer` `place` (§4.6) |
| Outline | `shape` (§4.8) |
| Size | `width` `height` `flex` `minWidth` `minHeight` `maxWidth` `maxHeight` `rules` |
| Text | `content` `runs` `face` `size` `weight` `color` `decoration` `textAlign` `textOverflow` `minTextSize` `lineHeight` `italic` |
| Scroll | `scrollTop` `scrollLeft` `scrollTopWith` `scrollLeftWith` `extent` `schema` |
| Input | `value` `placeholder` `inputMode` `maxLength` |
| Picture | `picture` `fit` |
| Meaning and actions | `role` `name` `description` `action` `collection` `range` `interactive` `tabIndex` `textAlt` `cursor` |
| Shared | `states` `flags` (§4.7) `style` |

- **`rules`**: directed size rules (`{axis, bound, source, scale, add}`); see app-framework.md.
- **`border.width`** is one number, or one for each side as in `padding`. Zero means no line. There are no dashed or
  dotted lines, because no viewer drew them.
- **`wrap`** applies to rows: children that do not fit continue on the next line, with `gap` between lines.
- **`align: baseline`** lines up each child's first line of text in a row. Elsewhere it means `start`.
- **`corners`** says what `borderRadius` does to each corner, from the top left clockwise: `round`, `cut` (straight across)
  or `square`. Borders, shadows, pictures and the focus ring follow. A viewer that does not know it rounds all.
- **`shadow`** is full under the element, fades over `blur` on both sides of its edge, and takes no room.
- **`effect`** colors the background, border or text with a function that the app supplied for a slot, and up to eight
  numbers for it (`app-framework.md`, "Effects"). A viewer that has no such function, or no effects at all, shows the plain
  color. No message carries the function yet, so apps in another process always get the plain color.
- **`extent`** is `{width, height, x, y}`: the size of everything, and where the built part starts in it.
  `scrollTop` and `scrollLeft` count from that part, so they stay exact in a list of a billion rows.
  A viewer may show placeholders for what `extent` says exists and was not sent.
- **`scrollLeftWith`** and **`scrollTopWith`** name another scroll area that this one moves with, such as a table's rows for
  its header. The app still sets both positions. A viewer that scrolls before the app answers moves both by as much.
- **`maxLength`** counts Unicode code points and limits only what a person enters, never a value from the app.
- **The flag `secret`** shows dots, on one line. Viewers do not copy the text, put it in a text projection or give it to
  assistive technology, but the value still travels to the viewer.
- **`cursor`** applies to an element and what is in it. Without it, fields, buttons and sliders choose their own.
- **`weight`** is a number from 100 to 900. A viewer without that weight uses the nearest it has.
- **`picture`** is the name of a built-in icon or the number of a slot. The slot's value may be an image, or later a
  live stream, without a change to the element.
- **`name`** is also what an image or canvas shows. It replaces `altText`.
- **`states: ['disabled']`** replaces the `disabled` property, so that one thing decides both input and look.

Removed: `margin` (use `gap` and `padding`), `fontFamily` (use `face: 'mono'`), `virtualWidth` and `virtualHeight` (use
`extent`), `disabled`, `altText`, `data` and `format` (use `picture`), `mode` (a canvas is always drawn by the
app), and `opacity` (use `pose`).

**Wire.** The field numbers are in `specs/schema/viewport.json`, under `Look` and `Own`. Names that are values are
numbers on the wire; the schema lists them. A viewer that does not know a property, or a new name for one, ignores it and passes it on unchanged. In
Zig, encoding, decoding and copying are derived from the types, so a new property needs one line in the table of
`core/encoding.zig`, one field, and its place in the schema.
Numbers that cannot be right, such as a negative slot, make the message invalid. These changes make this protocol
version 3.

### 4.3 Tree Serialization

**Initial render** sends a complete nested tree:

```
TREE {root: {
  id: 1, type: "box", dir: "column", style: @12, children: [
    {id: 2, type: "box", dir: "row", gap: 8, children: [
      {id: 3, type: "text", content: "hello", style: @5},
      {id: 4, type: "text", content: "world"}
    ]},
    {id: 5, type: "text", content: "footer"}
  ]
}}
```

### 4.4 Patching

**Incremental updates** use flat patches referencing node IDs:

```
PATCH {target: 3, set: {content: "goodbye"}}
PATCH {target: 2, children_insert: {index: 2, node: {id: 6, type: "text", content: "!"}}}
PATCH {target: 5, remove: true}
PATCH {target: 2, children_move: {from: 0, to: 2}}
PATCH {target: 2, replace: {id: 2, type: "box", dir: "column", children: [...]}}
```

Patches are applied atomically. Multiple patches can be batched in a single protocol
message for frame coherence.

**`answers`** (added 2026-12-26) is the low 32 bits of the frame sequence number of the last message from the viewer that
the PATCH takes into account. A viewer, or a proxy in front of it, that showed a guess drops it when the message behind
it is answered. An app that subscribes to scroll-position must answer ENV and each write of that cell, with a PATCH
without operations if nothing changed. For other input it is optional. Whoever has not seen `answers` on a connection must
not guess.

### 4.5 Declarative Transitions (adopted 2026-12-24)

The app says how an element should look now. The viewer moves it there over time. So an animation is one message
instead of 60 a second, and the viewer can leave out motion for users who prefer that.

| Property | Meaning |
|---|---|
| `pose` `{opacity, x, y, scale}` | How the element is drawn with everything in it, compared to its place in the layout |
| `transition` `{duration, delay, easing, glide}` | How long changes of the pose, background and border color take, in milliseconds. With `glide`, also changes of its place |
| `enter` | The pose it starts from when it first appears |
| `exit` | The pose it leaves in after it is gone |
| `source` | The element it comes from. Its poses scale around the center of that one, not its own |

- **Layout and input ignore the pose.** An element that slides in is at its final place from the start, and one that
  is leaving is only a picture: it takes no input and is not in the accessibility tree.
- **A change half way starts from what is on screen.** There is never a jump. This includes an element that comes back
  while it is leaving.
- **Easings** are `out` (cubic, the default), `in-out`, `linear` and `spring`. A spring that is interrupted keeps its
  speed and turns, so it suits what the user can change half way. It is critically damped (it does not swing by
  itself), and `duration` is the time until a thousandth of the way is left.
- **`glide`** shows where things went, for example when a list is sorted or a row is removed. The place counts from the
  nearest element around it that has a lasting ID, so what moves with its parent, or with a scroll, does not glide. When
  the window changes its size, everything is in its new place at once.
- **`source`** shows what caused something. A menu grows from its button and shrinks back to it. If the source is gone,
  an element that is leaving uses the last known point.
- **With reduced motion** (preference cell `reduced-motion`) things still fade, but do not move or change size.
- **Sizes do not animate** in the viewer, because each step needs layout. A component can do that itself (`ui.animate`).

Implemented by the viewer for embedded apps. The CPU painter and the TypeScript viewers show the end result at once.

An operation in a PATCH can also name a transition in a slot, `transition: @64`. That is **not implemented**.

### 4.6 Layers and Places (adopted 2026-12-24)

What is on top and where it goes are two questions, so they are two properties.

**`layer`**, 1 to 255, draws an element over everything in lower layers and outside the clips of what it is in.

- **It counts within the layer it is declared in.** What opens from a dialog is over that dialog, whatever its number.
  Of equal ones, the later is on top. Nothing else changes the order: not opacity, and not a pose.
- **The numbers have no meaning to the viewer.** Names for them belong in the app, which turns them into numbers before
  it sends them. What an element *is* comes from its `role` and flags.
- **A point in a layer never reaches what is below it**, unless it has the flag `pass-through`.
- An element with a layer and no place keeps its space in the layout, as a row does while it is dragged.

**`place`** puts an element beside or over another one, instead of in the flow of its parent, where it takes no space.

| Field | Meaning | Default |
|---|---|---|
| `side` | `below` `above` `right` `left` of the anchor, or `over` it | `below` |
| `align` | `start` `center` `end` `fill` along that side, or from left to right for `over` | `start` |
| `alignY` | The same from top to bottom, only for `over` | `start` |
| `gap` | Distance from the anchor, or from its edges inwards for `over` | 0 |
| `anchor` | An element's ID, or 0 for the window | the element it is declared in |
| `x`, `y` | A point to use instead, from the anchor's top left | |

- **With a layer, it is always inside the window**, and 8 units from the edge when beside an anchor. If it needs more
  room than its side has, and the other side has more, it goes there. If neither is enough it gets smaller, so a scroll
  area in it scrolls.
- **Without a layer**, it scrolls and is cut off with its parent, like a badge on an icon.
- A size rule can name any element that is laid out earlier, also in another layer.

**Closing and focus.** The app closes a layer. The viewer reports a press outside it, or an unused Escape, and the app
stops sending it. The anchor does not count as outside, so its own click can close it. A modal layer gets the focus when
it opens. When a layer closes that had the focus, the focus returns to where it was.

**Viewers without layers** show the element where it is declared, so its content is never lost.

### 4.7 Flags (adopted 2026-12-24)

`flags` holds what is true of an element, as bits in one 16-bit field. A property belongs there if it is yes or no, set by
the app, and no by default. A patch gives all of them again.

| Bit | Flag | Meaning |
|---|---|---|
| 0 | `modal` | Nothing below its layer takes input. Needs a layer |
| 1 | `pass-through` | The pointer goes through it and what is in it. With a layer, it takes no other input either |
| 2 | `toggle` | A button that stays pressed |
| 3 | `multiline` | |
| 4 | `secret` | A password (§4.2a) |
| 5 | `preserve-focus` | Pressing it leaves the active input and its selection in place |
| 6 | `window` | A window of its own, for another app in this one. Needs a layer (below) |
| 7 | `keys` | While it has the focus, the app gets every key, also Tab and Enter. For a terminal or an editor of the app's own, which gives the user another way out |

**`window`** (adopted 2026-12-26) keeps what an app opens inside the part that it has:

- Everything in it, with all its layers, is cut off at its edges.
- `anchor: 0` in it means this window, and what has a place and a layer stays inside it.
- Something `modal` in it holds up only what is in the same window. It gets the focus when it opens only if the user was in
  that window.
- Windows can be inside each other. A viewer that does not know the flag shows the app's dialogs over everything.

A viewer ignores bits it does not know and passes them on. `italic` and `wrap` are not flags, because they belong to a
shared look. States such as `disabled` are not either: the theme chooses colors by their names (§3.4).

---

### 4.8 Shapes (adopted 2026-12-24)

**`shape`** gives an element an outline of any form in place of its box. `background` fills it and `border` runs along
it, so states and transitions work as for a box. It serves icons, charts, samples and marks.

| Field | Meaning |
|-------|---------|
| `points` | Pairs of x and y. The first is where the first outline begins |
| `steps` | How each part goes on: `line` takes 1 point, `quadratic` 2, `cubic` 3. `move` takes 1 and begins another outline. `close` takes none and goes back to the beginning |
| `width`, `height` | The size it was drawn for. It is made to fit the element, in the middle, in its own proportions. Without them, points are in units from the top left of the element |

- **For a line or curve, the step is the degree.** Curves are Béziers. Four cubic ones make a circle that is wrong by at
  most 0.03% of its radius. Arcs, smooth curves through points, and SVG paths are helpers in the app that give the same
  list.
- **Fill** covers what the outlines go around (the nonzero rule). A hole is an outline that goes the other way. Open
  outlines are filled as if closed.
- **The line** is centered on the outline, with round corners and ends. Its width is the border's first width, in units,
  and does not scale with the shape.
- **Size.** Without children or a size of its own, the element takes the shape's `width` and `height`.
- **The pointer** hits what is drawn: inside, if there is a background, or within 4 units of the line.
- **The shadow and the focus ring** follow the outline.
- **Not affected:** what is in the element is not clipped. Radius and corners do nothing.
- **A viewer that does not know a step** ignores the shape and draws the box. The TypeScript viewers do not draw shapes
  yet and also draw the box.

## 5. Structured Data

### 5.1 Schemas (owner, 2026-12-27)

A SCHEMA message says what the rows of a slot are like, with an **Isoform schema** as `isoc` writes it. Its first message
describes a row.

```
SCHEMA {slot: 100, schema: <an Isoform schema artifact>}
```

So rows can have every type and shape that Isoform has, with messages and lists inside, and can come with a schema that the app
has already. Values whose shape is not known are a field of bytes with bind type 256: JSON.

What a viewer may do with the fields is metadata of the schema. Whoever does not know it ignores it.

| Key | What it has |
|---|---|
| `viewport.hints/1` | For each field: a title, whether it is hidden, and how to write it: `size` (48.2 kB), `percent`, `bar`, `time`, or `plain`. What to sort by. |
| `viewport.view/1` | A layout for each row (architecture.md §6.6). |

Isoform's own types already say what is a time (milliseconds or nanoseconds since 1970), a duration or a UUID. A schema with
hints for three fields takes about 150 bytes, once.

**A SCHEMA for a slot that has one starts it again without rows**, also if it is the same. So rows are never read by another
schema than their own, and this is how an app replaces all of them.

### 5.2 Records

```
DATA {schema: 100, records: [<record>, <record>, ...]}
```

Each record is a row in Isoform's tagged form, which is that of all messages. One message can have many, so an app sends all that it
has at the moment together. They are added below those that are there. If one of them cannot be read, none is taken.

A row with a name, a size and a time takes 33 bytes in a message with others, and 62 with a message of its own, header included.

**Replaced:** a list of columns with six types and `unit` and `format` as text, and rows as lists of self-describing values or as
maps with names. *Reasons:* Isoform describes the same and more. Two kinds of schema would need two of everything that reads them.
With the schema known, a row need not say what each value is. Rows of different shapes are a schema with a JSON field.
Whole numbers now take 8 bytes and not as few as they need, so a small row on its own is no smaller than before.

Each side has functions to make schemas from a list of fields: `dataSchema` in `src/core/data.ts` and `vp.data` in Zig.

### 5.3 Data-View Binding

Scroll regions can reference a schema slot to indicate that their content includes
streamed data. The viewer uses the schema's display hints to format values in text
projection and visual rendering:

```
TREE {root: {
  id: 1, type: "box", dir: "column", children: [
    {id: 2, type: "text", content: "Files", style: @82},
    {id: 3, type: "scroll", schema: @100, extent: {height: 10000}}
  ]
}}
```

The `schema` prop on a scroll node tells the viewer: "data records matching this schema
should be projected as content of this scroll region." The schema's column definitions
(including `format` hints) control how values are formatted.

---

## 6. Input Model

The event model is *cell updates are the only event primitive* (see
design-decisions.md → *Event model*): input values are viewer-written cells
the app explicitly subscribes to; updates fire on write, are discrete and
delivered in transport order; continuous quantities tick at a bounded
per-subscription rate; occurrence cells (click, key) update per occurrence,
never coalesced.

### 6.0 Cell Carrier: SUBSCRIBE and UPDATE (adopted 2026-07-06)

`DEFINE` is app→viewer only, so cell traffic gets its own pair of messages
with per-range direction rules (§3.1). **This is the only app-facing input
path** — see *Input unification* below.

```
SUBSCRIBE {subscriptions: [
             {slot: 131, attach: [130]},                       // click; snapshot pointer position
             {slot: 130, maxRateHz: 30},                       // pointer position, rate-bounded
             {slot: 134, debounceMs: 100, coalesce: "latest"}  // settled scroll position
           ],
           unsubscribe: [129]}
UPDATE    {updates: [{slot: 131, value: {target: 3, x: 4, y: 8, button: 0,
                                         clickCount: 1, seq: 7}, seq: 7,
                      attach: {130: {x: 4, y: 8, target: 3, buttons: 0, seq: 41}}}]}
```

- `SUBSCRIBE` (app→viewer) declares interest in viewer-owned cells (input
  cells 128–191, preference cells 192–255). Subscribing to a preference cell
  **is** the elicitation: the viewer answers immediately under user policy
  (from config, prompt, or decline) and keeps the subscriber current on
  changes. Subscribing to a continuous input cell that already has a value
  also delivers the current value immediately. A subscription to a
  non-subscribable slot fails with `ERROR(subscribe_invalid)`.
- `UPDATE` (viewer→app) carries an ordered batch of cell writes, only for
  subscribed cells. An app that never subscribes to pointer position never
  receives it.
- Every cell value carries a per-cell monotonic `seq` (occurrence metadata,
  distinct from the frame-header seq) so apps can detect drops/reordering
  across transports.

**Delivery policy (adopted 2026-07-06).** Each subscription sets its own
rate/aggregation policy; the viewer enforces it (a misbehaving app cannot
demand an unbounded stream):

- `maxRateHz` — leading + trailing throttle for continuous cells: the
  first write in a window delivers immediately; further writes are held
  and the window's close delivers the held state.
- `debounceMs` — trailing debounce: deliver only once the value has been
  quiet for the given time (settled scroll/resize values). Takes
  precedence over `maxRateHz` when both are set.
- `coalesce: "latest" | "batch"` — what a rate-bounded delivery carries:
  `latest` (default) drops intermediate values; `batch` delivers every
  held value since the last tick, in order, in one UPDATE.
- **Occurrence cells (click, key, text-commit) are never rate-limited,
  dropped, or coalesced** — every occurrence delivers immediately; the
  policy fields are ignored for them.

**Attach-on-occurrence (adopted 2026-07-06).** A subscription may declare
`attach: [slots…]`: each delivery then carries an `attach` map snapshotting
those cells' current values at write time. This is the *pull* consumption
mode — a click handler that needs the pointer position only at click time
attaches cell 130 instead of subscribing to a 60 Hz stream. Pull semantics
with zero polling and no query round-trip.

**Input unification (adopted 2026-07-06).** Subscriptions are the **only**
way apps receive input. The former `INPUT` message is retired: viewers map
platform input events onto standard cell writes and emit UPDATE for
subscribed cells — nothing else crosses the wire. Type byte 0x05 is
reserved (decode tolerance until wire freeze; never emitted). SDK helpers
(`cellInput(conn).onClick/onKey/onTextCommit/…`) make the standard
subscriptions one-liners with target-id routing. Former INPUT kinds map to
cells: `click`→131, `key`→132, `value_change`→133 (text-commit),
`scroll`→134, `focus`/`blur`→128. **Canvas input** (`canvas_pointer`/
`canvas_key`: high-rate, per-node, raw) is deferred with the canvas
subsystem itself and will get its own carrier decision there.

**Standard input cells** (128–191; value shapes are objects, `seq` implied):

| Slot | Name             | Kind       | Value shape                                        |
|------|------------------|------------|----------------------------------------------------|
| 128  | focused-node     | continuous | `{target: id \| null}` — the single focus owner    |
| 129  | hover-target     | continuous | `{target: id \| null}`                             |
| 130  | pointer-position | continuous | `{x, y, target, buttons}`                          |
| 131  | click            | occurrence | `{target, x, y, button, clickCount}`               |
| 132  | key              | occurrence | `{key, phase: press\|repeat\|release, target}`     |
| 133  | text-commit      | occurrence | `{target, text, source: keyboard\|ime\|paste\|autocomplete}` |
| 134  | scroll-position  | continuous | `{target, scrollTop, scrollLeft, aheadTop?, aheadLeft?}` |
| 135  | modifier-state   | continuous | `{modifiers}` bitmask                              |
| 136  | input-modality   | ambient    | `{modality: keyboard\|pointer\|touch}`             |

`aheadTop` and `aheadLeft` in scroll-position ask the app to build this much, in the same units, beyond what will show:
below and to the right, or above and to the left if negative. The app may give less.

The viewer-side input-event vocabulary (§6.2) describes what viewers feed
into their own input pipeline (`sendInput` in the reference viewers); those
events never reach apps directly.

### 6.1 Keyboard and Focus

The viewer manages a focus system:

- Tab order follows document order (or explicit `tabIndex` attributes).
- Focus trapping within modal regions.
- Standard keybindings (from standard definition slots) handled by the viewer.
- Application-declared keybindings sent via DEFINE messages.

### 6.2 Viewer-Side Input Events

Since input unification (§6.0) these are **not wire messages**: they are
the vocabulary a viewer's own input pipeline consumes (automation, harness,
platform event sources call `sendInput`), and the viewer maps them onto
standard cell writes.

```
{target: 3, kind: "click", x: 42, y: 8, button: 0}
{target: 3, kind: "hover", x: 50, y: 8}
{target: 7, kind: "value_change", value: "new text"}
{kind: "key", key: "ctrl+s"}
{target: 3, kind: "scroll", scrollTop: 120}
{target: 3, kind: "pointer_down", x: 42, y: 8, buttons: 1}
{target: 3, kind: "pointer_up", x: 42, y: 8, buttons: 0}
{kind: "pointer_move", x: 50, y: 12, buttons: 1}
```

Event kinds: `click`, `hover`, `focus`, `blur`, `key`, `value_change`,
`canvas_pointer`, `canvas_key`, `scroll`, `pointer_down`, `pointer_up`,
`pointer_move`.

**Pointer phases (adopted 2026-07-06).** `pointer_down` / `pointer_up` /
`pointer_move` carry a `buttons` bitmask (bit 0 = primary, bit 1 = secondary,
bit 2 = middle). The viewer sets the `pressed` state on the target of a
`pointer_down` and clears it on `pointer_up`; a press released **on the same
node** synthesizes a `click` (and a CLICK cell write for subscribers) — a
press dragged off the node and released elsewhere does not click, matching
every native toolkit. `key` events carry a `phase` field
(`press | repeat | release`, defaulting to `press`), forwarded into the KEY
cell value.

**Target resolution.** `target` is optional on pointer events. A viewer with
real geometry (the native pixel viewer) resolves a missing target by
hit-testing: the pointer position maps to the deepest node containing it in
paint order, then walks ancestors to the nearest interactive node
(`clickable`/`focusable`) for click/press events. Coordinate-only automation
(`clickAt(x, y)`) therefore drives apps with no node references at all.
Viewers without geometry (headless, text projection) require an explicit
`target`.

**Input modality.** The viewer tracks the current input modality
(`keyboard | pointer | touch`) from the event stream: key events set
`keyboard`, pointer/click events set `pointer`. Modality changes write the
`input-modality` cell (slot 136) for subscribers, and the modality at
focus-acquisition time decides `focus-visible` (§3.4).

### 6.3 Text Input

The viewer manages text editing for `input` nodes: cursor movement, selection, IME
composition, clipboard. The application receives `text-commit` occurrences
(cell 133) carrying the complete new value. This means text input
works at zero latency — the viewer handles it locally, even over remote connections.
Full IME support (live preedit rendering, candidate-window geometry) needs a
reverse-direction query primitive and is open — see design-decisions.md.

### 6.4 Standard Preference Cells (adopted 2026-07-06)

Preferences are **app-elicited, never ambient**: subscribing to a preference
cell is the elicitation, and the viewer answers under user policy. Standard
cells (192–255), value shapes `{value: …}`:

| Slot | Name                 | Value space                              |
|------|----------------------|------------------------------------------|
| 192  | color-scheme         | `no-preference \| light \| dark`         |
| 193  | reduced-motion       | `no-preference \| reduce`                |
| 194  | contrast             | `no-preference \| more \| less`          |
| 195  | forced-colors        | `none \| active`                         |
| 196  | reduced-transparency | `no-preference \| reduce`                |
| 197  | bold-text            | boolean                                  |
| 198  | text-scale           | ordinal bucket −2…4 (0 = default; never a raw float — fingerprint surface) |
| 199  | main-modifier        | control \| command: what "mod" is in an app's shortcuts. The viewer decides, by its system's conventions |
| 200  | time-zone            | the name of the user's time zone, such as `Europe/Berlin` |
| 201  | utc-offset           | minutes ahead of UTC, now. It is sent again when that changes |
| 202  | hour-cycle           | 12 \| 24                                 |
| 203  | letter-widths        | how the viewer measures text (below), or empty for the canonical metrics |

**letter-widths** lets an app without fonts lay out its page as the viewer does. It is whole numbers with spaces between: the size
of text without a size of its own (hundredths), then as thousandths of the size the height of a line, the width of a letter beyond
ASCII, the width of one as wide as high, and the widths of ASCII 32 to 126, normal and then bold. Other weights lie between. The app
is still off by what depends on pairs of letters and on named fonts, so what a press meant is what the viewer says was there, and
never where the app thinks something is. It tells an app something about the user's fonts, as text sizes in a browser do.

The viewer's answer policy is per-preference (answer truthfully from config /
prompt / decline with a canonical default) — one global switch is not enough
(the Tor/resistFingerprinting lesson). Most visual preferences (font scale,
density, transparency) are *also* realized as private viewer-side token
substitutions the app never sees; an app subscribes only when it will *act*
on the value (e.g. reduced-motion changing behavior, color-scheme picking
content variants).

---

## 7. Text Projection

Every node type has a well-defined text projection rule:

| Node type   | Projection rule                                           |
|-------------|-----------------------------------------------------------|
| `text`      | Content string                                            |
| `box`       | Children joined by newlines (column) or tabs (row)        |
| `scroll`    | Children content, plus data rows formatted via schema     |
| `input`     | Current value (or placeholder)                            |
| `image`     | `name` (or `[image]`)                                     |
| `canvas`    | `name` (or `[canvas]`)                                    |
| `separator` | A line of dashes                                          |

For scroll nodes with a schema reference, data rows are projected as a TSV-like table:
column headers from schema names, values formatted using schema display hints.

The viewer maintains text projection as a live parallel representation for:

1. **Copy-paste.** Selection follows content boundaries.
2. **Low-fidelity use**, such as logs. Screen readers and agents use the accessibility tree instead, which has roles,
   states and actions besides the text.
3. **Virtual file.** `cat $VIEWPORT_TEXT` captures what you'd see without formatting.

Applications can override per-node via `textAlt`.

---

## 8. Canvas and WebGPU

The canvas node is the escape hatch for applications that need pixel-level control.

**Rendering modes:**

- **Vector 2D:** Path, fill, stroke, text, image blit commands. Viewer rasterizes locally.
- **WebGPU:** WGSL shaders and draw commands. Viewer executes on local GPU.
- **Remote stream:** Server-side rendering, compressed video (H.264/AV1) to viewer.

```
LOCAL VECTOR:  App ──[draw commands]──→ Viewer rasterizer ──→ composite
LOCAL GPU:     App ──[WGSL + commands]──→ Viewer GPU ──→ composite
REMOTE STREAM: App GPU ──→ encode ──[H.264/AV1]──→ Viewer decode ──→ composite
```

Canvas receives raw input events when focused. No hit testing — the application handles
everything within its rectangle.

---

## 9. Audio

Minimal audio support routed through the system audio stack:

```
AUDIO {action: "play", builtin: "notification"}
AUDIO {action: "stream", format: "opus", data: [...]}
```

For complex audio, applications talk to the system audio API directly.

---

## 10. Environment Query

The viewer sends environment information on connection:

```
ENV {
  viewport_version: 2,
  display_width: 2560, display_height: 1440,       // in size_unit layout units
  size_unit: "px",                                  // "px" (logical) | "cell" (terminal viewers)
  pixel_density: 2.0,                               // device px per layout unit
  physical_width_mm: 597, physical_height_mm: 336,  // optional, when known
  gpu: true, gpu_api: "webgpu",
  color_depth: 10,
  video_decode: ["h264", "av1"],
  remote: false,
  latency_ms: 0
}
```

The application reads this and decides what to do. No GPU? Use vector 2D for canvas.
Small display? Adjust layout. This is not negotiation — the protocol has a standard;
all viewers implement it.

`ENV` is sent **on connect and again whenever the environment changes** (resize,
capability change): it is a continuous *advisory* signal, never a gate. The app
renders its first tree immediately (from `VIEWPORT` environment hints) without
awaiting `ENV`; when `ENV` arrives it may adapt content or structure. During a
continuous resize the viewer coalesces `ENV` sends (e.g. at most one per rendered
frame); apps key structural changes off their own thresholds over the raw
dimensions, which are stable by construction (a predicate only flips when a
threshold is crossed).

Dimensions are reported in the viewer's **layout units** — the units its layout
engine positions in (character cells for terminal viewers, density-independent
pixels otherwise) — declared in `size_unit`, alongside pixel density and, when
known, physical dimensions in millimeters. `ENV` carries environmental *facts*
only — it does **not** carry presentation preferences. Preference information
(color scheme, contrast, reduced motion) reaches an app only when the app
explicitly elicits it and the viewer answers under user policy; font scale and
density are typically private viewer-side token substitutions the app never sees
(see design-decisions.md → *Presentation authority*; the elicitation mechanism and
any standard preference vocabulary are open sub-decisions). There is **no size-class field on the
wire**: a class derived from raw dimensions adds no information, so the protocol
does not enshrine a taxonomy. The spec instead blesses a recommended,
non-normative derivation to named per-axis classes as SDK-level design vocabulary
(see design-decisions.md → *ENV size reporting*). Responsive *reflow* is automatic
in the viewer; *structural* adaptation is the app's job (see design-decisions.md →
Rendering responsibility). Resize is therefore just a subsequent `ENV`, not a
separate message type.

---

## 11. Wire Format Examples

### A. Minimal "hello world" (Tier 1)

```
if VIEWPORT starts with "stdio:":
    write(stdout, <VP frame: 24-byte header + encoded TREE payload>)
    // decoded payload:
    {root: {id: 1, type: "text", content: "Hello, Viewport!", style: {color: "#89b4fa"}}}
else if VIEWPORT is unset:
    // no viewer — auto-detect (transport.md §2, §6.2): embedded ANSI render
    // if isatty(stdout), otherwise plain text projection
    print("Hello, Viewport!")
```

### B. Table with structured data (Tier 2)

```
sock = connect(parse_uri($VIEWPORT))   // e.g. VIEWPORT=unix:///run/user/1000/viewport/sess.sock

// Say what the rows are like, with hints for showing them
files = dataSchema([
  {name: "name",     type: "string"},
  {name: "size",     type: "int", show: "size"},
  {name: "modified", type: "time"}
])
send(sock, SCHEMA, {slot: 100, schema: files.artifact})

// Send tree — scroll region references schema for data projection
send(sock, TREE, {root: {
  id: 1, type: "box", dir: "column", children: [
    {id: 2, type: "text", content: "Files", style: @82},
    {id: 3, type: "scroll", schema: @100, extent: {height: 10000}}
  ]
}})

// Add rows, as many at a time as there are
send(sock, DATA, {schema: 100, records: [
  encodeRow(files, ["server.log", 48231, 1738764180000]),
  encodeRow(files, {name: "config.yml", size: 892})
]})
```

### C. Interactive application with patches

```
send(sock, TREE, {root: {
  id: 1, type: "box", dir: "column", padding: 16, children: [
    {id: 2, type: "text", content: "Counter: 0", style: {size: @82}},
    {id: 3, type: "box", interactive: "clickable",
     style: {background: @2, padding: [8, 16], border_radius: 6},
     children: [
       {id: 4, type: "text", content: "Increment", style: {color: "#fff"}}
     ]}
  ]
}})

// Input unification: subscribe to the CLICK cell (131) — the only input path
send(sock, SUBSCRIBE, {subscriptions: [{slot: 131}]})

loop:
  msg = recv(sock)
  if msg.type == UPDATE:
    for u in msg.updates:
      if u.slot == 131 and u.value.target == 3:
        counter += 1
        send(sock, PATCH, {target: 2, set: {content: f"Counter: {counter}"}})
```
