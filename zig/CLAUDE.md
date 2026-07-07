# Zig Viewport Library

**Status: Viewer substrate (cells, theming, layout) + render path
(framebuffer/PNG, ANSI, text runs) implemented; source-side stub**

## Overview

A native Zig implementation of the Viewport protocol. Includes both a viewer
(embeddable, direct-call) and a source-side library (stub). The Zig viewer is
the primary standalone viewer target.

## Directory Structure

```
src/
  core/                     Shared types, wire format, tree ops, text projection
    types.zig               Core protocol types (VNode, RenderNode, RenderTree, etc.)
    wire.zig                Wire format: 24-byte v2 frame header encode/decode, FrameReader
    tree.zig                Render tree operations (create, set root, patch, walk, find)
    text_projection.zig     Text projection engine (per-node-type rules)
    text_runs.zig            Inline-run text helpers: textOf, sliceRuns, hardLineOffsets
    slots.zig                Standard slot-space layout + cell/token/state registries
    color.zig                OKLCH color math, gamut mapping, WCAG2 contrast
    expr.zig                 Expression-cell evaluator ([opcode, ...args] over CellValue)
    slot_table.zig           SlotTable: DAG cells, compound states, themes, overrides
    golden.zig               Golden-vector conformance tests (reads ../tests/golden/)
  source/                   Source-side local state (stub)
    source.zig               SourceState: pending + published + flush
  viewer/                   Viewer implementation
    viewer.zig               Main Viewer struct (EmbeddableViewer implementation)
    viewer_core.zig          ViewerCore: subscriptions, delivery policy, input→cells, viewer-set states
    layout.zig               Flex layout engine (grow/shrink, min-content floor, wrap, hit-test)
    font.zig                 Generated 5×7 bitmap font (see tools/gen_font.mjs)
    raster.zig               RGBA Framebuffer: clip stack, alpha blending, bitmap text
    png.zig                  Zero-dependency PNG encoder (stored-block zlib, not byte-identical to TS)
    paint.zig                Paint pass: RenderTree + computed_layout -> Framebuffer
    ansi_render.zig          Grid-based ANSI terminal renderer (TerminalBuffer, SGR)
    demo.zig                 `zig build demo` — renders a counter-like tree to a PNG
    example.zig              Smoke test / usage example
  main.zig                  Root module, re-exports all public symbols
tools/
  gen_font.mjs              Regenerates viewer/font.zig from ../src/viewer/native/font.ts
```

## Building

```bash
zig build          # Build the library
zig build test     # Run unit tests
zig build run      # Run the example
zig build demo     # Render a counter-like tree to zig-out/demo.png
```

Requires Zig 0.15.2+ (build API and unmanaged-ArrayList migration done
2026-07-06; older Zig versions will not build this).

Tests run from a single root (`src/main.zig` references every
sub-module); the golden-vector conformance tests read the shared corpus
at `../tests/golden/`, whose absolute path build.zig injects as the
`golden_paths` options module.

## Cell / Subscription / Theming Model (phase 2, 2026-07-06)

Ported from the TypeScript reference (`../src/core/slots.ts`,
`../src/core/expr.ts`, `../src/core/slot-table.ts`,
`../src/viewer/viewer-core.ts`):

- **`core/slots.zig`** — the standard slot-space ranges (theme tokens
  0–63, input cells 128–191, preference cells 192–255, app slots 256+),
  `TokenSlot`/`InputCell`/`PreferenceCell` enums with the same numbers as
  the TS reference, viewer/app state vocabularies, and the
  `disabled`-suppression rule.
- **`core/expr.zig`** — `CellValue` (number | string | boolean | Expr |
  Compound | raw opaque object) and the s-expr evaluator over it: all
  arithmetic/comparison/logical/string/color/contrast opcodes from the TS
  opcode table, `INVALID`-propagation semantics, DEFINE-time structural
  validation (depth/size caps, arity, ref well-formedness). `concat` and
  `format-num` need an allocator to produce owned strings; `EvalContext`
  carries an optional `string_arena` for this — without one those two
  opcodes evaluate to `INVALID` rather than allocate silently.
