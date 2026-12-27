# Viewport Design Decisions

**Status:** Living document
**Date:** February 2026

This document records design decisions, their rationale, and current status.

---

## Settled Decisions

These decisions are considered stable in **direction**. "Settled" does **not** mean
"implemented": several settled items below have no working code or no concrete wire
schema yet — notably canvas / WebGPU (protocol §8), audio (§9), declarative
transitions, standard slots (0–127), and mosh-style remote state sync. Their direction
is settled; the concrete protocol surface for those is tracked under Open Questions.

### Wire framing: 24-byte binary frame header

**Decision:** A fixed 24-byte binary frame header for fast dispatch, session
identification, and message ordering, wrapping an encoded payload.

**Header layout (v2):**
```
magic(2) + version(1) + type(1) + length(4 LE) + session(8 LE) + seq(8 LE) = 24 bytes
```

**Rationale:** The frame header enables dispatch, session routing, and per-node
staleness checks without deserializing the payload. It was expanded from 8 to 24 bytes
in v2 to add the session ID and sequence number; bytes 0-7 are identical to v1, keeping
magic and length at the same offsets for backward-compatible frame scanning.

**Version namespace:** There is a single protocol version, carried in the header
version byte (currently **4**). The `VIEWPORT_VERSION` env var and the `ENV` message's
`viewport_version` field report this same value. The mandatory baseline is not itself
negotiated; optional richer behaviors are advertised as capabilities
(`VIEWPORT_FEATURES` / `ENV` capability fields) that apps use only to decide whether to
emit optional message types, always degrading gracefully.

**The payload encoding is a separate decision**: Isoform since 2026-12-24, see *Payload encoding* below. (Zero-copy
formats such as Cap'n Proto and FlatBuffers were rejected early because data crosses trust boundaries and messages are
small enough that verification cost dominates; msgpack was passed over in favor of CBOR at first.)

### Session framing: 64-bit session ID + 64-bit sequence number

**Decision:** Every frame carries a session ID (created by the source at connection time)
and a monotonic sequence number (incremented per state-mutating message within a session).
Inspired by BSPL's session-based interaction model.

**Session ID format:** 48-bit epoch seconds (upper) + 16-bit random (lower). This is a
compact ULID-equivalent: unique enough to distinguish concurrent sessions on a single
viewer (which typically has only a handful of sources), while fitting in 8 bytes.

**Sequence number:** 64-bit monotonic counter within a session. Only the source increments
it (for now — multiagent view manipulation could change this). Allows the viewer to
discard superseded updates that arrive late (e.g., out-of-order delivery over unreliable
transports or through proxies).

**Rationale:**
- A viewer may have multiple sources connected simultaneously. The session ID lets it
  distinguish interleaved messages without additional framing or multiplexing.
- The sequence number enables idempotent delivery and late-arrival discard.
- Keeping session+seq in the fixed header (not in the encoded payload) means the transport
  layer can inspect them without deserializing the payload — useful for proxies, routers,
  and debugging tools.

### Per-node and per-slot version tracking

**Decision:** Staleness is checked per-node and per-slot, not per-frame. Multiple updates
within a single frame may share the same seq number, but the viewer tracks the last-seen
seq independently for each node ID, slot ID, schema slot, and data stream.

When a late-arriving message is processed, the viewer checks the version of each
individual target (node, slot, schema, data stream). If the target's recorded version
is already newer than the incoming seq, that specific update is skipped — but other
updates in the same message that target different (older-versioned) entities are still
applied.

**Rationale:**
- A frame's updates may target a mix of nodes and slots. Two frames at seq=5 and seq=7
  may update disjoint sets of nodes. Dropping the entire seq=5 frame would lose updates
  to nodes that seq=7 never touched.
- Per-node versioning is the correct granularity because the protocol's patch operations
  already target individual nodes by ID. The version check naturally aligns with the
  patch target.
- Slots, schemas, and data streams are each independently keyed (by slot number), so
  they get their own version maps following the same principle.
- This is strictly more correct than frame-level discard, with negligible overhead (one
  bigint comparison per patch op or slot update).

### Protocol structure: Tree + Patch with definition table

**Decision:** Separate tree structure and slot table. Explicit patch operations.

**Rationale:** Clear mental model (tree is a tree, slots are parameters). Explicit patches
are debuggable and replayable. Three protocol encodings were prototyped and evaluated:

| Encoding | Wire size | Debuggability | Verdict |
|----------|-----------|---------------|---------|
| **A: Tree + Patch (named keys)** | Baseline | Excellent | Reference implementation |
| **B: Unified Slot Graph** | Similar to A | Good | Equivalent correctness, different tradeoffs |
| **C: Integer Opcode Tuples** | ~60% of A | Poor | Most compact, hardest to debug |

All three are implemented and tested in the harness. The tree + patch model is the
canonical structure; the encoding (named keys vs integer keys vs opcodes) is an
optimization dimension.

### Connection model: Unix domain socket

