# Zig Viewport Library

**Status: Viewer substrate (cells, theming, layout) + render path
(framebuffer/PNG, ANSI, text runs) + draw lists for the Rust graphics layer
(`../gfx`) and desktop window (`../host`) + opt-in platform text shaping
(FreeType/HarfBuzz) + source-side local state (SourceState) + canonical CBOR wire encoding implemented**

## Overview

A native Zig implementation of the Viewport protocol. Includes both a viewer
(embeddable, direct-call) and a source-side library (`SourceState` — pending/
published state, flush/commit). The Zig viewer is the primary standalone
viewer target.

## Directory Structure

```
src/
  core/                     Shared types, wire format, tree ops, text projection
    types.zig               Core protocol types (VNode, RenderNode, RenderTree, etc.)
                              An element holds its own data, a shared look, and rare extras
    wire.zig                Wire format: 24-byte v2 frame header encode/decode, FrameReader
    tree.zig                Render tree operations (create, set root, patch, walk, find)
    text_projection.zig     Text projection engine (per-node-type rules)
    text_runs.zig            Inline-run text helpers: textOf, sliceRuns, hardLineOffsets
    slots.zig                Standard slot-space layout + cell/token/state registries
    color.zig                OKLCH color math, gamut mapping, WCAG2 contrast
    expr.zig                 Expression-cell evaluator ([opcode, ...args] over CellValue)
    slot_table.zig           SlotTable: DAG cells, compound states, themes, overrides
    cbor.zig                 RFC 8949 CBOR codec (cborg-compatible canonical subset)
    encoding.zig             Canonical [opcode, ...args] message codec (WireMessage)
    golden.zig               Golden-vector conformance tests (reads ../tests/golden/)
    golden_payloads.zig      Canonical CBOR payload conformance (reads ../tests/golden/payloads.json)
  source/                   Source-side local state
    controls.zig             Standard controls built from basic elements, styled through slots
    dropdown.zig, dialog.zig Popup controls, placed in their own layer
    collection.zig           Virtualized lists, shared columns, outlines
    actions.zig              Named commands shared by keys, buttons and agents
    navigation.zig           Pan and zoom for app-drawn areas
    source.zig               SourceState: pending + published state, deep-copy
                              ownership, flush()/commit()/discard() two-step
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
    constraints.zig          Size rules between elements: dependency graph, loop detection
    embedded.zig             Viewer for apps that own their window and GPU (no platform code)
    interaction.zig          Router: hit testing, focus, Tab order, keys, drags
    editor.zig, field.zig    Text editing state; caret, selection and scroll geometry
    paragraph.zig            Wrapping, clipping, "…" and shrinking for labels
    semantics.zig            Snapshot for accessibility and automation
    surface.zig              Drawing and named objects inside an app-drawn area
    faces.zig                Named text faces: user settings, then app, then viewer default
    shared_text.zig          TextStack over the Rust text engine (../text), via a C table
    text_stack.zig           TextStack interface: CanonicalStack (bitmap font, unchanged
                              behavior) + PlatformStack (FreeType+HarfBuzz, opt-in),
                              shaped-line cache, subpixel variants
    ft_hb.zig                Runtime-loaded (dlopen) bindings to system FreeType/HarfBuzz
    gpu/                     Draw lists for ../gfx, which owns the device
      scene.zig               Typed primitive scene (rects/glyphs, layers, clip rects)
      atlas.zig               Alpha-only glyph atlas, grown as glyphs are needed
      instances.zig           C layout of the instances the shaders read
      rect.wgsl, glyph.wgsl   Shaders, compiled by ../gfx
  main.zig                  Root module, re-exports all public symbols
  embedded_c.zig            The C interface (../include/viewport.h); build with `zig build c`
tools/
  gen_font.mjs              Regenerates viewer/font.zig from ../src/viewer/native/font.ts
```

## Building

```bash
zig build          # Build the library
zig build test     # Run unit tests
zig build run      # Run the example
zig build c        # The C libraries behind ../include/viewport.h
zig build demo     # Render a counter-like tree to zig-out/demo.png
```