- **`core/slot_table.zig`** — `SlotTable`: DAG dependency tracking with
  atomic DEFINE failure on cycles, compound (state-keyed) value
  resolution with the one-level `default` fallback, last-good caching so
  an `INVALID` expression never blanks a render, user overrides (atomic
  per-slot substitution), and the two built-in light/dark themes
  (including the derived `text-on-accent` / `focus-ring` cells).
  Deep-clones every value it stores, so callers keep ownership of what
  they pass in.
- **`viewer/viewer_core.zig`** — `ViewerCore`: wraps a `SlotTable` with
  DEFINE validation → ERROR, SUBSCRIBE/UPDATE handshake (preference-cell
  elicitation, current-value replay for input cells, `subscribe_invalid`
  rejection), viewer-side `InputEvent` → standard cell writes (click,
  pointer position, hover/focus/blur with `focus-visible`-on-keyboard,
  key, text-commit, scroll, input-modality, press/release→click
  synthesis), attach-on-occurrence snapshots, and the subscription
  delivery policy engine (`maxRateHz` leading+trailing throttle,
  `debounceMs` trailing debounce, `latest`/`batch` coalescing, occurrence
  cells always immediate).
- **`viewer/layout.zig`** — `LayoutEngine`: flex-like main-axis
  distribution (explicit size, else flex-basis-0, else intrinsic; positive
  free space to flex children by weight; negative free space shrinks
  compressible children with a min-content floor — text never compresses
  on the column axis), justify/align, padding/gap, greedy word wrap over
  the same advance/line-height metrics as the native TS viewer's embedded
  font (no glyph bitmaps needed for layout math), scroll arrangement, and
  hit-testing (`hitTest`, `interactiveTargetAt`).
- **`viewer/viewer.zig`** wires `ViewerCore` in: `processMessage(.subscribe)`
  converts the wire-shaped `types.SubscribeMessage` into
  `viewer_core.Subscription` and routes to `handleSubscribe`; cell
  updates/errors land in `Viewer.pending_cell_updates` /
  `pending_cell_errors` for the caller to drain. `computeLayout(w, h)`
  runs `LayoutEngine.layout()` over the tree root, filling every visited
  node's `computed_layout` (read back via the existing `getLayout`).

### Deliberate deviations from the TypeScript reference

- **Time model.** The TS `ViewerCore` schedules policy deliveries with
  `setTimeout`; Zig has no event loop here. `writeCell` takes an explicit
  `now_ms: i64` and callers must invoke `tick(now_ms)` periodically (or
  before reading results in tests) to fire due throttle window closes /
  settled debounces. This makes policy behavior deterministic and
  testable without real sleeps, at the cost of the caller owning the
  clock.
- **`Viewer` self-pointer binding.** `Viewer.init`/`initWithTarget` return
  a `Viewer` *by value*, so `ViewerCore`'s emit callback can't capture
  `&self` at construction time (the struct hasn't reached its final
  address yet). `Viewer.processMessage` calls a private
  `bindCellEmit()` on every invocation to (re)point
  `viewer_core.emit_ctx` at `self`; this means SUBSCRIBE routing works
  through `processMessage` but not through direct manipulation of
  `viewer.viewer_core` before the first `processMessage` call.