**Rationale:** Multiple concurrent connections, dynamic child process connections,
reconnection on viewer restart, discoverability via env var. File descriptors were
rejected (can't handle N panes without pre-allocating fd pairs).

### Styling: Flat, per-node

**Decision:** No cascade, no inheritance, no selectors, no specificity. Every node
carries its own style or references a slot.

**Rationale:** Eliminates the entire CSS resolution engine. ~40-50 properties vs CSS's
500+. The cost is verbosity for large trees, which is mitigated by slot references.

The Zig viewer shares looks between elements in this way since 2026-12-24 (app-framework.md §10). It does not yet
apply `style` slots from the wire.

### Layout: Flexbox + Grid only

**Decision:** No float, no position: absolute/relative/fixed/sticky as separate concepts.

**Rationale:** Flexbox + grid handle essentially every real UI layout. Implemented via
Taffy (~5k lines of Rust). Adding more layout modes increases viewer complexity for
marginal benefit.

### Text projection: Built into the protocol

**Decision:** Every node type has well-defined text projection rules. The viewer
maintains text projection as a live parallel representation.

**Rationale:** Serves three purposes (copy-paste, accessibility, virtual file) without
bolting on accessibility after the fact. Since it's protocol-level, it's guaranteed to
work for every application.

### Tiered adoption: Tier 0 / Tier 1 / Tier 2

**Decision:** Legacy PTY compatibility (Tier 0), structured stdout (Tier 1), full
socket (Tier 2).

**Rationale:** Critical for adoption. Legacy programs work unchanged. Programs can
opt in gradually.

### Viewer identity: No scripting runtime

**Decision:** The viewer never executes application code. No JavaScript, no sandbox,
no scripting runtime.

**Rationale:** This is the fundamental difference from browsers. The viewer is a
rendering server. Latency compensation that requires app-specific logic is handled by
the proxy pattern at the application layer (see below).

### Rendering responsibility: reflow-only viewer, app/proxy owns structural adaptation

**Decision:** A clear division of labor across the content → layout → pixels spectrum:

- **The app owns** semantic content, tree structure, declared layout *intent*
  (direction, flex, gap, align, min/max, wrap), and *content-amount* decisions
  (how many rows to stream, whether to include a heavy panel).
- **The viewer owns** turning that intent into geometry, fine reflow, rasterization,
  and reporting size/capabilities.

**Responsive adaptation is reflow-only.** The viewer adapts to size *automatically*
only through its layout primitives (flex grow/shrink, wrap, min/max, scroll/clip —
grid later). Any *structural* change (nav → overflow menu, column ↔ row, table ↔
cards, pagination depth) is decided by the app, or by its local proxy for
zero-latency adaptation over remote links. The viewer never evaluates conditional /
breakpoint layout — that is the declarative-becomes-scripting slope already rejected
for interaction (see *Latency compensation* and *Viewer identity*).

**Rationale:** Keeps the viewer thin and free of a conditional-layout engine while
still delivering real responsive behavior: common cases fall out of flexbox reflow,
and hard cases live in app/proxy code that actually understands the app's semantics.
Bounded viewer-side responsive primitives (e.g. grid auto-fit, a priority
overflow-menu widget) are deliberately deferred — added only if building shows the
app/proxy round-trip is genuinely too clumsy. **Starting point: reflow-only, and see
how far it goes.**

### Startup: optimistic, non-blocking; ENV is a continuous advisory signal

**Decision:** An app renders its first TREE immediately on connect (using dimension
hints from the `VIEWPORT` environment), without waiting for a handshake. The viewer
sends `ENV` promptly on connect and thereafter whenever the environment changes
(resize, capability change). `ENV` is *guaranteed but advisory*: it informs the app's
content and structural decisions but never blocks rendering. It carries raw display
facts — dimensions, density, capabilities; see *ENV size reporting* below for what is
(and deliberately is not) on the wire.

**Rationale:** Most of what an app emits — content, structure, layout intent — does
not depend on the display size, so blocking first paint on `ENV` only adds latency
and a failure mode (a slow or silent viewer). Making `ENV` a continuous stream folds
resize into the same channel and reconciles the two prior spec sentences
(transport.md §6.1 "viewer sends ENV, app sends TREE" and protocol.md §10 "not
negotiation"): ENV is always delivered, never awaited. This resolves the startup
*ordering*; error / version-mismatch / close semantics remain open below.

### ENV size reporting: raw facts on the wire; size-class vocabulary in the spec, not the protocol

**Decision (2026-07):** `ENV` reports raw display facts only:

- **Size in layout units** — the units the viewer's layout engine positions in
  (character cells for terminal viewers; density-independent "logical" pixels
  otherwise), with the unit itself declared (`size_unit`).
- **Pixel density** (device pixels per layout unit).
- **Physical dimensions** (millimeters), optional, when the viewer knows them.
  (Physical size still does not capture viewing distance; logical units remain the
  practical approximation of apparent size.)
- **Capabilities** (existing fields).

There is **no size-class field on the wire.** The spec instead defines a
*recommended, non-normative* derivation from raw dimensions to named per-axis
classes (iOS-flavored vocabulary — e.g. `compact` / `regular` / `expanded` per width
and height axis) as an SDK helper and shared design vocabulary for docs, test
matrices, and tooling. Threshold values are SDK/documentation-level and will be
pinned empirically as reflow work proceeds; they do not affect the wire freeze.

**Resize cadence:** during continuous resize the viewer coalesces `ENV` sends (e.g.
at most one per rendered frame); no protocol-level hysteresis is needed.

**Rationale:**

- A class deterministically derived from raw dimensions carries zero information
  beyond them; any consumer (SDK, agent, proxy) can compute it locally from a
  spec-defined formula. Keeping it off the wire avoids enshrining a taxonomy that
  apps with different needs would have to work around — the goal is to keep the
  web-learned parts that worked (a shared breakpoint vocabulary designers
  understand) while dropping the rigidity.
- Thrash-stability does not require a wire-level class: an app breakpoint predicate
  over raw dimensions only flips when a threshold is crossed. Resize churn is a
  *send-cadence* concern, handled by viewer-side coalescing.
- Apps whose needs don't fit the standard classes simply read raw dimensions.

**Rejected alternatives:**

- *Size class as a wire field.* Redundant with raw dimensions — unless the viewer
  deliberately diverges it (user "force compact", accessibility density), but that
  is a presentation *preference*, a different fact from geometry; conflating the two
  is a web media-query mistake not worth repeating. Preference handling is settled
  under *Presentation authority* below: app-elicited, never ambient — and density is
  typically a private viewer-side token substitution the app never sees at all.
- *App-declared breakpoints registered with the viewer.* Negotiation-shaped,
  requires per-app state in the viewer, and produces opaque bucket indices that
  third-party consumers (agents, proxies) cannot interpret — hostile to the
  tri-consumption wedge.
- *Width-only single class (Material-style).* Ignores height; terminals and panes
  are height-scarce in ways a width class misses. (Subsumed anyway: the recommended
  derivation is per-axis, and it lives outside the wire.)

### Presentation authority: cooperative theming via slots; no cascade, no viewer rewriting

**Decision (2026-07):**

- **Semantic tokens are viewer-populated standard slots (0–127).** The
  standard-slot table (protocol.md §3.1) is the theming surface: the viewer's theme
  populates standard tokens; apps opt into platform integration *per property* by
  referencing them (`{background: @0}`), and keep full fidelity by writing literal
  values. The standard token vocabulary will be derived from a survey of existing
  apps and design systems (see Open Questions → *Presentation: remaining
  sub-decisions*); the rest of the slot space stays open for app customization.
- **Token values are viewer-private; substitution is local (2026-07-03).**
  Standard-slot values are populated and resolved inside the viewer and never
  cross the wire in either direction; `DEFINE` remains app→viewer only. Apps
  reference tokens blindly (`{background: @0}`) the way terminal apps use the
  16-color palette without ever seeing the user's RGB values — which is also what
  makes per-slot user overrides invisible to apps and therefore risk-free, and
  makes a theme change a local re-resolve + re-render, not wire traffic. Theming
  is *private viewer-side constant substitution* — the user customizing their own
  viewer, which no protocol could prevent and ours facilitates. Many apparent
  "preferences" (font scale, density) collapse into this pattern: they are viewer
  substitutions on text-size/spacing tokens, not information the app needs.
- **Preferences are app-elicited, not ambient (2026-07-03; supersedes the earlier
  "preferences block in ENV").** When an app genuinely plans to *act* on
  preference information (color scheme to compute derived colors, reduced motion
  to change behavior), it must request it explicitly, through the same
  communication/input machinery the protocol uses elsewhere; the viewer answers
  under user policy (answer from config, prompt, decline). No preference data
  flows to an app that did not ask. Whether a small standard vocabulary of
  elicitable preferences exists (so viewers can auto-answer and apps don't each
  rebuild a dark-mode toggle) or elicitation stays fully app-defined is open —
  see Open Questions → *Presentation: remaining sub-decisions*.
- **User overrides are per-slot, at the user's own risk, with no cascade.** A user
  (via their viewer) may override any slot — standard token or app-defined — as a
  total, atomic substitution of that slot's value. No selectors, no specificity, no
  blending. Overrides are therefore trackable per app, transclusions can't bleed
  styling into other content, and provenance stays answerable: a node's styling is
  its literal props plus its slot refs, and each slot's value is exactly one of
  {app value, viewer theme, user override}.
- **User influence has exactly two tiers, at different pipeline points
  (2026-07-03).** (1) *Preferences* — selecting among modes the app offers
  (light/dark, reduced motion; some standard, some app-specific), acting
  *upstream* through the app via elicitation: they change what the app sends.
  (2) *Direct overrides* — the per-slot value substitution above (the
  user-stylesheet analog), acting *downstream* in the viewer at resolution time.
  Because the tiers operate at different points — one is input to the app, the
  other a substitution in the viewer — no priority negotiation between them is
  possible: there is no cascade and no `!important` tug-of-war to referee; if
  both are active they compose sequentially (app renders its mode, viewer
  substitutes overridden slots). The reserved forced-accessibility mode is not a
  third styling tier — it is the separately-specified bounded case, the only
  mechanism ever permitted to touch literal values.
- **The viewer never rewrites literal app-specified values.** Heuristic restyling
  (Dark Reader / Chrome auto-dark) is rejected. A *bounded, user-invoked
  forced-accessibility mode* (the `forced-colors` analog: spec-defined constrained
  substitution, flagged in ENV, detectable by apps) is explicitly **reserved** as a
  later accessibility item — apps may rely on any future override mode being
  bounded and detectable, never heuristic.
- **Defaults are app-specified; standard defaults are an explicit library, not
  implicit viewer behavior.** The protocol defines only bare rendering semantics
  for unstyled nodes (text renders in the environment default font; boxes lay out
  by their layout props). There is no UA-stylesheet analog of opinionated implicit
  defaults. Good-looking defaults come from an explicitly loaded standard library
  (SDK level — e.g. the app-sdk component set) that itself references standard
  tokens, so ecosystem themeability is nudged, not mandated.

**Rationale:** This is the union of the theming mechanisms that actually worked —
native toolkits' semantic tokens (apps using tokens get dark mode free) and the
terminal's 16-color palette (the most successful user-theming system in developer
tooling, broken only when truecolor let apps hard-code RGB past it) — while
rejecting the ones that failed: CSS cascade origin negotiation (user stylesheets
are dead; arbitrary co-styling of arbitrary content is combinatorially fragile) and
heuristic recoloring of uncooperative apps. Because Viewport styling is flat with
slot references and no cascade, override substitution is atomic — the
combinatorial-interaction problem is structurally absent. Keeping token values
viewer-private follows the terminal precedent a second time (apps never see the
palette) and keeps the dataflow one-way: an ambient viewer→app preference push is
browser-fingerprint surface, and most of what an app might read is a viewer-side
substitute for a constant it never needed; explicit elicitation preserves the
genuine uses while making them observable and consentable. The explicit-defaults
stance learns from the web's UA-stylesheet mistake: bad implicit defaults that
every serious app pays to reset (the reset/normalize.css industry).

**Rejected alternatives:**

- *Viewer override authority / heuristic restyling.* Auto-dark jank as a protocol
  feature; apps could never trust their output.
- *Pure app control, no theming.* Abandons dark mode, platform coherence, and the
  terminal's most-loved feature; the demand returns as fragile external hacks.
- *Cascade/origin levels for user styling.* The web's own failed mechanism for this
  exact negotiation.
- *Opinionated implicit viewer defaults (UA-stylesheet analog).* Bad defaults are
  work to remember to override; defaults belong in an explicit, versioned library.
- *Ambient preference/value push (ENV preferences block; viewer-sent DEFINE).*
  Apps receive data most of them never use; every ambient field is fingerprint
  surface; and a viewer-sent DEFINE muddies §2's message directions. Explicit
  elicitation keeps the legitimate uses (derived colors, motion adaptation)
  without the ambient flow.

### Slot values: compound values and the state axis

**Decision (2026-07-05):**

- **The slot model stays flat** (`slot → value`); the state dimension lives in a
  new **compound (k/v object) value kind**, not in the protocol core. A compound
  slot value maps state keys to values: `{default: …, hover: …, my-state: …}`.
  Nodes carry a set of active state keys; the viewer resolves a slot reference by
  lookup against the node's states, falling back to `default`. That fallback is
  the entire "cascade": one level, specified once.
- **The state vocabulary is open, with a small standard set.** The ownership rule
  makes this safe: *viewer-set* state bits (hover, focus, active/pressed,
  backdrop/inactive-window) must come from the standard names — the viewer can
  only set bits whose meaning it knows. *App-set* state bits (selected, disabled,
  current-item, anything app-specific) are unrestricted, because the same party
  defines and consumes the key. State support is opt-in per slot (most slots
  never need a hover variant).
- **Precedence is local: key order within the compound value.** When multiple
  active states match, earlier keys win. The slot's author declares priority;
  no global specificity system exists.

**Rationale:** Viewer-side state resolution is required for zero-latency
hover/focus feedback over remote connections (same principle as declarative
transitions: app declares, viewer executes). The open vocabulary preserves
simplicity and flexibility; the ownership rule preserves interop where it
matters (users theme standard states; app-specific states were never themeable
under atomic per-slot override anyway). Precedent: Qt's ColorGroup axis, the TUI
suffix idiom (`.inactive`, `-current`), Fluent's opt-in state variants. The
rejected shape is VS Code's per-component state-suffix sprawl (`role-state` role
names invented independently, ~350 ungoverned tokens).

