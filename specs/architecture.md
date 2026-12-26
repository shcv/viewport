# Viewport Architecture

**Status:** Draft v0.2
**Date:** February 2026

---

## 1. Overview

Viewport is an **application display protocol**, not a document format. Programs are
the authoring tool. The viewer is a thin rendering server that receives structured
layout descriptions and renders them — it never executes application code.

```
┌──────────────────────────────────────────────────────────┐
│                     Viewport Viewer                       │
│                                                           │
│  ┌──────────┐  ┌──────────┐  ┌──────────┐  ┌────────┐  │
│  │ App A    │  │ App B    │  │ App C    │  │ Shell  │  │
│  │ region   │  │ region   │  │ region   │  │ region │  │
│  └────┬─────┘  └────┬─────┘  └────┬─────┘  └───┬────┘  │
│       │              │              │             │       │
│  ┌────┴──────────────┴──────────────┴─────────────┴──┐   │
│  │              Connection Manager                    │   │
│  └────────────────────────────────────────────────────┘   │
│                                                           │
│  ┌─────────────┐  ┌───────────────┐  ┌────────────────┐  │
│  │ Layout      │  │ GPU Renderer  │  │ Text           │  │
│  │ Engine      │  │ (wgpu/Skia)   │  │ Projection     │  │
│  │ (flex/grid) │  │               │  │ Engine         │  │
│  └─────────────┘  └───────────────┘  └────────────────┘  │
│                                                           │
│  ┌──────────────┐  ┌───────────┐  ┌───────────────────┐  │
│  │ Input &      │  │ Audio     │  │ Session / Region  │  │
│  │ Focus Mgr    │  │ Passthru  │  │ Manager (tmux)    │  │
│  └──────────────┘  └───────────┘  └───────────────────┘  │
└──────────────────────────────────────────────────────────┘
```

### Core Design Principles

1. **Text compatibility.** Output of any Viewport application can always be captured as
   plain text. A virtual file provides a live text projection.

2. **Layered adoption.** Legacy terminal programs work unchanged (Tier 0). Programs can
   opt into structured output (Tier 1). Full rich rendering is available (Tier 2).

3. **Application, not document.** No markup language, no page concept. The viewer renders
   what applications tell it to render.

4. **Thin viewer.** No scripting runtime, no network stack in the protocol, no security
   sandbox. The viewer is a layout engine + GPU renderer + input dispatcher, targeting
   ~50-100k lines of code.

5. **Unix philosophy preserved.** Pipes still work. Text flows through fd 0/1/2.
   Structured data flows alongside through the Viewport protocol.

---

## 2. Connection Model

### 2.1 Unix Domain Socket

Each application connects to the viewer via a Unix domain socket:

```
VIEWPORT=unix:///run/user/1000/viewport/sess-a3f2.sock
VIEWPORT_VERSION=2
```

The `VIEWPORT` value is a transport URI; `unix://` is the primary local transport, but
other schemes (tcp, ws, stdio, …) use the same variable. See the transport spec for the
full URI model and supplementary env vars.

**Why sockets over file descriptors:**

- **Multiple connections.** A multiplexed viewer needs N applications each with their
  own channel. Sockets handle this naturally.
- **Dynamic connection.** Child processes connect independently.
- **Reconnection.** Sockets survive viewer restarts.
- **Discoverability.** `env | grep VIEWPORT`.

### 2.2 Tiered Adoption

#### Tier 0: Classic PTY (zero changes)

The viewer creates a PTY. Programs that don't know about Viewport get stdin/stdout/stderr
connected to the PTY slave. ANSI escape codes work. The viewer's ANSI shim parses escape
codes and translates them into the internal render tree.

#### Tier 1: Structured stdio (protocol frames on stdout)

A program that wants structured output writes protocol frames to stdout when
`VIEWPORT=stdio:` (see the transport spec). The viewer detects the `VP` magic bytes and
switches from ANSI parsing to protocol parsing. No new socket connection needed.

#### Tier 2: Full Viewport socket (rich rendering)

Programs that want rich UI connect using the transport named by the `VIEWPORT` URI
(typically `unix://…`). This gives a dedicated bidirectional channel. At this level,
stdout is purely the text projection.

