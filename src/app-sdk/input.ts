/**
 * Cell-driven input helpers — the standard way apps consume input.
 *
 * Input unification (2026-07-06): subscriptions to viewer-owned input
 * cells are the ONLY way apps receive input. These helpers make the
 * standard subscriptions trivial — one dispatcher per connection,
 * lazy per-cell subscription, and target-id routing — so an app never
 * hand-rolls the UPDATE switch:
 *
 *   const input = cellInput(conn);
 *   input.onClick([ID.INC_BTN, ID.INC_LABEL], () => { count++; render(); });
 *   input.onKey(['ArrowUp', 'k'], () => { count++; render(); });
 *   input.onTextCommit(ID.FILTER, (commit) => setFilter(commit.text));
 *
 * Advanced subscriptions (rate limits, debounce, batch coalescing,
 * attach-on-occurrence snapshots) pass Subscription options through:
 *
 *   input.onPointerMove((p) => track(p), { maxRateHz: 30 });
 *   input.onClick(ID.MAP, handler, { attach: [InputCell.POINTER_POSITION] });
 */

import type { AppConnection, CellUpdate, Subscription } from '../core/types.js';
import { InputCell } from '../core/slots.js';

// ── Standard cell value shapes ──────────────────────────────────────

export interface ClickValue {
  target: number | null;
  x: number;
  y: number;
  button: number;
  clickCount: number;
  seq: number;
}

export interface KeyValue {
  key: string;
  phase: 'press' | 'repeat' | 'release';
  target: number | null;
  seq: number;
}

export interface TextCommitValue {
  target: number | null;
  text: string;
  source: 'keyboard' | 'ime' | 'paste' | 'autocomplete';
  seq: number;
}

export interface ScrollValue {
  target: number | null;
  scrollTop: number;
  scrollLeft: number;
  seq: number;
}

export interface FocusValue {
  target: number | null;
  seq: number;
}

export interface PointerValue {
  x: number;
  y: number;
  target: number | null;
  buttons: number;
  seq: number;
}

export type SubscriptionOptions = Omit<Subscription, 'slot'>;

type Handler = (value: never, update: CellUpdate) => void;

interface Registration {
  targets: Set<number> | null;
  keys: Set<string> | null;
  fn: (value: unknown, update: CellUpdate) => void;
}

/** Per-connection input router over the standard input cells. */
export class InputCells {
  private conn: AppConnection;
  private registrations = new Map<number, Registration[]>();
  private subscribed = new Set<number>();
  private dispatcherInstalled = false;

  constructor(conn: AppConnection) {
    this.conn = conn;
  }

  /** Clicks, optionally routed to specific target node ids. */
  onClick(fn: (click: ClickValue, update: CellUpdate) => void, opts?: SubscriptionOptions): this;
  onClick(
    targets: number | number[],
    fn: (click: ClickValue, update: CellUpdate) => void,
    opts?: SubscriptionOptions,
  ): this;
  onClick(
    targetsOrFn: number | number[] | ((click: ClickValue, update: CellUpdate) => void),
    fnOrOpts?: ((click: ClickValue, update: CellUpdate) => void) | SubscriptionOptions,
    opts?: SubscriptionOptions,
  ): this {
    return this.route(InputCell.CLICK, targetsOrFn, fnOrOpts, opts);
  }

  /** Key occurrences, optionally filtered to specific keys. */
  onKey(fn: (key: KeyValue, update: CellUpdate) => void, opts?: SubscriptionOptions): this;
  onKey(
    keys: string | string[],
    fn: (key: KeyValue, update: CellUpdate) => void,
    opts?: SubscriptionOptions,
  ): this;
  onKey(
    keysOrFn: string | string[] | ((key: KeyValue, update: CellUpdate) => void),
    fnOrOpts?: ((key: KeyValue, update: CellUpdate) => void) | SubscriptionOptions,
    opts?: SubscriptionOptions,
  ): this {
    if (typeof keysOrFn === 'function') {
      this.register(
        InputCell.KEY,
        null,
        null,
        keysOrFn as (value: unknown, update: CellUpdate) => void,
        fnOrOpts as SubscriptionOptions,
      );
    } else {
      const keys = new Set(Array.isArray(keysOrFn) ? keysOrFn : [keysOrFn]);
      this.register(
        InputCell.KEY,
        null,
        keys,
        fnOrOpts as (value: unknown, update: CellUpdate) => void,
        opts,
      );
    }
    return this;
  }

