/**
 * ViewerCore — shared viewer-side machinery for the slot/cell model.
 *
 * Encapsulates everything the settled cell/state/theming decisions add to
 * a viewer, so each viewer implementation (headless, ANSI, DOM, …) stays a
 * renderer:
 *
 *   - SlotTable ownership: DEFINE validation (reserved ranges, expression
 *     structure, DAG) with atomic failure reported via ERROR.
 *   - Theme population (standard tokens are viewer-populated and
 *     viewer-private) and per-slot user overrides.
 *   - Input cells: viewer-side InputEvents are mapped onto standard cell
 *     writes; subscribed cells emit UPDATE messages viewer→app. This is
 *     the ONLY app-facing input path (input unification, 2026-07-06).
 *   - Subscription policy: per-subscription rate limiting (maxRateHz,
 *     leading+trailing), trailing debounce (debounceMs), latest|batch
 *     coalescing, and attach-on-occurrence snapshots. Occurrence cells
 *     are never rate-limited, dropped, or coalesced.
 *   - Preference cells: SUBSCRIBE is the elicitation; the core answers
 *     from its preference config (user policy) and keeps subscribers
 *     current on preference changes.
 *   - Viewer-set node states (hover/focus/pressed …) merged with app-set
 *     props.states for slot resolution.
 */

import type {
  DefineMessage,
  InputEvent,
  ProtocolMessage,
  RenderNode,
  SlotValue,
  SubscribeMessage,
  Subscription,
  CellUpdate,
} from '../core/types.js';
import { MessageType } from '../core/types.js';
import { SlotTable, LIGHT_THEME, DARK_THEME, type Resolved } from '../core/slot-table.js';
import type { CellValue } from '../core/types.js';
import {
  InputCell,
  PreferenceCell,
  isSubscribable,
  OCCURRENCE_CELLS,
} from '../core/slots.js';
import { CellProfiler, type ProfilerDump } from './profiler.js';

/** Built-in theme names (a real viewer would load user themes). */
export type ThemeName = 'light' | 'dark';

/** A registered subscription plus its delivery-policy state. */
interface ActiveSubscription {
  sub: Subscription;
  /** Cooldown/debounce timer, when a rate policy is active. */
  timer: ReturnType<typeof setTimeout> | null;
  /** Updates held back by the policy ('latest' keeps at most one). */
  pending: CellUpdate[];
}

export class ViewerCore {
  readonly slots = new SlotTable();

  private subscriptions = new Map<number, ActiveSubscription>();
  private cellSeqs = new Map<number, number>();
  /** nodeId → viewer-set state keys (hover, focus, pressed, …). */
  private viewerStates = new Map<number, Set<string>>();
  private hoverNode: number | null = null;
  private focusNode: number | null = null;
  private pressedNode: number | null = null;
  /** Last input modality; keyboard-modality focus gains focus-visible. */
  private modality: 'keyboard' | 'pointer' | 'touch' = 'keyboard';
  private emit: (msg: ProtocolMessage) => void;

  /** Preference answers under user policy (viewer config). */
  preferences: Map<number, unknown> = defaultPreferences();

  private themeName: ThemeName = 'light';

  /** Opt-in cell profiler (see profiler.ts); null costs nothing on the hot path. */
  private profiler: CellProfiler | null = null;

  constructor(emit: (msg: ProtocolMessage) => void) {
    this.emit = emit;
    this.slots.applyTheme(LIGHT_THEME);
  }

  /** Attach (or, with null, detach) a CellProfiler. Disabled by default. */
  attachProfiler(profiler: CellProfiler | null): void {
    this.profiler = profiler;
    this.slots.setEvalHook(profiler);
  }

  /** Combined profiler snapshot (counters + traces + live dependency edges), or null if unattached. */
  dumpProfile(): ProfilerDump | null {
    if (!this.profiler) return null;
    return { ...this.profiler.dump(), edges: this.slots.dependencyEdges() };
  }

