/**
 * Standard slot-space layout and vocabularies.
 *
 * The slot table is a single flat numeric namespace with reserved ranges:
 *
 *   0–63     standard theme tokens (viewer-populated; apps reference, never DEFINE)
 *   64–127   standard non-color tokens (type scale, radius, elevation — reserved)
 *   128–191  viewer-owned input cells (viewer-written; apps SUBSCRIBE)
 *   192–255  viewer-owned preference cells (app-elicited via SUBSCRIBE)
 *   256+     app slots (app-defined; user may override any slot atomically)
 *
 * Direction rules follow from the ranges: the app may DEFINE only slots
 * >= APP_SLOT_MIN; the viewer writes only its own ranges (0–255). A DEFINE
 * into a reserved range fails atomically with ERROR('slot_reserved').
 *
 * Vocabulary sources: specs/research/token-vocabulary-survey.org (round 1)
 * and specs/research/vocabulary-proposals.org (round 2). Decisions recorded
 * in specs/design-decisions.md.
 */

// ── Ranges ──────────────────────────────────────────────────────────

export const THEME_TOKEN_MIN = 0;
export const THEME_TOKEN_MAX = 63;
export const STANDARD_EXTRA_MIN = 64;
export const STANDARD_EXTRA_MAX = 127;
export const INPUT_CELL_MIN = 128;
export const INPUT_CELL_MAX = 191;
export const PREFERENCE_CELL_MIN = 192;
export const PREFERENCE_CELL_MAX = 255;
export const APP_SLOT_MIN = 256;

/** May the app DEFINE this slot? */
export function isAppDefinable(slot: number): boolean {
  return slot >= APP_SLOT_MIN;
}

/** May the viewer write this slot (input/preference cells + theme population)? */
export function isViewerOwned(slot: number): boolean {
  return slot >= 0 && slot < APP_SLOT_MIN;
}

/** Is this a viewer-owned cell an app may SUBSCRIBE to? */
export function isSubscribable(slot: number): boolean {
  return slot >= INPUT_CELL_MIN && slot <= PREFERENCE_CELL_MAX;
}

// ── Standard theme tokens (Tier 1 + status quartet + derived) ──────
//
// Tier 1: the seven guaranteed color roles every viewer class resolves.
// The status quartet (error/warning/success/info) is standardized as a
// group — viewer-owned defaults can ship all four accessibly at once.
// TEXT_ON_ACCENT and FOCUS_RING ship as standard *derived cells*
// (expressions over other tokens), inspectable and overridable.

export enum TokenSlot {
  SURFACE = 0,
  SURFACE_RAISED = 1,
  TEXT_PRIMARY = 2,
  TEXT_SECONDARY = 3,
  BORDER = 4,
  ACCENT = 5,
  ERROR = 6,
  WARNING = 7,
  SUCCESS = 8,
  INFO = 9,
  /** Standard derived cell: contrast-text against ACCENT. */
  TEXT_ON_ACCENT = 10,
  /** Standard derived cell: focus indicator color, derived from ACCENT. */
  FOCUS_RING = 11,
}

export const TOKEN_NAMES: Record<number, string> = {
  [TokenSlot.SURFACE]: 'surface',
  [TokenSlot.SURFACE_RAISED]: 'surface-raised',
  [TokenSlot.TEXT_PRIMARY]: 'text-primary',
  [TokenSlot.TEXT_SECONDARY]: 'text-secondary',
  [TokenSlot.BORDER]: 'border',
  [TokenSlot.ACCENT]: 'accent',
  [TokenSlot.ERROR]: 'error',
  [TokenSlot.WARNING]: 'warning',
  [TokenSlot.SUCCESS]: 'success',
  [TokenSlot.INFO]: 'info',
  [TokenSlot.TEXT_ON_ACCENT]: 'text-on-accent',
  [TokenSlot.FOCUS_RING]: 'focus-ring',
};

// ── Standard state vocabulary ───────────────────────────────────────
//
// Viewer-set states come only from this list (the viewer can only set
// bits whose meaning it knows). App-set states are unrestricted; the
// names below are the standard ones themes can target.

/** States the viewer sets from its input model. */
export const VIEWER_STATES = [
  'hover',
  'focus',
  'focus-visible',
  'pressed',
  'window-active',
  'dragged',
] as const;

/** Standard app-set (domain-semantic) states. */
export const APP_STATES = [
  'disabled',
  'selected',
  'current',
  'checked',
  'expanded',
  'invalid',
  'toggled',
  'indeterminate',
  'required',
  'busy',
  'read-only',
] as const;

export type ViewerState = (typeof VIEWER_STATES)[number];
export type AppState = (typeof APP_STATES)[number];

/**
 * `disabled` is a suppressor, not a peer: it short-circuits these states
 * unconditionally, regardless of compound-value key order. This is the one
 * precedence rule that is universal across surveyed systems.
 */
