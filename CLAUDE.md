# Viewport Protocol — Multi-Language Library

## Project Overview

This repository contains the design document for the **Viewport Protocol** (a new
application display protocol to replace terminal emulators) and implementations in
multiple languages (TypeScript, Zig; Rust below them for text and graphics).

Each language implementation provides both **source** (app-side) and **viewer** (display-side)
libraries. The source library manages pending/published state with explicit flush control.
The viewer library manages render state with dirty tracking for decoupled rendering.

## Quick Start

```bash
# TypeScript (reference implementation + test harness)
npm install
npm test                                    # Run all tests
npx tsx src/harness/cli.ts                  # Run all apps with default config
npx tsx src/harness/cli.ts --benchmark      # Run with interaction sequences
npx tsx src/harness/cli.ts --matrix         # Run full protocol×viewer matrix
npx tsx src/harness/cli.ts --app counter    # Run specific app

# Zig (primary standalone viewer)
cd zig && zig build test

# Rust (text, graphics, hosts)
cargo test --locked --workspace
CARGO_TARGET_DIR=target/module cargo test --locked --release --manifest-path module/Cargo.toml -p viewport-module

# All browser end-to-end tests: set PLAYWRIGHT to an installed playwright/index.mjs
tools/check-browsers.sh
```

## Repository Structure

```
src/                              TypeScript implementation
├── core/                         Shared types, wire format, tree ops, text projection
│   ├── types.ts                  All protocol types (VNode, RenderTree, PatchOp, etc.)
│   ├── wire.ts                   Frame header encode/decode
│   ├── tree.ts                   Render tree operations
│   ├── data.ts                   Rows as records of an Isoform schema
│   ├── text-projection.ts        Text projection engine
│   ├── slots.ts                  Slot-space layout + standard token/state/cell registries
│   ├── color.ts                  OKLCH color math, gamut mapping, contrast (swappable algorithm)
│   ├── expr.ts                   Expression-cell evaluator ([opcode, ...args] s-exprs)
│   ├── slot-table.ts             SlotTable: DAG cells, compound states, themes, overrides
│   └── transport*.ts             Transport interfaces and registry
├── source/                       Source-side local state library
│   ├── state.ts                  SourceState: pending + published + flush
│   ├── connection.ts             AppConnection backed by SourceState
│   └── flush.ts                  Flush helpers (auto, idle, immediate)
├── viewer/                       Viewer implementations
│   ├── state.ts                  ViewerState: dirty tracking
│   ├── viewer-core.ts            Shared cell/state/theme machinery (ERROR, SUBSCRIBE/UPDATE)
│   ├── env-coalesce.ts           ENV resize coalescing (leading + trailing throttle)
│   ├── headless/                 Headless viewer (testing, CI)
│   ├── dom/                      DOM viewer (HTML rendering)
│   ├── ansi/                     ANSI terminal viewer
│   ├── native/                   Native pixel viewer (flex layout, bitmap font, PNG, hit-testing)
│   └── gpu/                      GPU viewer (wgpu-based)
├── protocol/                     Protocol encoding
│   ├── encoding.ts               The wire format: Isoform, for all messages
│   ├── schema.ts                 Generated from specs/schema/viewport.json
│   └── variants/                 CBOR variants, kept to compare sizes
├── transports/                   Transport implementations (unix, tcp, stdio, websocket)
├── harness/                      Test orchestrator, metrics, quality checks, CLI
├── automation/                   Playwright-style ViewportPage API
├── mcp-server/                   MCP interface for AI agent interaction
├── app-sdk/                      App framework (defineApp, components)
└── test-apps/                    Test applications (classic TUI patterns + MVP demos)

zig/                              Zig implementation (primary standalone viewer)
├── src/
│   ├── core/                     Types, wire format, tree ops, text projection
│   ├── source/                   App side: local state, components (ui.zig) and controls (widgets.zig)
│   ├── viewer/                   Embeddable viewer
│   └── main.zig                  Root module
├── build.zig
└── CLAUDE.md

text/                             Text engine in Rust: fonts, shaping, wrapping, glyphs
gfx/                              Graphics layer in Rust on wgpu (desktop, WebGPU, WebGL2)
host/                             Desktop window (winit, AccessKit), browser host (web/viewport.js), Android package
module/                           `vp-module` runs one app module, locked in, and `vp-compile` makes code of it before (Rust, seccomp). A workspace of its own
runtime/                          C bindings for text, graphics, windows and browser builds
include/                          Public C headers: viewport.h, viewport_runtime.h
terminal/                         The terminal, `vp`: programs in tabs and splits, and `vp THING` for files and apps (first run tools/get-terminal-library.sh)
viewers/                          Modules that show pictures and PDF, in `vp`. Rust decoders in a workspace of its own
media/                            `vp-media`, a locked-in decoder for video and sound (C, FFmpeg). Works, not used yet
docs/building-apps.md             The guide for those who build an app with Viewport
examples/c/                       One C app for desktop and browsers
examples/painter/                 A C app with its own 3D view, drawn by its own Rust crate
examples/display/                 Large text for a screen, fed while it runs: window, browser and picture. The start for clients
examples/report/                  A command that shows its results in its own layout, or as text
examples/journal/                 An app that is a module, with files, a camera and the network
examples/monitor/                 An app in two parts: a program, for example over SSH, and a module that it offers to the terminal
examples/gallery/                 A Zig app with every control, a form, a table and an app-drawn area

specs/                            Design documents
```