  /** The attached profiler, if any (for topHottest()/storms access). */
  get cellProfiler(): CellProfiler | null {
    return this.profiler;
  }

  // ── Message handling ─────────────────────────────────────────────

  /**
   * Handle an app DEFINE. Returns true if the definition was accepted
   * (so the viewer can mirror it into its RenderTree bookkeeping).
   * Failures are atomic and reported to the app via ERROR.
   */
  handleDefine(msg: DefineMessage): boolean {
    this.profiler?.beginTrace(`define:${msg.slot}`);
    try {
      const result = this.slots.define(msg.slot, msg.value, 'app');
      if (!result.ok && result.error) {
        this.emit({
          type: MessageType.ERROR,
          code: result.error.code,
          message: result.error.message,
          slot: result.error.slot,
        });
        return false;
      }
      this.profiler?.recordWrite(msg.slot);
      this.profiler?.recordFanOut(msg.slot, result.changed);
      return true;
    } finally {
      this.profiler?.endTrace();
    }
  }

  /** Handle SUBSCRIBE: register interest; answer preference cells now. */
  handleSubscribe(msg: SubscribeMessage): void {
    this.profiler?.beginTrace('subscribe');
    try {
      this.handleSubscribeTraced(msg);
    } finally {
      this.profiler?.endTrace();
    }
  }

  private handleSubscribeTraced(msg: SubscribeMessage): void {
    for (const slot of msg.unsubscribe ?? []) {
      const active = this.subscriptions.get(slot);
      if (active?.timer !== null && active?.timer !== undefined) clearTimeout(active.timer);
      this.subscriptions.delete(slot);
    }
    const answers: CellUpdate[] = [];
    for (const sub of msg.subscriptions) {
      if (!isSubscribable(sub.slot)) {
        this.emit({
          type: MessageType.ERROR,
          code: 'subscribe_invalid',
          message: `slot ${sub.slot} is not a subscribable viewer-owned cell`,
          slot: sub.slot,
        });
        continue;
      }
      const previous = this.subscriptions.get(sub.slot);
      if (previous?.timer != null) clearTimeout(previous.timer);
      this.subscriptions.set(sub.slot, { sub, timer: null, pending: [] });

      // Preference cells: subscribing IS the elicitation — answer under
      // user policy immediately.
      if (sub.slot >= PreferenceCell.COLOR_SCHEME && this.preferences.has(sub.slot)) {
        const value = { value: this.preferences.get(sub.slot), seq: this.nextSeq(sub.slot) };
        this.slots.setCell(sub.slot, value);
        answers.push({ slot: sub.slot, value, seq: value.seq });
        continue;
      }
      // Input cells with a current value: deliver the current state so a
      // late subscriber doesn't wait for the next occurrence.
      const current = this.slots.resolve(sub.slot);
      if (current !== null && typeof current === 'object') {
        answers.push({
          slot: sub.slot,
          value: current,
          seq: this.cellSeqs.get(sub.slot) ?? 0,
        });
      }
    }
    if (answers.length > 0) {
      if (this.profiler) for (const a of answers) this.profiler.recordDelivery(a.slot, 'delivered');
      this.emit({ type: MessageType.UPDATE, updates: answers });
    }
  }

  // ── Input → cells + viewer-set states ────────────────────────────

  /**
   * Map a viewer-side InputEvent onto standard input-cell writes and
   * viewer-set node states. The cell writes are the protocol-level truth
   * — nothing else reaches the app (input unification, 2026-07-06).
   */
  processInputEvent(event: InputEvent): void {
    this.profiler?.beginTrace(`input:${event.kind}`);
    try {
      this.processInputEventTraced(event);
    } finally {
      this.profiler?.endTrace();
    }
  }