**Consequences:** `text-disabled` and `selection` from the token survey
reclassify as states (or accent-derived cells), not independent roles.

### Active slots: pure expression cells

**Decision (2026-07-05):**

- **A slot may hold an expression instead of a literal** — a pure function of
  other slots (spreadsheet cells / propagator style). The viewer evaluates and
  re-evaluates on dependency change; dirty propagation extends the existing
  dirty-tracking model (slot update → dependent cells → referencing nodes).
- **Values only, never structure.** Cells compute slot values; they can never
  produce tree nodes, children, visibility, or patches. This is the reflow-only
  boundary applied to computation: viewer-side computation is presentational;
  structure is the app's job. This line is what keeps cells from becoming
  React-in-the-viewer / a second app-logic runtime.
- **Pure and total by construction.** Expressions are a fixed, typed, versioned
  opcode vocabulary (arithmetic, clamp, mix/lighten/darken/alpha,
  contrast-against, conditional select — exact set open): no loops, no lambdas,
  no I/O, no time, no environment beyond the slot table. Non-termination is
  impossible; evaluation is deterministic and identical across viewer
  implementations (golden vectors in the conformance corpus).
- **Acyclicity is enforced at DEFINE time.** A DEFINE that would create a
  dependency cycle **fails atomically** — the slot keeps its previous value —
  and reports via the ERROR message (see Handshake completion) back to the app.
  (Rejected: "cells may only reference lower slot numbers" — single-pass simple,
  but couples a slot's stable identity to its topological position; adding a
  dependency later would force renumbering, breaking existing references. SDKs
  may still allocate in dependency order as a convention.)
- **Standard derived cells ship in the reserved range.** `text-on-accent` becomes
  an explicit standard expression (contrast-against accent), inspectable and
  overridable — not spec prose about a contrast formula viewers implicitly share.
  Overriding `accent` propagates to derived cells automatically; overriding the
  cell pins it. Both are ordinary atomic slot substitutions.
- **This settles the composition question** (Presentation: remaining
  sub-decisions): app slots *can* reference standard tokens — an app theme
  derived from the platform theme is just app cells referencing slots 0–127.

**Rationale:** Styling systems keep independently reinventing exactly this —
GTK3's `shade()`/`mix()`/`alpha()` over named colors, CSS `color-mix()` and
relative color syntax, Radix's accent-derived focus/selection, Material's
seed-derived tonal scales. A pull-based pure-function DAG *strengthens* the
provenance invariant: dependencies are explicit, so "why is this value X" is a
graph walk. Nothing is pushed; causes are always traceable. For tri-consumption,
a derivation is strictly more semantic information than a precomputed value.

**What of the browser's JS is being rejected, and what kept:** rejected —
unbounded computation (termination/resource attacks), ambient authority and
effects (the capability creep that turned a document viewer into an app
platform), opacity (minified logic that defeats inspection), closures over
hidden mutable state (invisible dataflow), and splitting app logic across the
wire. Kept — cheap derivation of presentation values next to the display
(latency), and user-space extensibility without protocol revisions.

**Representation (settled 2026-07-05):** s-expressions — nested
`[opcode, …args]` tuples in the canonical encoding grammar, so expressions
decode with the same machinery as protocol messages and stay directly
inspectable (provenance and tri-consumption both want derivations readable
from the slot table). Stack bytecode was rejected as a wire form (opaque,
needs a stack verifier, hostile to third-party consumers — viewers may compile
tuples to bytecode internally; the spec defines semantics, not a VM). Source
strings were rejected (parser in every viewer, canonicalization burden; SDKs
provide human syntax and emit tuples). Structured values reuse the same
grammar: maps with named children, slot-ID references for shared/DAG-shaped
substructure — no separate tree machinery for slot values.

**Open sub-decisions:** exact opcode vocabulary contents; indirect application
of slot-held expressions (near-lambdas; an `apply` opcode is reserved but
deferred); the color space for color math (naïve sRGB vs. oklch — CSS and GTK
both retrofitted this); evaluation limits (expression depth, graph size —
folds into the viewer resource-limit item).

### Event model: cell updates are the only event primitive

**Decision (2026-07-05):**

- The protocol has exactly one event kind: **a cell (slot) updated**. App-side
  "event handlers" are dependencies on cells the app subscribed to; there is no
  separate JS-style named-event vocabulary at the protocol level. Input values
  (cursor position, last click, key state) are accessible *as cells*.
- **Updates are discrete and ordered.** An update fires on *write*, not on value
  change (two clicks at the same position are two updates), and updates are
  delivered in transport order — one ordered stream, so interleaving across
  cells (typing vs. clicking) is globally preserved.
- **Continuous quantities are debounced into discrete ticks.** Pointer position,
  scroll, hover target update at a bounded, subscription-configurable rate
  (e.g. at most once per rendered frame); occurrence-shaped cells (click,
  keypress) update once per occurrence and are never coalesced. Coalescing is
  per-cell *policy*; delivery semantics are uniform.
- **Input cells are subscribed explicitly.** Viewer→app flow exists only for
  cells the app subscribed to — an app that never asks for pointer position
  never receives it. This is the same explicitness contract as elicited
  preferences, and preference elicitation is expected to *be* a subscription to
  a viewer-owned preference cell (leading candidate; surface open).

**Rationale:** One mechanism unifies dataflow, subscriptions, and input, and it
makes input *inspectable state* — an agent or test harness reads the same cells
the app does (tri-consumption). The FRP failure mode this avoids: Elm abandoned
continuous signals for discrete ordered messages, and this model *is* discrete
ordered messages — cells here are not behaviors-with-time-semantics; the update
is the event. Spreadsheet purity (cells) and interactive input (events) are
reconciled by making the write the occurrence.

**Consequences / open mechanics:** the carrier and occurrence-metadata shape
are now settled and implemented — `SUBSCRIBE`/`UPDATE` with per-range
direction rules and per-cell `seq` (see *Standard vocabularies + cell
carrier* and protocol.md §6.0). Still open: text-input/IME beyond
`text-commit` (live preedit needs a reverse-direction geometry query — a
data-flow primitive the cell model lacks), focus routing across regions,
occurrence timestamps, rate/backpressure policy for remote transports, and
whether subscription suppresses the duplicate legacy INPUT delivery.

### Authority boundary: single-app presentation; user-offered objects

**Decision (2026-07-05):**

- **All I/O and network connectivity belong to the app.** The viewer performs no
  I/O on the app's behalf — it never reads the filesystem or opens connections.
  The viewer's only outward flow is input the user chooses to provide.
- **User-side resources enter by viewer-mediated offer.** Files, images, video
  and similar objects reach the app only when the user explicitly offers them
  through the viewer (the file-picker consent model — the browser's one
  unambiguous success here), whether spontaneously or in answer to an app
  request. This requires typed object/stream representations and
  elicitation/request support — an open design area alongside §8/§9
  (canvas/audio) transfer mechanics.
- **There is no XSS analog.** A session is a single app's presentation layer;
  compositing places sessions side by side but never blends environments —
  slot tables, cell graphs, and state are strictly per-session. Within a
  session, cells reading their own slot table is not ambient authority in the
  dangerous sense: the reachable authority is the app's own presentation state
  plus viewer-standard tokens, and nothing else is addressable.

**Rationale:** This closes the remaining browser-JS hazard (ambient authority)
structurally rather than by sandboxing effort: the dangerous capabilities
(network from presentation logic, filesystem reach, cross-origin state) simply
have no protocol surface. What remains is the genuinely necessary flow — the
user handing an object to the app — and that gets an explicit, consent-shaped
mechanism instead of an ambient one.

**Open:** typed object vocabulary (file, image, media stream), transfer
mechanics (in-frame blobs vs. out-of-band channels), the offer/request surface,
and how it composes with the elicitation mechanism.

### Standard vocabularies + cell carrier (adopted 2026-07-06, MVP build)

The MVP build adopted the draft vocabularies from the two survey rounds
(`specs/research/token-vocabulary-survey.org`, `vocabulary-proposals.org`) and
settled the mechanics they needed. All of this is implemented in the TS
reference (slot table, expression evaluator, viewer core, demo apps, e2e
tests); normative tables live in protocol.md §2.1, §3.1–3.4, §6.0, §6.4.