```
Tier 0:  stdout ──[ANSI bytes]──→ Viewer ANSI parser ──→ render tree
Tier 1:  stdout ──[protocol frames]──→ Viewer protocol parser ──→ render + data
Tier 2:  stdout ──[text projection]──→ (available for pipes/capture)
         socket ──[full protocol]──→ Viewer (render tree, data, interaction)
```

---

## 3. Pipeline Integration

### 3.1 Text Pipelines (classic)

`prog_a | prog_b` works unchanged. Kernel pipe, text bytes.

### 3.2 Structured Data Pipelines

*Superseded by §9.1 (2026-12-24): data goes directly from program to program, not through the viewer.*

When a Viewport-aware shell manages a pipeline, it routes structured data between programs:

```
prog_a ──fd1──→ prog_b ──fd1──→ prog_c   (text, classic pipe)
prog_a ═══════→ prog_b ═══════→ prog_c   (structured data, viewer-mediated)
```

### 3.3 Legacy Interop

When a non-Viewport program is the next pipeline stage, the viewer produces the text
projection of upstream structured data and pipes it as classic bytes.

### 3.4 Viewport Stream Chaining

Programs can act as protocol proxies — read protocol messages, modify them, pass through:

```
data-source | vp-header "Status" | vp-filter "active" | vp-theme dark
```

Each stage transforms the message stream. Unknown message types are forwarded verbatim
for forward-compatibility.

---

## 4. Session Management

The viewer manages regions like tmux manages panes. Each connection is assigned to a
region. Standard operations: split, resize, move, close, tab groups, detach/reattach.
These are carried by the single `REGION` (0x07) message type as tagged operations:

```
REGION {op: "split",  direction: "horizontal", command: "/bin/sh"}
REGION {op: "resize", width: 1200, height: 400}
REGION {op: "focus",  focused: true}
```

> **Open design question.** The concrete `REGION` payload schema — the operation set,
> each operation's direction (app→viewer vs viewer→app), and whether the multi-app
> composite layout is viewer-internal or a protocol-level tree — is not yet settled.
> See design-decisions.md → Open Questions → *Region / session management*. (Earlier
> drafts used separate `REGION_REQUEST` / `REGION_RESIZE` / `FOCUS_CHANGE` messages;
> these are consolidated under `REGION`.)

---

## 5. Layout Engine

The viewer provides real layout computation:

- **Flexbox and grid.** The two layout modes that handle essentially every real UI.
  Implemented via a standard layout library (Taffy, ~5k lines of Rust).
- **Flat, per-node styling.** No cascade, no inheritance, no selectors, no specificity.
  ~40-50 style properties total, vs CSS's 500+.
- **Proportional text.** Font families resolved from system fonts. Text shaping via
  HarfBuzz.
- **Native scrolling.** Viewer-managed scroll regions with inertia, scroll bars,
  virtualization.
- **Pixel-precise rendering.** Layout at subpixel precision. Borders and backgrounds
  are style properties rendered by the viewer, not characters.

---

## 6. Remote Access

### 6.1 Mosh-Style Transport

A mosh-style transport replaces SSH for Viewport connections:

- **Multiple logical channels** over one connection: protocol stream, audio, video.
- **State synchronization** on the render tree. Diffs a document tree, which compresses
  far better than character grid diffs.
- **Reconnection.** Server-side daemon holds render tree state.
- **Selective quality degradation.** Drop canvas/image updates on bad connections,
  keep text flowing.

### 6.2 Viewer-Level Latency Handling

The viewer handles common interactions locally without round-trips:

- **Text input:** Viewer manages editing locally, sends value-change events. No
  round-trip per keystroke.
- **Scrolling:** Viewer scrolls cached content locally, pre-fetches from the app.
- **Hover states:** Entirely local.

These are built into all viewer implementations and work automatically.

### 6.3 Application-Level Latency: The Proxy Pattern

For latency-sensitive interactions beyond what the viewer handles natively (e.g.
filter-as-you-type, optimistic state changes), latency compensation is an
**application-layer concern**, not a protocol concern.

```
Without proxy:   remote app ←→ [network] ←→ viewer
With proxy:      remote app ←→ [network] ←→ local proxy ←→ viewer
```

A **local proxy** is app-provided code that runs on the user's machine. It speaks the
Viewport protocol in both directions — it's a protocol consumer on the remote side and
a protocol producer to the local viewer. For most messages, it's a pass-through. For
latency-sensitive interactions, it:

