# Zig Viewport Library

**Status: Viewer substrate (cells, theming, layout) + render path
(framebuffer/PNG, ANSI, text runs) + headless GPU render path (wgpu-native) +
windowed surface (GLFW + wgpu, real on-screen window) + opt-in platform
text shaping (FreeType/HarfBuzz) + source-side local state (SourceState) +
canonical CBOR wire encoding implemented**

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
    gpu/                     Headless GPU render path (phase 4, 2026-07-07)
      scene.zig               Typed primitive scene (rects/glyphs, layers, clip rects)
      atlas.zig               Alpha-only glyph atlas, shelf-packed from font.zig +
                               dynamically grown for platform-shaping glyphs
      wgpu_native.zig         Runtime-loaded (dlopen) bindings to vendored wgpu-native
      wgpu_renderer.zig       Instance/adapter/device → 2 pipelines → offscreen texture → readback
      demo.zig                `zig build gpu-demo` — same demo tree, rendered via wgpu
    window/                 Windowed surface (phase 5, 2026-07-07)
      glfw.zig                Runtime-loaded (dlopen) bindings to libglfw.so.3
      window_viewer.zig       WindowRenderer: GLFW window + wgpu surface + swapchain
      demo.zig                `zig build window` — interactive windowed counter demo
  main.zig                  Root module, re-exports all public symbols
  embedded_c.zig            The C interface (../include/viewport.h); build with `zig build c`
tools/
  gen_font.mjs              Regenerates viewer/font.zig from ../src/viewer/native/font.ts
vendor/
  wgpu-native/              Vendored wgpu-native headers (committed) + .so (gitignored, fetch.sh)
```

## Building

```bash
zig build          # Build the library
zig build test     # Run unit tests
zig build run      # Run the example
zig build demo     # Render a counter-like tree to zig-out/demo.png
zig build gpu-demo # Render the same tree via the wgpu (GPU) path to zig-out/gpu-demo.png
zig build window   # Open a real on-screen window (interactive counter demo)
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
  (no-op). `RenderTarget.texture` is now wired to the headless GPU path
  (`ensureGpuFramebuffer`) — see the GPU section's "`Viewer` integration"
  below for the full API.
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

## GPU Render Path (phase 4, 2026-07-07)

A headless wgpu-native backend, informed by the Zed/GPUI research notes
(`../specs/research/text-rendering-zed.org`): typed scene → glyph atlas →
two instanced-draw pipelines → offscreen texture → CPU readback. No window,
surface, or platform text shaping — see "Deferred" below.

### Architecture

```
RenderNode tree (laid out)
        │  scene.buildScene()  — same paint.Ctx resolution as paint.zig,
        │                        same tree-walk order, reuses paint.runPaint
        ▼
gpu/scene.Scene                  — one Layer per stacking context (today:
  layers: [Layer]                 always exactly one — see below), each
    rects:   [RectPrimitive]      holding rects then glyphs (GPUI's
    glyphs:  [GlyphPrimitive]     shadows→rects→glyphs→icons→images order,
                                  minus primitive kinds Viewport lacks)
        │
        │  wgpu_renderer.Renderer.render()
        ▼
2 instanced draws per layer (rect pipeline, glyph pipeline)
  → offscreen RGBA8Unorm texture → copyTextureToBuffer → map → readback
```

- **`gpu/scene.zig`**: `RectPrimitive` (solid-color quad; `corner_radius`
  is a stub field for future SDF rounded corners, per GPUI's precedent —
  unused by the shader today) and `GlyphPrimitive` (destination quad +
  atlas UV + color). `buildScene` walks the tree exactly like
  `paint.paintNode` does — same `switch` on `node_type`, same
  scroll-node-pushes-a-clip-rect behavior — and reuses `paint.Ctx`
  (exposed `pub` from `paint.zig` for this purpose) plus `paint.runPaint`
  for per-run text styling, so the CPU and GPU passes cannot disagree on
  *how* a color/state resolves, only on where the result goes.
- **One-layer safety argument**: Viewport's layout is flex-only — siblings
  never overlap — so "all rects, then all glyphs, in tree order" (what one
  `Layer` gives you) paints identically to interleaving them per node the
  way `paintNode` does. A future absolute/overlay positioning feature would
  need multiple `Layer`s (one per stacking context) to keep that
  guarantee; the type already supports a `Scene` with several layers, only
  `buildScene` currently ever produces one.
- **Clipping**: each primitive carries the pixel-space clip rect active
  when it was emitted (`ClipRect`, intersected the same way
  `raster.Framebuffer`'s clip stack is). Rather than changing GPU scissor
  state per primitive (which would force one draw call per distinct clip
  rect), the clip rect rides along as a per-instance attribute and the
  fragment shader `discard`s outside it — preserving "one instanced draw
  call per primitive type" per layer regardless of how many different
  clip regions are in play.
- **`gpu/atlas.zig`**: alpha-only (R8) texture, shelf/row bin-packed from
  every printable-ASCII character `font.hasGlyph` covers, plus one shared
  region for the fallback glyph. The packer (`ShelfPacker`) is generic over
  item size — today every glyph is the same `GLYPH_W x GLYPH_H` cell, so it
  degenerates to a grid, but nothing assumes uniform size. The lookup
  `Key` carries a `variant: u8` byte, always `0` today — reserved for the
  platform-shaping follow-up's subpixel-offset rasterization variants (up
  to 16 per glyph, per the Zed research notes), so that lands as a key-space
  change, not an atlas-format change.