- **Slot-space layout:** 0–63 theme tokens / 64–127 standard non-color
  (reserved) / 128–191 input cells / 192–255 preference cells / 256+ app
  slots. Write authority follows from the range; an app DEFINE below 256
  fails atomically with `ERROR(slot_reserved)`. (Supersedes the earlier
  "apps own ≥128" sketch.)
- **Token vocabulary:** Tier-1 seven roles (surface, surface-raised,
  text-primary, text-secondary, border, accent, error) at slots 0–6; the
  status quartet standardized as a group (warning/success/info join error at
  7–9); `text-on-accent` and `focus-ring` as standard derived cells (10–11).
  Tier 1 stays color-only; type-scale/radius/elevation are reserved range
  64–127 pending the text-model and elevation threads. Naming rule: role/
  intent, never appearance or hue guarantee.
- **State vocabulary:** viewer-set {hover, focus, focus-visible, pressed,
  window-active, dragged}; app-set {disabled, selected, current, checked,
  expanded, invalid, toggled, indeterminate, required, busy, read-only}.
  `disabled` is a suppressor (kills hover/pressed/focus-visible regardless of
  key order); everything else resolves by compound key order. App states
  travel in the node `states` prop via ordinary TREE/PATCH.
- **Cell value grammar:** one slot kind `cell` holding literal | expression |
  compound `{states: {...}}` (one level; nested compounds rejected). The
  active-state context propagates through the entire resolution chain —
  expression refs resolve under the referencing node's states.
- **Opcode vocabulary:** the corpus-derived core set (see protocol.md §3.3).
  OKLCH is the working space for all color math (HSL's muddy-gray mixing and
  fake lightness are the documented defects to avoid); gamut mapping is
  chroma-reduction binary search, not RGB clipping. No implicit coercion
  (CEL-style). `if`/`and`/`or`/`select` are lazy so guards work.
- **Invalid-sentinel semantics (was open):** any evaluation error produces a
  propagating invalid; the slot resolves to its **last-good value for that
  state context**, else null (render unstyled). Last-good over
  declared-default because it needs no extra authoring surface and favors
  visual continuity; the cache clears on theme swap so stale theme values
  can't shadow the new resolution. Evaluation caps: depth 32, 512 ops.
- **Contrast algorithm:** a named, swappable parameter (the CSS
  `contrast-color()` hedge) — `wcag2` implemented and default; APCA/WCAG3
  addable without touching expressions. (Resolves the contested item from
  the survey in the direction it recommended.)
- **Cell carrier (was open under Event model):** `SUBSCRIBE` (0x0D, app→
  viewer) + `UPDATE` (0x0C, viewer→app) with per-range direction rules,
  rather than making DEFINE bidirectional — slot ownership stays legible and
  DEFINE stays app→viewer. Subscribing to a preference cell IS the
  elicitation (answered immediately under user policy); subscribing to a
  continuous input cell with a current value delivers that value at once.
  Occurrence metadata: per-cell monotonic `seq` on every value; timestamps
  deferred.
- **Preference vocabulary:** standard cells color-scheme, reduced-motion,
  contrast, forced-colors, reduced-transparency, bold-text, text-scale
  (bucketed ordinal, never a raw float). Per-preference answer policy
  (truthful/prompt/canonical-decline), not one global switch.
- **ERROR message (0x0B):** codes `define_cycle`, `define_invalid`,
  `slot_reserved`, `subscribe_invalid`; atomic DEFINE failure is the
  flagship use. Version-mismatch and malformed-frame behavior remain open.
- **Legacy INPUT:** ~~retained as a compatibility carrier … suppression
  open~~ — superseded 2026-07-06 by *Input unification* (below):
  subscriptions become the only app-facing input path and INPUT is retired,
  resolving the dual-delivery question by removing the duplication.
- **Terminal alpha compositing (found by the demo apps):** translucent slot
  values (e.g. `set-alpha` accent tints) cannot render on a cell grid;
  terminal-class viewers flatten alpha against the nearest ancestor
  background at paint time. Recorded as viewer-class behavior, candidates
  for the conformance corpus.

### Input unification: subscriptions are the only input path (adopted 2026-07-06)

**Decision (direction):** unify app-facing input on the cell/subscription
model. Legacy `INPUT` is retired as the way apps receive input; every input
signal apps consume is a subscribed cell delivered via `UPDATE`. The SDK
makes the standard subscriptions trivial (e.g. an `onClick(node, fn)` helper
subscribes the CLICK cell once and routes by target), so simple apps never
see the machinery.

**Rationale:** one well-tested primitive instead of two half-owned ones; the
dual-delivery/double-handling question disappears by construction rather
than by suppression policy; apps declare exactly what input they want, which
is also what makes the cost model legible (an app that doesn't subscribe to
pointer position never pays for it). The protocol is pre-freeze with no
external apps, so a hard cutover beats a deprecation window.

**Rejected alternatives:** per-cell suppression of the mirrored INPUT kinds
(keeps two carriers alive forever, plus a normative cell↔kind mapping);
global cells-only mode flag (all-or-nothing, kills incremental migration);
documented dual delivery (bakes a dedupe footgun into the default path).

**Mechanics settled and implemented 2026-07-06** (user confirmed the
surface; see *Subscription surface* below): per-subscription policy
(`maxRateHz` / `debounceMs` / `coalesce: latest|batch`),
attach-on-occurrence for pull consumption, all former INPUT kinds mapped to
existing cells, 0x05 reserved, canvas input deferred with canvas. The
retirement is complete in the TS reference: no viewer emits INPUT, no
connection delivers it, and all nine test apps are cell-driven via the SDK
router (`cellInput(conn).onClick/onKey/onTextCommit/…`).

**Performance stance** (see `specs/research/input-scaling.org` for the full
analysis): the model avoids the per-widget-watcher failure mode by
construction — input cells are global with a `target` field (subscription
count is O(cell kinds), not O(widgets)); interaction styling
(hover/pressed) resolves viewer-locally and never crosses the wire;
subscription is explicit opt-in with viewer-enforced `maxRateHz`. The
guiding principle: **high-frequency loops live inside the viewer** (hover,
scroll, pan, drag, editing, animation); apps hear occurrences and
rate-bounded samples. Committed follow-ups from the analysis: a cell
profiler / dependency-graph observability surface, spatial-index
hit-testing and incremental layout as viewer-internal scaling work, and
camera-container + declarative-drag as the interactive primitives that keep
Miro-class apps on the tree instead of the canvas escape hatch.

### Input mechanics: pointer phases, hit-testing, deterministic native rendering (adopted 2026-07-06)

The gap-closing session settled the input mechanics the state vocabulary
needed and the rendering substrate that makes hit-testing possible. All
implemented in the TS reference (ViewerCore, native pixel viewer, automation,
MCP); normative text in protocol.md §3.4 and §6.2.

- **Pointer phases:** three new INPUT kinds — `pointer_down`, `pointer_up`,
  `pointer_move` — carrying a `buttons` bitmask. Chosen over (a) a single
  `pointer` kind with an `action` field (canvas_pointer's shape; rejected
  because phase drives viewer state machines, so it belongs in the dispatch
  key) and (b) synthesizing phases from click (impossible — click is the
  *output* of the press state machine, not its input).
- **Click synthesis:** press released **on the same node** synthesizes
  `click` (and the CLICK cell write); released elsewhere cancels. This is
  the native-toolkit behavior everywhere (Win32, Cocoa, GTK, DOM), and it
  makes `pressed` styling honest — the state users see tracks whether
  release would activate.
- **`pressed`:** viewer-set on pointer_down's target, cleared on pointer_up
  anywhere. **`focus-visible`:** set iff focus is acquired while input
  modality is `keyboard` (the CSS `:focus-visible` heuristic), cleared on
  blur — implemented directly in ViewerCore rather than as a derived cell
  over focus + input-modality (the §3.4 sketch); a derived-cell formulation
  can replace it later without protocol change since the state name is the
  contract, not the mechanism.
- **Input modality:** tracked from the event stream (key → keyboard,
  pointer/click → pointer); changes write the `input-modality` cell (136)
  for subscribers. KEY cell values carry `phase: press|repeat|release`.
- **Hit-testing:** viewers with real geometry resolve missing pointer-event
  targets — deepest node containing the point in paint order, then nearest
  interactive ancestor (`clickable`/`focusable`) for activation events.
  `target` stays optional-not-removed on INPUT: geometry-free viewers
  (headless, text projection) still need explicit targets, and app-supplied
  targets stay authoritative when present.
- **Deterministic native rendering (byte-stable golden images):** the
  native pixel viewer (`src/viewer/native/`) uses an embedded bitmap font
  and pure-CPU rasterization so identical trees render to identical bytes
  across machines. This is a deliberate property, not a limitation: golden
  PNG comparison in tests is exact (no perceptual-diff machinery), and the
  viewer doubles as the conforming-reflow reference. Platform-font,
  subpixel-AA rendering belongs to the Zig/GPU viewers, which will need
  perceptual comparison.
- **GPU acceleration is a viewer implementation detail**, not a protocol
  feature: the layout/raster split keeps the rasterizer swappable, and a
  wgpu backend belongs in the Zig standalone viewer. Orthogonal to the
  deliberately-deferred WebGPU *capability* (canvas escape hatch).