1. Forwards the input event to the remote app
2. Immediately produces a predicted tree update for the viewer
3. When the real response arrives, reconciles (replaces prediction with truth)

**Why proxy instead of viewer-side scripting:**

- The proxy is real code, not limited by declarative constraints.
- It's app-specific, so it understands the app's semantics.
- The protocol stays simple — no filter/binding/expression primitives.
- The viewer stays simple — it just renders what it receives.
- It's optional — apps work fine without a proxy, just with latency.

**Built 2026-12-26** in Zig as a library, without predictions: see [remote.md](./remote.md), *The proxy*. The "browser" and
"terminal" below are what it calls a shell.

**How it reaches the user, and what it may do:** see §6.4, which replaces the earlier table of trust levels.

**The "browser" is an app, not the viewer.** Applications that manage connections to
other Viewport apps (with trust UI, proxy approval, etc.) are themselves just apps
rendered by the viewer:

```
Viewer: renders a tree. That's it.

"Terminal" app:  connects to one remote app, runs its proxy if offered.
                 (mosh model — user trusts the remote)

"Browser" app:   manages multiple connections, trust UI, proxy approval.
                 (browser model — untrusted apps)

"IDE" app:       connects to dev tools, runs their proxies, manages layout.
                 (VS Code model — curated extensions)
```

The viewer doesn't know or care about proxies, trust, or networking. The protocol
doesn't need proxy concepts — a proxy is just an application that consumes the protocol
on one side and produces it on the other.

The protocol's only addition is an optional app-advertised field announcing that a
proxy is available (e.g. a URL). Where that field lives is still open: `ENV` is
viewer→app, so it cannot carry an app advertisement, and there is no handshake (see
design-decisions.md → Open Questions → *App-layer proxy surface*). The transport
layer decides whether to fetch and run an advertised proxy based on its trust model.

### 6.4 Shells and Companions (2026-12-26, not built)

"Proxy" was used for two things with opposite trust:

| | Shell | Companion |
|---|---|---|
| Does | Joins several apps, serves several viewers | Runs one app's own code near the user |
| Written by | Whoever makes the viewer or launcher | The app's author |
| Trusted | Yes, the user installed it | No |

**Decided (owner, 2026-12-26):** a companion gets no data and no connections that its app does not have, and only the shell
joins apps. So a companion can tell its author nothing that the app could not, and needs no question to the user. Code that
sees two apps could carry data from one to the other, which is why companions never do.

**What it does have that a remote app has not,** and what limits each:

| New power | Risk | Limit |
|---|---|---|
| Computing on the user's machine | Mining, heat, battery, slowness | Runs only when something arrives, with a budget. Memory cap |
| A clock beside the user's data | Reading other programs through timing | A process of its own, a coarse clock, no threads or shared memory |
| Storage | Recognizing the user later, stale data | A small quota for each app, which the user can see and clear |

**Proposed, to be tested:**

- *Form:* a WebAssembly module, with a few imports: receive and send messages, time, a timer, storage. No network, files,
  other apps, or loading of more code.
- *Delivery:* over the app's own connection, named by its hash and kept. So it always fits the app's version. Native code
  only if the user installs it like any program.
- *Turns:* it gets one message, returns within a budget, and cannot run in between. Over budget it is stopped, and if that
  goes on, dropped: the viewer then talks to the app itself. The viewer never waits for a companion.
- *Not visible:* no turns. The app is told, so that it sends less, and one whole tree brings the companion up to date again.
- *Optional:* the app must work without it. A test mode that turns it off belongs in the tools, as does a limit on its size.
- *Programming it:* cells, rules between them, debouncing and memory, as a library that apps can use too. Where a rule runs
  is then a choice and not a rewrite.

**Why this is not JavaScript in a browser.** There, scripts share the page's thread, memory, identity and network, and the
page is whatever they make of it. Here code is on the far side of a connection, and what the viewer gets is the same
checked tree of elements that it gets from any app. What does not go away by design: opaque code, and apps that in practice
need their companion. The last two proposals above are for that.

---

## 7. Embeddable Viewer Architecture

The protocol supports two viewer connection modes:

```
Socket viewer:     app → serialize → IPC → deserialize → viewer
Embeddable viewer: app → viewer (direct function calls, no serialization)
```

