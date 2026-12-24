/**
 * Subscription-surface tests: per-subscription delivery policy
 * (maxRateHz throttle, debounceMs, latest|batch coalescing),
 * attach-on-occurrence snapshots, and the SDK input router.
 */

import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { ViewerCore } from '../../src/viewer/viewer-core.js';
import { InputCell } from '../../src/core/slots.js';
import { RecordingConnection, cellInput } from '../../src/app-sdk/index.js';
import type { CellUpdate, ProtocolMessage, UpdateMessage } from '../../src/core/types.js';
import { MessageType } from '../../src/core/types.js';

function makeCore() {
  const emitted: ProtocolMessage[] = [];
  const core = new ViewerCore((msg) => emitted.push(msg));
  return { core, emitted };
}

function updatesFor(emitted: ProtocolMessage[], slot: number): CellUpdate[] {
  return emitted
    .filter((m): m is UpdateMessage => m.type === MessageType.UPDATE)
    .flatMap((m) => m.updates)
    .filter((u) => u.slot === slot);
}

function pointer(core: ViewerCore, x: number) {
  core.writeCell(InputCell.POINTER_POSITION, { x, y: 0, target: null, buttons: 0 });
}

describe('delivery policy: maxRateHz (leading + trailing throttle)', () => {
  beforeEach(() => vi.useFakeTimers());
  afterEach(() => vi.useRealTimers());

  it('collapses a burst to leading + latest trailing', () => {
    const { core, emitted } = makeCore();
    core.handleSubscribe({
      type: MessageType.SUBSCRIBE,
      subscriptions: [{ slot: InputCell.POINTER_POSITION, maxRateHz: 10 }], // 100ms window
    });
    for (const x of [1, 2, 3, 4, 5]) pointer(core, x);
    let got = updatesFor(emitted, InputCell.POINTER_POSITION);
    expect(got.map((u) => (u.value as { x: number }).x)).toEqual([1]);

    vi.advanceTimersByTime(100);
    got = updatesFor(emitted, InputCell.POINTER_POSITION);
    expect(got.map((u) => (u.value as { x: number }).x)).toEqual([1, 5]);
  });

  it('coalesce batch delivers every held value in order', () => {
    const { core, emitted } = makeCore();
    core.handleSubscribe({
      type: MessageType.SUBSCRIBE,
      subscriptions: [{ slot: InputCell.POINTER_POSITION, maxRateHz: 10, coalesce: 'batch' }],
    });
    for (const x of [1, 2, 3, 4]) pointer(core, x);
    vi.advanceTimersByTime(100);
    const got = updatesFor(emitted, InputCell.POINTER_POSITION);
    expect(got.map((u) => (u.value as { x: number }).x)).toEqual([1, 2, 3, 4]);
  });

  it('a write after the cooldown is immediate again', () => {
    const { core, emitted } = makeCore();
    core.handleSubscribe({
      type: MessageType.SUBSCRIBE,
      subscriptions: [{ slot: InputCell.POINTER_POSITION, maxRateHz: 10 }],
    });
    pointer(core, 1);
    vi.advanceTimersByTime(150);
    pointer(core, 2);
    const got = updatesFor(emitted, InputCell.POINTER_POSITION);
    expect(got.map((u) => (u.value as { x: number }).x)).toEqual([1, 2]);
  });
});

describe('delivery policy: debounceMs (trailing, settled value)', () => {
  beforeEach(() => vi.useFakeTimers());
  afterEach(() => vi.useRealTimers());

  it('delivers only the latest value once quiet', () => {
    const { core, emitted } = makeCore();
    core.handleSubscribe({
      type: MessageType.SUBSCRIBE,
      subscriptions: [{ slot: InputCell.SCROLL_POSITION, debounceMs: 50 }],
    });
    for (const top of [10, 20, 30]) {
      core.writeCell(InputCell.SCROLL_POSITION, { target: 1, scrollTop: top, scrollLeft: 0 });
      vi.advanceTimersByTime(20); // keeps resetting the quiet timer
    }
    expect(updatesFor(emitted, InputCell.SCROLL_POSITION)).toHaveLength(0);

    vi.advanceTimersByTime(50);
    const got = updatesFor(emitted, InputCell.SCROLL_POSITION);
    expect(got.map((u) => (u.value as { scrollTop: number }).scrollTop)).toEqual([30]);
  });
});

describe('occurrence cells are never rate-limited or dropped', () => {
  beforeEach(() => vi.useFakeTimers());
  afterEach(() => vi.useRealTimers());

  it('every click delivers immediately even with maxRateHz set', () => {
    const { core, emitted } = makeCore();
    core.handleSubscribe({
      type: MessageType.SUBSCRIBE,
      subscriptions: [{ slot: InputCell.CLICK, maxRateHz: 1 }],
    });
    for (let i = 0; i < 3; i++) {
      core.processInputEvent({ kind: 'click', target: 5, x: i, y: 0 });
    }
    expect(updatesFor(emitted, InputCell.CLICK)).toHaveLength(3);
  });
});