### Text metrics & shaping: hybrid canonical/platform (adopted 2026-07-07)

**Decision:** the deterministic-measurement tension identified in
`specs/research/text-rendering-zed.org` is resolved as the hybrid (option C
there):

- **Canonical metrics are the conformance and measurement basis.** The
  reference implementations, the golden pixel-parity corpus, headless
  viewers, and the app-side "text measurement is pure computation" story
  (see *Text layout model* below) all use the canonical text stack — today
  the embedded bitmap font, later a bundled shaper + pinned font tables
  when text layer 2 lands. Golden corpora stay byte-exact forever.
- **Interactive viewers MAY use platform shaping/rasterization**
  (FreeType/HarfBuzz, CoreText, DirectWrite) for native-quality glyphs,
  and MUST declare which stack is active via ENV (`text_metrics:
  canonical | platform`), so apps and proxies know whether their local
  measurement matches viewer geometry. Platform mode is opt-in per
  viewer configuration, never the silent default of a reference viewer.
- Reflow-only already forbids apps from depending on exact geometry, so
  platform metrics degrade nothing that is contractual; pagination-grade
  decisions on a platform-metrics viewer need either same-machine
  measurement or the (open) reverse-direction measurement query.

**Rejected:** (A) canonical metrics with platform pixels — renders glyphs
inside advances computed from a different font, ugly for arbitrary user
fonts; (B) viewer-local metrics only — destroys the byte-exact conformance
corpus and the pure-computation measurement story. The hybrid keeps both
where each matters. (Recorded from the standing lean in the research doc;
implementation begins with the Zig viewer's optional platform-shaping
path.)

### Canvas: WebGPU with vector 2D fallback

**Decision:** WebGPU (WGSL shaders) for full GPU control, vector 2D command set for
simple cases, remote video stream as fallback.

**Rationale:** WebGPU is the modern portable GPU API. WGSL shaders are constrained
enough for the trust model. Vector 2D covers charts and diagrams without requiring
GPU shaders.

### Remote transport: Mosh-style state sync

**Decision:** State synchronization on the render tree, not byte stream replay.

**Rationale:** Mosh's insight applied to a structured tree. Tree diffs compress better
than character grid diffs. Reconnection gives current state, not replay.

### Application framework direction (adopted 2026-12-23)

**Decision:** Viewport aims to be a good framework for building applications. For now large desktop
applications set priorities: app-drawn areas, text editing and desktop controls come before further
wire-format work. Viewport does not name or contain its applications (2026-12-26). Viewport owns the
interface around a drawing; the app owns what is drawn. See `app-framework.md`.

**Rationale:** The main risk to the project is that nothing real uses it. Many applications
need one interface for desktop and browser, and can embed the viewer without the unfinished wire format.

**Rejected:** putting plan drawing or 3D features in the protocol, which would make Viewport a
graphics engine and cost it its thinness; and keeping canvas deferred, which rules out drawing apps.

### License: MIT or Apache-2.0 (adopted 2026-12-23)

**Decision:** Dual-licensed, at the user's choice.

**Rationale:** Viewport is mostly a protocol and needs many implementations and apps, closed ones included.
Apache-2.0 adds a patent grant and matches Isoform; MIT keeps it usable in GPLv2 projects.

**Rejected:** copyleft (it would discourage adoption, and there is little to protect).

### Controls: app-side by default, viewer-run by offer (adopted 2026-12-23)

**Decision:** Every standard control has an app-side version built from basic elements by the
component library. A viewer may offer to run any of them locally. A light viewer offers none.
Meaning, IDs and results are the same either way, and one set of behaviour tests covers both.
Text entry remains a basic element that every interactive viewer provides. See
`app-framework.md` §4.

**Rationale:** Viewers can stay small or do more without splitting the app ecosystem. Local
versions remove network delay where it matters. AI makes extra implementations cheaper to write,
and the shared tests keep them consistent.

**Rejected:** all controls in the viewer (every viewer must implement everything); all controls in
the library (menus and lists lag on remote links); one fixed list of viewer controls (too much for
light viewers, too little for rich ones).

### Graphics: wgpu everywhere, with a WebGL2 fallback (adopted 2026-12-23)

**Decision:** Viewport and embedded apps draw through wgpu on desktop and in browsers. Browsers use
WebGPU where available and WebGL2 otherwise. A thin Rust layer behind a C interface provides it and
contains only graphics. Other language choices stay open. See `app-framework.md` §5.

**Rationale:** Several browsers still lack WebGPU, so WebGL2 is required. wgpu covers both from one
interface, and also gives Metal on Mac.

**Rejected:** OpenGL plus WebGL2 (kept as the fallback plan; apps would need porting again for a
good Mac version); WebGPU only (missing in some browsers); moving everything to Rust now (dependency
management and build times).

### Fonts: named faces, pushed fonts, and the user wins (adopted 2026-12-23)

**Decision:** Apps name faces and may push font packages. The viewer chooses the actual font and always
has a built-in one. The user's settings win, then the app's face, then the viewer's default. A face
marked exact is skipped by general font settings, but a user can still replace it by name. See
`app-framework.md` §8.

**Rationale:** Thin viewers need nothing installed, rich viewers can follow local taste and
accessibility needs, and icons survive a general font change. Nobody has to work around the system.

**Rejected:** the app's font always winning (weakens accessibility and local control); priority levels
like CSS's `!important` (each side escalates); locking exact faces (users would work around it).

### Layout: directed rules in a graph without loops (adopted 2026-12-23)

**Decision:** Sizes are cells, and each may have several sources (content, container, another element, a
value) that narrow its range, as propagators do. The designer picks the direction. The graph must have no
loops, and that is checked from the tree and rules alone, before layout and preferably at build time.
Contradictions are reported. See `app-framework.md` §9.

**Rationale:** Predictable, fast, and conflicts can be explained. It suits text, whose height depends on
its width. Several sources allow "at least this, but no less than that" without extra elements.

**Rejected:** one source per size (the first version of this decision, the same day: stricter than needed,
since loops are the real problem); a general constraint solver (hard to trace conflicts, poor fit for
wrapped text); numeric priorities (the same escalation as `!important`).

### Text engine: Rust, prepared once and wrapped with arithmetic (adopted 2026-12-23)

**Decision:** One engine for every platform, built on HarfRust and Zeno, behind a C function table. Inter
is the built-in font. See `app-framework.md` §8.

**Rationale:** The same line breaks everywhere, fast resizing, and memory safety for pushed fonts.

**Rejected:** FreeType and HarfBuzz in browsers (C code reading untrusted files).

---

### Shell: for agent harnesses first (adopted 2026-12-24)

Agents now run most commands, so compatibility with an agent harness is enough to be useful, and terminals need not be
imitated. Details and open questions are in `architecture.md` §9.1. Rejected: a new shell language as the first step,
and sending piped data through the viewer.

## Resolved Decisions (from design evaluation)

These were open questions that have been resolved through prototyping and discussion.

### Modules ask, and anything that satisfies the interface may answer (owner, 2026-12-27)

**Decision:** an app module asks for files, a camera or the network by a name, in a message to the shell. The user chooses what is behind each
name: a real thing, a substitute (a color, picture or video for a camera), or nothing. Restrictive choices are filled in, so that
one press runs an app and gives away nothing. See [modules.md](./modules.md).

**Rejected:** grants as WebAssembly imports or WASI (fixed at the start, more code inside the lock, and a refused app cannot load);
only allow or deny (people then allow).

### Apps learn the viewer's letter widths (2026-12-27)

**Decision:** a viewer with fonts of its own tells the app the widths of its letters and its line height, as preference 203. This answers
the open "reverse-direction measurement query" of *Text metrics & shaping* for components that ask for sizes, such as scroll areas.

**Why:** the terminal used the user's fonts and claimed canonical metrics. Apps laid out their page about a sixth too short, and dropped
presses further down, because something else was there in their own layout.

**Rejected:** asking the viewer for each text (a round trip for each layout); sending the fonts (large, and often not allowed);
canonical metrics with other fonts (letters overlap).

### Data: Isoform schemas and records (owner, 2026-12-27)

**Decision:** SCHEMA carries an Isoform schema, and DATA carries records of it. Hints and layouts are metadata of the schema. See
protocol.md §5.

**Replaces** "schema with positional arrays, or dict records", and the hints on `SchemaColumn`. Both are gone: they
described less, and what a terminal shows (architecture.md §6.6) already used Isoform schemas. Now an app and
a command describe their rows alike, and the same code reads them.

**A schema starts a slot again.** *Rejected:* keeping the rows, which were made by another schema, and a message to clear
them.

### Data-view binding: hints in the schema, not row templates

**Decision:** Display hints live in the schema.
The separate `RowTemplateSlot` concept (a VNode layout paired with a schema) has been
removed.

**Previous design:** A `row_template` slot paired a schema reference with a VNode layout
tree that described how each data row should be rendered. In practice, the layout VNode
was never used by any viewer — text projection ignored it and just rendered rows as
TSV using schema column info.

**New design** (hints are metadata of the Isoform schema since 2026-12-27): schema columns carry them directly. Scroll regions
reference a schema slot via a `schema` prop (instead of a `template` prop). The viewer
uses schema column definitions for formatting in text projection.