export const SUPPRESSED_BY_DISABLED: ReadonlySet<string> = new Set([
  'hover',
  'pressed',
  'focus-visible',
]);

/** The compound-value fallback key. */
export const STATE_DEFAULT = 'default';

// ── Standard input cells (viewer-written; apps subscribe) ──────────
//
// Continuous cells tick at a bounded rate while their quantity changes;
// occurrence cells update once per occurrence and are never coalesced.
// Every cell value object carries a per-cell monotonic `seq`.

export enum InputCell {
  /** Continuous: { target: number|null, seq } — the single focus owner. */
  FOCUSED_NODE = 128,
  /** Continuous: { target: number|null, seq }. */
  HOVER_TARGET = 129,
  /** Continuous: { x, y, target, buttons, seq }. */
  POINTER_POSITION = 130,
  /** Occurrence: { target, x, y, button, clickCount, seq }. */
  CLICK = 131,
  /** Occurrence: { key, phase: 'press'|'repeat'|'release', modifiers, target, seq }. */
  KEY = 132,
  /** Occurrence: { target, text, source: 'keyboard'|'ime'|'paste'|'autocomplete', seq }. */
  TEXT_COMMIT = 133,
  /** Continuous: { target, scrollTop, scrollLeft, seq }. */
  SCROLL_POSITION = 134,
  /** Continuous: modifier bitmask { modifiers, seq }. */
  MODIFIER_STATE = 135,
  /** Ambient: { modality: 'keyboard'|'pointer'|'touch', seq }. */
  INPUT_MODALITY = 136,
}

export const INPUT_CELL_NAMES: Record<number, string> = {
  [InputCell.FOCUSED_NODE]: 'focused-node',
  [InputCell.HOVER_TARGET]: 'hover-target',
  [InputCell.POINTER_POSITION]: 'pointer-position',
  [InputCell.CLICK]: 'click',
  [InputCell.KEY]: 'key',
  [InputCell.TEXT_COMMIT]: 'text-commit',
  [InputCell.SCROLL_POSITION]: 'scroll-position',
  [InputCell.MODIFIER_STATE]: 'modifier-state',
  [InputCell.INPUT_MODALITY]: 'input-modality',
};

/** Occurrence cells are never coalesced; continuous cells may be rate-limited. */
export const OCCURRENCE_CELLS: ReadonlySet<number> = new Set([
  InputCell.CLICK,
  InputCell.KEY,
  InputCell.TEXT_COMMIT,
]);

// ── Standard preference cells (app-elicited, never ambient) ────────
//
// Subscribing to one of these IS the elicitation: the viewer answers
// under user policy (from config, prompt, or decline), then keeps the
// cell current. No preference data flows to an app that did not ask.

export enum PreferenceCell {
  /** {value: 'no-preference'|'light'|'dark', seq} */
  COLOR_SCHEME = 192,
  /** {value: 'no-preference'|'reduce', seq} */
  REDUCED_MOTION = 193,
  /** {value: 'no-preference'|'more'|'less', seq} */
  CONTRAST = 194,
  /** {value: 'none'|'active', seq} */
  FORCED_COLORS = 195,
  /** {value: 'no-preference'|'reduce', seq} */
  REDUCED_TRANSPARENCY = 196,
  /** {value: boolean, seq} */
  BOLD_TEXT = 197,
  /** {value: ordinal bucket -2..4 (0 = default), seq} — bucketed, never a raw float. */
  TEXT_SCALE = 198,
  /** {value: 'control'|'command', seq} — what "mod" is in shortcuts. */
  MAIN_MODIFIER = 199,
  /** {value: the name of a time zone, such as 'Europe/Berlin', seq} */
  TIME_ZONE = 200,
  /** {value: minutes ahead of UTC, now, seq} */
  UTC_OFFSET = 201,
  /** {value: 12 | 24, seq} */
  HOUR_CYCLE = 202,
  /** {value: how wide the viewer's letters are (protocol.md §6.4), or '', seq} */
  LETTER_WIDTHS = 203,
}

export const PREFERENCE_CELL_NAMES: Record<number, string> = {
  [PreferenceCell.COLOR_SCHEME]: 'color-scheme',
  [PreferenceCell.REDUCED_MOTION]: 'reduced-motion',
  [PreferenceCell.CONTRAST]: 'contrast',
  [PreferenceCell.FORCED_COLORS]: 'forced-colors',
  [PreferenceCell.REDUCED_TRANSPARENCY]: 'reduced-transparency',
  [PreferenceCell.BOLD_TEXT]: 'bold-text',
  [PreferenceCell.TEXT_SCALE]: 'text-scale',
  [PreferenceCell.MAIN_MODIFIER]: 'main-modifier',
  [PreferenceCell.TIME_ZONE]: 'time-zone',
  [PreferenceCell.UTC_OFFSET]: 'utc-offset',
  [PreferenceCell.HOUR_CYCLE]: 'hour-cycle',
  [PreferenceCell.LETTER_WIDTHS]: 'letter-widths',
};