  private processInputEventTraced(event: InputEvent): void {
    switch (event.kind) {
      case 'click':
        this.setModality('pointer');
        this.writeCell(InputCell.CLICK, {
          target: event.target ?? null,
          x: event.x ?? 0,
          y: event.y ?? 0,
          button: event.button ?? 0,
          clickCount: 1,
        });
        break;

      case 'pointer_down': {
        this.setModality('pointer');
        if (this.pressedNode !== null) this.clearState(this.pressedNode, 'pressed');
        this.pressedNode = event.target ?? null;
        if (this.pressedNode !== null) this.addState(this.pressedNode, 'pressed');
        this.writeCell(InputCell.POINTER_POSITION, {
          x: event.x ?? 0,
          y: event.y ?? 0,
          target: event.target ?? null,
          buttons: event.buttons ?? 1,
        });
        break;
      }

      case 'pointer_up': {
        this.setModality('pointer');
        const wasPressed = this.pressedNode;
        if (wasPressed !== null) this.clearState(wasPressed, 'pressed');
        this.pressedNode = null;
        this.writeCell(InputCell.POINTER_POSITION, {
          x: event.x ?? 0,
          y: event.y ?? 0,
          target: event.target ?? null,
          buttons: event.buttons ?? 0,
        });
        // A press released on the node it started on is a click.
        if (wasPressed !== null && event.target === wasPressed) {
          this.writeCell(InputCell.CLICK, {
            target: wasPressed,
            x: event.x ?? 0,
            y: event.y ?? 0,
            button: event.button ?? 0,
            clickCount: 1,
          });
        }
        break;
      }

      case 'pointer_move':
        this.setModality('pointer');
        this.writeCell(InputCell.POINTER_POSITION, {
          x: event.x ?? 0,
          y: event.y ?? 0,
          target: event.target ?? null,
          buttons: event.buttons ?? 0,
        });
        break;

      case 'hover': {
        if (this.hoverNode !== null) this.clearState(this.hoverNode, 'hover');
        this.hoverNode = event.target ?? null;
        if (this.hoverNode !== null) this.addState(this.hoverNode, 'hover');
        this.writeCell(InputCell.HOVER_TARGET, { target: this.hoverNode });
        break;
      }

      case 'focus': {
        if (this.focusNode !== null) {
          this.clearState(this.focusNode, 'focus');
          this.clearState(this.focusNode, 'focus-visible');
        }
        this.focusNode = event.target ?? null;
        if (this.focusNode !== null) {
          this.addState(this.focusNode, 'focus');
          // focus-visible: only keyboard-modality focus shows the ring.
          if (this.modality === 'keyboard') this.addState(this.focusNode, 'focus-visible');
        }
        this.writeCell(InputCell.FOCUSED_NODE, { target: this.focusNode });
        break;
      }

      case 'blur': {
        if (this.focusNode !== null) {
          this.clearState(this.focusNode, 'focus');
          this.clearState(this.focusNode, 'focus-visible');
        }
        this.focusNode = null;
        this.writeCell(InputCell.FOCUSED_NODE, { target: null });
        break;
      }

      case 'key':
        this.setModality('keyboard');
        this.writeCell(InputCell.KEY, {
          key: event.key ?? '',
          phase: event.phase ?? 'press',
          target: this.focusNode,
        });
        break;

      case 'value_change':
        this.writeCell(InputCell.TEXT_COMMIT, {
          target: event.target ?? null,
          text: event.value ?? '',
          source: 'keyboard',
        });
        break;

      case 'scroll':
        this.writeCell(InputCell.SCROLL_POSITION, {
          target: event.target ?? null,
          scrollTop: event.scrollTop ?? 0,
          scrollLeft: event.scrollLeft ?? 0,
        });
        break;
    }
  }

  /**
   * Write a viewer-owned cell; deliver UPDATE to a subscriber under its
   * delivery policy. Occurrence cells always deliver immediately (never
   * rate-limited, dropped, or coalesced); continuous cells honor the
   * subscription's debounceMs / maxRateHz / coalesce settings.
   */
  writeCell(slot: number, value: Record<string, unknown>): void {
    this.profiler?.beginTrace(`write:${slot}`);
    try {
      this.writeCellTraced(slot, value);
    } finally {
      this.profiler?.endTrace();
    }
  }