- **DEFINE→SlotTable unification (2026-07-07).** `Viewer.processMessage(.define)`
  and `Viewer.defineSlot` now write exclusively into `ViewerCore.slots`
  (the `SlotTable`) via `ViewerCore.handleDefine`; there is no parallel
  slot store. This required widening `SlotTable.values`/`.overrides` from
  `AutoHashMap(u32, CellValue)` to `AutoHashMap(u32, types.SlotValue)` —
  mirroring the TS reference (`slot-table.ts`'s `Map<number, SlotValue>`)
  where `SlotValue` is a union of the legacy structural kinds (style/
  color/keybind/transition/text_size/schema/row_template/other) *and* a
  new `.cell` kind wrapping `expr.CellValue`. `SlotTable.define`/`.override`
  validate and track dependency edges only for `.cell` values (structure +
  DAG, as before); every other kind is an opaque, unvalidated passthrough
  — `SlotTable.resolve` returns it via the new `Resolved.legacy` case,
  matching the TS reference's `stored.kind !== 'cell'` branch exactly.
  `types.SlotValue` gained `.cell` (additive) plus `clone`/`deinit`: `.cell`
  deep-clones/frees through `expr.CellValue`; every legacy kind is a
  shallow (borrowing) copy with a no-op `deinit`, consistent with how the
  rest of the render tree (`VNode`/`NodeProps`) has always treated these
  string/slice fields — nothing in this codebase deep-clones them today.
  `getMetrics().slot_count` now comes from the new `SlotTable.count()`
  (distinct slots across `values` ∪ `overrides`), not a legacy tally.
  **Consequence:** app DEFINEs (`origin = .app`) are now subject to the
  same reserved-slot-range check as every other DEFINE path (slot must be
  ≥ `slots.APP_SLOT_MIN` = 256) — previously the legacy `tree.slots` map
  had no such constraint, since it wasn't really "DEFINE" in the protocol
  sense, just a bag apps could put anything in.
  **Known gap, out of this task's file ownership:** `core/text_projection.zig`
  still reads `RenderTree.slots` (the pre-existing, now-permanently-empty
  legacy map on `RenderTree` itself — distinct from `ViewerCore.slots`) to
  resolve a scroll node's `row_template` schema link. Nothing writes to
  `RenderTree.slots` anymore, so that lookup always misses; this was
  already effectively dead code (no app or test ever defined a
  `row_template` slot), so there is no behavioral regression, but wiring
  scroll/row-template rendering to read through `ViewerCore.slots` instead
  is follow-up work for whoever owns `text_projection.zig`.
- **`NodeProps.states` and pointer/key event fields are additive.** Added
  `states: ?[]const []const u8` to `NodeProps` (app-set state keys,
  mirroring `props.states` in TS) and `pointer_down`/`pointer_up`/
  `pointer_move` variants plus `buttons`/`phase` fields to
  `InputEvent`/`InputKind` — the TS reference always had these; the Zig
  port hadn't caught up yet.
- **Word wrap counts Unicode codepoints**, not UTF-16 code units (the TS
  reference's `[...text].length`); for ASCII content (all current test
  apps) these agree.

## Render Path (phase 3, 2026-07-06)

Ported from the TypeScript native pixel viewer and ANSI viewer
(`../src/viewer/native/{font,raster,png,layout,viewer}.ts`,
`../src/viewer/ansi/viewer.ts`) and the inline-run text model
(`../src/core/text-runs.ts`):

- **`core/text_runs.zig`** — `textOf` (joins `NodeProps.runs` or falls back
  to `.content`), `sliceRuns` (maps a wrapped line's byte range back onto
  the runs covering it, splitting a run at the boundary), `hardLineOffsets`
  (newline-only line splits, used by the ANSI renderer). `types.zig` gained
  `TextRun` (`{text, color: ?ColorRef, weight, italic, decoration}`) and
  `ColorRef = union(enum){literal: []const u8, slot: u32}` — additive,
  mirroring the TS `TextRun.color: string | number` union explicitly
  instead of via runtime `typeof` (Zig has no such reflection). `runs` on
  `NodeProps` is additive; `content`-only nodes are unaffected.
  `text_projection.zig` and `layout.zig`'s text measurement both route
  through `textOf` now.
- **`viewer/font.zig`** — the embedded 5×7 bitmap font, **generated** from
  `../src/viewer/native/font.ts` by `tools/gen_font.mjs` (`npx tsx
  zig/tools/gen_font.mjs > zig/src/viewer/font.zig`); the glyph ink comes
  from actually calling the TS `glyph()` function, so bitmaps are
  byte-identical, while the *character list* is hand-maintained in the
  generator (font.ts doesn't export its glyph map for enumeration — see
  the script's header comment). Metrics (`ADVANCE`, `LINE_HEIGHT`,
  `ASCENT_PAD`, `BASE_SIZE`, `scaleFor`) match `layout.zig`'s existing
  (bitmap-free) copies of the same constants exactly, by construction.
- **`viewer/raster.zig`** — `Framebuffer`: allocator-backed RGBA8 buffer,
  clip-rect stack, source-over alpha blending (`blend`/`fillRect`/
  `strokeRect`), and `drawText` (bitmap glyph blit, synthetic bold via a
  1px-offset second pass, underline/strikethrough rules) — a direct port
  of `raster.ts`'s compositing math.
- **`viewer/png.zig`** — zero-dependency PNG encoder (IHDR/IDAT/IEND,
  filter-0 scanlines). **Not byte-identical to the TS encoder**: TS pipes
  scanlines through Node's `zlib.deflateSync` (a real LZ77 + Huffman
  compressor); reproducing its exact output would mean reimplementing
  zlib's compression heuristics. This encoder instead wraps scanlines in
  DEFLATE "stored" (uncompressed) blocks inside a minimal zlib stream —
  larger files, identical pixels, and (unlike a real compressor) trivially
  self-invertible, which is what `inflateStored` and the IDAT round-trip
  test check without a general-purpose inflate implementation. Verified
  interoperable with real PNG decoders (`file`, PIL) despite the
  non-standard-effort compression. Cross-implementation **pixel** parity
  with the TS PNGs (not raw-byte parity) is achievable by decoding both to
  RGBA and comparing — untested here.