- **Why one glyph *quad* per character, not one quad per ink pixel**:
  `raster.zig`'s CPU `drawText` blits each 5×7 grid's ink pixels as
  individual `scale × scale` filled squares. The GPU path instead emits one
  textured quad per glyph, sized to the full `GLYPH_W*scale x
  GLYPH_H*scale` cell, and lets **nearest-neighbor** texture sampling do the
  upscaling — which reproduces the identical blocky look, because nearest-
  sampling a low-res bitmap stretched by an integer factor *is* "repeat
  each source pixel into a scale×scale block". This is why the sampler is
  configured `Nearest`/`Nearest`/`Nearest`, not for aesthetics but for
  pixel parity (see the parity test below).
- **`gpu/wgpu_native.zig`**: types come from `@cImport`-ing the vendored C
  headers (`vendor/wgpu-native/include/`) — correct struct layouts for
  free, since WebGPU's descriptors are numerous and deeply nested and
  hand-transcribing them risks silent ABI bugs. Functions are **not**
  linked at build time, though: `Api.load()` resolves every function
  pointer at runtime via `std.DynLib` (`dlopen`), keyed by name
  (`"wgpu" ++ TitleCase(field_name)`). This is why `zig build`/`zig build
  test` never depend on `vendor/wgpu-native/lib/` existing — only
  *running* a GPU test or `gpu-demo` does, and both treat a missing
  library exactly like a missing GPU adapter (see below).