describe('attach-on-occurrence', () => {
  it('click deliveries snapshot the attached pointer-position cell', () => {
    const { core, emitted } = makeCore();
    core.handleSubscribe({
      type: MessageType.SUBSCRIBE,
      subscriptions: [{ slot: InputCell.CLICK, attach: [InputCell.POINTER_POSITION] }],
    });
    // Move the pointer (unsubscribed — still tracked as viewer state).
    core.processInputEvent({ kind: 'pointer_move', x: 42, y: 17 });
    core.processInputEvent({ kind: 'click', target: 5, x: 42, y: 17 });

    const got = updatesFor(emitted, InputCell.CLICK);
    expect(got).toHaveLength(1);
    const snap = got[0].attach?.[InputCell.POINTER_POSITION] as { x: number; y: number };
    expect(snap).toBeDefined();
    expect(snap.x).toBe(42);
    expect(snap.y).toBe(17);
  });

  it('no attach field when the subscription declares none', () => {
    const { core, emitted } = makeCore();
    core.handleSubscribe({
      type: MessageType.SUBSCRIBE,
      subscriptions: [{ slot: InputCell.CLICK }],
    });
    core.processInputEvent({ kind: 'click', target: 5 });
    expect(updatesFor(emitted, InputCell.CLICK)[0].attach).toBeUndefined();
  });
});

describe('SDK input router (cellInput)', () => {
  it('subscribes lazily and records subscription options', () => {
    const conn = new RecordingConnection();
    cellInput(conn)
      .onClick(1, () => {})
      .onClick(2, () => {}) // same cell — no second subscription
      .onPointerMove(() => {}, { maxRateHz: 30 });
    expect(conn.subscriptions.map((s) => s.slot)).toEqual([
      InputCell.CLICK,
      InputCell.POINTER_POSITION,
    ]);
    expect(conn.subscriptions[1].maxRateHz).toBe(30);
  });

  it('routes clicks by target id', () => {
    const conn = new RecordingConnection();
    const hits: string[] = [];
    cellInput(conn)
      .onClick([1, 2], () => hits.push('a'))
      .onClick(3, () => hits.push('b'))
      .onClick(() => hits.push('any'));
    conn.simulateCellUpdate({
      slot: InputCell.CLICK,
      value: { target: 2, x: 0, y: 0, button: 0, clickCount: 1, seq: 1 },
      seq: 1,
    });
    conn.simulateCellUpdate({
      slot: InputCell.CLICK,
      value: { target: 9, x: 0, y: 0, button: 0, clickCount: 1, seq: 2 },
      seq: 2,
    });
    expect(hits).toEqual(['a', 'any', 'any']);
  });

  it('filters keys by name and ignores release phases', () => {
    const conn = new RecordingConnection();
    const hits: string[] = [];
    cellInput(conn).onKey(['Enter', ' '], () => hits.push('activate'));
    conn.simulateCellUpdate({
      slot: InputCell.KEY,
      value: { key: 'Enter', phase: 'press', target: null, seq: 1 },
      seq: 1,
    });
    conn.simulateCellUpdate({
      slot: InputCell.KEY,
      value: { key: 'Enter', phase: 'release', target: null, seq: 2 },
      seq: 2,
    });
    conn.simulateCellUpdate({
      slot: InputCell.KEY,
      value: { key: 'x', phase: 'press', target: null, seq: 3 },
      seq: 3,
    });
    expect(hits).toEqual(['activate']);
  });

  it('routes text commits per input node', () => {
    const conn = new RecordingConnection();
    const commits: string[] = [];
    cellInput(conn).onTextCommit(7, (c) => commits.push(c.text));
    conn.simulateCellUpdate({
      slot: InputCell.TEXT_COMMIT,
      value: { target: 7, text: 'hello', source: 'keyboard', seq: 1 },
      seq: 1,
    });
    conn.simulateCellUpdate({
      slot: InputCell.TEXT_COMMIT,
      value: { target: 8, text: 'other', source: 'keyboard', seq: 2 },
      seq: 2,
    });
    expect(commits).toEqual(['hello']);
  });
});

describe('policy fields survive the wire (backends)', () => {
  it('opcodes + canonical round-trip subscriptions and attach', async () => {
    const { createOpcodeBackend } = await import(
      '../../src/protocol/variants/opcodes/index.js'
    );
    const { CanonicalBackend } = await import('../../src/protocol/encoding.js');
    const sub = {
      type: MessageType.SUBSCRIBE as const,
      subscriptions: [
        { slot: 130, maxRateHz: 30, coalesce: 'batch' as const },
        { slot: 131, attach: [130], debounceMs: 16 },
      ],
    };
    const upd = {
      type: MessageType.UPDATE as const,
      updates: [{ slot: 131, value: { target: 3, seq: 1 }, seq: 1, attach: { 130: { x: 4 } } }],
    };
    for (const backend of [createOpcodeBackend(), new CanonicalBackend()]) {
      const sub2 = backend.decode(backend.encode(sub), sub.type);
      expect(sub2).toEqual(sub);
      const upd2 = backend.decode(backend.encode(upd), upd.type) as UpdateMessage;
      expect(upd2.updates[0].attach?.[130]).toEqual({ x: 4 });
    }
  });
});
