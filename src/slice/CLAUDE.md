# Vertical Slice — end-to-end tri-consumption over a real transport

**Status: working proof (2026-07)**

This directory holds the vertical slice that proves Viewport's core thesis end
to end: a single app emission is consumed three ways off the same viewer state,
with bytes crossing a real transport in both directions.

## Why it exists

The main test harness (`src/harness/harness.ts`) wires app → viewer with a direct
`processMessage()` call — nothing is serialized and no input crosses a wire.
That left the central claim ("keep the tree on the wire; render for humans,
project as text, drive as an agent — all at once") unvalidated at runtime. This
slice closes that gap.

## What it does

`E2ESession` (`session.ts`) stands up a real transport (a Unix socket by default,
via the existing `TransportRegistry`), runs the source-side local-state model
(pending → `flush()` → `encodeFrame()` → send), and round-trips input back to
the app as encoded UPDATE frames on subscribed cells (input unification). The flagship app is `git-log`
(`../test-apps/git-log.ts`): a commit list + diff pane over real `git log` / `git
show` output.

Three consumptions, one emission:

1. **Human render** — `session.screenshot()` (ANSI viewer in the demo).
2. **Text projection** — `session.getTextProjection()` (copy-paste / a11y).
3. **Agent drive** — `session.clickByText(...)` injects a click that crosses the
   wire to the app, which patches the diff pane; the patch crosses back.

The `counters` field exposes `appFramesSent / viewerFramesReceived /
updateFramesSent / appUpdateFramesReceived` so a test can assert bytes really moved.

## Run it

```bash
npm run slice                 # live demo against THIS repo's git history
npm run slice -- /path/to/repo
npx vitest run tests/integration/e2e-slice.test.ts   # deterministic proof
```

## Design notes / deliberate scope

- **Encoder behind one boundary.** The wire encoding is used only through the
  `ProtocolBackend` interface (currently the tree-patch CBOR backend). The planned
  CBOR → custom-canonical-binary swap is a one-line change in `session.ts`. See
  `specs/design-decisions.md` → Open Questions → *Payload encoding*.
- **Seq semantics.** App frames carry a monotonic per-message seq; UPDATE frames
  carry the viewer's own session/seq. The viewer→app ordering contract is a known
  open question (see design-decisions.md) — the slice uses a sensible default.
- **ENV crosses the wire.** The session sends ENV on connect and on `resize()`,
  and the git-log app consumes it (two-pane row collapses to a column below its
  width threshold — the structural-adaptation proof). Resize bursts are
  coalesced by `src/viewer/env-coalesce.ts` (leading + trailing throttle),
  enabled via the `envCoalesceMs` session option.
- **Patches, not appends.** Selecting a commit uses `PATCH(set)` on the detail
  pane (the coalescing-safe path), so the slice avoids the known structural-op
  coalescing bug in `SourceState`.
