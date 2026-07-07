/**
 * Expression cells (active slots) — the s-expr evaluator.
 *
 * Expressions are nested [opcode, ...args] tuples (see core/types.ts).
 * They are pure and total by construction: a fixed, typed opcode
 * vocabulary; no loops, no lambdas, no I/O, no time, no environment
 * beyond the slot table (reached via ['ref', slot]).
 *
 * Error semantics: any type error, unknown opcode, division by zero, or
 * unparseable color evaluates to the INVALID sentinel, which propagates
 * upward. A slot whose expression evaluates to INVALID resolves to its
 * last-good value (see slot-table.ts) — evaluation never halts rendering.
 *
 * Coercion policy (CEL-style): none. Numbers, strings, and booleans never
 * convert implicitly. The only "reading" of a string is color opcodes
 * accepting color strings ('#rrggbb', 'oklch(…)') — a typed parse, not a
 * coercion.
 *
 * Opcodes are kebab-case strings in the CBOR interim encoding; the
 * integer opcode registry lands with the custom canonical format.
 */

import type { Expr, ExprArg } from './types.js';
import { isExpr } from './types.js';
import {
  type Color,
  type ContrastAlgorithm,
  isColor,
  parseColor,
  formatColor,
  clampToGamut,
  contrastRatio,
} from './color.js';

export const INVALID = Symbol('invalid');

/** Runtime value domain for expression evaluation. */
export type ExprValue = number | string | boolean | Color | typeof INVALID;

export interface EvalContext {
  /** Resolve ['ref', slot] — supplied by the slot table. */
  resolveRef(slot: number): ExprValue;
  /** Contrast algorithm for contrast-text / contrast-ratio (swappable hedge). */
  contrastAlgorithm?: ContrastAlgorithm;
}

/** Evaluation caps (resource limits; see design-decisions.md → evaluation limits). */
export const MAX_EXPR_DEPTH = 32;
export const MAX_EXPR_OPS = 512;

// ── Static analysis (DEFINE-time) ───────────────────────────────────

/** Collect every slot referenced by an expression (['ref', n] leaves). */
export function collectRefs(expr: ExprArg, out: Set<number> = new Set()): Set<number> {
  if (isExpr(expr as never)) {
    const e = expr as Expr;
    if (e[0] === 'ref' && typeof e[1] === 'number') {
      out.add(e[1]);
    }
    for (let i = 1; i < e.length; i++) collectRefs(e[i], out);
  }
  return out;
}

/**
 * Validate an expression statically: known opcodes, plausible arity,
 * well-formed refs, depth/size caps. Returns an error string or null.
 * (Full type checking happens at evaluation; DEFINE-time validation
 * catches the structural errors that must fail atomically.)
 */
export function validateExpr(expr: ExprArg, depth = 0, budget = { ops: 0 }): string | null {
  if (depth > MAX_EXPR_DEPTH) return `expression exceeds max depth ${MAX_EXPR_DEPTH}`;
  if (!isExpr(expr as never)) {
    const t = typeof expr;
    if (t === 'number' || t === 'string' || t === 'boolean') return null;
    return `invalid literal of type ${t}`;
  }
  const e = expr as Expr;
  if (++budget.ops > MAX_EXPR_OPS) return `expression exceeds max size ${MAX_EXPR_OPS}`;

  const op = e[0];
  const spec = OPCODES[op];
  if (!spec) return `unknown opcode '${op}'`;
  const argc = e.length - 1;
  if (argc < spec.minArgs) return `opcode '${op}' expects at least ${spec.minArgs} args, got ${argc}`;
  if (spec.maxArgs !== null && argc > spec.maxArgs) {
    return `opcode '${op}' expects at most ${spec.maxArgs} args, got ${argc}`;
  }
  if (op === 'ref') {
    if (typeof e[1] !== 'number' || !Number.isInteger(e[1]) || e[1] < 0) {
      return `'ref' argument must be a non-negative integer slot number`;
    }
    return null;
  }
  for (let i = 1; i < e.length; i++) {
    const err = validateExpr(e[i], depth + 1, budget);
    if (err) return err;
  }
  return null;
}

// ── Evaluation ──────────────────────────────────────────────────────

export function evaluateExpr(expr: ExprArg, ctx: EvalContext): ExprValue {
  return evalNode(expr, ctx, { ops: 0 });
}