  private writeCellTraced(slot: number, value: Record<string, unknown>): void {
    const seq = this.nextSeq(slot);
    const cellValue = { ...value, seq };
    const changed = this.slots.setCell(slot, cellValue);
    this.profiler?.recordWrite(slot);
    this.profiler?.recordFanOut(slot, changed);
    const active = this.subscriptions.get(slot);
    if (!active) return;

    const update: CellUpdate = { slot, value: cellValue, seq };
    const attach = this.snapshotAttach(active.sub);
    if (attach) update.attach = attach;

    const { maxRateHz, debounceMs } = active.sub;
    if (OCCURRENCE_CELLS.has(slot) || (maxRateHz === undefined && debounceMs === undefined)) {
      this.profiler?.recordDelivery(slot, 'delivered');
      this.emit({ type: MessageType.UPDATE, updates: [update] });
      return;
    }

    if (debounceMs !== undefined) {
      // Trailing debounce: deliver once the value has been quiet.
      this.queue(active, update);
      if (active.timer !== null) clearTimeout(active.timer);
      active.timer = setTimeout(() => {
        active.timer = null;
        this.drain(active);
      }, debounceMs);
      return;
    }

    // maxRateHz: leading + trailing throttle. First write in a window
    // delivers immediately; further writes queue and the newest state
    // (or the whole batch) goes out when the window closes.
    const windowMs = 1000 / (maxRateHz as number);
    if (active.timer === null) {
      this.profiler?.recordDelivery(slot, 'delivered');
      this.emit({ type: MessageType.UPDATE, updates: [update] });
      active.timer = setTimeout(() => this.onCooldown(active, windowMs), windowMs);
    } else {
      this.queue(active, update);
    }
  }

  /** Deliver anything held by rate policies now (shutdown, tests). */
  flushPending(): void {
    for (const active of this.subscriptions.values()) {
      if (active.timer !== null) {
        clearTimeout(active.timer);
        active.timer = null;
      }
      this.drain(active);
    }
  }

  /** Cancel policy timers and drop pending deliveries. */
  dispose(): void {
    for (const active of this.subscriptions.values()) {
      if (active.timer !== null) {
        clearTimeout(active.timer);
        active.timer = null;
      }
      active.pending = [];
    }
  }

  // ── Viewer-side user actions ─────────────────────────────────────

  /** Switch the built-in theme (a local re-resolve, never wire traffic). */
  setTheme(name: ThemeName): Set<number> {
    this.themeName = name;
    this.profiler?.beginTrace(`theme:${name}`);
    const changed = this.slots.applyTheme(name === 'dark' ? DARK_THEME : LIGHT_THEME);
    if (this.profiler) for (const slot of changed) this.profiler.recordWrite(slot, `theme:${name}`);
    this.profiler?.endTrace();
    return changed;
  }

  get theme(): ThemeName {
    return this.themeName;
  }

  /** Per-slot user override (atomic substitution); null clears. */
  setUserOverride(slot: number, value: CellValue | null): Set<number> {
    this.profiler?.beginTrace(`override:${slot}`);
    const result = this.slots.override(slot, value === null ? null : { kind: 'cell', value });
    this.profiler?.recordWrite(slot);
    this.profiler?.recordFanOut(slot, result.changed);
    this.profiler?.endTrace();
    return result.changed;
  }

  /**
   * Change a preference (viewer-side user action). Updates the cell and
   * notifies subscribed apps — unsubscribed apps never see it.
   */
  setPreference(slot: number, value: unknown): void {
    this.profiler?.beginTrace(`preference:${slot}`);
    this.preferences.set(slot, value);
    if (this.subscriptions.has(slot)) {
      this.writeCell(slot, { value });
    }
    this.profiler?.endTrace();
  }

