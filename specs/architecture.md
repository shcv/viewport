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

### 6.4 Apps, Modules and Grants (2026-12-26)

Built for local files and addresses on 2026-12-27: [modules.md](./modules.md) says how.

**An app has a front, a back, or both** (owner, 2026-12-26).

- The *front* is one WebAssembly module that runs near the user. It can be a whole local app, or only make a remote one faster.
- The *back* is a program elsewhere that speaks the protocol. Without a front, the viewer talks to it directly.
- The *shell* is what the user installed: it starts apps, joins them in one view, asks the questions and holds the grants.
  Only the shell joins apps. The viewer itself still runs no app code (design-decisions.md, *Viewer identity*).

This replaces two earlier drafts of the same day: a table of trust levels, and "companions" that could never have more than
their app. That is now the default and not the limit.

**The server is where the app was received from,** and its identity matters (owner). The clearest case is the pattern for the
others: a program that the user starts over SSH has that connection behind it, and the user named the host. Other cases, such as
a link, a mirror, or a server that moved, must name their server as clearly. Details are open.

**Capabilities.** A module starts with messages to the viewer and to its server, a coarse clock and timers. Everything else it
asks for by name, and gets if granted: storage, files, camera, network, GPU, and later others (owner). Whatever satisfies the
interface can be behind the name, such as a picture for a camera. WebAssembly limits what the code
can reach by itself, and not what the shell can offer it. A GPU interface is one of these, so heavy drawing needs no other kind
of app. What it gives to the graphics driver has to be checked, as effects are now.

**Decided:**

1. *Who an app is:* its publisher's signing key, its name, and its server. Grants and storage belong to these three together.
   So a hostile server that offers a well-known signed module does not get the files the user gave it elsewhere.
2. *Signature and hash.* The hash names the exact code, for caching and to notice changes. The signature says that it is the same
   publisher as before, not that the publisher is honest. A new key, or an update that asks for more, stops and asks.
3. *Starting it explicitly* is like `npx`, but with nothing granted beyond the arguments, such as `--dir ~/notes`.
4. *From a link, or offered while running:* the shell asks, outside the app's area, saying what it is, who made it, where it comes
   from and what it wants. A program run over SSH offers its module in the same way.
5. *Without a question* only if it asks for nothing, and the user opened that app or host. Then no lasting storage.
6. *Storage* is given at launch, optional, separate for each app, and the user can see and clear it.

**Proposed, to be tested:**

- Files together with a server mean that the server can read them. A question names the result and not the parts.
- Picking a file in the shell's dialog is a grant for that file. Launch arguments are for scripts and what is started often.
- "Network" names hosts. This computer and the local network are never included and are granted separately.
- A module runs in turns, in a process of its own, with a budget and a memory cap. Over budget it is stopped. Hidden, it gets no
  turns, unless that was granted.
- An app that has a back should work without its front, and the tools should make that easy to try.

**What it does not solve.** Ordinary programs in a terminal have all of the user's access. An app can draw a false password field,
so its identity is always shown outside its area. Running strangers' code depends on the sandbox having no holes.

**Open:** recovery and change of signing keys, how a program offers a module over a terminal connection.

### 6.5 The Terminal First (owner, 2026-12-26)

Viewport's main product is a terminal that goes further, and the framework is what it is built with. Order: a window that runs an
ordinary shell; commands with rich results in the scrollback; local modules with grants; modules offered over SSH; links.
The first four are built (2026-12-27).

- **Full emulation, by a library.** libghostty-vt (MIT, stable C interface since 1.0). This replaces "imitating a terminal is no
  goal" in §9.1. Writing our own is still no goal.
- **What arrives as ordinary output only shows.** It never types into the shell and starts no action. Terminals had holes of
  exactly this kind, and accepting frames on stdout (Tier 1) would invite them again.
- **Both directions.** A Viewport app also runs in an old terminal, or few would risk writing one.
- **No shell of our own.** zsh and others work as they are. Nushell has typed data already and could be connected.

The first step is built, in `terminal/`: tabs and splits, each with a program in a pseudo-terminal.