- **`viewer/paint.zig`** — the paint pass: walks a tree already annotated
  with `computed_layout` (via `LayoutEngine.layout`) and paints
  background/border rects, wrapped/aligned text (per-run color/weight via
  `sliceRuns` for `runs`-nodes), input fields, separators, and image/canvas
  alt-text into a `Framebuffer`. Deterministic (checked by a
  render-twice-compare test and a golden-hash test on a small tree —
  update the hash by printing `std.hash.Wyhash.hash(0, fb.data)` and
  pasting the new value if font/layout/theme constants change).
  **Token-color fallback deviation**: TS node color/background/border
  props may be *either* a literal string or a numeric slot ref (resolved
  via runtime `typeof` through `SlotTable.resolveProp`); Zig's
  `NodeProps.color`/`.background`/`BorderStyle.color` are still plain
  `?[]const u8` (no slot-ref union wired for those fields — `template`/
  `style` on the same struct show the union pattern exists elsewhere, just
  not here yet), so this pass treats them as literal-or-absent. This
  matches TS's *observable* behavior on a literal string exactly (its
  fallback constants — `FALLBACK_TEXT`/`FALLBACK_BORDER`/etc. — are
  themselves plain constants, not token lookups, in the TS source too);
  only `TextRun.color`, `TokenSlot.surface` (top-level clear), and the
  input/separator token lookups that were *already* token-based in TS get
  real `SlotTable.resolve` calls here.
- **`viewer/ansi_render.zig`** — the ANSI terminal renderer, ported at the
  same fidelity level as `../src/viewer/ansi/viewer.ts`: a **simplified,
  non-flex layout** (row = equal-width split across children; column =
  `estimateNodeHeight`-based stacking), not the real `LayoutEngine` used by
  the framebuffer path — deliberately mirroring the TS ANSI viewer's own
  (lower-fidelity) box splitting rather than upgrading it. `TerminalBuffer`
  is a 2D grid of `{ch, style}` cells; styles are SGR sequences (24-bit
  `38;2;r;g;b` / `48;2;r;g;b`), diffed per line on render. Alpha values are
  flattened against the inherited background (`flattenAlpha`, terminals
  have no transparency) exactly as TS does. Named CSS colors (`red`,
  `blue`, …) are supported alongside hex/oklch/rgb, matching TS's local
  color table.
- **`viewer/viewer.zig`** wires all of this in: `RenderTarget.framebuffer`
  gets a real, lazily-(re)allocated `Framebuffer`, repainted on
  `ensureFramebuffer()` (gated by a `pixel_dirty` flag, separate from
  `metrics.dirty`, so `screenshot()` can repaint correctly regardless of
  whether `render()` was called first); `screenshot()` returns real PNG
  bytes for `.framebuffer` targets and grid-rendered ANSI text (via
  `ansi_render.renderTree`, cols/rows derived from `EnvInfo` the same way
  the TS `AnsiViewer` does: `min(120, width/8)` × `min(40, height/16)`)
  for every other target — replacing the old placeholder tree-dump
  `renderToAnsi`. `render()` for `.headless`/`.texture`/`.html` targets is
  unchanged (no-op).
- **`viewer/demo.zig`** (`zig build demo`) — builds a small counter-like
  tree (bordered/colored +/- buttons, bold title, separator) through the
  framebuffer target and writes a real PNG to `zig-out/demo.png` (override
  the path with a positional arg).

