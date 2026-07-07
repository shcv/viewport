/**
 * Canonical integer property keys for the Viewport wire format.
 *
 * CBOR encodes small integers (0-23) in a single byte, making
 * integer keys more compact than even abbreviated string keys.
 * These IDs are versioned and well-defined — adding new ones
 * always appends to the enum (never reuses IDs).
 *
 * This is the authoritative mapping used by all language
 * implementations (TS, Zig, Go).
 */

/** Property keys for VNode serialization. */
export const enum NodeKey {
  // Core (0-9)
  ID          = 0,
  TYPE        = 1,
  CHILDREN    = 2,
  TEXT_ALT    = 3,

  // Layout (10-19)
  DIRECTION   = 10,
  WRAP        = 11,
  JUSTIFY     = 12,
  ALIGN       = 13,
  GAP         = 14,

  // Spacing (20-24)
  PADDING     = 20,
  MARGIN      = 21,

  // Visual (25-34)
  BORDER      = 25,
  BORDER_RADIUS = 26,
  BACKGROUND  = 27,
  OPACITY     = 28,
  SHADOW      = 29,

  // Sizing (35-44)
  WIDTH       = 35,
  HEIGHT      = 36,
  FLEX        = 37,
  MIN_WIDTH   = 38,
  MIN_HEIGHT  = 39,
  MAX_WIDTH   = 40,
  MAX_HEIGHT  = 41,

  // Text (45-59)
  CONTENT     = 45,
  FONT_FAMILY = 46,
  SIZE        = 47,
  WEIGHT      = 48,
  COLOR       = 49,
  DECORATION  = 50,
  TEXT_ALIGN  = 51,
  ITALIC      = 52,
  RUNS        = 53,

  // Scroll (60-69)
  VIRTUAL_HEIGHT = 60,
  VIRTUAL_WIDTH  = 61,
  SCROLL_TOP  = 62,
  SCROLL_LEFT = 63,
  SCHEMA      = 64,

  // Input (70-79)
  VALUE       = 70,
  PLACEHOLDER = 71,
  MULTILINE   = 72,
  DISABLED    = 73,

  // Image/Canvas (80-89)
  DATA        = 80,
  FORMAT      = 81,
  ALT_TEXT    = 82,
  MODE        = 83,

  // Interactive (90-95)
  INTERACTIVE = 90,
  TAB_INDEX   = 91,
  STYLE       = 92,
  TRANSITION  = 93,
  STATES      = 94,
}

/** Property keys for PatchOp serialization. */
export const enum PatchKey {
  TARGET          = 0,
  SET             = 1,
  REMOVE          = 2,
  REPLACE         = 3,
  CHILDREN_INSERT = 4,
  CHILDREN_REMOVE = 5,
  CHILDREN_MOVE   = 6,
  TRANSITION      = 7,
  INDEX           = 8,
  NODE            = 9,
  FROM            = 10,
  TO              = 11,
}

/** Property keys for InputEvent serialization. */
export const enum InputKey {
  TARGET      = 0,
  KIND        = 1,
  KEY         = 2,
  VALUE       = 3,
  X           = 4,
  Y           = 5,
  BUTTON      = 6,
  ACTION      = 7,
  SCROLL_TOP  = 8,
  SCROLL_LEFT = 9,
}

/** Property keys for SchemaColumn serialization. */
export const enum SchemaKey {
  ID     = 0,
  NAME   = 1,
  TYPE   = 2,
  UNIT   = 3,
  FORMAT = 4,
}

/** Property keys for SlotValue serialization. */
export const enum SlotKey {
  KIND = 0,
  // Additional fields are encoded by their string name since
  // slot values are open-ended ({kind: string, [key: string]: unknown}).
  // The `kind` field is the only one that gets an integer key.
}

/**
 * Property keys for EnvInfo serialization (additive, 2026-07-07).
 * Mirrors every field of core/types.ts's EnvInfo.
 */