function evalNode(expr: ExprArg, ctx: EvalContext, budget: { ops: number }): ExprValue {
  if (!isExpr(expr as never)) {
    const t = typeof expr;
    if (t === 'number' || t === 'string' || t === 'boolean') return expr as ExprValue;
    return INVALID;
  }
  if (++budget.ops > MAX_EXPR_OPS) return INVALID;

  const e = expr as Expr;
  const op = e[0];
  const spec = OPCODES[op];
  if (!spec) return INVALID;

  // Lazy forms: only the taken branch is evaluated (so `if` can guard
  // division by zero etc.).
  if (op === 'ref') {
    return typeof e[1] === 'number' ? ctx.resolveRef(e[1]) : INVALID;
  }
  if (op === 'if') {
    const cond = evalNode(e[1], ctx, budget);
    if (typeof cond !== 'boolean') return INVALID;
    return evalNode(cond ? e[2] : e[3], ctx, budget);
  }
  if (op === 'and') {
    for (let i = 1; i < e.length; i++) {
      const v = evalNode(e[i], ctx, budget);
      if (typeof v !== 'boolean') return INVALID;
      if (!v) return false;
    }
    return true;
  }
  if (op === 'or') {
    for (let i = 1; i < e.length; i++) {
      const v = evalNode(e[i], ctx, budget);
      if (typeof v !== 'boolean') return INVALID;
      if (v) return true;
    }
    return false;
  }
  if (op === 'select') {
    const idx = evalNode(e[1], ctx, budget);
    if (typeof idx !== 'number' || !Number.isInteger(idx)) return INVALID;
    const option = e[2 + idx];
    if (idx < 0 || option === undefined) return INVALID;
    return evalNode(option, ctx, budget);
  }

  // Strict forms: evaluate all args, propagate INVALID.
  const args: ExprValue[] = [];
  for (let i = 1; i < e.length; i++) {
    const v = evalNode(e[i], ctx, budget);
    if (v === INVALID) return INVALID;
    args.push(v);
  }
  return spec.apply(args, ctx);
}

// ── Opcode table ────────────────────────────────────────────────────

interface OpcodeSpec {
  minArgs: number;
  maxArgs: number | null;
  apply(args: ExprValue[], ctx: EvalContext): ExprValue;
}

const nan = (v: ExprValue): boolean => typeof v !== 'number' || !Number.isFinite(v);

function numeric2(f: (a: number, b: number) => number | typeof INVALID): OpcodeSpec {
  return {
    minArgs: 2,
    maxArgs: 2,
    apply: ([a, b]) => (nan(a) || nan(b) ? INVALID : f(a as number, b as number)),
  };
}

function numericN(f: (nums: number[]) => number): OpcodeSpec {
  return {
    minArgs: 1,
    maxArgs: null,
    apply: (args) => (args.some(nan) ? INVALID : f(args as number[])),
  };
}

function compare(f: (a: number, b: number) => boolean): OpcodeSpec {
  return {
    minArgs: 2,
    maxArgs: 2,
    apply: ([a, b]) => (nan(a) || nan(b) ? INVALID : f(a as number, b as number)),
  };
}

/** Accept a Color or a parseable color string. */
function asColor(v: ExprValue): Color | null {
  if (isColor(v)) return v;
  if (typeof v === 'string') return parseColor(v);
  return null;
}

function colorOp(
  minArgs: number,
  maxArgs: number | null,
  f: (color: Color, args: ExprValue[], ctx: EvalContext) => ExprValue,
): OpcodeSpec {
  return {
    minArgs,
    maxArgs,
    apply: (args, ctx) => {
      const color = asColor(args[0]);
      if (!color) return INVALID;
      return f(color, args.slice(1), ctx);
    },
  };
}

const clamp01 = (v: number) => Math.max(0, Math.min(1, v));

/** Perceptual mix of two colors in OKLCH (hue via shortest arc). */
function mixColors(a: Color, b: Color, t: number): Color {
  const lerp = (x: number, y: number) => x + (y - x) * t;
  let dh = b.h - a.h;
  if (dh > 180) dh -= 360;
  if (dh < -180) dh += 360;
  // Hue is meaningless at zero chroma — take the other side's hue.
  let h: number;
  if (a.c < 1e-6) h = b.h;
  else if (b.c < 1e-6) h = a.h;
  else h = (a.h + dh * t + 360) % 360;
  return { l: lerp(a.l, b.l), c: lerp(a.c, b.c), h, alpha: lerp(a.alpha, b.alpha) };
}