## Local State Architecture

Both source and viewer sides use a local state model that decouples
producers from consumers:

```
Source (app) side:
  app mutations → pending state (coalesced) → flush() → transport sends
                                                          ↓
                                            published state updated

Viewer (display) side:
  transport receives → applyMessage() → tree updated + dirty marks
  renderer           → consumeDirty() → reads tree → renders → clears dirty
```

The two published states (source-side "what I've sent" and viewer-side
"what I've received") converge as messages are delivered.

### Source State (src/source/)

- `SourceState` accumulates app mutations in a pending buffer
- Multiple rapid updates coalesce (last-write-wins per property)
- `flush()` bundles pending ops into protocol messages
- Flush helpers: `autoFlush(intervalMs)`, `flushOnIdle()`, `flushImmediate()`

### Viewer State (src/viewer/)

- `ViewerState` applies messages and tracks dirty nodes/slots/schemas
- `consumeDirty()` returns what changed since last call and clears dirty flags
- Renderers call `consumeDirty()` at their own refresh rate

## Wire Format

Messages are in **Isoform's tagged form** behind a 24-byte binary header:

```
┌─────────┬─────────┬────────┬─────────────┬──────────────┬──────────────┬──────────────────┐
│ magic   │ version │ type   │ length      │ session      │ seq          │ payload          │
│ 2 bytes │ 1 byte  │ 1 byte │ 4 bytes LE  │ 8 bytes LE   │ 8 bytes LE   │ variable         │
└─────────┴─────────┴────────┴─────────────┴──────────────┴──────────────┴──────────────────┘
```

- `specs/schema/viewport.json` is the source. After changing it, run `tools/build-schema.sh` (needs `isoc`), which
  makes `viewport.isf` and `src/protocol/schema.ts`. Zig has its own tables, tested against the JSON.
- `specs/protocol.md` §1.3 explains the format. Looks are numbered per connection, so use one backend per connection.
- Isoform's runtime is copied to `src/vendor/isoform/` and `zig/src/vendor/isoform/` by `tools/vendor-isoform.sh`.
- The CBOR variants under `src/protocol/variants/` are only for comparing sizes in the harness.

## Design Documents

Protocol specification, architecture, and design decisions are in `specs/`:

- **`specs/protocol.md`** — Wire format, message types, tree model, data records, patching
- **`specs/architecture.md`** — System architecture, tiers, remote access, proxy pattern
- **`specs/transport.md`** — VIEWPORT URI, transport interfaces, registry, viewer config
- **`specs/design-decisions.md`** — What's settled, what's open, rationale
- **`specs/app-framework.md`** — Viewport as an app framework: boundary, controls, text, sizes, components
- **`specs/modules.md`** — Apps as WebAssembly modules: grants, questions, packages, the lock
- **`specs/roadmap.md`** — Design narrative, current status, and prioritized next steps (**start here**)

The original monolithic design document is preserved as `viewport-design.md`.

## Test Applications

| App | Pattern | Key Protocol Features Exercised |
|-----|---------|--------------------------------|
| counter | Simple interactive | TREE, PATCH(set), CLICK/KEY cells |
| file-browser | Scrollable list + data | SCHEMA, DATA, scroll, sorting |
| dashboard | Multi-panel monitor | Complex flexbox, PATCH(multi), canvas |
| table-view | Sortable/filterable table | TEXT_COMMIT cell, large TREE, sort |
| form-wizard | Multi-step form | TEXT_COMMIT/CLICK cells, conditional rendering, steps |
| chat | Message list + input | PATCH(childrenInsert), scroll append |
| status-board | Themed dashboard | Standard tokens, status quartet, compound states, derived cells |
| settings-form | Cell-driven form | SUBSCRIBE/UPDATE, preference elicitation, invalid state |
| git-log | Commit browser (slice) | ENV/resize structural adaptation, UPDATE round-trip |

All apps consume input exclusively through cell subscriptions (input
unification, 2026-07-06): the SDK router `cellInput(conn)` subscribes the
standard input cells (`onClick`/`onKey`/`onTextCommit`/…) and routes UPDATE
deliveries by target. The INPUT message is retired (0x05 reserved).
Subscriptions carry per-subscription delivery policy (`maxRateHz`,
`debounceMs`, `coalesce: latest|batch`) and `attach` snapshots — see
`specs/protocol.md` §6.0.

