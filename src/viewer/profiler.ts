/**
 * CellProfiler — opt-in observability for the slot/cell model.
 *
 * Answers "why did this update fire" and "why did this re-render" for
 * apps built on subscriptions + derived (expression) cells — the
 * questions the scaling analysis flags as the ones that kill debugging
 * sessions in reactive systems (specs/research/input-scaling.org →
 * "Observability: the cell profiler").
 *
 * Attachment is explicit and optional (`ViewerCore.attachProfiler`); every
 * hook on the hot path is a single `if (this.profiler)` branch (see
 * viewer-core.ts and core/slot-table.ts), so an unattached profiler costs
 * nothing beyond that branch.
 *
 * Model:
 *   - Per-slot counters: writes, evaluations (expression-cell resolves,
 *     including derived cells reached only through a `ref`), cumulative
 *     eval time, propagation fan-out (dependents dirtied per write),
 *     deliveries split into delivered/coalesced/suppressed, last-write
 *     source.
 *   - Dependency graph: pulled live from SlotTable.dependencyEdges() at
 *     dump time (always current, no separate bookkeeping to go stale).
 *   - Causality traces: a bounded ring buffer of (source → write →
 *     dirtied-dependents → eval → delivery) chains, one per top-level
 *     write. Evaluations that happen synchronously inside the write (the
 *     common case: attach-on-occurrence snapshots) are attributed to the
 *     open trace; evaluations from an independent, later render pass are
 *     not part of any trace — they still land in the per-slot counters.
 *   - Storm detection: sliding-window write-rate and single-write fan-out
 *     thresholds, checked as each write/fan-out is recorded. Surfaced
 *     through src/harness/quality.ts.
 */

import type { SlotEvalHook } from '../core/slot-table.js';

export interface SlotCounters {
  slot: number;
  writes: number;
  evaluations: number;
  evalTimeMs: number;
  /** Cumulative dependents dirtied across all writes to this slot. */
  fanOut: number;
  /** Largest single-write fan-out seen (what trips the cascade check). */
  maxFanOut: number;
  delivered: number;
  coalesced: number;
  suppressed: number;
  lastWriteSource: string | null;
}

export interface DependencyEdge {
  /** The dependent slot (the one whose expression contains the ref). */
  from: number;
  /** The slot it references. */
  to: number;
}

export type CausalityStepKind = 'write' | 'dirty' | 'eval' | 'delivered' | 'coalesced' | 'suppressed';

export interface CausalityStep {
  kind: CausalityStepKind;
  slot: number;
  atMs: number;
  detail?: string;
}

export interface CausalityTrace {
  id: number;
  /** What began the chain: 'input:click', 'define:300', 'theme:dark', … */
  source: string;
  startedAtMs: number;
  steps: CausalityStep[];
  /** Steps beyond the per-trace cap were dropped; this is the count. */
  overflow: number;
}

/** Combined snapshot assembled by ViewerCore.dumpProfile() (edges come from SlotTable). */
export interface ProfilerDump {
  slots: SlotCounters[];
  edges: DependencyEdge[];
  traces: CausalityTrace[];
}

export interface WriteStorm {
  kind: 'write-storm';
  slot: number;
  count: number;
  windowMs: number;
}

export interface FanOutCascade {
  kind: 'fanout-cascade';
  slot: number;
  fanOut: number;
  threshold: number;
}

export type StormEvent = WriteStorm | FanOutCascade;

export interface CellProfilerOptions {
  /** Traces retained in the ring buffer. Default 200. */
  traceBufferSize?: number;
  /** Steps retained per trace before overflow-counting kicks in. Default 64. */
  traceStepCap?: number;
  /**
   * Writes to the same slot within this window that trip a write-storm.
   * Default 200ms — see rationale in specs/architecture.md → Observability.
   */
  writeStormWindowMs?: number;
  /** Write count within the window that trips a write-storm. Default 50. */
  writeStormThreshold?: number;
  /** Single-write fan-out (dependents dirtied) that trips a cascade. Default 100. */
  fanoutCascadeThreshold?: number;
}

const DEFAULTS: Required<CellProfilerOptions> = {
  traceBufferSize: 200,
  traceStepCap: 64,
  writeStormWindowMs: 200,
  writeStormThreshold: 50,
  fanoutCascadeThreshold: 100,
};

function now(): number {
  return performance.now();
}

export class CellProfiler implements SlotEvalHook {
  private counters = new Map<number, SlotCounters>();
  private traces: CausalityTrace[] = [];
  private nextTraceId = 1;
  private currentTrace: CausalityTrace | null = null;
  private traceDepth = 0;
  private writeTimestamps = new Map<number, number[]>();
  readonly storms: StormEvent[] = [];
  private readonly opts: Required<CellProfilerOptions>;

  constructor(options: CellProfilerOptions = {}) {
    this.opts = { ...DEFAULTS, ...options };
  }

  // ── Trace lifecycle (nesting-safe: only the outermost pair files a trace) ──

