/**
 * SlotTable — the viewer-side slot store with expression cells, compound
 * (state-keyed) values, themes, and user overrides.
 *
 * Implements the settled decisions (design-decisions.md):
 *   - Active slots: expression cells over other slots; DAG enforced at
 *     DEFINE time with atomic failure (slot keeps its previous value).
 *   - Compound values: state-keyed {states: {...}} with key-order
 *     precedence and one-level 'default' fallback; `disabled` suppresses
 *     hover/pressed/focus-visible unconditionally.
 *   - Presentation authority: standard tokens (0–63) are viewer-populated
 *     (theme); token values are viewer-private; user overrides are per-slot
 *     atomic substitutions with no cascade. Provenance of any slot's value
 *     is exactly one of {app value, viewer theme, user override}.
 *   - Invalid propagation: an expression that evaluates INVALID resolves
 *     to the slot's last-good value for that state context, else null
 *     (render unstyled) — evaluation never halts rendering.
 */

import type { CellValue, SlotValue } from './types.js';
import { isCompound, isExpr } from './types.js';
import {
  INVALID,
  type ExprValue,
  collectRefs,
  evaluateExpr,
  toRenderable,
  validateExpr,
} from './expr.js';
import type { ContrastAlgorithm } from './color.js';
import { isColor } from './color.js';
import {
  APP_SLOT_MIN,
  STATE_DEFAULT,
  SUPPRESSED_BY_DISABLED,
  TokenSlot,
} from './slots.js';

export type SlotOrigin = 'app' | 'viewer' | 'user';

/**
 * Optional instrumentation hook: notified whenever an expression cell is
 * evaluated (slot itself, or a slot reached only through a `ref`). Attach
 * via `setEvalHook()`; the hot path checks a single reference (null when
 * disabled), so profiling costs nothing until attached. See
 * viewer/profiler.ts for the concrete implementation (CellProfiler).
 */
export interface SlotEvalHook {
  onEval(slot: number, evalTimeMs: number): void;
}

export interface SlotError {
  code: 'slot_reserved' | 'define_invalid' | 'define_cycle';
  message: string;
  slot: number;
}

export interface DefineResult {
  ok: boolean;
  error?: SlotError;
  /** The defined slot plus all transitive dependents (for dirty marking). */
  changed: Set<number>;
}

/** What resolve() returns: a renderable scalar, a raw cell object (input
 *  cells), a non-cell slot value (style/schema/... passthrough), or null. */
export type Resolved = number | string | boolean | object | null;

export class SlotTable {
  /** Committed values: app DEFINEs and viewer theme/cell writes. */
  private values = new Map<number, SlotValue>();
  /** User overrides — checked before values, atomic per slot. */
  private overrides = new Map<number, SlotValue>();
  /** slot → slots its expression(s) reference. */
  private deps = new Map<number, Set<number>>();
  /** slot → slots that reference it. */
  private dependents = new Map<number, Set<number>>();
  /** Last successfully resolved value per (slot | state-context) key. */
  private lastGood = new Map<string, number | string | boolean>();
  /** Opt-in evaluation-instrumentation hook (see SlotEvalHook). */
  private evalHook: SlotEvalHook | null = null;

  contrastAlgorithm: ContrastAlgorithm = 'wcag2';

  /** Attach (or, with null, detach) an evaluation-instrumentation hook. */
  setEvalHook(hook: SlotEvalHook | null): void {
    this.evalHook = hook;
  }

  /**
   * Dependency edges (dependent → referenced slot), for profiler/introspection
   * dumps. Always reflects current DEFINE state — no separate bookkeeping.
   */
  dependencyEdges(): Array<{ from: number; to: number }> {
    const edges: Array<{ from: number; to: number }> = [];
    for (const [slot, refs] of this.deps) {
      for (const ref of refs) edges.push({ from: slot, to: ref });
    }
    return edges;
  }

  // ── Writes ────────────────────────────────────────────────────────

