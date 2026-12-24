# Viewport — Design Narrative, Status & Roadmap

**Status:** Working notes as of 2026-07-06 (MVP build session — see §8)
**Purpose:** The connective reasoning behind the specs, the current state of the
code, and the prioritized next steps — the "start here" document for a new
development session.

For atomic decisions see `design-decisions.md`; wire/model in `protocol.md`;
system/architecture in `architecture.md`; transport in `transport.md`. This file is
the map that ties them together and records *why*.

> **2026-12-24:** the wire format is now Isoform in TypeScript and Zig, for all messages, and the Go port was dropped
> until the design is stable. Mentions of CBOR and Go below are history. See design-decisions.md → *Payload encoding*.

---

## 1. Where the project is (one paragraph)

Viewport has a solid TypeScript reference implementation (~12k LOC, 210 passing
tests), plus Zig and Go ports whose viewer cores are real but whose wire formats have
diverged (and the Zig build is currently broken on the installed toolchain). This
session did three things: (1) **reconciled the specs**, which contradicted themselves
and the code on the frame header, version, and discovery model; (2) **built and
proved a vertical slice** that runs the core thesis end-to-end over a real socket for
the first time; and (3) **settled a cluster of foundational design decisions**
(rendering responsibility, startup/ENV, payload-encoding direction, text-layout
goal). The wire format is deliberately **not yet frozen**.

---

## 2. The thesis and the wedge (why this project)

**Core insight — keep the tree on the wire, not the rasterized cells.** The terminal's
ANSI/VT substrate throws away an app's structure by flattening it to a character grid;
every TUI framework then rebuilds a widget model on top only to flatten it again.
Viewport sends the structured tree instead, and builds text-projection / accessibility
/ copy-paste into the protocol.

**The differentiated, defensible wedge is tri-consumption:** because the tree stays on
the wire, one app emission is simultaneously

1. a **human render**,
2. a clean **text projection** (copy-paste + screen-reader + `cat $VIEWPORT_TEXT`), and
3. an **agent-drivable** surface (locate by content, click, assert).

"Write your TUI once; get accessibility + scriptability + agent-control for free" is
genuinely novel as an *open* standard. Warp's "blocks" are proprietary and still speak
PTY downward; Kitty/Ghostty/WezTerm are cell grids with escape-code bolt-ons. The real
competitor is the browser / DOM-over-wire; Viewport's moat against it is
**thinness + pipe-composability + local-first + agent-legibility**, *not* raw
capability. Chasing capability (WebGPU, video) forfeits the moat.

**Biggest risk: chicken-and-egg adoption** — the graveyard of Plan 9 rio and
Arcan/Durden. Strategic response: **narrow hard to the tri-consumption wedge**; treat
the accessibility + scriptability story as the pitch (agent-drivability as the timely
bonus); and defer everything not needed for it.

**Deliberately deferred (moved off "settled" where mislabeled):** canvas/WebGPU,
audio, remote video, mosh-style sync, declarative transitions, the Tier-0 ANSI shim,
and structured-data pipeline routing. Deferred means "designed direction, not now."

---

## 3. What's built and validated

**Solid today:**

- TS core: 24-byte frame header (encode/decode correct), render-tree ops, complete
  integer prop-key registry, text-projection engine (conformant, mirrored in Go/Zig).
- Tooling: harness, real percentile metrics, quality checks, Playwright-style
  automation, MCP server (13 tools), 6 feature-exercising test apps.
- Transports: unix / tcp / stdio / fd / in-process are real and (mostly) tested;
  WebSocket is a stub.

**Vertical slice — NEW this session (`src/slice/`):** the piece that defeats the
"nothing crosses the wire" gap.

- `E2ESession` (`src/slice/session.ts`): app ↔ **real Unix socket** ↔ viewer, running
  the real source-side model (`pending → flush → encodeFrame → send`), with **INPUT
  round-tripping** viewer→app as encoded frames, and genuine async waiting.
- `git-log` app (`src/test-apps/git-log.ts`): commit list + diff pane; injectable data
  source (deterministic fake for tests, real `git log`/`git show` for the demo).
- Proof: `tests/integration/e2e-slice.test.ts` (3 tests) + `npm run slice` live demo.
  Frame counters confirm the full round-trip: TREE+PATCH out, INPUT back.
- **Tri-consumption demonstrated off one emission:** `screenshot()` (human),
  `getTextProjection()` (a11y/copy-paste), `clickByText()` (agent drive → diff
  round-trips back).
- The encoder is used only through the `ProtocolBackend` interface, so the planned
  CBOR → custom-binary swap is a one-line change.

See `src/slice/CLAUDE.md` for the code-level detail.

---

## 4. Known gaps / current state of the code (from the multi-agent review)

These are the honest liabilities a new session should know about. None are fatal;
several are scheduled below.