**Rationale:** The row template was dead code — no viewer instantiated the template
layout per row. The display hints that matter (human_bytes, relative_time, etc.) were
already on the schema columns. Collapsing the two concepts removes a layer of
indirection without losing functionality.

### Text model layer 1: inline runs (adopted 2026-07-06)

**Decision:** A text node's content is either a plain `content: string` (unchanged,
canonical for uniformly-styled text) or an array of styled spans, `runs: TextRun[]` —
additive and mutually exclusive; `runs` wins when both are present. Each run is
`{text: string, color?, weight?, italic?, decoration?}`, reusing exactly the fields
`NodeProps` already carries for whole-node text styling (`color` is the same
literal-or-slot-ref grammar as `NodeProps.color`, so runs reuse the standard token
vocabulary — see *Presentation authority* — instead of inventing a parallel one). A run
states only what differs from its node's own styling; anything it omits falls back to
the node's own text props.

- **Wire encoding:** `runs` was one property holding an opaque array of objects. Since 2026-12-24 it is a list of
  `TextRun` messages in the schema. It stays opaque in the comparison variants (tree-patch spreads
  props verbatim; slot-graph and opcodes pass unknown prop values through
  unchanged). `PATCH {set: {runs: [...]}}` replaces the array
  atomically, exactly like any other prop.
- **Text projection:** a runs-node's projection is its runs' `text` fields
  concatenated; styling drops, the same as any other node's projection is a
  content-only view (§7) — adding styling markup there would break the
  "clean copy-paste" purpose text projection exists for.
- **Rendering:** wrapping and line layout are unchanged — they operate on the
  joined plain text, and a run is *sliced* (not re-wrapped) at whatever
  character offset a line boundary lands on, so a run never has to align to a
  word or wrap boundary. The native pixel viewer paints each run in its own
  resolved color/weight; the ANSI viewer applies the same per-run slicing to
  its own (word-wrap-free) hard-line splitting. This is layer 1 — the inline
  *model*, not new typesetting; line-breaking, justification, and text flow
  remain open (layers 2–3 below).

**Rejected alternatives:**

- *`content: string | TextRun[]`* (a union on the existing field) — an additive
  `runs?` field avoids a type-narrowing pass at every call site that assumes
  `content` is a string (wrapping, projection, quality checks), and keeps
  precedence explicit (`runs` wins) instead of blurring which form is
  authoritative when both could be set.
- *Per-run integer-keyed structured encoding* — deferred as premature: runs are
  few per line (string-key overhead is noise at this scale), and freezing a
  sub-schema before the paragraph/typesetting layer (layer 2) is designed risks
  needing new fields (links, code spans, inline images) it didn't anticipate.
- *Wrap-aware run boundaries* (forcing wrap points onto run boundaries) — an
  implicit authoring constraint apps shouldn't have to satisfy; offset-based
  slicing (`core/text-runs.ts` → `sliceRuns`) handles a run straddling a wrap
  point without it.

**Consequences:** git-log's diff pane and status-board's service rows (the two
proving grounds) now use runs — the diff pane as one run per line, colored by
its `+`/`-`/`@@` marker through the standard status tokens (never a literal
color), and each service row collapsed from three separate text nodes into one
text node with three runs (glyph, name, status), reading as one clean line in
text projection instead of tab-joined fragments.

This resolves layer 1 of *Text layout model (pretext-level)* below (moved from
Open Questions); layers 2 (paragraph/typesetting) and 3 (text flow & linked
regions) remain open there.

### Latency compensation: Application-layer proxy, not protocol/viewer concern

**Amended 2026-12-26: three layers, each on top of the one before.** All of them exchange the same messages, and a viewer
cannot tell whether they come from the app, a proxy or both.

All of it is a toolkit that an app may use in part or not at all. It fixes no behavior (owner, 2026-12-26).

1. **Data ahead of need.** The viewer holds more than it shows, and moves first. Works for every app without code of its
   own, with any controls in the rows. Built for scrolling: `remote.md`, *The viewer scrolls first*.
2. **A proxy near the user**, which makes local-first apps possible: it holds state, answers at once, and goes on when the
   connection does not. It is a viewer to the app and an app to the viewer, as described below.
3. **A library for predictions**, on top of both. The app sends likely results in advance, as far as the bandwidth
   allows, and the proxy decides whether one still fits, and adjusts it before it shows.

Predictions therefore need no logic in the viewer, which keeps the reasons below intact. A guess is always replaced by the
answer, which `answers` in PATCH identifies (protocol.md §4.4). Nothing that cannot be undone is shown as done before the
app says so. Of layer 2, passing through, several apps in one view and several viewers are built (`remote.md`, *The
proxy*). State that lasts without a connection, and layer 3, are not.

**Decision:** Latency compensation beyond what the viewer handles natively (text editing,
scrolling, hover) is handled by an application-layer proxy pattern.

**What the viewer handles natively (all implementations):**
- Text input: edited locally, value_change sent to app
- Scrolling: scrolled locally, pre-fetch from app
- Hover states: entirely local

**What the proxy handles (app-specific, optional):**
- Filter-as-you-type: proxy filters cached data locally
- Optimistic state changes: proxy predicts tree updates
- Validation: proxy checks constraints locally

**Rejected alternatives:**
- **Declarative bindings in the viewer** (CSS-like filter/toggle/conditional expressions):
  Declarative approaches are inherently limited — almost by definition, you're selecting
  from predefined options instead of something constructive and composable. Filtering
  would be hard to model well. Binding expressions start looking like scripting quickly.
- **Scripting in the viewer:** The browser's trajectory is the cautionary tale. JavaScript
  started as `onclick="validate()"` and became a full application runtime. You need
  sandboxing, process isolation, memory limits — the exact complexity the design avoids.
  Also forces every viewer implementation to embed the same scripting runtime.

**Trust model (replaced 2026-12-26):** app code near the user is a signed WebAssembly module, the app's *front*. It starts with
nothing but its viewer and its server, and the user can grant more. See architecture.md §6.4. The sandbox that the viewer
avoids is then in the shell. That moves the complexity and does not remove it.

**Key insight:** The "browser" that manages trust and proxy delivery is itself an app
built using the Viewport protocol, not a feature of the viewer.

---

## Open Questions

> This list is intentionally expanded from earlier drafts, which undercounted the open
> surface. These are the genuinely unresolved protocol decisions; they will be worked
> one at a time toward a stable release. (This release milestone is distinct from the
> wire *version* byte, which is already 4.)

### Payload encoding

**Settled and switched 2026-12-24: Isoform, see the end of this section.** CBOR (RFC 8949) came first, chosen
partly to get a canonical/deterministic wire form "for free." In practice CBOR does not reliably provide that:

- "Canonical CBOR" is not one thing. RFC 7049 canonical, CTAP2 canonical, and
  RFC 8949 §4.2 core-deterministic disagree — most visibly on map-key ordering
  (bytewise vs length-first). Two conformant encoders can emit different bytes for the
  same value.
- Determinism is not enforced on decode. A decoder accepts non-canonical input, so
  received bytes can't be assumed canonical and round-tripping doesn't re-canonicalize.
- Floats, integers, tags, and indefinite-length items each admit multiple encodings
  unless a strict profile forbids them, and libraries vary in what they emit/accept.

**Resolved sub-question (2026-07-05):** canonical/deterministic encoding **is a
hard requirement**, and the answer is **(c)** — full CBOR complexity is not needed
and proper canonicalization is wanted. The custom format should be TLV-flavored
and kept deliberately simple: one valid encoding per value by construction
(fixed-width choices, defined map-key ordering, no indefinite lengths, no tags).
A practical accelerant: the cross-language reality (Zig CBOR unimplemented, Go on
string-keyed maps, both on the abandoned v1 header) means the realignment work in
roadmap §6 would otherwise implement CBOR three times only to replace it.

**Direction (2026-07, confirmed 2026-07-05):** The target is **(c) a custom canonical binary
encoding** (unrelated to comparison variant "Protocol C", the CBOR opcode-tuple
encoding in the table above) purpose-built for the tree/patch model and integer key
scheme — it is
canonical by construction (one encoding per value, no map-order ambiguity), a natural
fit for the integer-keyed node/patch structures (avoiding CBOR's map-vs-object
impedance), and it makes byte-equal cross-language golden vectors and frame signing
straightforward. We are not committing to its concrete layout yet: the near-term build
continues on CBOR so that the rest of the system (real transport, INPUT round-trip,
tri-consumption slice) comes together and *informs* what the custom format actually
needs — which message types and props are hot, how big frames get, what fields want
stable ordering — before the layout is frozen.

**Interim decision (2026-07):** Keep CBOR for now and rely on **tree-level**
canonicalization only — canonical form is obtained by normalizing and hashing the
*decoded* tree (as the harness already does for cross-variant equivalence), not by
requiring deterministic wire bytes. This is sufficient for the near-term vertical slice
(human render + text projection + agent drive), none of which needs byte-stable frames.
Until the custom format lands, code must not assume equal trees produce equal bytes. The
two known CBOR round-trip defects (nested-prop / dict-row `Map`-vs-object under
`useMaps:true`, and silent drop of unregistered node props) are fixed as part of the
near-term work; the unknown-field-passthrough policy chosen there should carry forward
into the custom format (see *Extensibility & forward-compatibility* above).