  /**
   * Define a slot. App-origin defines into reserved ranges are rejected;
   * cell values are validated (expression structure + acyclicity) and
   * failures are atomic: the slot keeps its previous value.
   */
  define(slot: number, value: SlotValue, origin: SlotOrigin = 'app'): DefineResult {
    if (origin === 'app' && slot < APP_SLOT_MIN) {
      return this.fail(slot, 'slot_reserved',
        `slot ${slot} is in the reserved range (< ${APP_SLOT_MIN}); apps may only DEFINE app slots`);
    }

    const err = this.validateSlotValue(slot, value);
    if (err) return err;

    const target = origin === 'user' ? this.overrides : this.values;
    target.set(slot, value);
    this.setDeps(slot, this.refsOf(slot));
    return { ok: true, changed: this.withDependents(slot) };
  }

  /** User override: atomic substitution of a slot's value; null clears. */
  override(slot: number, value: SlotValue | null): DefineResult {
    if (value === null) {
      this.overrides.delete(slot);
      this.setDeps(slot, this.refsOf(slot));
      return { ok: true, changed: this.withDependents(slot) };
    }
    return this.define(slot, value, 'user');
  }

  /**
   * Viewer-side raw cell write (input cells, preference cells). No
   * validation — the value is stored as an opaque object and returned
   * as-is from resolve(). Returns the changed-slot set.
   */
  setCell(slot: number, value: unknown): Set<number> {
    this.values.set(slot, { kind: 'cell', value: value as CellValue });
    return this.withDependents(slot);
  }

  /** Populate standard theme tokens (viewer origin). */
  applyTheme(theme: Record<number, CellValue>): Set<number> {
    const changed = new Set<number>();
    for (const [slotStr, value] of Object.entries(theme)) {
      const slot = Number(slotStr);
      const result = this.define(slot, { kind: 'cell', value }, 'viewer');
      if (result.ok) for (const s of result.changed) changed.add(s);
    }
    // Theme swap invalidates the last-good cache: stale values from the
    // previous theme must not shadow the new resolution.
    this.lastGood.clear();
    return changed;
  }

  // ── Reads ─────────────────────────────────────────────────────────

  /** The effective (post-override) stored value, if any. */
  get(slot: number): SlotValue | undefined {
    return this.overrides.get(slot) ?? this.values.get(slot);
  }

  has(slot: number): boolean {
    return this.overrides.has(slot) || this.values.has(slot);
  }

  get size(): number {
    const all = new Set([...this.values.keys(), ...this.overrides.keys()]);
    return all.size;
  }

  /**
   * Resolve a slot to its renderable value in a node's state context.
   * The state context propagates through the whole resolution chain:
   * expression refs and nested compounds all resolve under the same
   * active states.
   */
  resolve(slot: number, activeStates: readonly string[] = []): Resolved {
    const states = effectiveStates(activeStates);
    const stored = this.get(slot);
    if (stored === undefined) return null;

    // Non-cell slot kinds (style, schema, keybind, …) pass through.
    if (stored.kind !== 'cell') return stored;

    const value = (stored as { kind: 'cell'; value: CellValue }).value;
    const key = cacheKey(slot, states);
    let result: ExprValue | object | null;
    if (this.evalHook && isExpr(value)) {
      const t0 = performance.now();
      result = this.resolveCellValue(value, states, new Set([slot]));
      this.evalHook.onEval(slot, performance.now() - t0);
    } else {
      result = this.resolveCellValue(value, states, new Set([slot]));
    }

    if (result === INVALID) {
      // Last-good fallback: never halt rendering on a bad expression.
      return this.lastGood.get(key) ?? null;
    }
    if (result !== null && typeof result === 'object' && !isColor(result)) {
      // Raw cell object (input/preference cells) — return as-is.
      return result;
    }
    const renderable = toRenderable(result as ExprValue);
    if (renderable !== null) this.lastGood.set(key, renderable);
    return renderable;
  }

  /**
   * Resolve a node prop that may be a slot reference: numbers are slot
   * refs, everything else is a literal.
   */
  resolveProp(propValue: unknown, activeStates: readonly string[] = []): Resolved {
    if (typeof propValue === 'number') return this.resolve(propValue, activeStates);
    return (propValue as Resolved) ?? null;
  }

  /** All referenced-by edges for a slot (introspection/provenance). */
  dependentsOf(slot: number): ReadonlySet<number> {
    return this.dependents.get(slot) ?? new Set();
  }

  // ── Internals ─────────────────────────────────────────────────────