## Interfaces

### Key Types (src/core/types.ts)

- `VNode` — Virtual node in the app's tree
- `RenderNode` / `RenderTree` — Materialized tree in the viewer
- `PatchOp` — Incremental tree update operation
- `ProtocolMessage` — Union of all message types
- `ViewerMetrics` — Performance counters
- `EmbeddableViewer` — Direct-call viewer interface

### State Model Types

- `SourceState` — Pending + published state for source side
- `ViewerState` — Render tree + dirty tracking for viewer side
- `DirtySet` — What changed since last consumeDirty()

### Backend Interfaces

- **`ProtocolBackend`** — Encode/decode protocol messages to/from wire bytes
- **`ViewerBackend`** — Process messages, maintain tree, produce text projection
- **`AppConnection`** — Standard API that apps code against

## Instrumentation

The harness measures:

- **Wire efficiency**: bytes per message, total wire bytes, by message type
- **Parse performance**: encode time, decode time per message
- **Viewer performance**: frame processing time (avg, p50, p95, p99, peak)
- **State metrics**: node count, tree depth, slot count, data row count
- **Memory estimation**: rough heap usage
- **Quality checks**: tree integrity, ID uniqueness, text projection, accessibility

## Automation API

Playwright-style `ViewportPage` for programmatic testing:

```typescript
import { createPage } from './src/automation/index.js';

const page = createPage(counterApp);        // defaults: tree-patch protocol + native pixel viewer
page.expectText('Count: 0');
await page.click(page.getByText('+'));
page.expectText('Count: 1');

// Pixel-level testing (native viewer renders deterministically — byte-stable PNGs)
page.screenshot({ path: 'counter.png' });          // write a PNG
page.expectScreenshot('goldens/counter.png');      // golden-image comparison
                                                   // (creates golden if missing;
                                                   //  writes .actual.png on mismatch)
await page.clickAt(50, 24);                        // coordinate click via hit-testing
const rect = page.layout(page.getByText('+'));     // computed layout rect
page.setTheme('dark');
page.close();
```

The explicit form `createPage(app, protocol, viewer)` still works for
protocol/viewer matrix testing.

## MCP Server

Start the MCP server for AI agent interaction:

```bash
npx tsx src/mcp-server/index.ts
```

Available tools: `viewport_list_apps`, `viewport_load_app`, `viewport_get_tree`,
`viewport_get_text`, `viewport_click`, `viewport_type`, `viewport_press`,
`viewport_find`, `viewport_screenshot`, `viewport_metrics`, `viewport_quality_check`,
`viewport_resize`, `viewport_close`.

Sessions run the native pixel viewer; `viewport_screenshot` returns a real PNG
(base64 image content) by default, or the text projection with `format: "text"`.

## Native Pixel Viewer

`src/viewer/native/` renders the tree to an RGBA framebuffer with no terminal,
DOM, or GPU dependency: real flex layout (grow/shrink, min-content floor,
justify/align, word wrap), embedded bitmap font, state-resolved token colors,
zero-dependency PNG encoder. Rendering is **byte-deterministic**, which is what
makes golden-image testing exact. It is also the hit-testing reference: pointer
coordinates resolve to nodes, so `clickAt(x, y)` needs no node references.

```bash
npx tsx src/viewer/native/demo.ts out/    # render demo apps to PNGs
```

See `src/viewer/native/CLAUDE.md` for details.

## Developing

### Adding a new viewer (TypeScript)

1. Create a directory under `src/viewer/`
2. Implement `ViewerBackend` interface
3. Register in `src/harness/cli.ts`
4. Run `npm test`

### Adding a native implementation

`zig/` has its own `CLAUDE.md` with language-specific instructions. A Go port was dropped on 2026-12-24 until the design
is stable. All implementations are meant to share:

- Same wire format, tested against the shared vectors in `tests/golden/`
- Same tree operations (set tree, apply patches, walk, find)
- Same text projection rules
- Same local state model (source + viewer)
- Own build systems and test suites

Build and test:
```bash
# Zig
cd zig && zig build test
```

## Design Documents

See `specs/` for organized protocol and architecture specifications.
The original monolithic draft is preserved as `viewport-design.md`.

**Important:** All confirmed design decisions must be recorded in the appropriate
spec file under `specs/`. Each decision should include the choice made, the
rationale, and any rejected alternatives. This ensures the specs remain the
authoritative source of truth for the project's design.

- Protocol/wire format decisions → `specs/protocol.md`
- Architecture/system structure decisions → `specs/architecture.md`
- Transport/connection/config decisions → `specs/transport.md`
- Cross-cutting or general decisions → `specs/design-decisions.md`