Requires Zig 0.16 (I/O calls go through `src/core/platform.zig`; Linux builds link with LLD
because Zig's own linker rejects recent `crt1.o` files). Earlier: 0.15.2 (build API and unmanaged-ArrayList migration done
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
  Node color, background and border color are `types.ColorRef`: a literal or a slot, resolved with
  the element's states, as in the TS reference. Shadow color is still a literal.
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
  `renderToAnsi`. `render()` for `.headless`/`.html` targets is unchanged
  (no-op).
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

## GPU Draw Lists

`gpu/scene.zig` walks a laid-out tree like `paint.zig` does and shares its color and state resolution
(`paint.Ctx`, `paint.runPaint`), so the two cannot disagree on how a style resolves. It emits rects and
glyphs in layers, one per stacking context. `embedded.zig` turns a scene into the instance arrays that
`../gfx` (Rust, wgpu) uploads and draws with `rect.wgsl` and `glyph.wgsl`.

- **Clipping** travels with each instance and the shader discards outside it, so clip regions never
  split a draw call.
- **Atlas glyphs** use nearest sampling and are rasterized at the target resolution.
- **Alpha** in the target stays opaque, as in `raster.Framebuffer.blend()`.

The first GPU backend (wgpu-native bindings, a GLFW window, the `.texture` render target, `zig build
gpu-demo` and `zig build window`) was removed on 2026-12-23, replaced by `../gfx` and `../host`. Its
tests compared GPU and CPU pixels byte for byte; nothing does that for `../gfx` yet.

## Text Stack (platform text shaping, opt-in, 2026-07-07)

Implements `specs/design-decisions.md` → "Text metrics & shaping: hybrid
canonical/platform" and the architecture brief in
`specs/research/text-rendering-zed.org`: the embedded bitmap font
(`font.zig`) stays the default and the conformance basis forever; a viewer
may opt into FreeType + HarfBuzz for native-quality glyphs, and must declare
which stack is active via `EnvInfo.text_metrics` so apps/proxies know
whether their own canonical measurement matches viewer geometry.

### `TextStack` interface (`viewer/text_stack.zig`)

One vtable-of-function-pointers type (mirrors `Viewer.MessageHandler`'s
style, not a comptime generic, so layout/paint/scene code can hold a single
`*const TextStack` regardless of which concrete stack backs it):

```
TextStack
  .measureLine(text, opts)              -> LineMetrics{width, line_height}
  .shapeLine(allocator, text, opts)     -> []ShapedGlyph  (positioned, cluster-mapped)
  .rasterizeGlyph(allocator, glyph_id, opts, variant) -> RasterizedGlyph (alpha-only bitmap)
```

Two implementations:

- **`CanonicalStack`** wraps `font.zig`/`layout.zig`'s pre-existing
  module-level functions (`textWidth`, `wrapTextWithOffsets`, `scaleFor`,
  `LINE_HEIGHT`, `font.glyph`) with **zero behavior change** — every
  existing call site that used those functions directly still does, byte
  for byte; `CanonicalStack` is an alternate entry point for callers that
  want to go through the `TextStack` interface (new code, tests), not a
  reimplementation. `glyph_id` is just the Unicode scalar value, so
  `shapeLine`/`rasterizeGlyph` agree on identity without a lookup table.
  Stateless; `text_stack.canonical()` returns a shared singleton instance.
- **`PlatformStack`** shapes via HarfBuzz and rasterizes via FreeType,
  bound together through `hb-ft.h`'s `hb_ft_font_create_referenced` (an
  `hb_font_t` wired straight to an `FT_Face` — no hand-rolled
  `hb_font_funcs_t` callback table needed). One `FT_Face`/`hb_font_t` pair,
  resized in place per request via `FT_Set_Pixel_Sizes` (this viewer has no
  concurrency to speak of — see the general concurrency notes elsewhere in
  this file — so one face suffices instead of a pool keyed by size).

### dlopen bindings (`viewer/ft_hb.zig`)

Two choices, applied to both libraries:

1. **Types via `@cImport`** of the real system headers (`ft2build.h` +
   `freetype/freetype.h`, `hb.h` + `hb-ft.h`) — correct struct layouts for
   free (`FT_GlyphSlotRec`'s bitmap/bearing fields, `hb_glyph_info_t`/
   `hb_glyph_position_t`). They are *not* vendored:
   `build.zig`'s `discoverIncludePath`
   resolves them from `VIEWPORT_FREETYPE_INCLUDE`/`VIEWPORT_HARFBUZZ_INCLUDE`
   env vars first, then common system locations
   (`/usr/include/freetype2`, `/usr/include/harfbuzz`, ...). A system with
   neither dev package installed can't compile this file — same constraint
   every other `@cImport`-based binding in this codebase has.