  private resolveCellValue(
    value: CellValue | unknown,
    states: readonly string[],
    inFlight: Set<number>,
  ): ExprValue | object | null {
    // Compound: first key in insertion order matching an active state;
    // 'default' is the one-level fallback.
    if (isCompound(value as CellValue)) {
      const compound = (value as { states: Record<string, CellValue> }).states;
      for (const stateKey of Object.keys(compound)) {
        if (stateKey === STATE_DEFAULT) continue;
        if (states.includes(stateKey)) {
          return this.resolveCellValue(compound[stateKey], states, inFlight);
        }
      }
      if (STATE_DEFAULT in compound) {
        return this.resolveCellValue(compound[STATE_DEFAULT], states, inFlight);
      }
      return INVALID;
    }

    if (isExpr(value as CellValue)) {
      return evaluateExpr(value as CellValue as never, {
        contrastAlgorithm: this.contrastAlgorithm,
        resolveRef: (ref: number): ExprValue => {
          // Re-entrancy guard: DEFINE-time DAG enforcement makes cycles
          // unreachable in committed state, but guard anyway.
          if (inFlight.has(ref)) return INVALID;
          inFlight.add(ref);
          try {
            const stored = this.get(ref);
            if (stored === undefined) return INVALID;
            if (stored.kind === 'color' && typeof (stored as { value?: unknown }).value === 'string') {
              return (stored as { value: string }).value;
            }
            if (stored.kind !== 'cell') return INVALID;
            const refValue = (stored as { kind: 'cell'; value: CellValue }).value;
            let inner: ExprValue | object | null;
            if (this.evalHook && isExpr(refValue)) {
              const t0 = performance.now();
              inner = this.resolveCellValue(refValue, states, inFlight);
              this.evalHook.onEval(ref, performance.now() - t0);
            } else {
              inner = this.resolveCellValue(refValue, states, inFlight);
            }
            if (inner === null || (typeof inner === 'object' && inner !== null && !isColor(inner))) {
              return INVALID;
            }
            return inner as ExprValue;
          } finally {
            inFlight.delete(ref);
          }
        },
      });
    }

    const t = typeof value;
    if (t === 'number' || t === 'string' || t === 'boolean') return value as ExprValue;
    // Opaque object (raw input-cell value) — passthrough.
    if (t === 'object' && value !== null && value !== undefined) return value as object;
    return INVALID;
  }

  /** Structural + cycle validation for a slot value. */
  private validateSlotValue(slot: number, value: SlotValue): DefineResult | null {
    if (value.kind !== 'cell') return null;
    const cell = (value as { kind: 'cell'; value: CellValue }).value;

    const structural = validateCellValueStructure(cell);
    if (structural) return this.fail(slot, 'define_invalid', structural);

    const refs = collectCellRefs(cell);
    if (refs.has(slot)) {
      return this.fail(slot, 'define_cycle', `slot ${slot} references itself`);
    }
    // Would slot → refs create a cycle? Check whether slot is reachable
    // from any ref through the existing dependency graph.
    for (const ref of refs) {
      if (this.reaches(ref, slot)) {
        return this.fail(slot, 'define_cycle',
          `defining slot ${slot} would create a dependency cycle through slot ${ref}`);
      }
    }
    return null;
  }

  /** Is `to` reachable from `from` following dependency edges? */
  private reaches(from: number, to: number, seen: Set<number> = new Set()): boolean {
    if (from === to) return true;
    if (seen.has(from)) return false;
    seen.add(from);
    for (const next of this.deps.get(from) ?? []) {
      if (this.reaches(next, to, seen)) return true;
    }
    return false;
  }

  /** Effective refs of a slot's current (post-override) value. */
  private refsOf(slot: number): Set<number> {
    const stored = this.get(slot);
    if (stored === undefined || stored.kind !== 'cell') return new Set();
    return collectCellRefs((stored as { kind: 'cell'; value: CellValue }).value);
  }

  private setDeps(slot: number, refs: Set<number>): void {
    for (const old of this.deps.get(slot) ?? []) {
      this.dependents.get(old)?.delete(slot);
    }
    this.deps.set(slot, refs);
    for (const ref of refs) {
      let set = this.dependents.get(ref);
      if (!set) this.dependents.set(ref, (set = new Set()));
      set.add(slot);
    }
  }