export const enum EnvKey {
  VIEWPORT_VERSION    = 0,
  SIZE_UNIT           = 1,
  DISPLAY_WIDTH       = 2,
  DISPLAY_HEIGHT      = 3,
  PIXEL_DENSITY       = 4,
  PHYSICAL_WIDTH_MM   = 5,
  PHYSICAL_HEIGHT_MM  = 6,
  GPU                 = 7,
  GPU_API             = 8,
  COLOR_DEPTH         = 9,
  VIDEO_DECODE        = 10,
  REMOTE              = 11,
  LATENCY_MS          = 12,
  TEXT_METRICS        = 13,
}

/**
 * Bidirectional mapping from EnvKey integers to EnvInfo field names.
 * Used by encode/decode to translate between wire format and EnvInfo.
 */
export const ENV_KEY_TO_FIELD: Record<number, string> = {
  [EnvKey.VIEWPORT_VERSION]: 'viewportVersion',
  [EnvKey.SIZE_UNIT]: 'sizeUnit',
  [EnvKey.DISPLAY_WIDTH]: 'displayWidth',
  [EnvKey.DISPLAY_HEIGHT]: 'displayHeight',
  [EnvKey.PIXEL_DENSITY]: 'pixelDensity',
  [EnvKey.PHYSICAL_WIDTH_MM]: 'physicalWidthMm',
  [EnvKey.PHYSICAL_HEIGHT_MM]: 'physicalHeightMm',
  [EnvKey.GPU]: 'gpu',
  [EnvKey.GPU_API]: 'gpuApi',
  [EnvKey.COLOR_DEPTH]: 'colorDepth',
  [EnvKey.VIDEO_DECODE]: 'videoDecode',
  [EnvKey.REMOTE]: 'remote',
  [EnvKey.LATENCY_MS]: 'latencyMs',
  [EnvKey.TEXT_METRICS]: 'textMetrics',
};

/** Reverse mapping: EnvInfo field name → EnvKey integer. */
export const FIELD_TO_ENV_KEY: Record<string, number> = {};
for (const [key, field] of Object.entries(ENV_KEY_TO_FIELD)) {
  FIELD_TO_ENV_KEY[field] = Number(key);
}

/**
 * Structural VNode keys (id/type/children/textAlt) — NOT NodeProps keys.
 * These occupy NodeKey slots 0-3 in the wire map but are never looked up
 * through NODE_KEY_TO_PROP/PROP_TO_NODE_KEY, because a NodeProps object
 * (an open `[key: string]: unknown` bag) must never be able to place a
 * value at those same map slots and corrupt the structural fields. Any
 * incoming prop literally named 'id'/'type'/'children'/'textAlt' is
 * unrepresentable on the wire by construction (see encodeNode).
 */
export const STRUCTURAL_PROP_NAMES = new Set(['id', 'type', 'children', 'textAlt']);

/**
 * Bidirectional mapping from NodeKey integers to property name strings.
 * Used by encode/decode to translate between wire format and VNode props.
 * Deliberately excludes NodeKey.ID/TYPE/CHILDREN/TEXT_ALT — those are
 * structural VNode fields, encoded directly by encodeNode/decodeNode, and
 * must not be reachable as ordinary NodeProps keys (see STRUCTURAL_PROP_NAMES).
 */