  // ── State + resolution for renderers ─────────────────────────────

  /** Active states for a node: app-set (props.states) + viewer-set. */
  statesFor(node: RenderNode): string[] {
    const appStates = (node.props.states as string[] | undefined) ?? [];
    const viewer = this.viewerStates.get(node.id);
    return viewer ? [...appStates, ...viewer] : appStates;
  }

  /** Resolve a possibly-slot-referencing prop in the node's state context. */
  resolveProp(node: RenderNode, prop: string): Resolved {
    return this.slots.resolveProp(node.props[prop], this.statesFor(node));
  }

  // ── Internals ────────────────────────────────────────────────────

  /** Hold an update back under the subscription's coalesce policy. */
  private queue(active: ActiveSubscription, update: CellUpdate): void {
    if ((active.sub.coalesce ?? 'latest') === 'latest') {
      // The value being overwritten (if any) never reaches the app.
      if (active.pending.length > 0) this.profiler?.recordDelivery(active.pending[0].slot, 'suppressed');
      active.pending = [update];
    } else {
      active.pending.push(update);
    }
    this.profiler?.recordDelivery(update.slot, 'coalesced');
  }

  /** Deliver everything a policy has held back. */
  private drain(active: ActiveSubscription): void {
    if (active.pending.length === 0) return;
    if (this.profiler) for (const u of active.pending) this.profiler.recordDelivery(u.slot, 'delivered');
    const updates = active.pending;
    active.pending = [];
    this.emit({ type: MessageType.UPDATE, updates });
  }

  /** Rate-limit window closed: send the trailing value, reopen if it existed. */
  private onCooldown(active: ActiveSubscription, windowMs: number): void {
    active.timer = null;
    if (active.pending.length > 0) {
      this.drain(active);
      active.timer = setTimeout(() => this.onCooldown(active, windowMs), windowMs);
    }
  }

  /** Snapshot the current values of a subscription's attach list. */
  private snapshotAttach(sub: Subscription): Record<number, unknown> | undefined {
    if (!sub.attach || sub.attach.length === 0) return undefined;
    const snap: Record<number, unknown> = {};
    for (const slot of sub.attach) {
      const value = this.slots.resolve(slot);
      if (value !== null) snap[slot] = value;
    }
    return snap;
  }

  /** Track input modality; writes the INPUT_MODALITY cell on change. */
  private setModality(modality: 'keyboard' | 'pointer' | 'touch'): void {
    if (this.modality === modality) return;
    this.modality = modality;
    this.writeCell(InputCell.INPUT_MODALITY, { modality });
  }

  private addState(nodeId: number, state: string): void {
    let set = this.viewerStates.get(nodeId);
    if (!set) this.viewerStates.set(nodeId, (set = new Set()));
    set.add(state);
  }

  private clearState(nodeId: number, state: string): void {
    const set = this.viewerStates.get(nodeId);
    if (set) {
      set.delete(state);
      if (set.size === 0) this.viewerStates.delete(nodeId);
    }
  }

  private nextSeq(slot: number): number {
    const next = (this.cellSeqs.get(slot) ?? 0) + 1;
    this.cellSeqs.set(slot, next);
    return next;
  }
}

/** Default preference answers (viewer config / user policy). */
function defaultPreferences(): Map<number, unknown> {
  return new Map<number, unknown>([
    [PreferenceCell.COLOR_SCHEME, 'light'],
    [PreferenceCell.REDUCED_MOTION, 'no-preference'],
    [PreferenceCell.CONTRAST, 'no-preference'],
    [PreferenceCell.FORCED_COLORS, 'none'],
    [PreferenceCell.REDUCED_TRANSPARENCY, 'no-preference'],
    [PreferenceCell.BOLD_TEXT, false],
    [PreferenceCell.TEXT_SCALE, 0],
    [PreferenceCell.MAIN_MODIFIER, 'control'],
  ]);
}