  /** slot + all transitive dependents. */
  private withDependents(slot: number, out: Set<number> = new Set()): Set<number> {
    if (out.has(slot)) return out;
    out.add(slot);
    for (const dep of this.dependents.get(slot) ?? []) {
      this.withDependents(dep, out);
    }
    return out;
  }

  private fail(slot: number, code: SlotError['code'], message: string): DefineResult {
    return { ok: false, error: { code, message, slot }, changed: new Set() };
  }
}

/** Apply the disabled-suppression rule to a state set. */
function effectiveStates(states: readonly string[]): readonly string[] {
  if (!states.includes('disabled')) return states;
  return states.filter((s) => !SUPPRESSED_BY_DISABLED.has(s));
}

function cacheKey(slot: number, states: readonly string[]): string {
  return states.length === 0 ? String(slot) : `${slot}|${[...states].sort().join(',')}`;
}

/** Collect refs from a cell value, including inside compound state values. */
export function collectCellRefs(value: CellValue): Set<number> {
  const out = new Set<number>();
  const walk = (v: CellValue): void => {
    if (isCompound(v)) {
      for (const inner of Object.values(v.states)) walk(inner);
    } else if (isExpr(v)) {
      collectRefs(v, out);
    }
  };
  walk(value);
  return out;
}

/** Validate structure of a cell value (expressions inside compounds too). */
function validateCellValueStructure(value: CellValue): string | null {
  if (isCompound(value)) {
    for (const [key, inner] of Object.entries(value.states)) {
      if (isCompound(inner)) return `nested compound under state key '${key}' (one level only)`;
      const err = validateCellValueStructure(inner);
      if (err) return `state '${key}': ${err}`;
    }
    return null;
  }
  if (isExpr(value)) return validateExpr(value);
  const t = typeof value;
  if (t === 'number' || t === 'string' || t === 'boolean') return null;
  return `invalid cell value of type ${t}`;
}

// ── Built-in standard themes ─────────────────────────────────────────
//
// Viewer-owned defaults: the theme populates the standard tokens, and the
// derived cells (text-on-accent, focus-ring) ship as explicit standard
// expressions — inspectable and overridable. Overriding ACCENT propagates
// to them automatically; overriding the cell pins it.

const DERIVED_CELLS: Record<number, CellValue> = {
  [TokenSlot.TEXT_ON_ACCENT]: ['contrast-text', ['ref', TokenSlot.ACCENT], '#ffffff', '#000000'],
  [TokenSlot.FOCUS_RING]: ['set-alpha', ['ref', TokenSlot.ACCENT], 0.85],
};

export const LIGHT_THEME: Record<number, CellValue> = {
  [TokenSlot.SURFACE]: '#fafafa',
  [TokenSlot.SURFACE_RAISED]: '#ffffff',
  [TokenSlot.TEXT_PRIMARY]: '#1a1a1e',
  [TokenSlot.TEXT_SECONDARY]: '#5c5c66',
  [TokenSlot.BORDER]: '#d4d4dc',
  [TokenSlot.ACCENT]: '#3355cc',
  [TokenSlot.ERROR]: '#b3261e',
  [TokenSlot.WARNING]: '#9a6a00',
  [TokenSlot.SUCCESS]: '#1e7d3c',
  [TokenSlot.INFO]: '#20658f',
  ...DERIVED_CELLS,
};

export const DARK_THEME: Record<number, CellValue> = {
  [TokenSlot.SURFACE]: '#1a1a22',
  [TokenSlot.SURFACE_RAISED]: '#26262f',
  [TokenSlot.TEXT_PRIMARY]: '#ececf1',
  [TokenSlot.TEXT_SECONDARY]: '#a3a3b0',
  [TokenSlot.BORDER]: '#3d3d4a',
  [TokenSlot.ACCENT]: '#7a9aff',
  [TokenSlot.ERROR]: '#ff7a70',
  [TokenSlot.WARNING]: '#e0aa30',
  [TokenSlot.SUCCESS]: '#5fd080',
  [TokenSlot.INFO]: '#66b5e8',
  ...DERIVED_CELLS,
};