export const NODE_KEY_TO_PROP: Record<number, string> = {
  [NodeKey.DIRECTION]: 'direction',
  [NodeKey.WRAP]: 'wrap',
  [NodeKey.JUSTIFY]: 'justify',
  [NodeKey.ALIGN]: 'align',
  [NodeKey.GAP]: 'gap',
  [NodeKey.PADDING]: 'padding',
  [NodeKey.MARGIN]: 'margin',
  [NodeKey.BORDER]: 'border',
  [NodeKey.BORDER_RADIUS]: 'borderRadius',
  [NodeKey.BACKGROUND]: 'background',
  [NodeKey.OPACITY]: 'opacity',
  [NodeKey.SHADOW]: 'shadow',
  [NodeKey.WIDTH]: 'width',
  [NodeKey.HEIGHT]: 'height',
  [NodeKey.FLEX]: 'flex',
  [NodeKey.MIN_WIDTH]: 'minWidth',
  [NodeKey.MIN_HEIGHT]: 'minHeight',
  [NodeKey.MAX_WIDTH]: 'maxWidth',
  [NodeKey.MAX_HEIGHT]: 'maxHeight',
  [NodeKey.CONTENT]: 'content',
  [NodeKey.FONT_FAMILY]: 'fontFamily',
  [NodeKey.SIZE]: 'size',
  [NodeKey.WEIGHT]: 'weight',
  [NodeKey.COLOR]: 'color',
  [NodeKey.DECORATION]: 'decoration',
  [NodeKey.TEXT_ALIGN]: 'textAlign',
  [NodeKey.ITALIC]: 'italic',
  [NodeKey.RUNS]: 'runs',
  [NodeKey.VIRTUAL_HEIGHT]: 'virtualHeight',
  [NodeKey.VIRTUAL_WIDTH]: 'virtualWidth',
  [NodeKey.SCROLL_TOP]: 'scrollTop',
  [NodeKey.SCROLL_LEFT]: 'scrollLeft',
  [NodeKey.SCHEMA]: 'schema',
  [NodeKey.VALUE]: 'value',
  [NodeKey.PLACEHOLDER]: 'placeholder',
  [NodeKey.MULTILINE]: 'multiline',
  [NodeKey.DISABLED]: 'disabled',
  [NodeKey.DATA]: 'data',
  [NodeKey.FORMAT]: 'format',
  [NodeKey.ALT_TEXT]: 'altText',
  [NodeKey.MODE]: 'mode',
  [NodeKey.INTERACTIVE]: 'interactive',
  [NodeKey.TAB_INDEX]: 'tabIndex',
  [NodeKey.STYLE]: 'style',
  [NodeKey.TRANSITION]: 'transition',
  [NodeKey.STATES]: 'states',
};

/** Reverse mapping: property name → NodeKey integer. */
export const PROP_TO_NODE_KEY: Record<string, number> = {};
for (const [key, prop] of Object.entries(NODE_KEY_TO_PROP)) {
  PROP_TO_NODE_KEY[prop] = Number(key);
}

// ── Unknown-field passthrough (append-only forward-compat) ─────────
//
// The wire format is append-only: a newer peer may send a NodeKey/PatchKey/
// InputKey/SchemaKey/EnvKey integer this build doesn't recognize yet (a
// field added by a later protocol revision). Per specs/protocol.md's
// append-only claim, decode must not discard it — a decode→re-encode round
// trip (e.g. a proxy) has to reproduce it byte-for-byte.
//
// Policy: unknown *integer* keys survive decode, reversibly, stashed under
// a reserved prop-name pattern this module owns end-to-end
// (`$unknown:<n>`, disjoint from STRUCTURAL_PROP_NAMES and every
// registered name, since real prop names are never allowed to start with
// `$`). encodeNode/encodePatchOp re-emit them at their original integer
// key. Unknown *string* keys (e.g. an unregistered NodeProps field with no
// NodeKey) are dropped on encode — silently, by design: only registered
// names get wire representation at all, so "unknown string key" can only
// arise from hand-built props bypassing the type system, not from
// append-only evolution (which always adds integer keys here first).
export const UNKNOWN_PROP_PREFIX = '$unknown:';

/** Wrap a decoded-but-unrecognized integer key as a passthrough prop name. */
export function unknownPropName(key: number): string {
  return `${UNKNOWN_PROP_PREFIX}${key}`;
}

/** True if a prop name is a passthrough slot for an unrecognized integer key. */
export function isUnknownPropName(name: string): boolean {
  return name.startsWith(UNKNOWN_PROP_PREFIX);
}

/** Extract the original integer key from a passthrough prop name. */
export function unknownPropKey(name: string): number {
  return Number(name.slice(UNKNOWN_PROP_PREFIX.length));
}