**Adopted 2026-12-24 (first assessed 2026-12-23): Isoform's tagged form** (`~/projects/isoform`, Apache-2.0,
release candidate 0.1.0). The user suggested it. It meets the requirements above: one encoding per value,
simple length-prefixed fields with integer IDs, budgets for hostile input, recursive messages, and a
schema shared by all languages. It has C, Zig, Rust, Python and Guile runtimes.

To settle first:
- Patches (one of several kinds) and maps are conventions, so Viewport must check them itself. That
  includes key order, because two orders would give two encodings of one value.
- App data rows have shapes defined while running. They need generic values or a schema sent by the app.
  Settled 2026-12-23: allow both, and the developer picks.
- List elements have fixed-width length prefixes (1, 2, 4 or 8 bytes). Two bytes stop a child subtree at
  64 KB; four cost space on every small element.

Compared with CBOR on the 14 golden messages (2026-12-23). All 14 came back unchanged.

| | CBOR | Isoform, same field types | Isoform, small field types |
|---|---|---|---|
| Total bytes | 1024 | 1349 | 1036 |

- The small version uses numbers for enums and 16-bit IDs. CBOR could use numbers for enums too.
- Fixed widths cost space but are also what this section asks for, so any such format pays some of this.
- A row of app data takes 18 bytes in CBOR, 30 to 51 as a generic Isoform value, and 33 to 35 with the
  app's own schema, plus about 110 bytes once for that schema.
- Speed in Zig: encoding took 3.4 µs against 5.1, decoding 4.3 against 5.6, or 5.7 with full validation.
  This compares a hand-written Isoform codec with ours, not the formats themselves.

The 24-byte frame header would stay. The embedded viewer does not use an encoding, so embedded apps are not
blocked by this.

**The element set as an Isoform schema (2026-12-24, measured beside CBOR before the switch).** The two codecs give the same bytes for the shared test messages, and Isoform's own tool reads and writes
those bytes unchanged. Its shape differs from the CBOR messages:

- Looks are messages of their own, numbered in the order sent. Elements that look the same name one look. A new
  tree starts the numbers over, so a viewer never keeps looks of a page that is gone.
- Elements are columns: a list of IDs, one of types, one of look numbers, one of child counts, and one of what
  belongs to each element. Children follow their parent, so nesting depth is no concern.
- An ID is sent as its difference from the one before plus 1, modulo 2^32, so IDs in order take a byte each.
- Names (`"center"`, `"button"`) are numbers. The schema lists them.

| Bytes | CBOR now | CBOR, new shape | Isoform |
|---|---|---|---|
| Table, 1,000 rows of 5 elements | 303,540 | 74,891 | 74,934 |
| Same, deflated | 24,418 | 8,160 | 8,157 |
| One more row | 317 | 97 | 102 |
| New text in one cell | 18 | 17 | 19 |
| Table example app | 4,228 | 2,052 | 2,044 |
| Counter example app | 320 | 226 | 272 |

- The savings come from the shape. With the same shape, Isoform is the same size as CBOR on large pages and up to
  20% larger on small ones, where looks weigh most: their numbers still have fixed widths.
- Compression does not favor either. In the same shape, the example apps come out 5 to 12% larger in Isoform when
  deflated, and the table the same. An earlier layout, one record for each element, deflated to 19,728 bytes in
  Isoform and 24,814 in CBOR. That came from byte order: CBOR with its IDs as 4 little-endian bytes gave 18,570, and
  big-endian 24,454. With zstd it was the reverse, 15,917 against 12,547. Sending differences removes it, 8,465 even
  in rows.
- Against CBOR now, the example apps are 15 to 54% smaller, and all are smaller deflated too.
- Zig, 5,001 elements, to and from the viewer's own types: encoding 0.51 ms against 1.52, decoding 0.11 against 1.36.
  Part of this is our CBOR decoder building a generic value first.
- TypeScript, the same table: encoding 21 ms against 16, decoding 3.9 against 6.0. Small pages are slower both ways,
  by up to 0.1 ms.

Rows instead of columns, with fixed-width numbers, took 134,939 bytes for the table and 0.23 ms to decode in Zig.
Isoform gained `element_packing` (varints in lists) for this. Differences of IDs being signed saves at most 54 bytes
on a page here, and nothing on the table.

Rejected: Isoform's positioned form for large trees. A tagged list is already one block to read in place, and text
already points into the message.

**Decided 2026-12-24: Isoform's tagged form becomes the wire format, with this shape.** Reasons: one schema shared by
every language and checked by a tool, one valid encoding for each message, and sizes equal to CBOR on large pages. Rejected: CBOR in the same shape, which matches the size but neither of the
other two.

**Switched 2026-12-24** in TypeScript and Zig, for every message type (protocol version 4; format in protocol.md §1.3).
Decided while building:

- *Isoform's runtime is copied into the repository* (`tools/vendor-isoform.sh`), at commit `551abbe`, until there is a
  release to depend on.
- *One message for generic values.* Whole numbers have one form, and maps keep their order, because it decides which
  state of a compound value wins. CBOR sorted the keys. Rejected: sorted keys, and a separate message for each kind of
  cell.
- *Looks are state of the connection*, so an update that cannot be read makes the receiver wait for a new tree.
- *Only element properties are kept when unknown* in Zig, since nothing there relays other messages.
- *The CBOR variants stay* in `src/protocol/variants/`, only to compare sizes in the test harness.

The sizes and times above were measured before the switch. In Zig, decoding now builds the viewer's messages first,
not its own types directly, and has not been timed again. Optimizing is for later.

**Go was dropped 2026-12-24.** It was still on the first header and could talk to neither of the others. Two languages
stay in step until the design is stable; then it can be ported once. The old code is in the history at `1146826`.

### Extensibility & forward-compatibility

Unknown/future node props and message types need a defined policy. Today the encoder
silently *drops* unregistered node props (yet preserves unknown slot-value keys — an
inconsistency), and "unknown messages forwarded verbatim" (architecture §3.4) is
undefined given every frame carries session/seq state. Decide: unknown-field
passthrough, reserved vendor/experimental key and message-type ranges, and slot
deletion (the reserved `OP_DEL`).

### Handshake, negotiation, versioning, errors

The startup *ordering* is settled — see *Startup: optimistic, non-blocking* under
Settled Decisions — and the `ERROR` message type now exists (0x0B, with codes for
atomic DEFINE/SUBSCRIBE failures; see *Standard vocabularies + cell carrier*).
Still open: header decoders ignore the version byte, a malformed frame is an
uncaught exception rather than an error path, and the version-mismatch behavior
(reject vs route) and the baseline-mandatory + capability-advertisement
negotiation model (see *Wire framing*) are unconfirmed.

### Presentation: remaining sub-decisions

The presentation-authority contract is settled, and the vocabularies are now
**adopted and implemented** — see *Standard vocabularies + cell carrier*
(tokens, states, opcodes, preferences, input cells, slot-range layout).
Still open within the presentation surface:

- **Tier semantics.** Is degrade behavior spec-defined per slot (what a
  viewer without elevation/radius support does with Tier-2 tokens)? Becomes
  concrete when slots 64–127 get assignments.
- **Brand vs. accent** (*contested*, survey round 2): does a brand-sensitive
  app get any brand-color escape hatch, or is uniformity-over-brand an
  accepted tradeoff of the viewer-private token model? Needs a philosophical
  decision, not a new slot.
- **Region/context-scoped slot resolution** (*contested*): sidebar-style
  chrome wanting `surface` to resolve differently per region. The
  status-board demo composes this with app cells (SLOT_SIDEBAR_BG derived
  from surface), which worked — evidence the app-composition answer may
  suffice; not yet closed.
- **Chart/data-viz color as a distinct kind** (array-valued slot or
  generative `tone-at` opcode) — no concrete shape drafted.
- **Elevation scale** as a standard derived cell family (expression over
  surface parameterized by depth and the light/dark axis) — direction agreed
  in round 2, not yet designed.

### Text layout model (pretext-level)

**Goal:** First-class, high-quality text layout — the level of chenglou's *pretext*
(Knuth-Plass paragraph breaking, multi-column flow, obstacle-aware wrapping,
width-tight sizing) rather than HTML/CSS's weak text flow, which is a long-standing
complaint. Viewport should not inherit it. Build with this in mind from the start.

**Key enabling insight (from pretext):** text measurement and layout is *pure
computation*, not a DOM/measure round-trip. This fits the reflow-only boundary
exactly (the viewer computes text geometry deterministically from declared intent)
and it also lets the *app* run the same deterministic measurement to make
content-amount decisions (how many rows fit, where to paginate) without a viewer
round-trip.

**Open design surface, three layers (worked as its own thread; layer 1 is the
foundation):**

1. **Inline model — resolved 2026-07-06.** ~~Replace the flat `text.content: string`
   with a real inline-run model~~ — see *Text model layer 1: inline runs* above
   (Resolved Decisions) and protocol.md §4.1a. Scope actually shipped: styled spans
   (text + color/weight/italic/decoration). Links, code chips, and inline images are
   not yet modeled — they need their own shape (an inline node reference? a run
   `kind` discriminant?) and are left for a later pass, possibly alongside layer 2.