- It is an ordinary Viewport app. Each program is one drawn area that takes all keys (protocol.md, flag `keys`); the tabs,
  dividers and dialogs are the usual components. A screen reader gets the visible text as the area's description.
- Threads read the programs' output into at most 1 MB each and wake the window. The emulation runs in the window's thread,
  so it needs no locks. A program that prints faster than that waits.
- Programs cannot read the clipboard, ask for the title, or show files as pictures (they can send a picture's bytes, up to
  128 MB in all). Pasting several lines asks first, unless the program marks pastes.
- **What a program asks for waits for a person** (2026-12-27). To fill the clipboard asks each time, unless the settings or an
  "Always here" say otherwise. Notifications only show while the user is elsewhere. A flood of either keeps the last one.
- **Links** open with Ctrl held. `http`, `https` and `mailto` open at once. Any other kind can start any program with any
  file, so it asks. If a program made the link, its real address shows at the bottom.
- **The settings are Ghostty's format and names, and the keys kitty's** where the two differ. People already have such files
  and habits, and a third set would help nobody. The file is our own (`~/.config/viewport/terminal.conf`), since settings
  that we lack would otherwise be reported each time. Commands and their keys are a `Keymap` layer (app-framework.md §10).
- **Shell marks** (OSC 133) come from small files that zsh and bash read at the start. They let the terminal find prompts and
  the output of one command, which step two, rich results, needs as well. Written by us, since the usual ones have licenses
  of their own.
- `TERM` is `xterm-256color`, which every system knows, also over SSH.
- libghostty-vt needs a newer Zig than we use, so `tools/get-terminal-library.sh` builds a pinned version of it apart.

`terminal/README.md` lists the keys, and what Ghostty and kitty have that this has not.

**Apps in a pane** (2026-12-27). Each pane has a socket, and programs in it find it as `VIEWPORT=unix://…`. An app that connects is
shown in place of the lines, and Ctrl+Shift+B goes back and forth. The terminal is a shell for it as in [remote.md](./remote.md), so
the app cannot draw outside the pane, and the terminal's own keys stay the terminal's. The socket is only for this user, which is
the same trust as the pseudo-terminal beside it. Third step, local modules: [modules.md](./modules.md).

### 6.6 Results in the Scrollback (owner, 2026-12-27)

A command can show a table, a tree or a layout of its own among the lines of the terminal. How much of Viewport it uses is up to
the program, and each level works without the one above it:

| | The program sends | What is shown |
|---|---|---|
| 0 | text | text |
| 1 | JSON or CSV | types are guessed, then the default view |
| 2 | an Isoform snapshot: a schema and its records | the default view, with real types |
| 3 | the same, with hints | sizes, bars, titles, hidden columns, what to sort by |
| 4 | the same, with a layout | the program's own layout, once for each row |

**Isoform describes the data, and Viewport how it looks.** An Isoform schema has names, nested messages and lists, and room for
extras that do not change the format. The snapshot profile of Isoform already is "a schema and records", so there is no new
container. Data without a shape are a field of bytes whose type says JSON (bind type 256). Hints and layout are metadata of the
schema (`viewport.hints/1`, `viewport.view/1`), which others can ignore.

**The mark.** Data travel in the ordinary output, in an escape sequence that starts with `ESC _ vp;`:

```
ESC _ vp;show;type=json;name=disks;more=0;BASE64 ESC \
text for when that fails
ESC _ vp;end ESC \
```

`type` is json, csv, tsv or isoform. `more` is how many rows were not sent. So a shell script can do it too. Everything stays
in order and works over SSH. *Rejected:* a socket beside the terminal, which SSH does not carry and which has no place among the lines,
and guessing from the text of known commands.

**When a program may send it.** Like the check for a pipe: only if standard output is a terminal that says so.

- `VIEWPORT_TTY` names the terminal, as in `/dev/pts/5`, and has to be the one that the program writes to. So tmux, or another
  terminal started from this one, which inherit the variable, get text.