  /** Committed text (viewer-managed editing), optionally per input node. */
  onTextCommit(
    fn: (commit: TextCommitValue, update: CellUpdate) => void,
    opts?: SubscriptionOptions,
  ): this;
  onTextCommit(
    targets: number | number[],
    fn: (commit: TextCommitValue, update: CellUpdate) => void,
    opts?: SubscriptionOptions,
  ): this;
  onTextCommit(
    targetsOrFn:
      | number
      | number[]
      | ((commit: TextCommitValue, update: CellUpdate) => void),
    fnOrOpts?: ((commit: TextCommitValue, update: CellUpdate) => void) | SubscriptionOptions,
    opts?: SubscriptionOptions,
  ): this {
    return this.route(InputCell.TEXT_COMMIT, targetsOrFn, fnOrOpts, opts);
  }

  /** Scroll position (continuous — consider debounceMs/maxRateHz). */
  onScroll(fn: (scroll: ScrollValue, update: CellUpdate) => void, opts?: SubscriptionOptions): this;
  onScroll(
    targets: number | number[],
    fn: (scroll: ScrollValue, update: CellUpdate) => void,
    opts?: SubscriptionOptions,
  ): this;
  onScroll(
    targetsOrFn: number | number[] | ((scroll: ScrollValue, update: CellUpdate) => void),
    fnOrOpts?: ((scroll: ScrollValue, update: CellUpdate) => void) | SubscriptionOptions,
    opts?: SubscriptionOptions,
  ): this {
    return this.route(InputCell.SCROLL_POSITION, targetsOrFn, fnOrOpts, opts);
  }

  /** Focus-owner changes. */
  onFocusChange(
    fn: (focus: FocusValue, update: CellUpdate) => void,
    opts?: SubscriptionOptions,
  ): this {
    this.register(
      InputCell.FOCUSED_NODE,
      null,
      null,
      fn as (value: unknown, update: CellUpdate) => void,
      opts,
    );
    return this;
  }

  /** Pointer position (continuous — pass maxRateHz unless you want raw rate). */
  onPointerMove(
    fn: (pointer: PointerValue, update: CellUpdate) => void,
    opts?: SubscriptionOptions,
  ): this {
    this.register(
      InputCell.POINTER_POSITION,
      null,
      null,
      fn as (value: unknown, update: CellUpdate) => void,
      opts,
    );
    return this;
  }

  /** Subscribe any cell with full policy control and a raw handler. */
  onCell(
    slot: number,
    fn: (value: unknown, update: CellUpdate) => void,
    opts?: SubscriptionOptions,
  ): this {
    this.register(slot, null, null, fn, opts);
    return this;
  }

  // ── Internals ─────────────────────────────────────────────────────

  private route(
    slot: number,
    targetsOrFn: number | number[] | ((value: never, update: CellUpdate) => void),
    fnOrOpts?: Handler | SubscriptionOptions,
    opts?: SubscriptionOptions,
  ): this {
    if (typeof targetsOrFn === 'function') {
      this.register(
        slot,
        null,
        null,
        targetsOrFn as (value: unknown, update: CellUpdate) => void,
        fnOrOpts as SubscriptionOptions,
      );
    } else {
      const ids = new Set(Array.isArray(targetsOrFn) ? targetsOrFn : [targetsOrFn]);
      this.register(
        slot,
        ids,
        null,
        fnOrOpts as (value: unknown, update: CellUpdate) => void,
        opts,
      );
    }
    return this;
  }

  private register(
    slot: number,
    targets: Set<number> | null,
    keys: Set<string> | null,
    fn: (value: unknown, update: CellUpdate) => void,
    opts?: SubscriptionOptions,
  ): void {
    if (!this.dispatcherInstalled) {
      this.dispatcherInstalled = true;
      this.conn.onCellUpdate((update) => this.dispatch(update));
    }
    let list = this.registrations.get(slot);
    if (!list) this.registrations.set(slot, (list = []));
    list.push({ targets, keys, fn });
    // Subscribe after the handler is registered so a synchronous
    // current-value answer (harness transport) reaches it.
    if (!this.subscribed.has(slot) || opts) {
      this.subscribed.add(slot);
      this.conn.subscribe([{ slot, ...opts }]);
    }
  }

  private dispatch(update: CellUpdate): void {
    const list = this.registrations.get(update.slot);
    if (!list) return;
    const value = update.value as Record<string, unknown> | null;
    for (const reg of list) {
      if (reg.targets) {
        const target = value?.target;
        if (typeof target !== 'number' || !reg.targets.has(target)) continue;
      }
      if (reg.keys) {
        const key = value?.key;
        if (typeof key !== 'string' || !reg.keys.has(key)) continue;
        const phase = (value?.phase as string | undefined) ?? 'press';
        if (phase === 'release') continue; // act on press/repeat, like toolkits do
      }
      reg.fn(value, update);
    }
  }
}

/** Create the input router for a connection. */
export function cellInput(conn: AppConnection): InputCells {
  return new InputCells(conn);
}
