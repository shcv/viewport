/**
 * Unit tests for the slot table: expression cells, compound state values,
 * DAG enforcement, themes, user overrides, last-good fallback.
 */

import { describe, it, expect } from 'vitest';
import { SlotTable, LIGHT_THEME, DARK_THEME } from '../../src/core/slot-table.js';
import { TokenSlot, APP_SLOT_MIN } from '../../src/core/slots.js';
import { evaluateExpr, INVALID, validateExpr } from '../../src/core/expr.js';
import { parseColor, contrastRatio } from '../../src/core/color.js';

const cell = (value: unknown) => ({ kind: 'cell' as const, value: value as never });

describe('expression evaluator', () => {
  const ctx = { resolveRef: () => INVALID as never };

  it('evaluates arithmetic and comparisons strictly', () => {
    expect(evaluateExpr(['add', 2, 3], ctx)).toBe(5);
    expect(evaluateExpr(['clamp', 0, 15, 10], ctx)).toBe(10);
    expect(evaluateExpr(['add', 1, 'x'], ctx)).toBe(INVALID);
    expect(evaluateExpr(['eq', 1, '1'], ctx)).toBe(INVALID);
    expect(evaluateExpr(['div', 1, 0], ctx)).toBe(INVALID);
  });

  it('if is lazy: the untaken branch is not evaluated', () => {
    expect(evaluateExpr(['if', ['gt', 1, 0], 42, ['div', 1, 0]], ctx)).toBe(42);
  });

  it('validates structure at DEFINE time', () => {
    expect(validateExpr(['add', 1, 2])).toBeNull();
    expect(validateExpr(['nope', 1])).toMatch(/unknown opcode/);
    expect(validateExpr(['add', 1])).toMatch(/at least 2/);
    expect(validateExpr(['ref', 'x'])).toMatch(/non-negative integer/);
  });
});

describe('slot table: define + ranges', () => {
  it('rejects app DEFINE into the reserved range', () => {
    const table = new SlotTable();
    const result = table.define(5, cell('#ff0000'), 'app');
    expect(result.ok).toBe(false);
    expect(result.error?.code).toBe('slot_reserved');
    expect(table.resolve(5)).toBeNull();
  });

  it('accepts app DEFINE at APP_SLOT_MIN and resolves literals', () => {
    const table = new SlotTable();
    const result = table.define(APP_SLOT_MIN, cell('#ff0000'), 'app');
    expect(result.ok).toBe(true);
    expect(table.resolve(APP_SLOT_MIN)).toBe('#ff0000');
  });
});

describe('slot table: expression cells + DAG', () => {
  it('resolves expressions over other slots', () => {
    const table = new SlotTable();
    table.define(300, cell(10), 'app');
    table.define(301, cell(['mul', ['ref', 300], 3]), 'app');
    expect(table.resolve(301)).toBe(30);
  });

  it('rejects cycles atomically (slot keeps previous value)', () => {
    const table = new SlotTable();
    table.define(300, cell(1), 'app');
    table.define(301, cell(['add', ['ref', 300], 1]), 'app');
    // 300 → 301 would close the loop 301 → 300 → 301
    const result = table.define(300, cell(['add', ['ref', 301], 1]), 'app');
    expect(result.ok).toBe(false);
    expect(result.error?.code).toBe('define_cycle');
    expect(table.resolve(300)).toBe(1); // previous value kept
    expect(table.resolve(301)).toBe(2);
  });

  it('rejects self-reference and structural errors', () => {
    const table = new SlotTable();
    expect(table.define(300, cell(['ref', 300]), 'app').error?.code).toBe('define_cycle');
    expect(table.define(300, cell(['bogus-op', 1]), 'app').error?.code).toBe('define_invalid');
  });

  it('reports changed dependents on redefine', () => {
    const table = new SlotTable();
    table.define(300, cell(1), 'app');
    table.define(301, cell(['add', ['ref', 300], 1]), 'app');
    table.define(302, cell(['add', ['ref', 301], 1]), 'app');
    const result = table.define(300, cell(5), 'app');
    expect([...result.changed].sort()).toEqual([300, 301, 302]);
    expect(table.resolve(302)).toBe(7);
  });

  it('falls back to last-good when an expression turns invalid', () => {
    const table = new SlotTable();
    table.define(300, cell(2), 'app');
    table.define(301, cell(['mul', ['ref', 300], 10]), 'app');
    expect(table.resolve(301)).toBe(20);
    // 300 becomes a string; mul now INVALID → 301 keeps last-good 20
    table.define(300, cell('oops'), 'app');
    expect(table.resolve(301)).toBe(20);
  });
});