- Over SSH the variable is missing. Then the program asks with `ESC _ vp;ask ESC \` and right after it a question that all
  terminals answer (`ESC [ c`). If the answer to the second comes first, it is no.
- Everywhere else it writes text. `vp.marks` has both for programs in Zig.

**A layout never comes without its data.** Sorting, filtering, copying, searching and agents use the data, and a layout that is
broken or too new leaves the default view. The user can always see the table.

**It can only show.** Of a layout, only what arranges and colors elements is taken: no actions, layers, input, shaders, or pictures
other than the built-in icons, and at most 64 elements. Properties follow fields directly: the words, a size between
two limits, or a choice of a color or icon for each word. There are no formulas. Whatever needs an answer from the program is
an app, with grants (steps three and four of §6.5).

**In the terminal** a result takes as many lines as its view needs, 18 at most, and has plain text in them. The lines are links to
an address that only this screen knows. So the terminal library keeps track of them when the window changes size, what
the program clears or overwrites stops being part of a result, and a program cannot claim lines of another result.

- Text that comes with data loses its control characters before it is shown as text, copied or written by `vp table`.
- `type` can also be a media type such as `image/png`. Then an app that the user has for it shows the file ([modules.md](./modules.md) §8).
- Limits: 24 MB for a mark, 64 MB for all results of a screen. The oldest lose their data and stay as text.
- Full-screen programs cannot show results. They get the text for when it fails.

**Results that change** (2026-12-27). `show` can have `live=ID`, with a random ID, and `lines=N` for how much room to
leave. Then these go on with it, also after other output:

```
ESC _ vp;add;live=ID;type=json;BASE64 ESC \     more rows
ESC _ vp;set;live=ID;type=json;BASE64 ESC \     all of it is new
```

- Added fields are matched by name, and new ones become columns. A table keeps about 50,000 rows or 16 MB, and the first ones go.
- Someone who looks at the end sees new rows arrive. Someone who scrolled away, or sorted, stays there.
- It does not say whether the command still runs. A program that is killed cannot tell, so it would be wrong when it matters.
- *Rejected:* printing the table again and again, which fills the scrollback and loses what the user sorted.

**A diff is data with a layout**: rows of file, old line, new line, change and text (`terminal/diff.zig`). The terminal knows
nothing about diffs, so any program could have done this. Outside this terminal `vp` passes a diff on unchanged, so that it can be a
pager for git.

**Times** are shown in the zone of whoever looks, also for a program on another computer. Text in a terminal is in the
local zone, and text for a file or another program in UTC, with a Z.

**For agents** `vp table --brief` prints some rows as CSV and a summary of each column, or the upper parts of a tree, and says what is
missing. Options choose more of it (`--rows`, `--columns`, `--filter`, `--at`).

- It cannot be automatic from a variable that says "an agent runs this" (`AI_AGENT` and others). An agent's output is an ordinary
  file or pipe, just like that of `vp data.csv > saved.csv`, and every program inside inherits the variable. Shortening would silently
  lose data in files.
- So `VIEWPORT_BRIEF=DEVICE:INODE` names the one output that it is for, as `VIEWPORT_TTY` names the terminal. An agent's harness
  can set it for each command: `VIEWPORT_BRIEF=$(stat -Lc %d:%i /proc/$$/fd/1)`.

Not done: changed words in a line of a diff and closing its files, comparing two tables by their keys, a harness that sets
`VIEWPORT_BRIEF`.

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

*Direction since 2026-12-24, amended by §6.5: the terminal for people comes first again.* Commands are now mostly run by agents, and people read what happened. So the first user of
these ideas is an agent harness, not a person at a prompt, and compatibility with a harness is enough to be useful. This
replaces the earlier plan of a nushell-like shell with a fallback for dumb terminals.

- **One output, three readers.** A command gives typed results. The person sees a live view (a table to sort, a
  diff to open), the agent gets compact text with a limit on its size, and other programs get the data. All come from the
  same output, so what the person sees is what the agent was told.
- **No new shell language at first.** A harness runs programs and existing shells. Ordinary output still works, as text.
- **Typed data goes directly between programs**, not through the viewer. A viewer in the middle would add a copy, make
  every pipeline depend on a window, and has nothing to add.
- **Full-screen programs** run in an existing terminal library inside an element (§6.5).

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