- **Cross-language wire incompatibility.** *(Zig side resolved 2026-07-07: v2
  header, canonical CBOR codec, golden-verified — see §8.2 items 2 and 5.)*
  Go remains on the abandoned v1 (8-byte header) with string-keyed CBOR maps.
  The "same wire format across languages" claim now holds for TS↔Zig; Go
  realignment is still open (§6).
- ~~**Zig build broken** on Zig 0.15.2~~ *(fixed 2026-07-06, phase 1).*
- **The "canonical" encoder is used by nothing** — still true: the
  harness/MCP/automation run the three "comparison variants." *(Its
  round-trip defects, however, were fixed 2026-07-07 — encoder hygiene,
  §8.2 item 5 — and it is now golden-vector-pinned; the remaining step is
  the switchover making it the default backend.)*
- **Source-side state model half-built + untested (TS).** The advertised
  "two published states converge" is not implemented (`published.tree` never
  advanced by PATCH); `ViewerState`/`consumeDirty` is dead scaffolding never
  instantiated; two coalescing data-loss bugs (patch-after-`setTree`
  dropped; multiple structural ops to one target collapse to the last). The
  slice sidesteps these by using `PATCH(set)`. *(The Zig `SourceState`
  implemented 2026-07-07 fixes all of these by design and is the semantic
  reference for the eventual TS repair — see zig/CLAUDE.md.)*
- **REGION / AUDIO / CANVAS** are spec-listed message types with no payload schema and
  no model in any implementation (7 of 10 message types are real).
- ~~**No cross-language golden-vector conformance corpus**~~ *(stood up
  2026-07-06/07: `tests/golden/` — frame headers, frames, CBOR payloads,
  pixel scenes — verified by TS and Zig both.)*

**Addendum (2026-07-02, verified review):** a follow-up multi-agent review confirmed
every claim above (210/210 tests pass; the slice demo works) and added these
confirmed gaps:

- *Slice/transport:* `SocketConnection` attaches its `data` listener in the
  constructor, so frames arriving before `onMessage` registration are silently
  dropped (a race against optimistic startup); delivery sync in the slice is a fixed
  20 ms sleep — the protocol has no awaitable delivery/ack signal; the slice runs
  the tree-patch *variant*, so canonical-encoder fixes stay unexercised by the
  flagship proof; the 24-byte header layout is hard-coded a second time in
  `net-socket.ts`'s FrameReader.
- *SourceState (beyond the bugs above):* the per-target coalescing map reorders ops
  across targets on flush; a pure `set` patch after a structural patch on the same
  target erases the structural op; `flush()` commits published state and destroys
  pending *before* the transport sends (no error path); redefining a schema in the
  same pending window corrupts earlier-emitted DATA rows; three unrelated seq
  counters exist and `published.seq` never reaches the wire; pending/published hold
  app objects by reference (later app mutation silently changes what flushes).
