# Zig Viewport Library

**Status: Viewer substrate (cells, theming, layout) implemented; source-side stub**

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
    example.zig              Smoke test / usage example
  main.zig                  Root module, re-exports all public symbols
```

## Building

```bash
zig build          # Build the library
zig build test     # Run unit tests
zig build run      # Run the example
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
- **`DEFINE` does not yet feed the cell/expression `SlotTable`.**
  `Viewer.processMessage(.define)` still only writes into the older
  `tree.slots: AutoHashMap(u32, SlotValue)` (style/color/keybind/
  transition/schema slots used by text projection). Unifying that with
  `ViewerCore.slots: SlotTable` (which uses the richer `CellValue`
  union) is future work — for now the two slot stores are independent,
  matching the pre-existing fork between `types.SlotValue` (fixed enum
  of slot kinds) and `expr.CellValue` (literal/expr/compound/raw).
- **`NodeProps.states` and pointer/key event fields are additive.** Added
  `states: ?[]const []const u8` to `NodeProps` (app-set state keys,
  mirroring `props.states` in TS) and `pointer_down`/`pointer_up`/
  `pointer_move` variants plus `buttons`/`phase` fields to
  `InputEvent`/`InputKind` — the TS reference always had these; the Zig
  port hadn't caught up yet.
- **Word wrap counts Unicode codepoints**, not UTF-16 code units (the TS
  reference's `[...text].length`); for ASCII content (all current test
  apps) these agree.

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
- Metrics collection
- SourceState stub interface

## What Is NOT Implemented (TODOs)

- **CBOR decode/encode**: Wire payload parsing (not needed for embeddable mode)
- **DEFINE → SlotTable unification**: app DEFINE messages still only
  populate the legacy `tree.slots` map, not `viewer_core.slots`
- **Word wrap for the actual paint path**: `layout.zig` computes wrapped
  line geometry for measurement; there is no ANSI/pixel renderer in Zig
  yet to consume it
- **SourceState implementation**: Pending/published state, flush, coalescing
- **Viewer dirty tracking**: Currently processes eagerly
- **Rendering backends**: ANSI, GPU, framebuffer are stubs

## Reference

- TypeScript core types: `../src/core/types.ts`
- TypeScript source state: `../src/source/state.ts`
- TypeScript viewer state: `../src/viewer/state.ts`
- TypeScript viewer-core: `../src/viewer/viewer-core.ts`
- TypeScript slot/expr/color: `../src/core/slots.ts`, `../src/core/expr.ts`,
  `../src/core/slot-table.ts`, `../src/core/color.ts`
- TypeScript native layout: `../src/viewer/native/layout.ts`
- Property key enums: `../src/core/prop-keys.ts`
- Subscription/UPDATE normative semantics: `../specs/protocol.md` §6.0