2. **Functions via `std.DynLib`** (runtime dlopen), not linked at build
   time — `zig build`/`zig build test` never depend on
   `libfreetype.so.6`/`libharfbuzz.so.0` existing. Only constructing a
   `PlatformStack` does, and unavailability is an
   ordinary error: `Freetype.load()`/`Harfbuzz.load()` return
   `error.LibraryNotFound`/`error.MissingSymbol`, never a crash. FT/HB
   symbol names follow no single case rule, so `ft_hb.zig` uses an explicit
   `symbol_names` table (field name -> C symbol) per library.

Sonames are the system-conventional ones (`libfreetype.so.6`,
`libharfbuzz.so.0`), resolved via the normal runtime linker search path
(`std.DynLib.open` consults `LD_LIBRARY_PATH`/`ld.so.cache`/`DT_RUNPATH`) —
no absolute path hardcoded.

### Font discovery

`PlatformStack.init(allocator, font_path_override)` resolves a font file in
this order: `font_path_override` (if given and it exists) → `VIEWPORT_FONT`
env var (if set and it exists) → a default search list (DejaVu Sans,
Liberation Sans, Noto Sans, at their common Linux distro paths) → 
`error.FontNotFound`. `VIEWPORT_FONT` is what lets this sandbox's Guix
recipe (below) point at a Guix-native font without touching any code.

### Shaped-line cache

Keyed by `(content, font-size, bold, italic)` — an exact-match key over
owned copies (the map key's `content` is a dupe, not a borrow of the
caller's string, since callers commonly pass arena-scoped or transient
slices). **Invalidated never**: every entry is immutable once shaped (the
same input always shapes to the same output for a fixed font+size+style —
nothing to invalidate). **Growth: unbounded**, not LRU — chosen because the
expected working set (every distinct line of text visible across an app's
lifetime) is small at TUI scale, and an LRU would need every `measureLine`/
`shapeLine` call site to thread a recency signal through for an
eviction concern that doesn't matter at this scale. `LineCache.reset()`
is an escape hatch for a host that wants to reclaim memory periodically
(e.g. after a very long session with unique streaming text) — nothing in
this codebase calls it today. `measureLine` on the platform stack reuses
`shapeLine` under the hood (summing glyph advances), so repeated
measurement of the same line after the first shape is a cache hit, not a
re-shape.

### Subpixel variants

`text_stack.SubpixelVariant` quantizes a glyph's fractional pen-position
x-offset to one of 4 steps (0, ¼, ½, ¾ px — `forX(x)` does the
quantization). The canonical stack only ever rasterizes `.none`: the
embedded bitmap font has no antialiasing to vary by fractional position, so
a subpixel offset would be indistinguishable from `.none` — pinning it
avoids wasting atlas slots on identical bitmaps. The platform stack applies
the offset via `FT_Set_Transform` (a pure horizontal translation in 26.6
fixed point) immediately before `FT_Load_Glyph`/`FT_Render_Glyph`, then
clears the transform — this shifts *only* the rendered phase, not the
shaped advance (which already came from HarfBuzz and is unaffected).