2. **Paragraph / typesetting.** Declarative quality hints the viewer executes:
   line-break algorithm (greedy vs Knuth-Plass), justification, hyphenation, hanging
   punctuation / optical margins, widows/orphans.
3. **Text flow & linked regions** (the specifically-flagged gap). A model for
   declaring a *flow* of content separate from the ordered *regions* it fills, so
   text flows from one container into the next (print/InDesign linked frames / the
   abandoned CSS Regions). Candidate models: (a) named flows + region references
   (content defined once, regions pull from it in order); (b) region continuation
   chains (`continuesInto`); (c) single-node internal multi-column only (a subset,
   no cross-node flow). True cross-region flow is wanted, so (a) leads; (c) is a
   common special case of it.

### Region / session management

`REGION` (0x07) has no payload schema. Decide the operation set
(split/resize/move/close/tab/detach/reattach/focus), each operation's direction, and —
the hard part — whether the multi-app composite layout is viewer-internal or a
protocol-level tree an app can read and manipulate.

### Subscription surface: policy, attach, unification mechanics (settled 2026-07-06)

Settled (user confirmed the shape) and implemented the same day; normative
text in protocol.md §6.0. Moved here from Open Questions.

- **Per-subscription policy:** `{slot, maxRateHz?, debounceMs?, coalesce?:
  'latest'|'batch', attach?: [slots…]}`. `maxRateHz` is a leading+trailing
  throttle; `debounceMs` is a trailing debounce and takes precedence when
  both are set (they answer different questions: bounded stream vs settled
  value); `coalesce` picks what a rate-bounded delivery carries — `latest`
  (default) or the whole held `batch` in order. The **viewer** enforces
  policy, so an app cannot demand an unbounded stream. Occurrence cells
  ignore all of it: never rate-limited, dropped, or coalesced (the
  event-model invariant).
- **Push vs pull = attach-on-occurrence:** a subscription may declare
  `attach: [slots…]`; each delivery snapshots those cells' current values
  into `CellUpdate.attach` at write time. Pull consumption with zero
  polling and no query round-trip (a click handler samples pointer
  position at click time without a 60 Hz stream). Rejected: an app-side
  "sample now" query primitive (adds a latency-bound round-trip for a
  value the viewer already has at delivery time).
- **Former INPUT kinds** map onto existing cells: click→131, key→132,
  value_change→133 (text-commit), scroll→134, focus/blur→128. **Canvas
  input** (`canvas_pointer`/`canvas_key`: high-rate, per-node, raw) is
  deferred with the canvas subsystem — its carrier is decided there, not
  pre-designed now.
- **Type byte 0x05 reserved** (decode tolerance until wire freeze, never
  emitted). InputEvent survives as the *viewer-side* event vocabulary
  (`sendInput` for automation/platform sources), not a wire type.
- **Viewer plumbing invariant:** input events always write their cells
  (subscribed or not), so continuous cells hold current values and a late
  subscriber gets the current state immediately at subscribe time.
- **SDK:** `cellInput(conn)` router — `onClick`/`onKey`/`onTextCommit`/
  `onScroll`/`onFocusChange`/`onPointerMove`/`onCell` with target-id and
  key-name routing, lazy per-cell subscription, and policy passthrough —
  so the standard subscriptions are one-liners and the easy path is the
  correct one.

### Focus / keyboard / input depth

No wire message sets focus; "modal region" is undefined; keybinding precedence
(viewer-standard slots vs app `DEFINE` keybinds vs OS), canvas `key` vs `canvas_key`
routing, and IME composition-vs-commit semantics across the app/viewer boundary are all
unspecified.

### App-layer proxy surface

**Several sources in one view (raised 2026-12-26, speculative).** If a proxy consumes and produces the same messages, it can
also combine several remote apps and local modules. Three cases, from easy to hard:

- *Side by side* (built 2026-12-26, `remote.md`): each source owns a part of the tree. The proxy renumbers elements, slots and looks, and sends input to
  the owner of its target. A source can change nothing outside its part.
- *Joined:* one table with columns from different sources. This needs records with keys. DATA rows have none today.
- *Actions that involve several sources.* This is where interaction-oriented programming (BSPL) could help: say who
  decides which fact, under which key, instead of in which order messages arrive.

The proxy should make all three possible and require none of them (owner, 2026-12-26). The rule to try for all three is BSPL's: every fact has one source. Merging then never has to choose between two values. UI
state changes, unlike a BSPL parameter, so a fact would be keyed by its version too, and a guess is a different fact from the
answer. Open: whether that covers what real apps need, and what the user sees when one source is gone.

**Several people changing the same content (raised 2026-12-26, no design yet).** The rule holds if the facts are the edits, not
the document. Each edit has one author and a key (document, author, number) and never changes, and the document is worked out
from the set of edits. That is what a CRDT is, and edits may then arrive in any order. Where only one outcome is possible,
such as the last seat, one role decides it, or a consensus protocol stands in for that role. Both belong in the app or
proxy, so an app can choose its own library. What the protocol lacks for it: a field reports its whole text, not the edit,
and text from elsewhere should keep the user's caret and selection where they were, in both directions.

**Several displays for one app (raised 2026-12-26).** One `Host` and `Session` for each viewer over the same app data
works today, each with its own scroll position, focus and size (tested). Missing:

- *Splitting:* the app must know which display it is building for, to put other content there, and move a panel across.
- *View-only:* the app or proxy ignores input from that viewer. It cannot be left to the viewer. It must also be possible to
  leave out what that person may not see, since everything in the tree is sent.
- *Following:* a viewer that shows the same place as another one, for a presentation, shares its `Host` instead.
- *Telling the others:* today the app has to step every other session when its data changes.

The proxy-advertisement field (architecture §6.3) is undefined and currently described
on the wrong message (`ENV` is viewer→app; a proxy URL is app-advertised). The
predicted-vs-authoritative reconciliation also collides with per-node seq versioning
and needs its own lane. Partly settled 2026-12-26: `answers` in PATCH says when a prediction is over.

### Viewer resource limits & trust boundary

A "thin viewer" hosting multiple, possibly untrusted, apps needs enforced caps (node
count, tree depth, slot count, DATA memory, patch rate) and inter-region isolation.
Only transport-level auth is specified today.

### Flow control & append-stream semantics

No backpressure/flow-control for high-rate DATA/PATCH, and DATA currently uses a
newer-version-wins gate on an append-only ordered stream (which drops rows under
reorder). Define append semantics under loss/reorder for the mosh-style transport.

### Tier 0 ANSI shim & Tier 1 framing

The Tier 0 ANSI→render-tree mapping (cursor/grid/scrollback/attributes) and the Tier 1
mixed plain-text + `VP`-frame stdout escaping/resync rules are unspecified.

### Several viewers from one project (idea, 2026-12-26)

One element tree has several useful views: pixels, a character grid, plain text, and the accessibility tree that agents
read. Each could be a viewer of its own, either as modes of one `vp` command or as separate programs. They would also show
how differently a client can be made. Not scheduled.

### Interactive primitives

Which interactive behaviors should be viewer-built-ins vs app-level?

Current built-ins: clickable, focusable, input (text editing).

Open questions:
- Drag-and-drop: probably not in the initial stable release. But
  **declarative drag** is now the named candidate (2026-07-06, from the
  scaling analysis): app marks a node draggable with constraints
  (axis/bounds/snap); the viewer moves it locally, sets the `dragged`
  state, and emits a drag-end occurrence with the final position. Zero
  wire traffic during the gesture — the same shape as scroll, transitions,
  and text editing. The pointer-phase machinery is its prerequisite (done).
- **Camera / transform container** (2026-07-06, from the scaling
  analysis): a pannable/zoomable 2D container where the viewer owns the
  transform — the 2D sibling of `scroll`. Pan/zoom on a 10k-widget board
  costs zero protocol messages; the app subscribes to a camera cell at a
  coarse rate for virtualization/LOD. This is what keeps Miro-class apps
  on the tree (tri-consumption intact) instead of the canvas escape hatch.
  See `specs/research/input-scaling.org`.

Settled 2026-12-24: selects, menus, dialogs and tooltips are app components made of the properties `layer`, `place` and `flags`. The viewer
places the layer, isolates input and animates (protocol.md §4.5 and §4.6, app-framework.md §10).

### Layout engine selection

Current candidates: Taffy (Rust, flexbox + grid), Yoga (C++, flexbox only),
Pure TypeScript (for testing).

Taffy is the leading candidate for the production viewer. The test harness uses a
pure TypeScript subset.

---

## Comparison to Existing Systems

| System | Relationship |
|--------|-------------|
| **VT100/ANSI** | Tier 0 compatibility target. ANSI shim translates legacy programs. |
| **Nushell** | Philosophical predecessor for structured data pipelines. |
| **X11** | Remote rendering protocol, but primitives too low-level and too high-level. |
| **Wayland** | Compositor protocol, not application protocol. Viewport sits above or replaces. |
| **Plan 9 rio** | Closest ancestor: window manager + terminal, shared protocol. Viewport is rio with modern layout. |
| **Chromium** | Similar expressiveness target, 1/100th implementation size. No JS, no adversarial trust. |
| **Electron** | The problem Viewport solves. Ships a whole browser for web layout. |
| **mosh** | Key insight (state sync, local prediction) applied systematically to a richer protocol. |