const WHITE: Color = { l: 1, c: 0, h: 0, alpha: 1 };
const BLACK: Color = { l: 0, c: 0, h: 0, alpha: 1 };

const OPCODES: Record<string, OpcodeSpec> = {
  // Special forms (handled in evalNode; specs here for validation only).
  ref: { minArgs: 1, maxArgs: 1, apply: () => INVALID },
  if: { minArgs: 3, maxArgs: 3, apply: () => INVALID },
  and: { minArgs: 1, maxArgs: null, apply: () => INVALID },
  or: { minArgs: 1, maxArgs: null, apply: () => INVALID },
  select: { minArgs: 2, maxArgs: null, apply: () => INVALID },

  // Arithmetic
  add: numeric2((a, b) => a + b),
  sub: numeric2((a, b) => a - b),
  mul: numeric2((a, b) => a * b),
  div: numeric2((a, b) => (b === 0 ? INVALID : a / b)),
  mod: numeric2((a, b) => (b === 0 ? INVALID : ((a % b) + b) % b)),
  neg: {
    minArgs: 1,
    maxArgs: 1,
    apply: ([a]) => (nan(a) ? INVALID : -(a as number)),
  },
  min: numericN((nums) => Math.min(...nums)),
  max: numericN((nums) => Math.max(...nums)),
  clamp: {
    minArgs: 3,
    maxArgs: 3,
    apply: ([lo, v, hi]) =>
      nan(lo) || nan(v) || nan(hi)
        ? INVALID
        : Math.max(lo as number, Math.min(v as number, hi as number)),
  },
  round: {
    minArgs: 1,
    maxArgs: 2,
    apply: ([v, precision]) => {
      if (nan(v)) return INVALID;
      if (precision === undefined) return Math.round(v as number);
      if (nan(precision)) return INVALID;
      const scale = Math.pow(10, precision as number);
      return Math.round((v as number) * scale) / scale;
    },
  },
  floor: { minArgs: 1, maxArgs: 1, apply: ([v]) => (nan(v) ? INVALID : Math.floor(v as number)) },
  ceil: { minArgs: 1, maxArgs: 1, apply: ([v]) => (nan(v) ? INVALID : Math.ceil(v as number)) },
  abs: { minArgs: 1, maxArgs: 1, apply: ([v]) => (nan(v) ? INVALID : Math.abs(v as number)) },

  // Comparison / equality (no implicit coercion: eq on mixed types is INVALID)
  eq: {
    minArgs: 2,
    maxArgs: 2,
    apply: ([a, b]) => {
      if (typeof a !== typeof b) return INVALID;
      if (isColor(a) || isColor(b)) return INVALID;
      return a === b;
    },
  },
  ne: {
    minArgs: 2,
    maxArgs: 2,
    apply: ([a, b]) => {
      if (typeof a !== typeof b) return INVALID;
      if (isColor(a) || isColor(b)) return INVALID;
      return a !== b;
    },
  },
  lt: compare((a, b) => a < b),
  le: compare((a, b) => a <= b),
  gt: compare((a, b) => a > b),
  ge: compare((a, b) => a >= b),
  not: {
    minArgs: 1,
    maxArgs: 1,
    apply: ([v]) => (typeof v === 'boolean' ? !v : INVALID),
  },

  // Strings
  concat: {
    minArgs: 1,
    maxArgs: null,
    apply: (args) =>
      args.every((a) => typeof a === 'string') ? (args as string[]).join('') : INVALID,
  },
  'format-num': {
    minArgs: 2,
    maxArgs: 2,
    apply: ([v, precision]) =>
      nan(v) || nan(precision) ? INVALID : (v as number).toFixed(precision as number),
  },

  // mix — dispatches on argument type: (num, num, t) scalar lerp,
  // (color, color, t) perceptual OKLCH mix.
  mix: {
    minArgs: 3,
    maxArgs: 3,
    apply: ([a, b, t]) => {
      if (nan(t)) return INVALID;
      const tt = clamp01(t as number);
      if (typeof a === 'number' && typeof b === 'number') return a + (b - a) * tt;
      const ca = asColor(a);
      const cb = asColor(b);
      if (ca && cb) return mixColors(ca, cb, tt);
      return INVALID;
    },
  },

  // Color adjustments (OKLCH; scale-toward-bound semantics, not absolute add)
  lighten: colorOp(2, 2, (c, [amt]) =>
    nan(amt) ? INVALID : { ...c, l: c.l + (1 - c.l) * clamp01(amt as number) },
  ),
  darken: colorOp(2, 2, (c, [amt]) =>
    nan(amt) ? INVALID : { ...c, l: c.l * (1 - clamp01(amt as number)) },
  ),
  'set-alpha': colorOp(2, 2, (c, [v]) =>
    nan(v) ? INVALID : { ...c, alpha: clamp01(v as number) },
  ),
  'adjust-alpha': colorOp(2, 2, (c, [d]) =>
    nan(d) ? INVALID : { ...c, alpha: clamp01(c.alpha + (d as number)) },
  ),
  'with-lightness': colorOp(2, 2, (c, [v]) =>
    nan(v) ? INVALID : { ...c, l: clamp01(v as number) },
  ),
  'with-chroma': colorOp(2, 2, (c, [v]) =>
    nan(v) ? INVALID : { ...c, c: Math.max(0, v as number) },
  ),
  'with-hue': colorOp(2, 2, (c, [v]) =>
    nan(v) ? INVALID : { ...c, h: (((v as number) % 360) + 360) % 360 },
  ),
  'rotate-hue': colorOp(2, 2, (c, [d]) =>
    nan(d) ? INVALID : { ...c, h: ((c.h + (d as number)) % 360 + 360) % 360 },
  ),
  saturate: colorOp(2, 2, (c, [amt]) =>
    nan(amt) ? INVALID : { ...c, c: c.c * (1 + clamp01(amt as number)) },
  ),
  desaturate: colorOp(2, 2, (c, [amt]) =>
    nan(amt) ? INVALID : { ...c, c: c.c * (1 - clamp01(amt as number)) },
  ),
  tint: colorOp(2, 2, (c, [amt]) =>
    nan(amt) ? INVALID : mixColors(c, WHITE, clamp01(amt as number)),
  ),
  shade: colorOp(2, 2, (c, [amt]) =>
    nan(amt) ? INVALID : mixColors(c, BLACK, clamp01(amt as number)),
  ),
  grayscale: colorOp(1, 1, (c) => ({ ...c, c: 0 })),
  component: colorOp(2, 2, (c, [channel]) => {
    switch (channel) {
      case 'lightness': return c.l;
      case 'chroma': return c.c;
      case 'hue': return c.h;
      case 'alpha': return c.alpha;
      default: return INVALID;
    }
  }),
  'to-gamut': colorOp(1, 1, (c) => clampToGamut(c)),

  // Contrast (algorithm is the swappable hedge; default wcag2)
  'contrast-ratio': {
    minArgs: 2,
    maxArgs: 2,
    apply: ([a, b], ctx) => {
      const ca = asColor(a);
      const cb = asColor(b);
      if (!ca || !cb) return INVALID;
      const ratio = contrastRatio(ca, cb, ctx.contrastAlgorithm ?? 'wcag2');
      return ratio === null ? INVALID : ratio;
    },
  },
  'contrast-text': {
    minArgs: 3,
    maxArgs: 3,
    apply: ([bg, optA, optB], ctx) => {
      const cbg = asColor(bg);
      const ca = asColor(optA);
      const cb = asColor(optB);
      if (!cbg || !ca || !cb) return INVALID;
      const algo = ctx.contrastAlgorithm ?? 'wcag2';
      const ra = contrastRatio(cbg, ca, algo);
      const rb = contrastRatio(cbg, cb, algo);
      if (ra === null || rb === null) return INVALID;
      return ra >= rb ? ca : cb;
    },
  },
};

/** The set of known opcode names (for spec/docs/tests). */
export const OPCODE_NAMES: readonly string[] = Object.keys(OPCODES);

/**
 * Convert an ExprValue to its renderable wire form: colors format to
 * '#rrggbb(aa)'; INVALID maps to null (caller applies last-good fallback).
 */
export function toRenderable(v: ExprValue): number | string | boolean | null {
  if (v === INVALID) return null;
  if (isColor(v)) return formatColor(v);
  return v;
}