### Pixel-parity status vs. TypeScript

- **Font glyphs**: byte-identical (generated from the same source).
- **Layout math**: same formulas (flex distribution, wrap, justify/align),
  ported independently — not verified pixel-identical against TS PNGs.
- **PNG bytes**: not byte-identical (different DEFLATE strategy, see
  above); pixel-level (decoded RGBA) parity is untested.
- **Overall**: untested end-to-end against the TS native viewer's golden
  PNGs. The `zig build demo` output visually matches the TS demo's counter
  app layout (bold title, separator, bordered buttons) on inspection, but
  no automated cross-implementation comparison exists yet.

## Local State Architecture

The source-side `SourceState` (stub) mirrors the TypeScript implementation:
- App mutations go to pending state (coalesced)
- `flush()` bundles pending ops into protocol messages
- Published state tracks what has been sent to the viewer

The viewer already implements the viewer-side state model:
- `processMessage()` updates the render tree
- Dirty tracking to be added (currently processes eagerly)

## What Is Implemented

- All core types matching `src/core/types.ts`
- 24-byte v2 frame header encode/decode (magic, version 2, type, length,
  session, seq — byte-identical to the TS reference, verified against the
  golden-vector corpus in `../tests/golden/`)
- FrameReader for streaming frame parsing
- Full render tree operations
- Complete text projection engine
- Cell/subscription/theming model: slot registry, expression evaluator,
  SlotTable (DAG + compound values + themes + overrides), ViewerCore
  (SUBSCRIBE/UPDATE, input→cells, delivery policy)
- Flex layout engine with hit-testing
- Viewer struct with embeddable API, now wired to viewer_core + layout
- Inline text runs (`TextRun`/`ColorRef`), threaded through text
  projection, layout measurement, and both renderers
- Bitmap font (generated), RGBA framebuffer, zero-dependency PNG encoder
- Paint pass (framebuffer target): background/border/text/input/
  separator/image-alt painting, deterministic
- Grid-based ANSI renderer (`.ansi` and default targets):
  `screenshot()` returns real rendered text, not a tree dump
- Metrics collection
- SourceState stub interface

## What Is NOT Implemented (TODOs)

- **CBOR decode/encode**: Wire payload parsing (not needed for embeddable mode)
- **DEFINE → SlotTable unification**: app DEFINE messages still only
  populate the legacy `tree.slots` map, not `viewer_core.slots` (so
  per-node `color`/`background`/`border.color` can't yet come from an
  app-defined slot — see "Token-color fallback deviation" above)
- **SourceState implementation**: Pending/published state, flush, coalescing
- **Viewer dirty tracking for the tree/text-projection path**: still
  processes eagerly; only the new pixel framebuffer has its own
  `pixel_dirty` gate
- **GPU/wgpu rendering backend**: `RenderTarget.texture` is still a stub;
  deferred to the Zed-informed work (see `../specs/roadmap.md`)
- **Platform text shaping** (kerning, ligatures, non-Latin scripts,
  East-Asian width): out of scope for the bitmap font; deferred alongside GPU
- **Cross-implementation pixel parity**: no automated PNG-vs-PNG (decoded
  RGBA) comparison against the TS native viewer's goldens yet

## Reference

- TypeScript core types: `../src/core/types.ts`
- TypeScript source state: `../src/source/state.ts`
- TypeScript viewer state: `../src/viewer/state.ts`
- TypeScript viewer-core: `../src/viewer/viewer-core.ts`
- TypeScript slot/expr/color: `../src/core/slots.ts`, `../src/core/expr.ts`,
  `../src/core/slot-table.ts`, `../src/core/color.ts`
- TypeScript native layout: `../src/viewer/native/layout.ts`
- TypeScript native font/raster/png/viewer:
  `../src/viewer/native/{font,raster,png,viewer}.ts`
- TypeScript ANSI viewer: `../src/viewer/ansi/viewer.ts`
- TypeScript text runs: `../src/core/text-runs.ts`
- Property key enums: `../src/core/prop-keys.ts`
- Subscription/UPDATE normative semantics: `../specs/protocol.md` §6.0