- *Canonical encoder (beyond the two known defects):* there is **no EnvKey integer
  registry at all** — ENV is encoded as a raw string-keyed object and decodes to a
  JS `Map` (doesn't round-trip); the opcode and MessageType numberings collide
  (an encoded REGION decodes as ENV); node props named `id`/`type`/`children`/
  `textAlt` silently corrupt structure on the wire; DEFINE slot values convert only
  the top level (nested structures decode as Maps); the single test importing the
  encoder cannot detect any of these; unknown-field *drop is symmetric* — decode
  also discards unknown integer keys, so passthrough policy must cover both
  directions.
- *Cross-language:* data-row projection is keyed off `schema` in TS (matching the
  spec) but off the removed `template`/RowTemplateSlot concept in Go; per-node
  version staleness exists only in TS; Zig's frame reader treats an unknown message
  type byte like corruption and desyncs (relevant to adding an `ERROR` type).
- *Viewers:* **no TS viewer implements conforming reflow** — the ANSI viewer clips
  text at the rect (no wrapping) and splits row width equally among children,
  ignoring flex/width; only the DOM viewer honors `wrap`. Reflow-only currently has
  no reference implementation in any language.
- *Facts feeding the open design questions:* ENV never crosses a wire anywhere in
  the codebase; the ENV wire keys are snake_case in the spec but camelCase in code;
  no test app consumes resize; the slice's viewer stamps its **own** session ID on
  INPUT frames while the spec says the session ID is source-created (session
  ownership/correlation is unsettled); the MessageType space 0x01–0x0A is fully
  allocated, so `ERROR` means claiming 0x0B (and would desync unpatched Zig); a
  malformed frame today is an uncaught exception (process crash), not an error
  path; `app-sdk`'s `AppContext` is a second, parallel API surface beside
  `SourceConnection` that any inline-run or ENV change must update in tandem.

---

## 5. Decisions settled this session

All recorded in `design-decisions.md`; summarized here with the reasoning.

### 5.1 Spec reconciliation

24-byte header everywhere (was contradicted by `transport.md`'s stale 8-byte text);
single protocol version = **2** (header byte = `VIEWPORT_VERSION` = `ENV.viewport_version`);
single `VIEWPORT` URI discovery model (retired `VIEWPORT=1` / `VIEWPORT_SOCKET`);
`REGION` consolidated to one message type (was three divergent names); `§1` reordered;
Open Questions expanded from 2 items to the real surface.

### 5.2 Payload encoding — reopened; heading toward a custom binary

CBOR was chosen partly for a canonical/deterministic wire form it does not reliably
deliver (multiple conflicting "canonical" profiles; not enforced on decode; float/int/
map-order variance).

- **Interim:** keep CBOR, and rely on **tree-level** canonicalization only (normalize
  and hash the *decoded* tree, as the harness already does) — sufficient for
  everything near-term; code must not assume equal trees ⇒ equal bytes.
- **Long-term target: a custom, canonical-by-construction binary encoding** (option C)
  purpose-built for the tree/patch model + integer keys — canonical by construction, a
  natural fit for integer-keyed structures, and it makes byte-equal golden vectors and
  frame signing straightforward. **Defer its concrete layout** until the build reveals
  what it actually needs (hot message types, frame sizes, fields wanting stable order).
- Gating question for eventually *needing* wire-byte determinism: are **frame signing**
  and **content-addressed remote sync** (mosh-style "send a hash, skip the retransmit")
  in scope? If yes → custom-C; if no → tree-level is the permanent answer.

### 5.3 Rendering responsibility — reflow-only viewer

Boundary across content → layout → pixels:

- **App owns:** semantic content, structure, layout *intent* (flex/gap/align/min-max/
  wrap), and *content-amount* decisions (pagination depth, include/omit panels).
- **Viewer owns:** geometry from that intent, fine reflow, rasterization, size
  reporting.
- **Responsive adaptation is reflow-only:** the viewer auto-adapts only via its layout
  primitives; *structural* changes (nav→menu, column↔row, table↔cards) are app-driven
  (or its local proxy, for zero-latency over remote links). The viewer never evaluates
  conditional/breakpoint layout — the declarative-becomes-scripting slope already
  rejected for interaction. Bounded viewer responsive primitives (grid auto-fit, an
  overflow-menu widget) are deferred; add on evidence. **Start reflow-only; see how far
  it goes.**

### 5.4 Startup — optimistic; ENV is a continuous advisory signal

The app renders its first TREE immediately from `VIEWPORT` env hints, without a
handshake. The viewer sends `ENV` promptly on connect and again on every change
(resize, capability change). `ENV` is *guaranteed but advisory* — it informs content
and structural decisions but never blocks rendering — and carries a stable coarse
**size class** plus raw dims/density/capabilities. Resize is just another `ENV`. This
reconciles the two prior contradictory spec sentences (ENV guaranteed vs. "not
negotiation"): ENV is always delivered, never awaited. (Startup *ordering* settled;
`ERROR` type + version-mismatch behavior still open.)

### 5.5 Text layout — a first-class goal (pretext-level)

Target: the level of chenglou's *pretext* (Knuth-Plass paragraph breaking, multi-column
flow, obstacle-aware wrapping, width-tight sizing), not HTML/CSS's weak text flow.

**Key enabling insight:** text measurement/layout is *pure computation*, not a DOM
round-trip. This fits the reflow-only boundary (viewer computes text geometry
deterministically) **and** lets the *app* run the same deterministic measurement for
pagination decisions without a round-trip — which resolves the one real tension in
reflow-only (the app needs size feedback without a request/response per layout
question). It also reinforces the custom-C encoding direction (a stable inline-run
representation).

Three-layer design surface, worked as its own thread (layer 1 is the foundation):

1. **Inline model** — replace flat `text.content: string` with real styled runs
   (spans, links, code chips, inline images).
2. **Paragraph / typesetting** — declarative hints the viewer executes (break
   algorithm, justification, hyphenation, hanging punctuation, widows/orphans).
3. **Flow + linked regions** — declare a *flow* of content separate from the ordered
   *regions* it fills, so text flows container→container (InDesign linked frames / the
   abandoned CSS Regions). Leading model: **named flows + region references**;
   single-node multi-column is a subset.

---

## 6. Open design questions — the sequence to resolve them

Settled: reflow-only, startup/ENV, encoding-interim (§5). Remaining, in recommended
order (dependencies noted):

1. **Text model, layer 1 — inline-run model.** Foundation for pretext-level text;
   also the biggest immediate quality win (the slice's diff pane is text). *Next design
   question.*
2. **ENV / size-class + resize handling.** *Settled 2026-07-02:* raw facts on the
   wire (layout units + declared `size_unit`, density, optional physical mm,
   capabilities); **no wire size-class field** — a recommended per-axis vocabulary
   (compact/regular/expanded) lives in the spec/SDK as a non-normative derivation;
   ENV coalesced during resize. See design-decisions.md → *ENV size reporting*.
   Remaining: implement across the slice (Thread A). Spun off and *also settled
   2026-07-02*: **presentation authority** — cooperative theming via standard-slot
   semantic tokens; per-slot user override at the user's own risk, no cascade;
   viewer never rewrites literal values (bounded forced-accessibility mode
   reserved); defaults are app-specified with an explicit standard library, no
   UA-stylesheet analog. *Extended 2026-07-03:* token values are viewer-private
   (local substitution, never on the wire; DEFINE stays app→viewer); preferences
   are app-elicited, never ambient (supersedes the ENV preferences block); user
   influence is two tiers at different pipeline points — preferences upstream
   through the app, per-slot overrides downstream in the viewer — so no
   inter-tier priority negotiation exists. See
   design-decisions.md → *Presentation authority* (settled) and *Presentation:
   remaining sub-decisions*. Survey complete
   (`specs/research/token-vocabulary-survey.org`); vocabulary adoption pending.
   *Settled 2026-07-05:* the slot model gains **compound (state-keyed) values**
   (open state vocabulary; viewer-set states standard-only; key-order
   precedence; one-level default fallback) and **active slots** — pure
   expression cells over other slots (values-only, fixed typed opcode
   vocabulary, DAG enforced at DEFINE with atomic failure + ERROR; settles the
   composition question; `text-on-accent` ships as a standard derived cell).
   See design-decisions.md → *Slot values* and *Active slots*. *Also settled
   2026-07-05:* expression representation = s-expr `[opcode, …args]` tuples;
   **cell updates are the only event primitive** (discrete, ordered,
   fires-on-write; input values are subscribed viewer-written cells; see
   design-decisions.md → *Event model*); **authority boundary** — all I/O
   app-side, user-offered objects via viewer-mediated consent, no XSS analog
   (see *Authority boundary*). Still open: vocabulary adoption + tier semantics
   + slot layout, opcode vocabulary contents + color-math color space, input
   cell mechanics (viewer→app update carrier, occurrence metadata, IME, focus
   routing, rate policy), preference elicitation (leading: subscription to
   viewer-owned preference cells), typed user-offered objects (file/image/
   stream) + transfer mechanics. *Adoption plan (2026-07-05):* survey round 2
   — practitioner opinions on existing token vocabularies plus evidence for
   the state/opcode/preference/input-cell/object vocabularies (results in
   `specs/research/vocabulary-proposals.org`) → draft standard vocabularies →
   build a few demo applications exercising tokens/states/cells/input-cells
   to pressure-test the design → adopt and freeze the slot layout.
3. **Encoder hygiene.** Fix the `useMaps` round-trip corruption; decide the
   **unknown-field passthrough** policy (must carry forward into custom-C).
4. **Handshake completion.** `ERROR` message type (now also the carrier for
   atomic `DEFINE` failures — expression-cell cycle/type errors); version-mismatch
   behavior (reject vs route); confirm baseline + capability-advertisement model.
5. **Text model, layers 2–3.** Typesetting hints; flow + linked regions.
6. **Wire freeze.** *Confirmed 2026-07-05:* canonicalization is a hard
   requirement and the custom canonical binary format (TLV-flavored, one valid
   encoding per value) replaces CBOR — see design-decisions.md → *Payload
   encoding*. Decide the concrete layout; build the golden-vector conformance
   corpus; align Go/Zig headers + encoding (note: switching before realignment
   avoids implementing CBOR three times — Zig's CBOR is unimplemented and Go is
   misaligned anyway); fix the Zig build.
7. **Later (scale/multi-app).** REGION/session composition, focus/keyboard routing,
   proxy/latency surface, viewer resource-limit + trust model, Tier-0 ANSI shim.

---

## 7. Next development steps (concrete)

Two threads; sequence rather than fork attention.

**Thread A — push reflow-only ("see how far we get").** The slice is fixed-size and
never reflows. Add resize + `ENV`/size-class to `E2ESession`; make `git-log` reflow;
collapse the two-pane layout column→row when narrow — the first point where reflow-only
hits its limit and app-driven structural adaptation takes over. This empirically
*validates* the §5.3 boundary and drives out the ENV/size-class shape.

**Thread B — text model, layer 1 (inline runs).** Open the inline-run model as the next
design question (options: flat spans array vs. nested inline nodes vs. a marks/offsets
model), then implement it and upgrade the `git-log` diff pane to styled runs
(added/removed/context) as the proving ground.

**Recommendation:** A first (small, concrete, validates the decision just made), then
open B. Hygiene items (fix encoder round-trip bugs; wire `ENV` across the slice; start
the golden-vector corpus) can slot in any time and de-risk the eventual wire freeze.

---

## 8. MVP build session (2026-07-06): design → implementation → gaps

This session turned the settled decision cluster (tokens/states/cells/
preferences/input-cells/event-model) into working code, adopted the pending
vocabularies, built two new demo apps, and ran a gap-hunt. All decisions
recorded in design-decisions.md → *Standard vocabularies + cell carrier* and
protocol.md §2.1/§3.1–3.4/§6.0/§6.4.

**Built (TS reference, all tested end-to-end over a real Unix socket; 255
tests passing):**

- `src/core/slots.ts` — slot-range layout + standard token/state/input-cell/
  preference registries.
- `src/core/color.ts` — OKLCH color math (Ottosson reference constants,
  verified), CSS4-style gamut mapping, WCAG2 contrast behind a swappable
  algorithm parameter.
- `src/core/expr.ts` — the s-expr evaluator: full adopted opcode set, strict
  typing (no implicit coercion), lazy `if/and/or/select`, invalid-sentinel
  propagation, depth/op caps, static ref collection + validation.
- `src/core/slot-table.ts` — SlotTable: DEFINE-time DAG enforcement with
  atomic failure, compound state resolution (key order, default fallback,
  disabled suppression, state context propagating through refs), last-good
  fallback, viewer themes (light/dark incl. derived cells), per-slot user
  overrides, dirty propagation (slot → transitive dependents).
- `src/viewer/viewer-core.ts` — shared viewer machinery: ERROR emission,
  SUBSCRIBE handling + preference answering under policy, input-event → cell
  writes, viewer-set node states, resolveProp for renderers. Wired into the
  headless and ANSI viewers; the ANSI viewer now paints resolved backgrounds
  with inherited-backdrop **alpha flattening** (terminals have no
  transparency — found by the demo apps).
- New messages ERROR (0x0B) / UPDATE (0x0C) / SUBSCRIBE (0x0D) through types,
  the tree-patch backend, SourceState/SourceConnection (subscribe,
  onCellUpdate/onError/onEnv), and E2ESession (ENV on connect + resize(),
  full message routing, theme/override/preference helpers).
- SourceState coalescing fixes: patches are an ordered list (structural ops
  never merge or reorder, cross-target order preserved); patch-after-setTree
  is no longer dropped (TREE then PATCH flush).
- Demo apps: **status-board** (all-token theming, status quartet, compound
  hover/current row styling, app palette derived from standard tokens via
  expression cells, sidebar chrome from derived cells) and **settings-form**
  (fully cell-driven — no legacy input handler; color-scheme elicitation,
  text-commit/click/focused-node subscriptions, `invalid` state driving the
  error token). **git-log** now consumes ENV/resize and collapses its
  two-pane row to a column below its own width threshold (the Thread-A
  structural-adaptation proof).
- Tests: `tests/unit/slot-table.test.ts` (20) + `tests/integration/
  e2e-mvp.test.ts` (11) covering: zero-wire-traffic theme switch, override →
  derived-cell propagation, compound states over the wire, cycle/reserved
  DEFINE → ERROR + atomic keep, preference elicitation + change
  notification, cell-driven form round-trips, ENV resize breakpoint flip.

**Gaps found by the build (new; the §4 list otherwise stands; status
updated after the gap-closing session, §8.1):**

- ~~The **harness** doesn't route SUBSCRIBE/UPDATE/ERROR/ENV~~ — **fixed
  (§8.1)**: the harness routes all cell-carrier messages both directions and
  delivers ENV on start and resize; settings-form is fully functional under
  it.
- **Dual input delivery**: a subscribed app also receives legacy INPUT for
  the same occurrence; fine for disjoint apps, double-handling risk for
  mixed ones. Needs the suppression policy decision — **still open**
  (surfaced as the next design question).
- ~~**`pressed`/`focus-visible`** viewer states have no source~~ — **fixed
  (§8.1)**: pointer_down/up/move phases + input-modality tracking in
  ViewerCore; press-release click synthesis; KEY cell carries `phase`.
  `window-active`/`dragged` remain unimplemented (need window-system and
  drag sources).
- **RenderTree.slots vs SlotTable** are two stores (tree.slots kept for
  metrics/back-compat; resolution reads the table). Unify when ViewerState
  becomes the real viewer substrate — **still open**.
- ~~**Hit-testing** doesn't exist~~ — **fixed (§8.1)**: the native pixel
  viewer's layout engine hit-tests pointer coordinates to the deepest node
  in paint order and resolves interactive ancestors; coordinate-only clicks
  drive apps end-to-end.
- ~~ENV resize **coalescing** unimplemented~~ — **fixed (§8.1)**:
  `src/viewer/env-coalesce.ts` (leading + trailing throttle), wired into
  E2ESession behind `envCoalesceMs`.
- Expression cells hold **no easing/bezier value type** yet (transitions
  thread), and `to-gamut`'s target-gamut enum (ANSI-256 etc.) is
  unspecified — currently always sRGB. **Still open.**
- Preference cells answer from a **static config map**; the prompt/decline
  policy surface and per-preference truthfulness knob are not implemented.
  **Still open.**

### 8.1 Gap-closing + native viewer session (2026-07-06, second session)

Closed the harness/input/hit-testing/coalescing gaps above and built the
first non-terminal renderer plus the UI-testing surface (291 tests passing):

- **Native pixel viewer** (`src/viewer/native/`) — renders the tree to an
  RGBA framebuffer with **no terminal, DOM, or GPU dependency**: embedded
  5×7 bitmap font (byte-deterministic output), real flex layout engine
  (grow/shrink with flex-basis-0, min-content shrink floor, justify/align,
  gaps, greedy word wrap), state-resolved token colors with alpha blending,
  and a zero-dependency PNG encoder. This is the first TS viewer with
  **conforming reflow** (closes the §4 "reflow-only has no reference
  implementation" gap) and the first with real geometry — which is what
  makes hit-testing possible.
- **Hit-testing + pointer phases**: `pointer_down`/`pointer_up`/
  `pointer_move` input kinds (protocol.md §6.2); ViewerCore tracks pressed
  state, synthesizes click on same-node release, tracks input modality, and
  sets `focus-visible` per the CSS heuristic. The native viewer resolves
  missing targets by hit-testing, so `clickAt(x, y)` works with no node
  references.
- **UI-testing tools**: `createPage(app)` (defaults: tree-patch + native
  viewer), `page.screenshot({path})`, `page.expectScreenshot(golden)`
  (golden-image byte comparison — valid because rendering is
  deterministic; writes `.actual.png` on mismatch), `clickAt`/`hoverAt`,
  `layout(target)`, `setTheme`. The MCP server's `viewport_screenshot`
  returns real PNGs (base64 image content) so agents *see* the render.
- **GPU acceleration — position taken:** the layout/raster split makes the
  rasterizer a swappable backend; a GPU rasterizer belongs in the **Zig
  standalone viewer** (wgpu) where it earns its complexity, not the TS
  reference, which stays the deterministic CPU implementation golden tests
  depend on. WebGPU-*capability* (canvas escape hatch) remains deliberately
  deferred per §2 — GPU as viewer implementation detail is orthogonal to
  that and uncontroversial.

### 8.2 Direction set 2026-07-06 (input unification, scaling, text quality, Zig-primary)

User direction after reviewing the gap-closing session; decisions recorded
in design-decisions.md, analysis in `specs/research/`:

- **Input unification (decided):** subscriptions become the *only*
  app-facing input path; legacy INPUT retires (resolving dual delivery by
  removal, not suppression). SDK must make standard subscriptions trivial.
  See design-decisions.md → *Input unification*.
- **Subscription surface (active design question):** per-subscription
  rate/aggregation policy (`maxRateHz`/`debounceMs`/`coalesce`), push vs
  pull consumption (leading: **attach-on-occurrence** — occurrence
  subscriptions snapshot named cells at delivery, e.g. click carries
  pointer position), canvas input carrier, 0x05 disposition. See
  design-decisions.md → Open Questions → *Subscription surface*.
- **Scaling + observability (committed follow-ups):** the
  watcher-slowness analysis for Miro-class canvases and game-engine usage
  is in `specs/research/input-scaling.org` — the model avoids per-widget
  watchers by construction (global cells + target routing; viewer-local
  interaction styling; opt-in subscriptions). Committed: cell profiler /
  dependency-graph tracing ("why did this re-render"), storm detection in
  harness quality checks, spatial-index hit-testing + incremental layout
  (viewer-internal), **camera/transform container** + **declarative drag**
  as the interactive primitives that keep large canvases on the tree.
  Principle: high-frequency loops live inside the viewer; apps hear
  occurrences and rate-bounded samples.
- **Graphical text quality:** learn from Zed/GPUI (per-primitive shaders,
  alpha-only glyph atlas with subpixel variants, platform shaping with a
  shaped-line cache) — notes + the determinism tension and its options in
  `specs/research/text-rendering-zed.org`. Lands in the Zig viewer.
- **Zig-primary:** promote the Zig implementation to primary viewer.
  Sequencing recommendation: fix the 0.15.2 build first, stand up the
  golden-vector conformance corpus so TS and Zig are pinned to the same
  wire behavior, then port viewer-core/slot-table/layout and build the
  GPU + text stack there. TS remains the reference/conformance
  implementation and design-iteration harness.

**Next steps (supersedes the 8.1 list):**

1. ~~Subscription surface design + input unification~~ — **DONE
   2026-07-06 (same day)**: user confirmed the surface; policy fields
   (maxRateHz/debounceMs/coalesce) + attach-on-occurrence implemented in
   ViewerCore with viewer-enforced delivery; `cellInput()` SDK router
   added; all nine test apps migrated; INPUT retired end-to-end (no
   viewer emits it, 0x05 reserved); 303 tests green. See protocol.md
   §6.0 and design-decisions.md → *Subscription surface*.
2. ~~Zig thread, phase 1~~ — **DONE 2026-07-06**: build fixed for Zig
   0.15.2 (addLibrary/createModule build API, unmanaged ArrayList
   migration, single test root, new stdout writer in the example); wire
   header aligned to the 24-byte v2 format (session/seq fields,
   PROTOCOL_VERSION 2, ERROR/UPDATE/SUBSCRIBE added to the message-type
   enum, 0x05 marked reserved); golden-vector corpus stood up at
   `tests/golden/` (frame-headers + frames JSON, generated by
   `tests/golden/generate.ts` from the TS reference) with both sides
   verifying: `tests/unit/golden-vectors.test.ts` (TS) and
   `zig/src/core/golden.zig` (Zig). Zig CBOR remains unimplemented —
   payload vectors arrive with encoder hygiene (item 5). **Phase 2 also
   DONE 2026-07-06**: slots registry, OKLCH color math, full expression
   evaluator, SlotTable (DAG deps, compound states, themes, overrides),
   ViewerCore (SUBSCRIBE/UPDATE handshake, input→cell writes, full
   delivery-policy engine with an explicit-time model — `writeCell(...,
   now_ms)` + `tick(now_ms)` instead of timers — and attach snapshots),
   and a flex layout engine with word wrap and hit-testing; 125 Zig tests
   green, no leaks. Deviations + deferrals (CBOR, paint path, DEFINE→
   SlotTable unification, SourceState) documented in `zig/CLAUDE.md`.
   **Phase 3 (render path) also DONE 2026-07-06**: text runs in Zig core
   (textOf/sliceRuns), bitmap font generated byte-identical from the TS
   native viewer's glyph data (`zig/tools/gen_font.mjs`), RGBA raster
   with clipping + alpha blend, zero-dependency PNG encoder (stored
   deflate — same pixels as TS, not byte-identical files), paint pass
   with per-run styling and determinism + golden-hash tests, grid-based
   ANSI renderer with 24-bit SGR, `zig build demo` renders a real PNG;
   152 Zig tests green. **Phase 4 (GPU + unification + parity) DONE
   2026-07-07** except platform text shaping (deferred — it intersects
   the text-layer-2 design question): (a) headless wgpu render path
   (`zig/src/viewer/gpu/` — typed scene per the Zed model reusing the
   CPU paint walk, shelf-packed R8 glyph atlas with color-by-multiply,
   rect+glyph WGSL pipelines with instanced draws, offscreen render +
   readback; wgpu-native v22.1.0.5 vendored headers + sha256-pinned
   fetch script, runtime dlopen so builds never need the .so, tests
   skip without an adapter) — GPU output is **byte-identical** to the
   CPU paint path (`zig build demo` and `zig build gpu-demo` produce
   the same PNG, verified on RADV); (b) DEFINE→SlotTable unification —
   the Zig viewer has one slot store; SlotValue gained a `.cell`
   variant mirroring TS, app DEFINEs enforce the ≥256 reserved range,
   slot_count sources from the unified table; (c) cross-implementation
   pixel-parity corpus (`tests/golden/pixels.json`, 8 scenes, raw RGBA)
   verified by both TS (`tests/unit/golden-pixels.test.ts`) and Zig
   (`golden_pixels.zig`) — TS and Zig matched byte-for-byte on first
   attempt. 173 Zig tests green (GPU-active; 4 skip without one).
   **Zig thread COMPLETE 2026-07-07** (second batch, six parallel
   subagent workstreams): SourceState implemented for real (arena
   deep-copy ownership, flush/commit/discard two-step, the TS
   reference's coalescing bugs deliberately fixed rather than ported);
   GPU renderer wired into `Viewer.render()`/`screenshot()`
   (`RenderTarget.texture`, lazy once-per-size init,
   `error.GpuUnavailable` latch + `gpuAvailable()` probe);
   borderRadius rendered in all three pixel renderers from one IQ
   rounded-box SDF (TS↔Zig CPU byte-exact via a new golden scene, GPU
   within the ≤1 contract); Zig CBOR + canonical codec
   (`core/cbor.zig` cborg-canonical subset, `core/encoding.zig`
   WireMessage for all 11 opcodes, unknown-key passthrough, wire-frame
   integration — 14/14 payload vectors, two narrow documented
   re-encode exceptions in `zig/CLAUDE.md`); opt-in platform text
   shaping (FreeType+HarfBuzz via dlopen, TextStack abstraction,
   shaped-line cache, subpixel atlas variants, ENV `textMetrics`
   declaration per design-decisions.md → *Text metrics & shaping*;
   canonical goldens unchanged); windowed surface (GLFW via dlopen +
   wgpu surface, X11/Wayland runtime detection, input through the
   cell path, `zig build window` — verified live on Wayland/RADV).
   Full-env test matrix: 242/243 Zig (the 1 skip is an
   inverse-availability test), 226 + 17 env-gated skips plain,
   427/427 TS, CPU/GPU demo PNGs still byte-identical. Still open on
   the Zig side (small, tracked in `zig/CLAUDE.md`): viewer
   consumption of WireMessage end-to-end (decodeWireFrame →
   processMessage plumbing), resizable GPU atlas (512×512 cap),
   platform-advance re-wrap, BiDi itemization, RGB subpixel,
   swapchain readback, Win32/Cocoa surfaces.
3. ~~Text model layer 1 (inline runs)~~ — **DONE 2026-07-06**:
   `TextRun` (`{text, color?, weight?, italic?, decoration?}`) as an
   additive `runs?: TextRun[]` on NodeProps (`content` stays canonical
   for plain text; runs win when both present); `src/core/text-runs.ts`
   is the shared primitive (`textOf`/`sliceRuns`); round-trips all four
   backends (canonical NodeKey.RUNS = 53); native viewer paints per-run
   color/weight through word wrap, ANSI emits per-run SGR, DOM emits
   spans; git-log diff pane + status-board rows migrated; projection,
   findByText, locators, and the slice's click-by-text all runs-aware.
   See protocol.md §4.1a and design-decisions.md → *Text model layer 1*.
   Layers 2 (typesetting) and 3 (flow) remain open.
4. ~~Cell profiler + harness storm checks~~ — **DONE 2026-07-06**:
   `CellProfiler` (src/viewer/profiler.ts) attachable via
   `ViewerCore.attachProfiler()` — per-slot write/eval/fan-out/delivery
   counters (delivered vs coalesced vs suppressed), causality-trace ring
   buffer, dependency-graph dump; zero-cost when detached. Harness
   quality checks gained write-storm, fan-out-cascade, and
   subscription-policy-gap detection; `--profile-cells` CLI flag reports
   hottest slots. No false positives across the 120-combination matrix.
   See architecture.md §10 (Observability).
5. ~~Encoder hygiene + canonical-payload golden vectors~~ — **DONE
   2026-07-07**: the canonical encoder's confirmed defects are fixed
   (systematic Map→object decode, EnvKey integer registry 0–13,
   exhaustive opcode switch killing the REGION/ENV collision,
   structural-prop-name exclusion by construction, symmetric
   unknown-integer-key passthrough via `$unknown:<n>`); policy +
   tables recorded in protocol.md §1.4; `tests/golden/payloads.json`
   holds 14 pinned hex vectors verified by TS
   (`tests/unit/golden-payloads.test.ts`) and Zig
   (`zig/src/core/golden_payloads.zig`). The canonical encoder is
   still not wired in as the default backend (the harness/slice run
   the comparison variants) — that switchover is its own future step.
6. IME reverse-direction geometry query; `window-active`/`dragged`
   sources (dragged arrives with declarative drag).
7. RenderTree.slots vs SlotTable unification when ViewerState becomes the
   real viewer substrate.

### 8.3 Direction set 2026-12-23 (application framework)

A large desktop application becomes Viewport's first real application and sets priorities. This supersedes
the open items in §8.2 and ends the deferral of canvas in §2 for app-drawn areas. The boundary,
missing capabilities, demo and order are in `app-framework.md`. Where controls
live is settled (§4 there). Graphics use wgpu
everywhere (§5 there). The cross-platform rendering proof passed on 2026-12-23 (§5 there).
Display scaling and a shared text engine work in the demo (§10 there).
Named faces and width rules work in Zig (§10 and §11 there).
The common controls, text editing, keyboard focus, height rules, a C interface and hosts for desktop
and browsers were built the same day (§3 there). Apps can draw their own 3D view (§5 there).
The first Zig GPU backend and GLFW window (Phase 4 above) were removed; `gfx/` and `host/` replace them.
The application's real core now edits, undoes and saves, on desktop and in browsers (§12 there).
**Next step:** the demo on a phone, a Windows screen reader and Japanese input, then the comparison with
GPUI (§7 there).

## 9. How this project is worked

Design questions are surfaced **one at a time**, each with context, options, pros/cons,
tradeoffs, and a recommendation; the user decides; the decision is recorded in `specs/`
(the authoritative source of truth). Specs are reconciled before new design work opens.
Build-to-learn: prefer proving a thing end-to-end over broadening scope, and let the
build inform the still-open decisions (encoding layout, responsive primitives, text
flow) rather than freezing them early.
