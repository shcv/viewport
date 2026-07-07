/**
 * Cell profiler tests: per-slot counters (write/eval/fan-out/delivery),
 * causality traces, dependency-edge introspection, and the harness storm
 * checks (write-storm, fan-out cascade, subscription-policy gap) — see
 * specs/research/input-scaling.org → "Observability: the cell profiler"
 * and specs/architecture.md → Observability.
 */

import { describe, it, expect } from 'vitest';
import { SlotTable } from '../../src/core/slot-table.js';
import { ViewerCore } from '../../src/viewer/viewer-core.js';
import { CellProfiler } from '../../src/viewer/profiler.js';
import { InputCell, APP_SLOT_MIN } from '../../src/core/slots.js';
import { MessageType } from '../../src/core/types.js';
import type { DefineMessage, ProtocolMessage, RenderTree, SubscribeMessage } from '../../src/core/types.js';
import { runQualityChecks } from '../../src/harness/quality.js';
import { runSingle } from '../../src/harness/runner.js';
import { createTreePatchBackend } from '../../src/protocol/variants/tree-patch/index.js';
import { createHeadlessViewer } from '../../src/viewer/headless/index.js';
import { counterApp } from '../../src/test-apps/counter.js';

const cell = (value: unknown) => ({ kind: 'cell' as const, value: value as never });

function define(slot: number, value: unknown): DefineMessage {
  return { type: MessageType.DEFINE, slot, value: cell(value) };
}

function emptyTree(): RenderTree {
  return { root: null, nodeIndex: new Map() } as unknown as RenderTree;
}

describe('SlotTable eval hook', () => {
  it('fires only for expression-cell resolves, not literals or compounds', () => {
    const calls: Array<[number, number]> = [];
    const table = new SlotTable();
    table.setEvalHook({ onEval: (slot, ms) => calls.push([slot, ms]) });

    table.define(300, cell(42), 'app');
    table.resolve(300);
    expect(calls).toHaveLength(0); // literal: no expression evaluated

    table.define(301, cell(['add', 1, 2]), 'app');
    table.resolve(301);
    expect(calls.map((c) => c[0])).toEqual([301]);
  });

  it('attributes an eval to the referenced slot when reached only through a ref', () => {
    const calls: number[] = [];
    const table = new SlotTable();
    table.setEvalHook({ onEval: (slot) => calls.push(slot) });

    table.define(300, cell(['add', 1, 1]), 'app'); // expr — will be counted when referenced
    table.define(301, cell(['mul', ['ref', 300], 10]), 'app');
    table.resolve(301);

    // Both the top-level expr (301) and the referenced expr (300) evaluated.
    expect(calls.sort()).toEqual([300, 301]);
  });

  it('dependencyEdges() reflects the live DAG', () => {
    const table = new SlotTable();
    table.define(300, cell(1), 'app');
    table.define(301, cell(['ref', 300]), 'app');
    expect(table.dependencyEdges()).toContainEqual({ from: 301, to: 300 });
  });
});

describe('CellProfiler + ViewerCore: counters', () => {
  function makeCore() {
    const emitted: ProtocolMessage[] = [];
    const profiler = new CellProfiler();
    const core = new ViewerCore((msg) => emitted.push(msg));
    core.attachProfiler(profiler);
    return { core, profiler, emitted };
  }

  it('is a no-op until attached (default disabled)', () => {
    const core = new ViewerCore(() => {});
    expect(core.cellProfiler).toBeNull();
    expect(core.dumpProfile()).toBeNull();
    // Should not throw with no profiler attached.
    core.writeCell(InputCell.CLICK, { target: 1, x: 0, y: 0, button: 0, clickCount: 1 });
  });

  it('counts writes and deliveries for a subscribed occurrence cell', () => {
    const { core, profiler } = makeCore();
    core.handleSubscribe({
      type: MessageType.SUBSCRIBE,
      subscriptions: [{ slot: InputCell.CLICK }],
    });
    core.processInputEvent({ kind: 'click', target: 5, x: 1, y: 2 });

    const counters = profiler.dump().slots.find((s) => s.slot === InputCell.CLICK);
    expect(counters?.writes).toBe(1);
    expect(counters?.delivered).toBe(1);
    expect(counters?.lastWriteSource).toBe('input:click');
  });

  it('records fan-out (dependents dirtied) on a write that has dependents', () => {
    const { core, profiler } = makeCore();
    const BASE = APP_SLOT_MIN;
    core.handleDefine(define(BASE, 1));
    core.handleDefine(define(BASE + 1, ['add', ['ref', BASE], 1]));
    core.handleDefine(define(BASE + 2, ['add', ['ref', BASE + 1], 1]));

    const redefine = profiler.dump().slots.find((s) => s.slot === BASE);
    // First define (no dependents yet) contributes fan-out 0; nothing to
    // assert there. Redefine BASE now dirties BASE+1 and BASE+2.
    profiler.reset();
    core.handleDefine(define(BASE, 5));
    const counters = profiler.dump().slots.find((s) => s.slot === BASE);
    expect(counters?.fanOut).toBe(2);
    expect(counters?.maxFanOut).toBe(2);
    expect(redefine).toBeDefined(); // sanity: earlier snapshot wasn't empty
  });

  it('splits deliveries into delivered/coalesced/suppressed under a rate policy', async () => {
    const { core, profiler } = makeCore();
    core.handleSubscribe({
      type: MessageType.SUBSCRIBE,
      subscriptions: [{ slot: InputCell.POINTER_POSITION, maxRateHz: 10, coalesce: 'latest' }],
    });
    for (const x of [1, 2, 3]) {
      core.writeCell(InputCell.POINTER_POSITION, { x, y: 0, target: null, buttons: 0 });
    }
    const counters = profiler.dump().slots.find((s) => s.slot === InputCell.POINTER_POSITION);
    expect(counters?.delivered).toBe(1); // the leading write
    expect(counters?.coalesced).toBeGreaterThanOrEqual(2); // x=2 and x=3 held
    expect(counters?.suppressed).toBe(1); // x=2 overwritten by x=3 under 'latest'
  });

  it('exposes live dependency edges via dumpProfile()', () => {
    const { core } = makeCore();
    const BASE = APP_SLOT_MIN;
    core.handleDefine(define(BASE, 1));
    core.handleDefine(define(BASE + 1, ['ref', BASE]));
    expect(core.dumpProfile()?.edges).toContainEqual({ from: BASE + 1, to: BASE });
  });
});