- **`gpu/wgpu_renderer.zig`**: `Renderer.init` creates an instance (with
  `InstanceExtras.backends = Primary` (since 2026-12-23: the OpenGL backend panics with
  current Mesa; it was `Primary | Secondary`, i.e. "try every backend
  wgpu-native knows about"), synchronously requests an adapter and device
  (native backends resolve these callback-based APIs inline — no real
  async I/O to wait on, see `wgpu_native.requestAdapterSync` /
  `requestDeviceSync`), builds the glyph atlas texture + sampler once, and
  compiles two WGSL pipelines (rect, glyph) sharing a `group(0)` uniform
  (viewport size, for pixel→NDC conversion in the vertex shader); the glyph
  pipeline adds a `group(1)` texture+sampler bind group. Both pipelines
  generate their quad's 6 vertices procedurally from `@builtin(vertex_index)`
  in a function-local `var` array (see "gotcha" below) — no per-vertex
  buffer, only a per-*instance* one (`stepMode: .instance`), so a whole
  layer's rects (or glyphs) draw in one `draw(6, instanceCount)` call.
  `render()` uploads one instance buffer per primitive kind per layer, runs
  one render pass (clear to `scene.clear_color`, then draw), and reads the
  result back: `copyTextureToBuffer` (row-padded to the required 256-byte
  `bytesPerRow` alignment) → `bufferMapAsync` + `wgpuDevicePoll` spin
  (native map-async completion needs polling, unlike adapter/device
  requests) → `bufferGetMappedRange` → de-padded into a tightly-packed
  RGBA8 buffer, the same layout `raster.Framebuffer.data` and
  `png.encodePng` use.
- **Blend state**: color channels use standard straight-alpha source-over
  (`SrcAlpha, OneMinusSrcAlpha`); the **alpha** channel uses
  `(Zero, One)` — i.e. "keep whatever the clear left it at" (always
  `1.0`/opaque) — matching `raster.Framebuffer.blend()`'s CPU invariant
  that output alpha is always `255`, never accumulated.
- **`gpu/demo.zig`** (`zig build gpu-demo`) builds the identical tree
  `../demo.zig` does, runs it through `Viewer.computeLayout` +
  `scene.buildScene` + `Renderer.render`, and writes a PNG via the same
  `png.zig` encoder. On this dev machine, its output is **byte-identical**
  to `zig build demo`'s (`cmp` reports no difference; see the parity test
  below for the mechanism).

### Dependency: vendored wgpu-native v22.1.0.5

See `vendor/wgpu-native/VERSION.md` for the full pinning rationale. Short
version: the latest wgpu-native releases (v25+) require `GLIBC_2.43`
symbols in their prebuilt `.so` (a few libm trig functions, pulled in via a
GL-backend dependency) — newer than most currently-installed glibcs.
v22.1.0.5 tops out at `GLIBC_2.28` and predates the `WGPUStringView`-based
string-ABI churn in the WebGPU spec, so its header uses plain `char const
*` labels: a simpler, more stable target for these bindings. Only
`include/` (headers) is committed; `lib/libwgpu_native.so` is gitignored —
run `vendor/wgpu-native/fetch.sh` to (re-)download it. Its absence doesn't
fail `zig build`/`zig build test` (see `wgpu_native.zig` above); GPU tests
and `gpu-demo` just report `error.LibraryNotFound` / skip.

An existing Zig-bindings package (`bronter/wgpu_native_zig`) was tried
first and rejected — not because it doesn't exist, but because getting a
*working, live-GPU-exercising* setup needed more than swapping in a
binding library; see "What blocked the packaged binding" below for why
this repo ended up with small hand-written bindings instead.

### Running GPU tests / `gpu-demo` locally

`zig build test` always passes — without a real GPU/driver available, the
GPU-specific tests report `error.SkipZigTest` rather than failing (see
`wgpu_renderer.zig`'s `skipIfUnavailable`). To actually exercise a GPU:

1. Fetch the vendored library once: `zig/vendor/wgpu-native/fetch.sh`.
2. Make sure a Vulkan (or other wgpu-native-supported) backend is
   reachable at runtime — on a normal Linux install this needs nothing
   extra (the system's own Vulkan loader + ICD are already consistent with
   whatever libc built your Zig toolchain). `zig build test` /
   `zig build gpu-demo` should then just work.
3. **This dev sandbox is not a normal Linux install**: its Zig toolchain
   comes from Guix (glibc 2.41), while the host's Vulkan/Mesa stack is an
   Arch Linux system install (glibc 2.43) — two incompatible glibcs on one
   machine. Loading the system Mesa driver into a Guix-glibc process
   crashes (see "What blocked the packaged binding" below). The fix used
   here: get a *Guix-native* Mesa (`guix build mesa`, which built/
   substituted cleanly, needing nothing installed to the permanent
   profile) and point the Vulkan loader at it, keeping the whole chain on
   one consistent glibc:
   ```sh
   GCC_LIB=$(guix build gcc-toolchain | grep -v -e -debug -e -static | tail -1)/lib   # the main output has libgcc_s.so.1 (`gcc:lib` is not a buildable package name here)
   VK_LIB=$(guix build vulkan-loader | tail -1)/lib
   MESA=$(guix build mesa | tail -1)
   LD_LIBRARY_PATH="$GCC_LIB:$VK_LIB" VK_ICD_FILENAMES="$MESA/share/vulkan/icd.d/radeon_icd.x86_64.json" \
     zig build test        # or: zig build gpu-demo
   ```
   (swap `radeon_icd` for the ICD matching your GPU vendor — `mesa`'s
   `share/vulkan/icd.d/` has one per driver). This is a **local dev-
   environment workaround**, not something baked into the shipped Zig
   code — a normal single-glibc Linux system needs none of it.

### What blocked the packaged binding (`bronter/wgpu_native_zig`)

In order, on this sandbox:

1. Its bindings are pinned to Zig 0.14 API and use `callconv(.C)`
   (capital `C`), renamed to `callconv(.c)` in 0.15 — 221 occurrences,
   mechanically patchable, but a sign of real staleness against 0.15.2.
2. After patching, it pins wgpu-native **v25.0.2.1**, whose `.a` requires
   `GLIBC_2.43` (`asinf`/`acosf`/`sinhf`/`coshf`) — unavailable from this
   sandbox's Guix-provided Zig toolchain (glibc 2.41). Forcing
   `LD_LIBRARY_PATH` to include the *system* (Arch, glibc 2.43) libm got
   further but then **segfaulted** inside `dlopen` itself
   (`invalid mode for dlopen(): Invalid argument`) — mixing a
   Guix-glibc-linked binary's runtime with system-glibc shared objects is
   unsound, not just a version-check formality.
3. Switching to wgpu-native **v22.1.0.5** (`GLIBC_2.28` floor, satisfied by
   Guix's own glibc — see VERSION.md) plus a `std.DynLib`-based loader
   (rather than static linking) got instance creation and even a real
   `wgpuInstanceRequestAdapter` round trip working — but adapter
   enumeration itself failed (`status=Unavailable`) because the Vulkan
   *driver* (`libvulkan_radeon.so`, Mesa) lives only under the system's
   `/usr/lib`, and loading it (plus its ~20 transitive dependencies —
   LLVM, DRM, X11/Wayland, SPIRV-Tools, ...) into the Guix-glibc process
   reproduced the same `dlopen` segfault as step 2.
4. Building a Guix-native Mesa (`guix build mesa`) sidestepped the whole
   problem by keeping every runtime library on one consistent glibc — see
   "Running GPU tests" above. At that point a real adapter enumerated:
   `AMD Radeon RX 9070 XT (RADV GFX1201)`, driver `radv`, `Mesa 26.0.2`,
   backend `Vulkan`.

None of this is a wgpu-native or Zig defect — it's a two-glibc sandbox
being unusually hostile to runtime library loading. On a normal machine
(one glibc), step 3's approach (v22.1.0.5 + `std.DynLib`) is expected to
just work, which is why that's what shipped rather than reverting to a
vendored static link.

### CPU/GPU pixel parity

`wgpu_renderer.zig`'s "CPU/GPU parity" test lays out a small tree once,
then renders it through both `paint.paint` (CPU) and
`Renderer.render(scene.buildScene(...))` (GPU) against the *same*
`ViewerCore`/tree, and diffs every byte. On this machine (RADV/GFX1201):
**zero byte difference** — not just within tolerance, bit-for-bit
identical — and `zig build demo` / `zig build gpu-demo`'s output PNGs for
the full counter-app tree are also byte-identical (`cmp` agrees, matching
SHA-256). This isn't guaranteed by the architecture in general (float
blending on GPU hardware vs. `@round`-based CPU math could legitimately
differ by ±1 in a rounding-mode edge case — the test asserts `max_delta <=
1` and prints where/how much it differs if it ever isn't 0), but for the
solid-color/opaque-ink cases exercised so far, RADV's blend unit and this
CPU path agree exactly.

### `Viewer` integration (2026-07-07)

`RenderTarget.texture` now goes through the same `Viewer` API as every other
target (`viewer.zig`, not `gpu/`):

- **Lazy init, reused across frames.** `Viewer.ensureGpuFramebuffer` (private)
  creates a `gpu_wgpu_renderer.Renderer` on first use of a `.texture` target
  and caches it in `Viewer.gpu_renderer`; adapter/device creation only
  happens again if the viewport size changes (the renderer's offscreen
  texture has no resize API, so a size change tears down and recreates it).
  `Viewer.deinit` releases it. This mirrors `ensureFramebuffer`'s
  `pixel_fb`/`pixel_dirty` pattern exactly, with its own `gpu_pixels`
  (owned RGBA8 readback) and `gpu_dirty` flag — a separate cache from the
  CPU `.framebuffer` target's `pixel_fb`, since the two targets never share
  storage.
- **`render()`** (`.texture` case): runs layout, builds a `gpu/scene.Scene`
  via `gpu_scene.buildScene(allocator, &viewer_core, tree.root, &renderer.atlas)`
  reusing the same `viewer_core` the CPU path resolves tokens/state through,
  then `renderer.render(&scene)`. Like the existing `.framebuffer` case,
  `render()`'s `bool` return can't carry an error, so GPU-unavailable
  failures are swallowed here (see `screenshot()`/`gpuAvailable()` below for
  how to observe them).
- **`screenshot()`** (`.texture` case): calls the same lazy-init path, then
  PNG-encodes the cached `gpu_pixels` via the existing `png.zig` — same
  `ScreenshotResult{.format = .png, ...}` shape as `.framebuffer`.
- **Error surface**: `error.GpuUnavailable` (added to `ViewerError`) is
  returned by `screenshot()` and latched (`Viewer.gpu_unavailable`) the
  first time GPU init fails for any reason (`wgpu_renderer.UnavailableError`
  — missing library/symbol, no adapter, no device) — later calls fail the
  same way immediately instead of retrying the expensive init. Never
  crashes, never silently falls back to another format.
- **`gpuAvailable()`** (public): probes (and caches) GPU availability
  without requiring the caller to catch an error first — the documented,
  explicit way to choose a CPU fallback:
  ```zig
  const target: RenderTarget = if (viewer.gpuAvailable()) .texture else .{ .framebuffer = .{ .ptr = 0 } };
  ```
- **Metrics**: frame timing (`getMetrics().*_frame_time_ms`) is recorded the
  same way for every render path — `.texture` doesn't bypass
  `InternalMetrics.recordFrameTime`, since GPU rendering happens inside the
  same `setTree`/`applyPatches`/`processMessage` calls that already time
  themselves; `render()`/`screenshot()` don't add their own separate timers
  (matching the pre-existing `.framebuffer` behavior).
- **Tests** (`viewer.zig`): one runs unconditionally and only exercises the
  unavailable-path error surface (`gpuAvailable()` returning `false` ⇒
  `screenshot()` returns `error.GpuUnavailable` twice in a row, proving the
  latch); the others call `gpuAvailable()` first and `return error.SkipZigTest`
  if it's `false`, then exercise `render()`/`screenshot()` end-to-end
  through the `Viewer` API (distinct from `wgpu_renderer.zig`'s own
  lower-level tests) and check renderer reuse across frames.

### Deferred

- **Platform text shaping** — implemented as of 2026-07-07; see the
  "Text Stack" section below. What's *still* deferred within it: kerning
  pair fallback for the canonical stack, full BiDi/script itemization
  before shaping (HarfBuzz's `hb_buffer_guess_segment_properties` handles
  the common single-script case only), a resizable GPU atlas texture (the
  512×512 texture from GPU phase 4 is reused as-is — see that section
  below), and a real re-wrap pass using platform per-line advances (word
  wrap itself still always uses the canonical monospace column count as
  an approximation, even in platform mode).
- **SDF rounded corners** — `RectPrimitive.corner_radius` is a stub field;
  the shader ignores it (plain rectangles only).
- **RGB-subpixel (ClearType-style) rendering** — a config knob the Zed
  notes mention for standard-DPI displays; not implemented (only the 4
  quarter-pixel x-offset variants from the design decision are).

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

Same two-part pattern as `gpu/wgpu_native.zig` (see that file's doc comment
for the full rationale), applied to two libraries:

1. **Types via `@cImport`** of the real system headers (`ft2build.h` +
   `freetype/freetype.h`, `hb.h` + `hb-ft.h`) — correct struct layouts for
   free (`FT_GlyphSlotRec`'s bitmap/bearing fields, `hb_glyph_info_t`/
   `hb_glyph_position_t`). Unlike wgpu-native's vendored headers, FreeType/
   HarfBuzz's are *not* vendored — `build.zig`'s `discoverIncludePath`
   resolves them from `VIEWPORT_FREETYPE_INCLUDE`/`VIEWPORT_HARFBUZZ_INCLUDE`
   env vars first, then common system locations
   (`/usr/include/freetype2`, `/usr/include/harfbuzz`, ...). A system with
   neither dev package installed can't compile this file — same constraint
   every other `@cImport`-based binding in this codebase has.
2. **Functions via `std.DynLib`** (runtime dlopen), not linked at build
   time — `zig build`/`zig build test` never depend on
   `libfreetype.so.6`/`libharfbuzz.so.0` existing. Only constructing a
   `PlatformStack` does, and unavailability fails the same documented way
   GPU init does: `Freetype.load()`/`Harfbuzz.load()` return
   `error.LibraryNotFound`/`error.MissingSymbol`, never a crash. FT/HB
   symbol names don't share wgpu's one mechanical case-prefix rule, so
   `ft_hb.zig` uses an explicit `symbol_names` table (field name -> C
   symbol) per library instead of `wgpu_native.zig`'s comptime name
   derivation.

Sonames are the system-conventional ones (`libfreetype.so.6`,
`libharfbuzz.so.0`), resolved via the normal runtime linker search path
(`std.DynLib.open` consults `LD_LIBRARY_PATH`/`ld.so.cache`/`DT_RUNPATH`) —
no absolute path hardcoded, unlike wgpu-native's vendored `.so`.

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
  `buildScene()` is unchanged (`buildSceneWithStack(..., null)`), which
  `Viewer.ensureGpuFramebuffer` now calls, passing its atlas as `*Atlas`
  (mutable — needed for `insertGlyph`) instead of the old `*const Atlas`.
  `buildGlyphRunPlatform` shapes, rasterizes, inserts into the atlas, and
  emits a `GlyphPrimitive`. After a platform-mode scene build,
  `Renderer.reuploadAtlas()` (new) re-uploads the CPU-side atlas pixels to
  the GPU texture via `queueWriteTexture` — cheap (no allocation, no
  pipeline rebuild) as long as the atlas stays within the fixed 512×512
  texture `Renderer.init` created; it `std.debug.assert`s rather than
  silently truncating if `insertGlyph` ever grows past that (see
  "Deferred": a resizable atlas texture is future work, not needed for the
  glyph counts this viewer renders today).
- **`EnvInfo.text_metrics: ?core.types.TextMetrics`** (new, additive field
  — mirrors the TS reference's `EnvInfo.textMetrics`): `null`/absent means
  canonical, matching pre-existing wire behavior for any viewer/message
  that never sets it. `Viewer.textMetrics()` reports which stack is
  active; `Viewer.envInfoWithTextMetrics()` returns `self.env` (or a
  default) with `text_metrics` filled in.
- **Error surface**: `setTextStack(.platform)` returns
  `error.PlatformUnavailable` (added to `ViewerError`) on dlopen/font
  failure. Unlike `error.GpuUnavailable`, this is **not latched** — the
  viewer simply keeps whatever stack it already had, and a later
  `setTextStack(.platform)` call (e.g. after the caller sets
  `VIEWPORT_FONT`) may succeed; there's no expensive repeated-probe cost to
  guard against the way there is for GPU adapter enumeration.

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
  and returns `error.SkipZigTest` on failure, mirroring the GPU tests'
  pattern exactly. No golden-hash assertions on platform output (by
  design — antialiased glyph bitmaps are font/FreeType-version/hinting-
  dependent, not meant to be byte-reproducible across machines); instead:
  shaping produces monotonic non-negative advances, the shaped-line cache's
  `count()` proves a repeat shape is a hit not a re-shape, the atlas gets
  distinct regions per subpixel variant, a platform-mode paint smoke test
  asserts nonzero summed coverage in the framebuffer after rendering real
  text, and an `EnvInfo` test asserts `text_metrics` reports correctly in
  both modes.

### Running platform-shaping tests locally (this sandbox)

Same underlying issue as the GPU section above: this sandbox's Zig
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
GCC_LIB=$(guix build gcc-toolchain | grep -v -e -debug -e -static | tail -1)/lib   # libgcc_s.so.1, same reasoning as the GPU recipe

VIEWPORT_FREETYPE_INCLUDE="$FT/include/freetype2" \
VIEWPORT_HARFBUZZ_INCLUDE="$HB/include/harfbuzz" \
LD_LIBRARY_PATH="$GCC_LIB:$FT/lib:$HB/lib" \
VIEWPORT_FONT="$FONT_DIR/share/fonts/truetype/DejaVuSans.ttf" \
  zig build test        # 214 passed, 7 skipped (only the GPU-hardware skips remain)
```

Verified on this machine: without the recipe, `zig build test` reports 207
passed / 14 skipped (7 GPU + 7 platform-text skips, on top of the 188/7
baseline from before this feature). With the recipe above, 214 passed / 7
skipped — every platform-text test actually ran against real FreeType 2.13.3
+ HarfBuzz 11.4.4 + DejaVu Sans, zero leaks, zero failures. A normal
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
- **`zig build test`**: 204 pass, 7 skip (pre-existing GPU skips —
  unrelated), zero leaks (`std.testing.allocator` catches leaks
  automatically and none were reported).

A windowed surface (`wgpuSurface*`, a real on-screen window) is no longer
deferred — see the next section.

## Windowed Surface (phase 5, 2026-07-07)

A real on-screen window: GLFW for window/input, a wgpu-native surface for
presentation. This is the last piece of "Zig as the primary standalone
viewer" — every render path before this one was headless/offscreen-only.

```
src/viewer/window/
  glfw.zig            Runtime-dlopen bindings to libglfw.so.3 (hand-declared
                       extern surface, not @cImport — see its doc comment)
  window_viewer.zig    WindowRenderer: GLFW window + wgpu surface + swapchain,
                       reusing gpu/wgpu_renderer.zig's shared pipeline code
  demo.zig             `zig build window` — interactive windowed counter demo
```

### Architecture

```
GLFW window (glfw.zig, dlopen)
     │  glfwGetX11Display/Window or glfwGetWaylandDisplay/Window
     ▼
wgpuInstanceCreateSurface(instance, SurfaceDescriptorFrom{Xlib,Wayland})
     │
     ▼
wgpuSurfaceGetCapabilities(surface, adapter)  — pick preferred format
wgpuSurfaceConfigure(surface, {device, format, usage, width, height, Fifo})
     │  once per frame, only when dirty:
     ▼
wgpuSurfaceGetCurrentTexture(surface) → WGPUSurfaceTexture{texture, status}
     │  wgpuTextureCreateView
     ▼
gpu_renderer.recordSceneDraws(...)   — same shared draw-recording code the
     │                                 headless Renderer.render uses
     ▼
wgpuQueueSubmit + wgpuSurfacePresent (no readback — the swapchain IS the
                                       destination)
```

- **`window/glfw.zig`** — the needed GLFW subset (init/terminate, window
  create/destroy/poll, framebuffer size, cursor pos, the input callbacks,
  and the X11/Wayland native-handle getters), resolved at runtime via
  `std.DynLib` exactly like `gpu/wgpu_native.zig`. **Hand-declared, not
  `@cImport`-ed**: `glfw3native.h`'s native-handle getters are guarded by
  `#include <X11/Xlib.h>` / `#include <wayland-client.h>`, which would make
  those system headers a *build-time* dependency; a runtime-resolved
  binding only needs the small, stable C ABI shape (opaque `?*anyopaque`
  handles), not the full header. GLFW's own naming convention already
  includes the `glfw` prefix in each symbol, so the loader looks functions
  up by field name directly (no title-casing trick, unlike
  `wgpu_native.zig`'s `Api.load`).
- **`displayAvailable()`** — a cheap, side-effect-free probe (env vars +
  a dlopen-and-close, no `glfwInit()`) tests/callers can call before paying
  any GLFW/wgpu cost; `WindowRenderer.init` itself returns a `WindowError`
  (never crashes) for every "can't do this right now" case: `LibraryNotFound`
  /`MissingSymbol` (GLFW itself unavailable — `WindowUnavailable`), or
  `NoDisplay` (GLFW loaded but `glfwInit()`/window/surface creation failed).
- **`window/window_viewer.zig`**'s `WindowRenderer.init` opens the GLFW
  window, then creates the wgpu surface by probing X11 first
  (`glfwGetX11Display`/`glfwGetX11Window`, both non-null/non-zero only when
  GLFW is actually running under X11), falling back to Wayland
  (`glfwGetWaylandDisplay`/`glfwGetWaylandWindow`). The adapter is requested
  with `compatibleSurface` set (unlike the headless path's
  `requestAdapterSync(..., null)`), so its capabilities are meaningful;
  `wgpuSurfaceGetCapabilities` picks the surface's first-preferred format
  (often `BGRA8Unorm` on Linux, not the offscreen path's fixed
  `RGBA8Unorm`) and `wgpuSurfaceConfigure` sets up the swapchain at
  `PresentMode_Fifo` (classic vsync — every backend supports it per the
  WebGPU spec, unlike Mailbox/Immediate; this is also what keeps the render
  loop from spinning as fast as possible, see the event loop below).
- **Reuse, not reimplementation, of `gpu/wgpu_renderer.zig`'s machinery**
  (the refactor this phase needed — see that file's updated doc comments):
  `makeInstancedPipeline` became a module-level function taking an explicit
  `color_format` parameter (previously hardcoded to `RGBA8Unorm` inside
  `Renderer.init`, via a new `makeRgba8Pipeline` thin forwarder that
  preserves the offscreen path's exact prior behavior) so the windowed path
  can build the *same* rect/glyph pipelines targeting the surface's own
  format instead. `recordSceneDraws` (a new free function, `RecordTarget`
  struct bundling everything it needs) extracted the render-pass
  recording loop out of `Renderer.render` verbatim — same clear, same
  per-layer rect/glyph instanced draws — so both the offscreen readback
  path and the windowed present path share one draw-recording
  implementation instead of two copies that could drift. `RECT_SHADER`/
  `GLYPH_SHADER` (renamed `RECT_SHADER_SRC`/`GLYPH_SHADER_SRC`),
  `RectInstance`/`GlyphInstance`, `RECT_ATTRIBUTES`/`GLYPH_ATTRIBUTES`,
  `makeShaderModule`, and `AdapterInfo.dupeInfoPublic` were all made
  `pub`/module-level for the same reason. **This refactor's conformance
  anchor is the existing CPU/GPU parity tests in `wgpu_renderer.zig`**
  (byte-identical framebuffer-vs-GPU-render comparison, plus
  `zig build demo`/`zig build gpu-demo` producing byte-identical PNGs) —
  verified to still pass/match exactly after the split (188/195→195/195
  passing with a real GPU present, zero behavior change).
- **Per-frame render**: `WindowRenderer.renderAndPresent` acquires the
  current surface texture (`wgpuSurfaceGetCurrentTexture`, checking
  `.status` — `Outdated`/`Lost` surface `error.SurfaceOutdated`/
  `error.SurfaceLost` back to the caller, which should `resize()` and
  retry rather than presenting garbage), creates a view, runs the shared
  `recordSceneDraws` into it, submits, and calls `wgpuSurfacePresent` — no
  readback anywhere in this path (contrast with the headless
  `Renderer.render`'s `copyTextureToBuffer`+map+readback tail).
- **`resize()`** reconfigures the surface (new width/height, same format/
  present mode) and rewrites the uniform buffer's viewport-size — called
  from the demo's framebuffer-size callback (see event loop below).

### Event loop + input (`window/demo.zig`)

Redraw-on-dirty, not a busy loop: the event loop only calls
`renderAndPresent` when `AppState.dirty` is set (by `setTree`/
`applyPatches`, a resize, or any input event that might change what's
rendered — hover/hit-target changes, in particular), and blocks on
`PresentMode_Fifo` otherwise capping the *rate* dirty frames actually
present at. GLFW callbacks (bridged through
`glfwSetWindowUserPointer`/`glfwGetWindowUserPointer`, since C callbacks
only receive a `?*Window`) route every input kind through the viewer's
*existing* input path — `ViewerCore.processInputEvent` — the same one
the embeddable API's automation/test harness use, not a parallel window-
specific input mechanism:

- **Cursor move** → hit-tests the last-computed layout
  (`layout.interactiveTargetAt`, behavior `.clickable`) for a target, then
  `pointer_move`.
- **Mouse button press/release** → `pointer_down`/`pointer_up` (with the
  same hit-tested target); `ViewerCore` synthesizes a `click` when
  down-target and up-target match, exactly like the embeddable API's
  existing press/release→click synthesis (see the phase-2 section above) —
  the window demo does not synthesize clicks itself.
- **Key press/repeat/release** → `key` events with a small
  `GLFW_KEY_*`→name table (`Enter`/`Tab`/`Backspace`/`Space`/arrows/
  `Escape`; extend as needed). `Escape` also calls
  `glfwSetWindowShouldClose` directly (a window-level affordance, not
  routed through the cell model).
- **Scroll** → `scroll` events (`scroll_top`/`scroll_left` derived from
  GLFW's `xoffset`/`yoffset`).
- **Window resize** → the framebuffer-size callback calls
  `WindowRenderer.resize()` then `Viewer.updateEnv()` (a new, additive
  `Viewer` method — see below) then marks the layout stale for the next
  frame's `relayout()`.
- **Click → input cell → app-side PATCH**: the demo subscribes to
  `InputCell.click` (`processMessage(.subscribe)`) so `writeCell` actually
  populates `pending_cell_updates` (an unsubscribed occurrence cell writes
  but never emits to a caller — see viewer_core.zig's `writeCell`); each
  frame, `AppState.drainClickUpdates` reads the target node id back out of
  the cell's `RawObject` fields and calls `applyClick`, which
  `viewer.applyPatches` a new `"Count: N"` string onto the count text
  node. This is the click → input cell → app-side handler → PATCH path a
  real split source/viewer process pair would use over the wire, collapsed
  into one binary here (there is no separate "app process" in this demo,
  matching `../demo.zig`/`../gpu/demo.zig`'s existing single-binary
  posture).

**`Viewer.updateEnv` (new, additive, `viewer.zig`)**: `initEnv` resets the
tree (it mirrors the wire protocol's ENV message — a fresh session starts
with an empty tree), which is wrong for a live window resize: the app's
tree and cell/subscription state must survive it. `updateEnv` just updates
`self.env` and marks the pixel/GPU framebuffers dirty, leaving the tree
alone; the caller is still responsible for re-running layout at the new
size before the next repaint (same as after any other tree mutation).

### `zig build window`

Builds `viewport-window`: opens a window showing the interactive counter
demo tree (same node ids/layout as `../demo.zig`/`../gpu/demo.zig`, titled
"Counter App (windowed)"), clicking `+`/`-` really increments/decrements the
displayed count via the path described above.

Flags:
- `--frames N` — auto-quit after N frames (smoke testing; no window-manager
  interaction needed).
- `--screenshot PATH` — writes a PNG. **Not a surface readback**: the
  swapchain's current texture isn't created with `CopySrc` usage, and
  reconfiguring the surface's usage flags just for an occasional debug
  screenshot seemed like the wrong tradeoff. Instead this renders one
  *headless* frame of the identical tree via `gpu/wgpu_renderer.zig`'s
  offscreen `Renderer` (same scene, same shared `recordSceneDraws`
  pipeline code) and writes that PNG — pixels match what's on screen, they
  just come from the offscreen path rather than a surface readback.

### Tests

Window tests skip (`error.SkipZigTest`) when no display is reachable —
gated by `displayAvailable()` up front, so `zig build test` never depends
on GLFW/a display existing, mirroring the GPU tests' `skipIfUnavailable`
posture exactly. A dedicated test asserts the *other* half: when a display
genuinely is not reachable, `WindowRenderer.init` returns
`WindowError.NoDisplay` (a distinct, catchable error), not a crash. The
`glfw.zig` bindings have their own small unit tests (symbol-naming
convention; `Api.load` against a nonexistent path returns
`error.LibraryNotFound`) that run unconditionally, same posture as
`wgpu_native.zig`'s.

### Running `zig build window` locally (sandbox recipe)

Extends the GPU section's Guix-Mesa recipe: this dev sandbox's Zig
toolchain is Guix-glibc, while the system's GLFW/X11/Wayland libraries are
Arch-glibc — the same "two incompatible glibcs on one machine" situation
that motivated the Guix-Mesa workaround, and it bites here too (dlopen-ing
the system's `libglfw.so.3` from this Guix-glibc process either fails to
find it cleanly if nothing else on the search path resolves it, or — if
partially mixed with system libraries some other way — is unsound the same
way mixing glibcs always is). The fix is the same shape: get Guix-native
builds of the whole GLFW+X11 stack and keep everything on one glibc:

```sh
GCC_LIB=$(guix build gcc-toolchain | grep -v -e -debug -e -static | tail -1)/lib
GLFW_LIB=$(guix build glfw | tail -1)/lib
X11_LIB=$(guix build libx11 | tail -1)/lib   # GLFW dlopens libX11.so.6 itself
VK_LIB=$(guix build vulkan-loader | tail -1)/lib
MESA=$(guix build mesa | tail -1)
LD_LIBRARY_PATH="$GCC_LIB:$GLFW_LIB:$X11_LIB:$VK_LIB" \
  VK_ICD_FILENAMES="$MESA/share/vulkan/icd.d/radeon_icd.x86_64.json" \
  zig build window -- --frames 60 --screenshot /tmp/window.png
```

(swap `radeon_icd` for the ICD matching your GPU vendor, same as the GPU
section.) On this dev machine, GLFW auto-selects **Wayland** (since
`WAYLAND_DISPLAY` is set and GLFW prefers native Wayland over XWayland),
so `libx11`/`libxcb`/etc. are actually only needed if X11 ends up being
the platform GLFW picks (e.g. `GLFW_PLATFORM=x11` forced, or no
`WAYLAND_DISPLAY`) — fetched here anyway since either path should work.
Without any of this `LD_LIBRARY_PATH` setup, `zig build test`/
`zig build window` still don't fail the *build* — `displayAvailable()`
returns `false` cleanly (dlopen fails to find a usable `libglfw.so.3`) and
window tests skip, matching the GPU path's posture when its library/driver
isn't reachable either.

**Verified on this machine (2026-07-07)**: with the recipe above, a real
window opened via Wayland, presented for 60/180 frames against a real GPU
(`AMD Radeon RX 9070 XT`, `radv`/Mesa 26.0.2), and `--screenshot` wrote a
correct 320×200 PNG of the counter tree. Click-routing (pointer_down→
pointer_up→click synthesis→subscribed cell update→app PATCH) was verified
against the real `ViewerCore` (not a mock) via a synthetic
`processInputEvent` sequence exercising the exact same code path
`window/demo.zig`'s `onMouseButton` callback calls, since driving a real
mouse click through this sandbox's Wayland compositor programmatically
(`ydotool` needs a root-privileged daemon; `xdotool` needs XWayland, which
crashed when GLFW was forced into X11 mode here — a separate, not-yet-
diagnosed gap in this sandbox's Guix X11 stack, likely a missing
transitive dependency such as `libxcb`/`libxkbcommon`/`libXau` beyond
`libx11` alone) wasn't available in this environment.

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
- Headless GPU render path (`gpu/`): typed scene builder, shelf-packed
  glyph atlas, wgpu-native bindings + offscreen instanced-draw renderer,
  byte-exact CPU/GPU parity on this dev machine (see the GPU section above)
- `RenderTarget.texture` wired into `Viewer.render()`/`.screenshot()`
  (lazy-init/reused GPU renderer, `error.GpuUnavailable` error surface,
  `gpuAvailable()` — see the GPU section's "`Viewer` integration" above)
- Windowed surface (`window/`): GLFW bindings, wgpu-native surface
  creation/swapchain (X11 or Wayland, runtime-detected), per-frame
  acquire/render/present reusing the GPU path's shared pipeline code,
  event loop with input routed through the existing `ViewerCore` cell
  path, live resize, `zig build window` interactive demo — see the
  Windowed Surface section above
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
  processes eagerly; only the pixel/GPU framebuffers have their own
  dirty gates
- **Windowed surface readback**: `--screenshot` on `zig build window`
  renders an equivalent *headless* frame rather than reading the
  presented surface back (the swapchain texture isn't `CopySrc`-usage by
  default) — see the Windowed Surface section
- **Text input (char callback)**: `glfw.CharFun`/`glfwSetCharCallback` are
  bound but not yet wired into `window/demo.zig`'s event loop (no text
  field in the demo tree to route it to); key events are wired
- **Platform-specific native-handle probing beyond X11/Wayland**: no
  Win32/Cocoa surface descriptors (this is a Linux-first port, matching
  the rest of this codebase's dev environment)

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