The `EmbeddableViewer` interface extends `ViewerBackend` with direct-call methods:

- `setTree(root)` — Set root tree directly
- `applyPatches(ops)` — Apply patches directly
- `defineSlot(slot, value)` — Define a slot directly
- `getLayout(nodeId)` — Query computed layout rectangle
- `render()` — Render to target output

Render targets: `ansi` (terminal), `framebuffer`, `texture` (GPU), `headless` (testing),
`html` (DOM).

---

## 8. Viewer Implementations

Because Viewport is a protocol, multiple viewer implementations can exist:

| Viewer | Language | Use Case |
|--------|----------|----------|
| **Headless** | TypeScript | Testing, CI, MCP server |
| **DOM (HTML)** | TypeScript | Visual testing, screenshot comparison |
| **ANSI terminal** | TypeScript | Fallback/compatibility |
| **GPU** | TypeScript (stub) + native | Software fallback + wgpu bridge |
| **Zig Embeddable** | Zig | Native embedding, high performance |
| **Native GPU** | Rust (future) | Production use (wgpu + Taffy + HarfBuzz) |

All viewers implement the same view model. Differences are in rendering output, not
behavior. Anything that works in one viewer works in all of them.

---

## 9. Ecosystem

### 9.1 Shell

*Direction since 2026-12-24.* Commands are now mostly run by agents, and people read what happened. So the first user of
these ideas is an agent harness, not a person at a prompt, and compatibility with a harness is enough to be useful. This
replaces the earlier plan of a nushell-like shell with a fallback for dumb terminals.

- **One output, three readers.** A command gives typed results. The person sees a live view (a table to sort, a
  diff to open), the agent gets compact text with a limit on its size, and other programs get the data. All come from the
  same output, so what the person sees is what the agent was told.
- **No new shell language at first.** A harness runs programs and existing shells. Ordinary output still works, as text.
- **Typed data goes directly between programs**, not through the viewer. A viewer in the middle would add a copy, make
  every pipeline depend on a window, and has nothing to add.
- **Full-screen programs** run in an existing terminal library inside an element. Imitating a terminal is no goal.

Open: how a program offers typed results to a harness that does not know Viewport, what the compact text leaves out and
how an agent asks for the rest, and how a person steps in while a command runs.

### 9.2 Compatibility Layers

- **ANSI shim** (built into viewer): Translates legacy ANSI programs to render tree.
- **Ink adapter**: Swap "serialize to ANSI" with "emit Viewport patches."
- **Textual adapter**: Replace the Python output driver.
- **Bubbletea adapter**: Replace the Go renderer.

### 9.3 Rich Coreutils

Showcase applications: `rich-ls`, `rich-ps`, `rich-df` emitting typed records and
rich rendering while writing classic text to stdout.

---

## 10. Observability

The cell/subscription model (§7, and the input-unification work described in
`specs/design-decisions.md`) trades per-widget watchers for a small set of
viewer-owned cells and a slot DAG for derived values. That shape is scalable
by construction (see `specs/research/input-scaling.org`), but scalable
constructions still fail in *specific instances* — an app that redefines a
slot in a loop, or fans a hot input cell out to thousands of derived cells.
Those failures are diagnosed with tooling or not at all: "why did this update
fire" and "why did this re-render" are the questions that kill debugging
sessions in reactive systems. The **cell profiler** (`src/viewer/profiler.ts`,
`CellProfiler`) answers them.

### 10.1 Attachment model

The profiler is opt-in and attached per `ViewerCore`:

```ts
const profiler = new CellProfiler();
viewerCore.attachProfiler(profiler);   // null detaches
```