describe('slot table: compound state values', () => {
  const compound = {
    states: {
      pressed: '#111111',
      hover: '#222222',
      selected: '#333333',
      default: '#444444',
    },
  };

  it('matches the first active state in key order, else default', () => {
    const table = new SlotTable();
    table.define(300, cell(compound), 'app');
    expect(table.resolve(300, [])).toBe('#444444');
    expect(table.resolve(300, ['hover'])).toBe('#222222');
    expect(table.resolve(300, ['selected', 'hover'])).toBe('#222222'); // key order wins
    expect(table.resolve(300, ['pressed', 'hover'])).toBe('#111111');
  });

  it('disabled suppresses hover/pressed but not app-semantic states', () => {
    const table = new SlotTable();
    table.define(300, cell(compound), 'app');
    expect(table.resolve(300, ['disabled', 'hover'])).toBe('#444444');
    expect(table.resolve(300, ['disabled', 'pressed', 'selected'])).toBe('#333333');
  });

  it('state context propagates through expression refs', () => {
    const table = new SlotTable();
    table.define(300, cell(compound), 'app');
    table.define(301, cell(['lighten', ['ref', 300], 0]), 'app');
    const base = table.resolve(301, []);
    const hovered = table.resolve(301, ['hover']);
    expect(base).not.toBe(hovered);
  });

  it('rejects nested compounds (one level only)', () => {
    const table = new SlotTable();
    const nested = { states: { hover: { states: { default: 1 } }, default: 2 } };
    expect(table.define(300, cell(nested), 'app').error?.code).toBe('define_invalid');
  });
});

describe('slot table: themes, overrides, derived cells', () => {
  it('populates standard tokens and derives text-on-accent', () => {
    const table = new SlotTable();
    table.applyTheme(LIGHT_THEME);
    expect(table.resolve(TokenSlot.SURFACE)).toBe('#fafafa');
    // Light accent #3355cc is dark → white text wins
    expect(table.resolve(TokenSlot.TEXT_ON_ACCENT)).toBe('#ffffff');
  });

  it('override on accent propagates to the derived cell; overriding the cell pins it', () => {
    const table = new SlotTable();
    table.applyTheme(LIGHT_THEME);
    // Very light accent → black text wins
    const result = table.override(TokenSlot.ACCENT, cell('#eeeeff'));
    expect(result.changed.has(TokenSlot.TEXT_ON_ACCENT)).toBe(true);
    expect(table.resolve(TokenSlot.TEXT_ON_ACCENT)).toBe('#000000');
    // Pin the derived cell directly
    table.override(TokenSlot.TEXT_ON_ACCENT, cell('#123456'));
    expect(table.resolve(TokenSlot.TEXT_ON_ACCENT)).toBe('#123456');
    // Clearing the override restores derivation
    table.override(TokenSlot.TEXT_ON_ACCENT, null);
    expect(table.resolve(TokenSlot.TEXT_ON_ACCENT)).toBe('#000000');
  });

  it('theme swap changes token resolution without touching app slots', () => {
    const table = new SlotTable();
    table.applyTheme(LIGHT_THEME);
    table.define(300, cell(['darken', ['ref', TokenSlot.ACCENT], 0.2]), 'app');
    const light = table.resolve(300);
    table.applyTheme(DARK_THEME);
    const dark = table.resolve(300);
    expect(light).not.toBe(dark);
    expect(table.resolve(TokenSlot.SURFACE)).toBe('#1a1a22');
  });

  it('derived text-on-accent maintains WCAG2 contrast against every theme accent', () => {
    for (const theme of [LIGHT_THEME, DARK_THEME]) {
      const table = new SlotTable();
      table.applyTheme(theme);
      const accent = parseColor(table.resolve(TokenSlot.ACCENT) as string)!;
      const textOn = parseColor(table.resolve(TokenSlot.TEXT_ON_ACCENT) as string)!;
      expect(contrastRatio(accent, textOn, 'wcag2')!).toBeGreaterThan(4.5);
    }
  });
});

describe('slot table: raw cells + resolveProp', () => {
  it('passes raw cell objects through resolve', () => {
    const table = new SlotTable();
    table.setCell(131, { target: 42, x: 1, y: 2, button: 0, seq: 1 });
    expect(table.resolve(131)).toEqual({ target: 42, x: 1, y: 2, button: 0, seq: 1 });
  });

  it('resolveProp treats numbers as refs and strings as literals', () => {
    const table = new SlotTable();
    table.applyTheme(LIGHT_THEME);
    expect(table.resolveProp(TokenSlot.ACCENT)).toBe('#3355cc');
    expect(table.resolveProp('#abcdef')).toBe('#abcdef');
  });
});