describe('CellProfiler: causality traces', () => {
  it('captures a write + delivery chain for one input event', () => {
    const profiler = new CellProfiler();
    const core = new ViewerCore(() => {});
    core.attachProfiler(profiler);
    core.handleSubscribe({
      type: MessageType.SUBSCRIBE,
      subscriptions: [{ slot: InputCell.CLICK }],
    });
    core.processInputEvent({ kind: 'click', target: 5 });

    const traces = profiler.dump().traces;
    expect(traces).toHaveLength(1);
    expect(traces[0].source).toBe('input:click');
    const kinds = traces[0].steps.map((s) => s.kind);
    expect(kinds).toContain('write');
    expect(kinds).toContain('delivered');
  });

  it('does not nest a second trace inside writeCell when one is already open', () => {
    const profiler = new CellProfiler();
    const core = new ViewerCore(() => {});
    core.attachProfiler(profiler);
    // pointer_up internally issues two writeCell calls (position + click);
    // both should land in the single 'input:pointer_up' trace.
    core.processInputEvent({ kind: 'pointer_down', target: 9, x: 1, y: 1 });
    core.processInputEvent({ kind: 'pointer_up', target: 9, x: 1, y: 1 });

    const traces = profiler.dump().traces;
    const upTrace = traces.find((t) => t.source === 'input:pointer_up')!;
    expect(upTrace).toBeDefined();
    const writeSlots = upTrace.steps.filter((s) => s.kind === 'write').map((s) => s.slot);
    expect(writeSlots).toEqual([InputCell.POINTER_POSITION, InputCell.CLICK]);
  });
});

describe('harness quality checks: storm + policy-gap detection', () => {
  it('flags a write-storm', () => {
    const profiler = new CellProfiler();
    const core = new ViewerCore(() => {});
    core.attachProfiler(profiler);
    for (let i = 0; i < 60; i++) {
      core.writeCell(InputCell.POINTER_POSITION, { x: i, y: 0, target: null, buttons: 0 });
    }
    const report = runQualityChecks(emptyTree(), { profiler });
    const check = report.checks.find((c) => c.name === 'write-storms');
    expect(check?.passed).toBe(false);
  });

  it('flags a fan-out cascade', () => {
    const profiler = new CellProfiler();
    const core = new ViewerCore(() => {});
    core.attachProfiler(profiler);
    const BASE = APP_SLOT_MIN;
    core.handleDefine(define(BASE, 1));
    for (let i = 1; i <= 150; i++) {
      core.handleDefine(define(BASE + i, ['add', ['ref', BASE], i]));
    }
    core.handleDefine(define(BASE, 2)); // redefine: dirties all 150 dependents at once

    const report = runQualityChecks(emptyTree(), { profiler });
    const check = report.checks.find((c) => c.name === 'fanout-cascades');
    expect(check?.passed).toBe(false);
    expect(check?.details).toContain(`slot ${BASE}`);
  });

  it('passes (no storms) when no profiler is attached', () => {
    const report = runQualityChecks(emptyTree(), {});
    expect(report.checks.find((c) => c.name === 'write-storms')?.passed).toBe(true);
    expect(report.checks.find((c) => c.name === 'fanout-cascades')?.passed).toBe(true);
  });

  it('flags a high-rate cell subscribed with no delivery policy', () => {
    const subs: SubscribeMessage[] = [
      { type: MessageType.SUBSCRIBE, subscriptions: [{ slot: InputCell.POINTER_POSITION }] },
    ];
    const report = runQualityChecks(emptyTree(), { subscriptions: subs });
    const check = report.checks.find((c) => c.name === 'subscription-policy-gaps');
    expect(check?.passed).toBe(false);
  });

  it('passes when the high-rate cell declares maxRateHz', () => {
    const subs: SubscribeMessage[] = [
      { type: MessageType.SUBSCRIBE, subscriptions: [{ slot: InputCell.POINTER_POSITION, maxRateHz: 30 }] },
    ];
    const report = runQualityChecks(emptyTree(), { subscriptions: subs });
    const check = report.checks.find((c) => c.name === 'subscription-policy-gaps');
    expect(check?.passed).toBe(true);
  });

  it('does not false-positive on a well-behaved test app run through the full harness', () => {
    const result = runSingle(
      counterApp,
      createTreePatchBackend(),
      createHeadlessViewer(),
      [
        ...Array.from({ length: 10 }, () => ({ kind: 'click' as const, target: 7 })),
        ...Array.from({ length: 5 }, () => ({ kind: 'key' as const, key: 'ArrowUp' })),
      ],
      undefined,
      true, // profileCells
    );
    expect(result.quality.passed).toBe(true);
    expect(result.quality.checks.find((c) => c.name === 'write-storms')?.passed).toBe(true);
    expect(result.quality.checks.find((c) => c.name === 'fanout-cascades')?.passed).toBe(true);
    expect(result.profile?.storms).toHaveLength(0);
    expect(result.profile?.hottest.length).toBeGreaterThan(0);
  });
});