Every instrumentation site on the hot path (`ViewerCore.writeCell`,
`handleDefine`, `setTheme`, `setUserOverride`, `setPreference`,
`handleSubscribe`, and `SlotTable`'s expression evaluator) is a single
`if (this.profiler)` / `if (this.evalHook)` branch, so an unattached profiler
costs nothing beyond that branch. `SlotTable` only depends on the minimal
`SlotEvalHook` interface (`onEval(slot, evalTimeMs)`), not on the concrete
`CellProfiler` class — the core layer stays independent of the viewer layer.

The harness attaches a profiler by reaching into each viewer's `core`
property at runtime (`(viewer as any).core.attachProfiler(profiler)`);
every `ViewerBackend` implementation constructs a `ViewerCore` under that
name, so this works uniformly across headless/DOM/ANSI/GPU/native without
each viewer needing profiler-specific code.

### 10.2 Counters, dependency graph, causality traces

Per-slot counters (`SlotCounters`): writes, evaluations (expression-cell
resolves, including a derived cell reached only through a `ref` from
another slot's expression), cumulative eval time, propagation fan-out
(dependents dirtied per write, cumulative and max-single-write), and
deliveries split into `delivered` / `coalesced` / `suppressed`:

- **delivered** — an UPDATE actually reached the app (immediate emit, or
  a later drain of a held-back value).
- **coalesced** — a write was held back by the subscription's rate policy
  (`maxRateHz` / `debounceMs`), pending a later delivery.
- **suppressed** — a write was *dropped*: overwritten by a newer value
  under `coalesce: 'latest'` before it was ever sent.

The **dependency graph** (edges: dependent slot → referenced slot) is not
tracked incrementally — `ViewerCore.dumpProfile()` pulls it live from
`SlotTable.dependencyEdges()`, so it's always current with zero staleness
risk.

**Causality traces** are a bounded ring buffer (default 200 traces, 64
steps/trace) of `(source → write → dirtied-dependents → eval → delivery)`
chains, one per top-level operation (`input:<kind>`, `define:<slot>`,
`theme:<name>`, `override:<slot>`, `preference:<slot>`, `subscribe`).
Nested operations (e.g. a `pointer_up` event issuing both a
`POINTER_POSITION` and a `CLICK` write) share one trace via a depth
counter — only the outermost begin/end pair files it. Evaluations that
happen synchronously inside the triggering write (the common case:
attach-on-occurrence snapshots) are attributed to that trace; evaluations
from an independent, later render pass are not part of any trace, though
they still land in the per-slot counters. Empty traces (nothing recorded
between begin/end) are dropped rather than polluting the buffer.

`ViewerCore.dumpProfile()` returns the combined `{ slots, edges, traces }`
snapshot (JSON-able); `CellProfiler.topHottest(n)` ranks slots by combined
write+eval activity for a quick "what's hot" report.

### 10.3 Storm detection (harness quality checks)

Three checks run in `src/harness/quality.ts`'s `runQualityChecks()`
(`'warning'` severity — they flag a pattern worth looking at, not a
protocol violation):

| Check | Trips when | Default threshold | Rationale |
|---|---|---|---|
| `write-storms` | a slot is written more than *N* times within a sliding window | 50 writes / 200ms | Any legitimate continuous cell is rate-limited by its subscription's `maxRateHz`/`debounceMs` (typically ≤60Hz); 250 writes/sec to one slot is far above what any policy would allow through, so it signals a runaway loop (bad-pattern #1) rather than real input. |
| `fanout-cascades` | a single write dirties more than *M* dependents | 100 dependents | Ordinary UI derivations fan out to a handful of dependents per token; hundreds dirtied by one write is the "10k expressions over a hot input cell" shape (bad-pattern #2) the scaling analysis calls out as needing a profiler warning. |
| `subscription-policy-gaps` | a continuous, high-native-rate cell (`POINTER_POSITION`, `SCROLL_POSITION`) is subscribed with neither `maxRateHz` nor `debounceMs` | n/a (structural) | These are the two input cells whose native event rate is unbounded (bad-pattern #1's other half: nothing throttles the source, so the app must). |

Both storm checks are no-ops (pass, `info`-level "profiler not attached")
when the run didn't request profiling — they never fail a run that isn't
being profiled. The policy-gap check needs no profiler; it reads
`SUBSCRIBE` messages directly from the harness message log.

### 10.4 Harness integration

```bash
npx tsx src/harness/cli.ts --app counter --profile-cells
npx tsx src/harness/cli.ts --matrix --profile-cells
```

`RunConfig.profileCells` / `runSingle(..., profileCells)` attach a
`CellProfiler` for the run's lifetime; `RunResult.profile` carries the
top-10 hottest slots and any storms observed, printed alongside the
quality report (non-JSON mode) or included in the JSON output.
Thresholds are per-`CellProfiler` constructor options
(`CellProfilerOptions`), not hardcoded, for apps with legitimately
different traffic shapes.