  /** Start (or extend, if already inside one) a causal chain. */
  beginTrace(source: string): void {
    if (this.traceDepth === 0) {
      this.currentTrace = { id: this.nextTraceId++, source, startedAtMs: now(), steps: [], overflow: 0 };
    }
    this.traceDepth++;
  }

  /**
   * Close the outermost trace and file it into the ring buffer — unless
   * nothing was actually recorded (e.g. a SUBSCRIBE with no immediate
   * answer), in which case it's dropped rather than polluting the buffer
   * with empty chains.
   */
  endTrace(): void {
    if (this.traceDepth === 0) return;
    this.traceDepth--;
    if (this.traceDepth === 0 && this.currentTrace) {
      if (this.currentTrace.steps.length > 0 || this.currentTrace.overflow > 0) {
        this.traces.push(this.currentTrace);
        if (this.traces.length > this.opts.traceBufferSize) this.traces.shift();
      }
      this.currentTrace = null;
    }
  }

  // ── Recording ─────────────────────────────────────────────────────

  recordWrite(slot: number, source?: string): void {
    const c = this.counter(slot);
    c.writes++;
    c.lastWriteSource = source ?? this.currentTrace?.source ?? 'external';
    this.step({ kind: 'write', slot, atMs: now(), detail: c.lastWriteSource });
    this.trackStormWindow(slot);
  }

  /** `dirtied` is the write's own changed-set (self included, per SlotTable convention). */
  recordFanOut(slot: number, dirtied: ReadonlySet<number>): void {
    const count = Math.max(0, dirtied.size - 1);
    const c = this.counter(slot);
    c.fanOut += count;
    if (count > c.maxFanOut) c.maxFanOut = count;
    if (count > 0) this.step({ kind: 'dirty', slot, atMs: now(), detail: `${count} dependent(s)` });
    if (count > this.opts.fanoutCascadeThreshold) {
      this.storms.push({ kind: 'fanout-cascade', slot, fanOut: count, threshold: this.opts.fanoutCascadeThreshold });
    }
  }

  recordDelivery(slot: number, kind: 'delivered' | 'coalesced' | 'suppressed'): void {
    const c = this.counter(slot);
    if (kind === 'delivered') c.delivered++;
    else if (kind === 'coalesced') c.coalesced++;
    else c.suppressed++;
    this.step({ kind, slot, atMs: now() });
  }

  /** SlotEvalHook: SlotTable calls this whenever an expression cell is evaluated. */
  onEval(slot: number, evalTimeMs: number): void {
    const c = this.counter(slot);
    c.evaluations++;
    c.evalTimeMs += evalTimeMs;
    this.step({ kind: 'eval', slot, atMs: now(), detail: `${evalTimeMs.toFixed(3)}ms` });
  }

  // ── Reporting ─────────────────────────────────────────────────────

  /** Slot counters + traces (edges are pulled from SlotTable — see ViewerCore.dumpProfile()). */
  dump(): Omit<ProfilerDump, 'edges'> {
    return {
      slots: [...this.counters.values()].map((c) => ({ ...c })),
      traces: this.traces.map((t) => ({ ...t, steps: [...t.steps] })),
    };
  }

  /** Top-N slots by combined write+eval activity — the "hottest cells" report. */
  topHottest(n = 10): SlotCounters[] {
    return [...this.counters.values()]
      .sort((a, b) => (b.writes + b.evaluations) - (a.writes + a.evaluations))
      .slice(0, n);
  }

  reset(): void {
    this.counters.clear();
    this.traces.length = 0;
    this.currentTrace = null;
    this.traceDepth = 0;
    this.writeTimestamps.clear();
    this.storms.length = 0;
    this.nextTraceId = 1;
  }

  // ── Internals ─────────────────────────────────────────────────────

  private counter(slot: number): SlotCounters {
    let c = this.counters.get(slot);
    if (!c) {
      c = {
        slot, writes: 0, evaluations: 0, evalTimeMs: 0,
        fanOut: 0, maxFanOut: 0, delivered: 0, coalesced: 0, suppressed: 0,
        lastWriteSource: null,
      };
      this.counters.set(slot, c);
    }
    return c;
  }

  private step(entry: CausalityStep): void {
    if (!this.currentTrace) return;
    if (this.currentTrace.steps.length >= this.opts.traceStepCap) {
      this.currentTrace.overflow++;
      return;
    }
    this.currentTrace.steps.push(entry);
  }

  private trackStormWindow(slot: number): void {
    const t = now();
    let ts = this.writeTimestamps.get(slot);
    if (!ts) this.writeTimestamps.set(slot, (ts = []));
    ts.push(t);
    const cutoff = t - this.opts.writeStormWindowMs;
    while (ts.length > 0 && ts[0] < cutoff) ts.shift();
    if (ts.length > this.opts.writeStormThreshold) {
      this.storms.push({ kind: 'write-storm', slot, count: ts.length, windowMs: this.opts.writeStormWindowMs });
    }
  }
}