`gpu/atlas.zig`'s `Key.variant: u8` byte (present since GPU phase 4,
previously always `0`) now carries a real `SubpixelVariant` value for
platform glyphs via the new `Key.forGlyphId(glyph_id, variant)` constructor
— distinguished from `Key.make`'s codepoint keys by a `len = 5` sentinel
(one more than any single UTF-8 codepoint's byte length can produce), so
the two key spaces never collide even if a glyph id happens to numerically
match a codepoint. `Atlas.insertGlyph` (new) grows the atlas dynamically
(realloc + shift, height-only growth) as new `(glyph_id, variant)` pairs are
encountered — unlike `Atlas.build`'s upfront pack of the whole static ASCII
set — and is idempotent, so re-"inserting" an already-cached glyph every
frame (the common case) is a hash lookup, not a re-blit.

### Wiring: `Viewer.setTextStack`

```zig
try viewer.setTextStack(.platform, null); // null = default font discovery
// ... or: try viewer.setTextStack(.platform, "/path/to/font.ttf");
try viewer.setTextStack(.canonical, null); // back to the default, always succeeds
```

- **`LayoutEngine.text_stack: ?*const TextStack`** (new field, default
  `null`): `measure()`'s `.text`/`.input` branches check it and call
  `measureTextBlockWithStack`/`stack.measureLine` instead of
  `measureTextBlock`/`textWidth` when set — `null` means the exact
  pre-existing canonical call, unchanged. Word-wrap itself (which
  characters land on which line) still always uses the canonical
  monospace-column approximation in both modes — only the *measured width*
  of each already-wrapped line differs; see "Deferred" above for the
  full-platform-rewrap follow-up this defers.
- **CPU paint (`paint.zig`)**: `paint.Ctx.text_stack` (new field);
  `paint()` is unchanged (`paintWithStack(..., null)`), `paintWithStack()`
  is the stack-aware entry point `Viewer.ensureFramebuffer` now calls.
  `paintText` branches per-run/per-line to `drawTextThroughStack` (shape +
  rasterize + `Framebuffer.drawGlyphBitmap`, the new alpha-bitmap blit
  helper — the platform-mode counterpart to `drawText`'s ink-pixel blit)
  when a stack is set.
- **GPU scene (`gpu/scene.zig`)**: `Builder.text_stack` (new field);
  `buildSceneWithStack` takes a mutable `*Atlas`, because
  `buildGlyphRunPlatform` shapes, rasterizes and inserts glyphs as it emits
  each `GlyphPrimitive`. The atlas counts revisions, and `../gfx` uploads it
  again when the revision changes.
- **`EnvInfo.text_metrics: ?core.types.TextMetrics`** (new, additive field
  — mirrors the TS reference's `EnvInfo.textMetrics`): `null`/absent means
  canonical, matching pre-existing wire behavior for any viewer/message
  that never sets it. `Viewer.textMetrics()` reports which stack is
  active; `Viewer.envInfoWithTextMetrics()` returns `self.env` (or a
  default) with `text_metrics` filled in.
- **Error surface**: `setTextStack(.platform)` returns
  `error.PlatformUnavailable` (added to `ViewerError`) on dlopen/font
  failure. The
  viewer keeps whatever stack it already had, and a later
  `setTextStack(.platform)` call (e.g. after the caller sets
  `VIEWPORT_FONT`) may succeed.

### Tests

- **Canonical goldens are untouched.** `CanonicalStack`/`measureTextBlockWithStack`/
  the `text_stack == null` branches in layout/paint/scene are additional
  code paths, not replacements — every pre-existing call site keeps calling
  the original functions when no stack is set, and the full existing test
  suite (including `paint.zig`'s "paint golden hash" byte-checksum test and
  `viewer/golden_pixels.zig`'s cross-implementation RGBA comparison) passes
  unchanged.
- **Platform tests skip cleanly when unavailable**: every `PlatformStack`-
  dependent test calls `PlatformStack.init` (or `Viewer.setTextStack(.platform, ...)`)
  and returns `error.SkipZigTest` on failure. No golden-hash assertions on platform output (by
  design — antialiased glyph bitmaps are font/FreeType-version/hinting-
  dependent, not meant to be byte-reproducible across machines); instead:
  shaping produces monotonic non-negative advances, the shaped-line cache's
  `count()` proves a repeat shape is a hit not a re-shape, the atlas gets
  distinct regions per subpixel variant, a platform-mode paint smoke test
  asserts nonzero summed coverage in the framebuffer after rendering real
  text, and an `EnvInfo` test asserts `text_metrics` reports correctly in
  both modes.

### Running platform-shaping tests locally (this sandbox)

This sandbox's Zig
toolchain is Guix (glibc 2.41); the system's `/usr/lib/libfreetype.so.6`/
`libharfbuzz.so.0` are Arch (glibc 2.43). `zig build test` **always
passes** either way — without a working FT/HB + font combination, every
`PlatformStack`-dependent test reports `error.SkipZigTest` rather than
crashing (confirmed: plain `zig build test` here compiles against the
system headers fine, since `@cImport` only needs the headers, but
`PlatformStack.init`'s dlopen fails cleanly at runtime). To actually
*execute* the platform-shaping tests (not skip them), get Guix-native
FreeType, HarfBuzz, and a font, and point both the compiler's include
search and the runtime linker at them:

```sh
FT=$(guix build freetype | tail -1)
HB=$(guix build harfbuzz | tail -1)
FONT_DIR=$(guix build font-dejavu | tail -1)
GCC_LIB=$(guix build gcc-toolchain | grep -v -e -debug -e -static | tail -1)/lib   # the main output has libgcc_s.so.1

VIEWPORT_FREETYPE_INCLUDE="$FT/include/freetype2" \
VIEWPORT_HARFBUZZ_INCLUDE="$HB/include/harfbuzz" \
LD_LIBRARY_PATH="$GCC_LIB:$FT/lib:$HB/lib" \
VIEWPORT_FONT="$FONT_DIR/share/fonts/truetype/DejaVuSans.ttf" \
  zig build test
```

A normal
single-glibc Linux system needs none of this — plain `zig build test` there
should exercise the platform path directly as long as `libfreetype.so.6`/
`libharfbuzz.so.0` and a font are installed.

## Canonical CBOR Encoding (2026-07-07)

Zig now speaks the full v2 wire format: `core/cbor.zig` (RFC 8949 CBOR
subset) + `core/encoding.zig` (the `[opcode, ...args]` canonical message
codec, mirroring `../src/protocol/encoding.ts`'s `CanonicalBackend`).
Verified byte-for-byte against the shared cross-language corpus
(`../tests/golden/payloads.json`) by `core/golden_payloads.zig`. This closes
the "CBOR unimplemented" gap noted throughout this file's older sections
below (those notes are left as historical record of what changed).

- **`core/cbor.zig`**: a generic `Value` tagged union (uint/negint/float/
  bytes/string/array/map/bool/null) plus `encodeValue`/`decodeValue`. Not a
  general-purpose CBOR library — implements exactly the subset the
  protocol uses, encoded to match `cborg`'s default `encode()` byte-for-
  byte (the cross-language contract): **canonical map-key sorting** (major
  type, then numeric value for uint/negint or (encoded-byte-length, then
  bytewise lexical) for strings — verified against `cborg`'s `mapSorter`/
  `compareTokens` source) and **smallest-exact-width float encoding**
  (float16, else float32, else float64 — whichever is the first to
  round-trip the value bit-for-bit, matching `cborg`'s `encodeFloat` with
  its default `float64: false`). `Value.num(f64)` is the constructor for
  any plain-`number`-typed field (mirrors `is.js`'s `Number.isInteger &&
  Number.isSafeInteger` classification: an integer-valued, safely-sized
  float encodes as uint/negint, not a float token) — used everywhere a
  NodeProps/EnvInfo/etc. numeric field is encoded, since the TS reference
  types every such field as plain `number` with no int/float distinction
  of its own.
- **`core/encoding.zig`**: `WireMessage` — **not** `types.ProtocolMessage`.
  `types.ProtocolMessage` (consumed by `viewer/viewer.zig`'s
  `processMessage` via an exhaustive switch) has no ERROR/UPDATE variant;
  widening it would break that exhaustive switch, and `viewer/` was out of
  this work's file-ownership scope. `WireMessage` is this module's own
  superset — every `ProtocolMessage` variant plus `.error_msg` and
  `.update` — covering all 11 opcodes from `specs/protocol.md` §1.4.
  `WireMessage.asProtocolMessage()` converts the 8 shared variants for
  callers that need a `ProtocolMessage` (returns `null` for
  `.error_msg`/`.update`); `.fromProtocolMessage()` goes the other way.
  `encodeMessage`/`decodeMessage` handle the CBOR payload; `encodeWireFrame`/
  `decodeWireFrame` layer the 24-byte header on via `wire.zig`.
- **`NodeKey`/`PatchKey`/`InputKey`/`SchemaKey`/`SlotKey`/`EnvKey`**: local
  `struct { pub const FOO: i64 = n; }` groups inside `encoding.zig` mirror
  `../src/core/prop-keys.ts`'s enums exactly (same integer values — the
  authoritative cross-language mapping). `EnvKey` includes `TEXT_METRICS = 13`
  (`../../../specs/protocol.md` §1.4, adopted 2026-07-07 alongside this
  work) — `types.EnvInfo` gained a matching `text_metrics: ?TextMetrics`
  field (additive) plus a handful of other previously-missing `EnvInfo`
  fields (`size_unit`, `physical_width_mm`, `physical_height_mm`) that the
  TS reference already had.
- **Unknown-integer-key passthrough** (`specs/protocol.md` §1.4): a
  NodeKey/PatchKey integer this build doesn't recognize (a field added by
  a later protocol revision) survives decode → re-encode exactly. Storage:
  additive `NodeProps.unknown_props: ?[]const UnknownProp` where
  `UnknownProp{key: u32, raw: []const u8}` holds the *still-CBOR-encoded*
  bytes for that one value (opaque to this build) — re-decoded into a
  `cbor.Value` and spliced back at its original key on re-encode. This
  differs from the TS reference's approach (which stashes a fully-decoded
  JS value under a reserved `` `$unknown:<n>` `` prop name, since
  `NodeProps` there is an open string-keyed bag) because `types.NodeProps`
  is a closed Zig struct with no open extension point — a typed side-list
  is the natural equivalent. Tested with a hand-crafted CBOR buffer
  containing an unregistered NodeKey (`golden_payloads.zig`).
- **`types.zig` additive changes**: `ErrorMessage`, `UpdateMessage` +
  `CellUpdateWire`/`AttachEntryWire` (wire-shaped mirrors of
  `viewer/viewer_core.zig`'s richer `CellUpdate`/`AttachEntry` — kept in
  `core/` so it stays free of any `viewer/`-layer import, same rationale
  as the pre-existing `SubscribeMessage`/`CellSubscription`), `TextMetrics`
  enum, several new `EnvInfo` fields, `NodeProps.unknown_props` +
  `UnknownProp`, and `DataMessage.row_keys: ?[]const []const u8` (see
  below). `types.ProtocolMessage` itself was **not** widened (see
  `WireMessage` above).
- **DATA dict-rows**: the wire format's DATA row is either a positional
  array or a string-keyed dict (`../../../src/core/types.ts`'s
  `DataMessage.row: unknown[] | Record<string, unknown>`); `types.DataRow`
  (`[]DataValue`, shared with `RenderTree.data_rows` elsewhere in this
  codebase) has no way to carry field names. Fixed additively:
  `DataMessage.row_keys: ?[]const []const u8 = null` — when present, a
  dict row, positionally paired with `row` (`row_keys[i]` names `row[i]`);
  null means an ordinary positional row.
- **`CellSubscription.coalesce` round-trip gap (documented, not fixed)**:
  `types.CellSubscription.coalesce` is a plain `CoalesceMode` (not
  `?CoalesceMode`) because `viewer/viewer_core.zig` and `viewer/viewer.zig`
  — both out of this work's file-ownership scope — compare it directly
  with `== .latest` and would fail to build against an optional. This
  means the codec cannot distinguish "coalesce omitted on the wire" from
  "explicitly `'latest'`": both decode to `.latest`, and encode always
  emits it explicitly. Exercised by one golden vector
  (`subscribe-with-policy`'s first subscription, slot 130): a *semantic*
  round-trip (decoded value is correct) but not a *byte-exact* one for
  that one field. `golden_payloads.zig` tests this explicitly rather than
  silently skipping it.
- **Float-precision gap (documented, not fixed)**: several `NodeProps`
  fields (`opacity`, `gap`, spacing, etc.) are pre-existing `?f32`, while
  the wire format carries full f64 precision (JS has only one `number`
  type). A value like `opacity: 0.9` has no exact `f32` representation, so
  it round-trips through this codec as the float32 approximation of 0.9
  (still cborg-canonical — smallest width that round-trips the *f32*
  value exactly) rather than the golden vector's f64-precision bytes.
  Exercised by the `tree-nested-styled` golden vector's `opacity: 0.9`
  field — the one byte range excluded from that vector's exact-encode
  assertions, with a dedicated test quantifying that this is the only
  affected field and bounding the discrepancy. Widening the affected
  fields to `f64` would fix this but touches shared pre-existing types
  more broadly than this task's scope covered.
- **Golden verification** (`core/golden_payloads.zig`): for each of the 14
  vectors in `../tests/golden/payloads.json`, (a) builds a `WireMessage`
  from the vector's JSON `message` (a generic `std.json.Value` walk,
  `jsonToWireMessage` — not per-message typed JSON structs, since the
  shapes here are too varied for one narrow struct the way
  `viewer/golden_pixels.zig`'s scene JSON is) and asserts the encoded
  bytes match the golden hex exactly; (b) decodes the golden hex and
  asserts the *re-encoded* bytes still match exactly. All 14 vectors pass
  both directions except the two documented exceptions above (each tested
  with its own narrow, explicit assertion rather than being silently
  skipped).

## Local State Architecture

### Source-side: `SourceState` (`src/source/source.zig`)

Implements the *intended* pending/published local-state model — not a port
of the TypeScript `SourceState` (`../src/source/state.ts`), which has several
confirmed bugs (`../specs/roadmap.md` §4, "SourceState" bullets). This is a
from-scratch implementation of what that model is supposed to do, with every
one of those bugs deliberately not reproduced.

**API surface**: `setTree(root)`, `patch(ops)`, `defineSlot(slot, value)`,
`defineSchema(slot, columns)`, `emitData(schema_slot, row)`,
`subscribe(subs)`, `unsubscribe(slots)` accumulate into pending state.
`flush(allocator) ![]ProtocolMessage` builds messages from pending state.
`commit() !void` advances published state from pending, bumps `seq`, and
resets pending. `discard()` abandons pending without publishing. `hasPending()`,
`getPendingSnapshot()`, `getPublished()` are read-only introspection.

**Flush/commit two-step**: `flush()` does NOT clear pending or advance
published state — it only builds `[]ProtocolMessage` referencing data still
owned by the pending arena. The caller sends those messages over its
transport and only calls `commit()` once the send has actually succeeded.
If the send fails, the caller just doesn't call `commit()`: pending is
untouched, and calling `flush()` again reproduces the identical messages
(patches, data rows, everything) for a retry. `discard()` exists for the
caller that wants to give up on a pending window without retrying, so that
case is explicit in caller code rather than silently indistinguishable from
a successful commit. This is the fix for the TS bug where `flush()` mutates
published state and destroys pending *before* the transport send, with no
error path.

**Ownership / deep-copy**: pending and published state each own an arena
allocator (`std.heap.ArenaAllocator`). Every `VNode`/`PatchOp`/`SlotValue`/
`SchemaColumn`/`CellSubscription`/data row handed to `SourceState` is
deep-copied into the relevant arena before being stored, so the caller's
original values can be freed or mutated immediately after the call returns,
and later app-side mutation of what was passed in can never retroactively
change what `flush()` emits (verified by dedicated tests). This follows
`slot_table.zig`'s existing "the table deep-clones what it stores"
precedent rather than the render-tree convention of borrowing string/slice
data, because unlike a `RenderTree` (transient, viewer-owned, rebuilt from
each incoming message) `SourceState`'s pending buffer must outlive and be
independent of whatever the app does with its own local variables between
calls. A **gotcha hit during development**: `PendingState`/`PublishedState`
originally used `std.AutoHashMap` (managed) initialized with
`arena.allocator()` — but `ArenaAllocator.allocator()` returns an `Allocator`
value pointing at the arena's *address at that moment*, and since
`PendingState.init()` returns by value into a `SourceState` field (a move),
the captured `Allocator` ended up pointing at a dead stack temporary,
producing a real segfault in testing. Fixed by switching to
`std.AutoHashMapUnmanaged`, which never stores an `Allocator` value — only
takes one as a fresh parameter at each `.put()` call.

**Coalescing rules** (deliberately different from the TS reference's
per-target `Map`, which reorders and drops data): patches are an ordered
`ArrayList`. A pure `set` op (only `.set` populated, no structural fields)
merges into the most recent pending op for the *same target* only when that
prior op is itself a pure `set` (field-level last-write-wins, mirroring the
TS `{...mergeable.set, ...op.set}` spread via `mergeNodeProps`'s
`inline for` over `NodeProps`' fields). Structural ops
(`children_insert`/`children_remove`/`children_move`/`remove`/`replace`)
are always appended in order and never merged — and merging a pure `set`
into an existing pure `set` never changes that op's position in the list,
so ops on *other* targets interleaved between them keep their original
relative order too.

**seq**: one `u64` field on `SourceState`, incremented exactly once per
successful `commit()`. This is the value the caller is expected to stamp on
the outgoing frame header's `seq` field — `SourceState` doesn't touch wire
encoding, but this is the single coherent counter the TS reference was
missing (it has three unrelated seq-like counters and never actually wires
`published.seq` onto anything sent).

**Data rows and schema redefinition**: `emitData()` stamps each pending row
with a *snapshot* of whatever schema (pending, else published) is in effect
for its `schema_slot` at the moment `emitData()` is called — not resolved
lazily against the schema map at flush time. This stops a same-window
`defineSchema()` call from retroactively changing how already-queued rows
should be interpreted (see the dedicated test: two rows emitted between two
different `defineSchema` calls for the same slot each keep their own schema
snapshot, even though only the final schema is what actually gets sent as
the SCHEMA message).

**Time model**: no timers, matching the rest of this Zig port — `flush()`/
`commit()` are called explicitly by the caller whenever it decides to
flush. Auto/idle/immediate flush *policy* (the TS reference's `flush.ts`
helpers) is the caller's job, not `SourceState`'s.

**Deviations from the TypeScript reference** — every TS-bug bullet from
`../specs/roadmap.md` §4 handled here, with the fix:
- Per-target coalescing reordering ops across targets on flush — fixed by
  the ordered-`ArrayList` + in-place merge design above (merging never
  moves an op's position).
- A pure-`set` patch after a structural patch on the same target erasing
  the structural op — fixed: `isPureSet()` gates which prior ops are
  eligible to merge into, so a `set` following a structural op for the same
  target is appended as its own new op instead of overwriting it.
- `flush()` committing published state and destroying pending before the
  transport send, with no error path — fixed by the explicit flush/commit/
  discard two-step above.
- Redefining a schema in the same pending window corrupting earlier-emitted
  DATA rows — fixed by the per-row schema snapshot above.
- Three unrelated seq counters, with `published.seq` never reaching the
  wire — fixed by the single `seq` field described above.
- Pending/published holding app objects by reference (so a later app
  mutation silently changes what flushes) — fixed by the arena-backed
  deep-copy described above.

**Tests** (in `src/source/source.zig`, `zig build test`): empty flush;
setTree→flush→commit publishing the tree and bumping seq while pending
stays intact until commit; discard abandoning pending; a failed send
retried via a second `flush()` before commit; patch-after-setTree
preserved vs. patch-before-setTree dropped; multiple structural ops on one
target preserving order; per-target coalescing not reordering across
targets; a pure set after a structural op on the same target not erasing
it; a pure set merging into a prior pure set; `defineSlot` last-write-wins;
schema redefinition not corrupting earlier DATA rows (checks both the
per-row snapshot and the final SCHEMA message); data rows never coalesced;
subscribe/unsubscribe clearing each other; two deep-copy tests (mutating
the caller's `VNode`/`PatchOp` after handing it to `SourceState` does not
affect what's stored); `reset()`; `commit()` as a no-op with nothing
pending; and a full-surface test asserting the documented flush message
order (`DEFINE, SCHEMA, SUBSCRIBE, TREE, PATCH, DATA`).

### Viewer-side

The viewer already implements the viewer-side state model:
- `processMessage()` updates the render tree
- Dirty tracking to be added (currently processes eagerly)

## What Is Implemented

- All core types matching `src/core/types.ts`
- 24-byte v2 frame header encode/decode (magic, version 2, type, length,
  session, seq — byte-identical to the TS reference, verified against the
  golden-vector corpus in `../tests/golden/`)
- FrameReader for streaming frame parsing
- Canonical CBOR wire encoding (`core/cbor.zig` + `core/encoding.zig`):
  full `[opcode, ...args]` message codec for all 11 opcodes, verified
  byte-for-byte against `../tests/golden/payloads.json` — see the
  "Canonical CBOR Encoding" section above for the two documented,
  narrow exceptions (subscription coalesce omission, opacity f32
  precision)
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
- Draw lists for the Rust graphics layer (`gpu/`, `embedded.zig`)
- Metrics collection
- SourceState (pending + published state, flush/commit/discard)

## What Is NOT Implemented (TODOs)

- **Viewer emission of `.error_msg`/`.update` as wire frames**:
  `Viewer.processFrame` (2026-07-07) consumes app→viewer wire frames
  end-to-end (`decodeWireFrame` → `asProtocolMessage` →
  `processMessage`, with decoded-message memory in a viewer-owned
  `wire_arena`; ERROR/UPDATE frames are rejected with
  `error.UnsupportedWireMessage` since a viewer emits those rather than
  consumes them) — but the emission direction (draining
  `pending_cell_updates`/`pending_cell_errors` into encoded UPDATE/ERROR
  frames for a transport) is still the embedder's job by hand
- **Viewer dirty tracking for the tree/text-projection path**: still
  processes eagerly; only the pixel framebuffer has its own dirty gate
- **Byte comparison of CPU and GPU output** for `../gfx`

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
- Canonical encoding: `../src/protocol/encoding.ts`, `../specs/protocol.md` §1.4
- Canonical CBOR payload corpus: `../tests/golden/payloads.json`
