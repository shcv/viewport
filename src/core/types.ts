/**
 * Core Viewport protocol types.
 *
 * These types are the shared language between apps, protocol backends,
 * viewers, and the test harness. They map directly to the concepts in
 * viewport-design.md.
 */

// ── Wire format constants ──────────────────────────────────────────

export const MAGIC = 0x5650; // ASCII 'VP'
export const PROTOCOL_VERSION = 4;

export enum MessageType {
  DEFINE = 0x01,
  TREE = 0x02,
  PATCH = 0x03,
  DATA = 0x04,
  /** RETIRED (input unification, 2026-07-06): 0x05 is reserved; apps
   *  receive input only via UPDATE on subscribed cells. Kept for decode
   *  tolerance until wire freeze. */
  INPUT = 0x05,
  ENV = 0x06,
  REGION = 0x07,
  AUDIO = 0x08,
  CANVAS = 0x09,
  SCHEMA = 0x0a,
  ERROR = 0x0b,
  UPDATE = 0x0c,
  SUBSCRIBE = 0x0d,
  PICTURE = 0x0e,
}

export interface FrameHeader {
  magic: number;
  version: number;
  type: MessageType;
  length: number;     // payload size in bytes (LE u32)
  session: bigint;    // session ID (48-bit epoch seconds + 16-bit random)
  seq: bigint;        // monotonic sequence number within session
}

// ── Session ID ────────────────────────────────────────────────────

/**
 * A 64-bit session identifier created by the source (app) at connection time.
 *
 * Format: 48-bit seconds since epoch (upper) + 16-bit random (lower).
 * This is compact enough for the frame header while being unique enough
 * to distinguish concurrent sessions on a single viewer. One viewer
 * typically has only a handful of sources, so 16 bits of randomness
 * is more than sufficient.
 *
 * Stored as a bigint for 64-bit precision in JavaScript.
 */
export type SessionId = bigint;

/** Generate a new session ID: 48-bit epoch seconds + 16-bit random. */
export function generateSessionId(): SessionId {
  const epochSeconds = BigInt(Math.floor(Date.now() / 1000));
  const random = BigInt(Math.floor(Math.random() * 0x10000));
  return (epochSeconds << 16n) | random;
}

/** Extract the epoch seconds from a session ID. */
export function sessionEpochSeconds(session: SessionId): number {
  return Number(session >> 16n);
}

/** The zero session ID — used for messages where session is not applicable. */
export const SESSION_NONE: SessionId = 0n;

// ── Node types ─────────────────────────────────────────────────────

export type NodeType =
  | 'box'
  | 'text'
  | 'scroll'
  | 'input'
  | 'image'
  | 'canvas'
  | 'separator';

export interface BorderStyle {
  /** One width, or one for each side as in `padding`. 0 means no line. */
  width?: Spacing;
  color?: string | number; // color string or slot ref
}

export interface ShadowStyle {
  x: number;
  y: number;
  blur: number;
  color: string | number; // color string or slot ref
}

/** Colors part of an element with a function in a slot. The plain color shows
 * where there are no effects, as in all viewers here. */
export interface EffectStyle {
  slot: number;
  on?: 'background' | 'border' | 'text';
  /** Up to eight, which mean what the function makes of them. */
  values?: number[];
}

/** Every side; or vertical, horizontal; or top, right, bottom, left. */
export type Spacing = number | [number, number] | [number, number, number, number];

/**
 * One directed rule: this element's size on `axis` follows `source`,
 * times `scale`, plus `add`. Earlier rules win if they cannot all hold.
 */
export interface SizeRule {
  axis: 'width' | 'height';
  bound: 'at-least' | 'at-most' | 'equal';
  source:
    | { units: number }
    | { naturalOf: number } // what that element's content needs
    | { widthOf: number }
    | { heightOf: number };
  scale: number;
  add: number;
}

/** The value of a slider or a divider. */
export interface ValueRange {
  min: number;
  max: number;
  step: number;
  value: number;
  /** For a divider: the element whose size is 100, and its direction. */
  split?: { track: number; stacked: boolean };
}

/** Place in a list, table or outline. Counted from one; absent if unknown. */
export interface CollectionInfo {
  rows?: number;
  columns?: number;
  row?: number;
  column?: number;
  level?: number;
  position?: number;
  size?: number;
  sort?: 'ascending' | 'descending';
  branch?: boolean;
  active?: number;
  controls?: number;
}

// ── Text runs (inline styled spans) ─────────────────────────────────
//
// Layer 1 of the text model (specs/design-decisions.md → Open Questions
// → "Text layout model (pretext-level)" → Inline model). A text node's
// `content: string` stays valid and canonical for plain text; `runs` is
// an additive alternative for a single line that mixes styling — e.g. a
// diff line with red/green segments, or a label + colored value. Styling
// fields mirror the node-level text props they can override (`color`,
// `weight`, `italic`, `decoration`) so a run only needs to state what
// differs from the node's own styling.

export interface TextRun {
  text: string;
  /** Color literal or slot ref, same grammar as NodeProps.color. */
  color?: string | number;
  weight?: number;
  italic?: boolean;
  decoration?: 'none' | 'underline' | 'strikethrough';
}

// ── VNode: the virtual node tree apps produce ──────────────────────

export interface VNode {
  id: number;
  type: NodeType;
  props: NodeProps;
  children?: VNode[];
  textAlt?: string; // override text projection
}

// ── Cell values (expressions, compound state values) ───────────────
//
// A slot may hold a *cell value*: a literal, an expression (active slot),
// or a compound state-keyed value. See design-decisions.md → "Active slots"
// and "Slot values: compound values and the state axis".
//
//   literal    — string | number | boolean
//   expression — [opcode, ...args] s-expr tuple; ['ref', slot] references
//                another slot. Opcodes are strings in the CBOR interim
//                encoding; an integer opcode registry lands with the
//                custom canonical format at wire freeze.
//   compound   — { states: { stateKey: CellValue, ... } }. Key order is
//                precedence; 'default' is the one-level fallback.

export type Expr = [string, ...ExprArg[]];
export type ExprArg = number | string | boolean | Expr;

export interface CompoundValue {
  states: Record<string, CellValue>;
}

export type CellValue = number | string | boolean | Expr | CompoundValue;

/** True if a cell value is an expression tuple (vs a literal array — cells never hold plain arrays). */
export function isExpr(v: CellValue): v is Expr {
  return Array.isArray(v) && typeof v[0] === 'string';
}

/** True if a cell value is a compound (state-keyed) value. */
export function isCompound(v: CellValue): v is CompoundValue {
  return typeof v === 'object' && v !== null && !Array.isArray(v) && 'states' in v;
}

/**
 * How an element is drawn, with everything inside it, compared to where layout
 * put it. Leave out what has its default.
 */
export interface Pose {
  /** 1 by default. */
  opacity?: number;
  x?: number;
  y?: number;
  /** Around its center, or that of its `source`. 1 by default. */
  scale?: number;
}

/** In milliseconds. */
export interface Transition {
  duration: number;
  delay?: number;
  /** 'out' by default: fast at first. 'spring' keeps its speed when interrupted. */
  easing?: 'out' | 'in-out' | 'linear' | 'spring';
  /** Also when the layout puts it somewhere else in its parent. */
  glide?: boolean;
}

/** See specs/protocol.md §4.6. Leave out what has its default. */
export interface Place {
  /** 'below' by default. */
  side?: 'below' | 'above' | 'right' | 'left' | 'over';
  /** Along that side, or from left to right for 'over'. 'start' by default. */
  align?: 'start' | 'center' | 'end' | 'fill';
  /** From top to bottom, only for 'over'. */
  alignY?: 'start' | 'center' | 'end' | 'fill';
  /** From the anchor, or from its edges inwards for 'over'. */
  gap?: number;
  /** An element's ID. By default the one it is declared in. 0 is the window. */
  anchor?: number;
  /** A point to use instead, from the top left of the anchor. */
  x?: number;
  y?: number;
}

/** See specs/protocol.md §4.8. */
export interface Shape {
  /** Pairs of x and y. The first is where the first outline begins. */
  points: number[];
  /** 'line' takes one point, 'quadratic' two, 'cubic' three, 'move' one and 'close' none. */
  steps: ('move' | 'line' | 'quadratic' | 'cubic' | 'close')[];
  /** The size it was drawn for. It is made to fit the element. */
  width?: number;
  height?: number;
}

/** In the order of their bits in a message, so only add to the end. */
export const FLAGS = ['modal', 'pass-through', 'toggle', 'multiline', 'secret', 'preserve-focus', 'window', 'keys'] as const;
/** A number is the bit of a flag from a newer version. */
export type Flag = (typeof FLAGS)[number] | number;

/** In the order of their numbers in a message. */
export const CORNERS = ['round', 'cut', 'square'] as const;
export type Corner = (typeof CORNERS)[number];
export type Corners = readonly [Corner, Corner, Corner, Corner];

/**
 * Union of all possible node properties. Which fields are relevant
 * depends on the node type. This keeps the type system simple while
 * allowing the protocol to carry any property.
 */
export interface NodeProps {
  // Box layout
  direction?: 'row' | 'column';
  wrap?: boolean;
  justify?: 'start' | 'end' | 'center' | 'between' | 'around' | 'evenly';
  align?: 'start' | 'end' | 'center' | 'stretch' | 'baseline';
  gap?: number;

  // Spacing
  padding?: Spacing;

  // Visual
  border?: BorderStyle;
  borderRadius?: number;
  /** What `borderRadius` does to each corner: top left, top right, bottom
   * right, bottom left. All are round by default. */
  corners?: Corners;
  background?: string | number;
  shadow?: ShadowStyle;
  effect?: EffectStyle;
  pose?: Pose;
  transition?: Transition;
  /** The pose it starts from when it first appears. */
  enter?: Pose;
  /** The pose it leaves in after it is gone. */
  exit?: Pose;

  // Sizing
  width?: number | string;
  height?: number | string;
  flex?: number;
  minWidth?: number;
  minHeight?: number;
  maxWidth?: number;
  maxHeight?: number;
  /** Sizes that follow other elements. */
  rules?: SizeRule[];

  // Text
  content?: string;
  /**
   * Inline styled spans — an additive alternative to `content` for a
   * single line that mixes styling (see TextRun). When present, `runs`
   * is authoritative for a text node's content; `content` is ignored.
   * Runs concatenate to plain text for projection purposes; per-run
   * styling not set falls back to this node's own text props.
   */
  runs?: TextRun[];
  size?: number;
  /** A named face, such as 'mono'. `size` and `weight` win over its own. */
  face?: string;
  /** 100 (thin) to 900 (black); 400 is normal and 700 bold. */
  weight?: number;
  color?: string | number;
  decoration?: 'none' | 'underline' | 'strikethrough';
  textAlign?: 'left' | 'center' | 'right';
  italic?: boolean;
  textOverflow?: 'wrap' | 'clip' | 'ellipsis' | 'shrink' | 'scroll';
  /** Where `shrink` stops. */
  minTextSize?: number;
  /** A multiple of the text size. */
  lineHeight?: number;

  // Scroll
  scrollTop?: number;
  scrollLeft?: number;
  /**
   * Everything a scroll area could show, and where the part that is built
   * starts, when that is not all of it. `scrollTop` counts from that part.
   */
  extent?: { width: number; height: number; x: number; y: number };
  schema?: number; // slot ref for data schema (display hints for data rows)
  /** Beside or over another element. Viewers without this show it where it is declared. */
  place?: Place;
  /**
   * 1 to 255: over everything in lower layers. Counts within the layer it is
   * declared in. Names for these belong in the app.
   */
  layer?: number;
  /**
   * What is true of it. A patch gives all of them again.
   * - modal: nothing below its layer takes input
   * - pass-through: the pointer goes through it
   * - toggle: a button that stays pressed
   * - multiline
   * - secret: a password, shown as dots
   * - preserve-focus: pressing it leaves the active input and its selection in place
   * - window: a window of its own, for another app in this one. Needs a layer
   */
  flags?: readonly Flag[];
  /** The scroll areas that this one moves with, sideways and up and down. */
  scrollLeftWith?: number;
  scrollTopWith?: number;
  /** The element it comes from: its poses scale around that one. */
  source?: number;
  /** An outline in place of the box, for the background and border. */
  shape?: Shape;

  // Input
  value?: string;
  placeholder?: string;
  inputMode?: 'text' | 'decimal' | 'numeric' | 'tel' | 'search' | 'email' | 'url';
  /** The most characters (Unicode code points) a person can enter. */
  maxLength?: number;

  // Image
  /** The name of a built-in icon, or the slot of a picture the app supplied. */
  picture?: string | number;
  fit?: 'contain' | 'cover' | 'fill';

  // Accessibility and actions
  role?: string;
  /** What this is called. For an image, what it shows. */
  name?: string;
  description?: string;
  /** A named command, shared with menus, shortcuts and agents. */
  action?: string;
  collection?: CollectionInfo;
  range?: ValueRange;

  // Interactive behaviors
  interactive?: 'clickable' | 'focusable';
  /** 0, or -1 to leave it out of the Tab order. */
  tabIndex?: number;
  /** Pointer shape, named as in CSS. */
  cursor?: string;

  /**
   * App-set state keys active on this node (e.g. 'selected', 'disabled',
   * 'invalid'). Viewer-set states (hover, focus, pressed, …) are tracked
   * by the viewer and merged at slot-resolution time; they never appear
   * here. See core/slots.ts for the standard state vocabulary.
   */
  states?: string[];

  // Style slot reference
  style?: number; // slot ref

  // Any additional properties
  [key: string]: unknown;
}

// ── Slot values (definition table) ─────────────────────────────────

export interface StyleSlot {
  kind: 'style';
  [key: string]: unknown;
}

export interface ColorSlot {
  kind: 'color';
  role: string;
  value: string;
}

export interface KeybindSlot {
  kind: 'keybind';
  action: string;
  key: string;
}

export interface TransitionSlot {
  kind: 'transition';
  role: string;
  durationMs: number;
  easing: string;
}

export interface TextSizeSlot {
  kind: 'text_size';
  role: string;
  value: number;
}

/**
 * A cell slot: holds a CellValue — literal, expression (active slot), or
 * compound state-keyed value. This is the slot kind behind theming tokens,
 * derived cells, input cells, and preference cells.
 */
export interface CellSlot {
  kind: 'cell';
  value: CellValue;
}

export type SlotValue =
  | StyleSlot
  | ColorSlot
  | KeybindSlot
  | TransitionSlot
  | TextSizeSlot
  | CellSlot
  | { kind: string; [key: string]: unknown };

// ── Protocol messages ──────────────────────────────────────────────

export interface DefineMessage {
  type: MessageType.DEFINE;
  slot: number;
  value: SlotValue;
}

export interface TreeMessage {
  type: MessageType.TREE;
  root: VNode;
}

export interface PatchOp {
  target: number;
  set?: Partial<NodeProps>;
  childrenInsert?: { index: number; node: VNode };
  childrenRemove?: { index: number };
  childrenMove?: { from: number; to: number };
  remove?: boolean;
  replace?: VNode;
  transition?: number; // slot ref for animation
}

export interface PatchMessage {
  type: MessageType.PATCH;
  ops: PatchOp[];
  /** The last viewer message taken into account: the low 32 bits of its header's sequence number. */
  answers?: number;
}

export interface DataMessage {
  type: MessageType.DATA;
  /** The slot of its SCHEMA. */
  schema: number;
  /** Rows, each a record of that schema. See `core/data.ts`. */
  records: Uint8Array[];
}

/**
 * A viewer-side input event — the argument to ViewerBackend.sendInput()
 * (automation, harness, real event sources). Since input unification
 * (2026-07-06) this NEVER crosses the wire to the app: the viewer maps it
 * onto standard input-cell writes and subscribed apps receive UPDATE.
 */
export interface InputEvent {
  target?: number;
  kind:
    | 'click'
    | 'pointer_down'
    | 'pointer_up'
    | 'pointer_move'
    | 'hover'
    | 'focus'
    | 'blur'
    | 'key'
    | 'value_change'
    | 'canvas_pointer'
    | 'canvas_key'
    | 'scroll';
  key?: string;
  /** Key occurrence phase; default 'press'. Feeds the KEY cell's phase field. */
  phase?: 'press' | 'repeat' | 'release';
  value?: string;
  x?: number;
  y?: number;
  button?: number;
  /** Pressed-buttons bitmask for pointer events (bit 0 = primary). */
  buttons?: number;
  action?: string;
  scrollTop?: number;
  scrollLeft?: number;
}

/**
 * RETIRED wire message (input unification, 2026-07-06). Nothing emits
 * INPUT anymore; the type remains for decode tolerance until wire freeze.
 */
export interface InputMessage {
  type: MessageType.INPUT;
  event: InputEvent;
}

export interface EnvInfo {
  viewportVersion: number;
  /**
   * The unit the viewer's layout engine positions in: character cells for
   * terminal viewers, density-independent logical pixels otherwise.
   * displayWidth/Height are expressed in this unit. Default: 'px'.
   */
  sizeUnit?: 'cell' | 'px';
  displayWidth: number;
  displayHeight: number;
  /** Device pixels per layout unit. */
  pixelDensity: number;
  /** Physical dimensions in millimeters, when the viewer knows them. */
  physicalWidthMm?: number;
  physicalHeightMm?: number;
  gpu: boolean;
  gpuApi?: string;
  colorDepth: number;
  videoDecode?: string[];
  remote: boolean;
  latencyMs: number;
  /**
   * Which text stack the viewer's layout/measurement runs on.
   * `canonical` (the default when absent) means the bundled
   * deterministic metrics — app-side measurement matches viewer
   * geometry exactly. `platform` means OS shaping/rasterization
   * (FreeType/HarfBuzz, CoreText, DirectWrite): native-quality glyphs,
   * but app-side canonical measurement no longer matches viewer
   * geometry. See design-decisions.md → Text metrics & shaping.
   */
  textMetrics?: 'canonical' | 'platform';
}

export interface EnvMessage {
  type: MessageType.ENV;
  env: EnvInfo;
}

export interface SchemaMessage {
  type: MessageType.SCHEMA;
  slot: number;
  /** An Isoform schema. See `core/data.ts`. */
  schema: Uint8Array;
}

/** What elements with this slot show. A width of 0 takes it away. */
export interface PictureMessage {
  type: MessageType.PICTURE;
  slot: number;
  width: number;
  height: number;
  /** Red, green, blue and opacity, a byte each, row by row. */
  pixels?: Uint8Array;
}

// ── ERROR / UPDATE / SUBSCRIBE (handshake completion + event model) ─

/**
 * ERROR — reports a protocol-level failure to the peer. The primary
 * near-term use is atomic DEFINE failure (expression-cell cycle or
 * validation errors): the slot keeps its previous value and the viewer
 * reports why. Codes are stable machine-readable strings.
 */
export interface ErrorMessage {
  type: MessageType.ERROR;
  /** Stable machine-readable code, e.g. 'define_cycle', 'define_invalid', 'slot_reserved'. */
  code: string;
  /** Human-readable detail. */
  message: string;
  /** The slot the error refers to, if any. */
  slot?: number;
  /** The node the error refers to, if any. */
  node?: number;
}

/**
 * A single cell write. Updates are discrete and ordered; an update fires
 * on write (two clicks at the same position are two updates). `seq` is a
 * per-cell monotonic occurrence counter — metadata distinct from the
 * frame-header seq.
 */
export interface CellUpdate {
  slot: number;
  value: unknown;
  seq: number;
  /**
   * Attach-on-occurrence snapshots: current values of the cells named in
   * the subscription's `attach` list, keyed by slot, captured at write
   * time. Pull semantics with zero polling — e.g. a click subscription
   * attaching pointer-position gets the pointer state at click time.
   */
  attach?: Record<number, unknown>;
}

/**
 * UPDATE — the viewer→app carrier for cell writes. Sent only for cells
 * the app subscribed to. DEFINE remains app→viewer only; slot ranges
 * determine write authority (see core/slots.ts).
 */
export interface UpdateMessage {
  type: MessageType.UPDATE;
  updates: CellUpdate[];
}

export interface Subscription {
  slot: number;
  /**
   * Max delivery rate for continuous cells (leading + trailing throttle).
   * Occurrence cells are never rate-limited or dropped.
   */
  maxRateHz?: number;
  /**
   * Trailing debounce for continuous cells: deliver only after the value
   * has been quiet for this long (e.g. settled scroll position). Takes
   * precedence over maxRateHz when both are set.
   */
  debounceMs?: number;
  /**
   * What a rate-bounded delivery carries: 'latest' (default) drops
   * intermediate values; 'batch' delivers every value since the last
   * tick, in order. Occurrence cells are implicitly batch.
   */
  coalesce?: 'latest' | 'batch';
  /**
   * Attach-on-occurrence: slots whose current values are snapshotted
   * into each delivery's `attach` map (see CellUpdate.attach).
   */
  attach?: number[];
}

/**
 * SUBSCRIBE — app→viewer: declare interest in viewer-owned cells (input
 * cells, preference cells). The viewer answers preference subscriptions
 * under user policy, and thereafter delivers writes as UPDATE messages.
 */
export interface SubscribeMessage {
  type: MessageType.SUBSCRIBE;
  subscriptions: Subscription[];
  unsubscribe?: number[];
}

export type ProtocolMessage =
  | DefineMessage
  | TreeMessage
  | PatchMessage
  | DataMessage
  | InputMessage
  | EnvMessage
  | SchemaMessage
  | ErrorMessage
  | UpdateMessage
  | SubscribeMessage
  | PictureMessage;

// ── Render tree (materialized state in viewer) ─────────────────────

export interface RenderNode {
  id: number;
  type: NodeType;
  props: NodeProps;
  children: RenderNode[];
  computedLayout?: ComputedLayout;
  /** Sequence number of the last update that touched this node. */
  version: bigint;
}

export interface ComputedLayout {
  x: number;
  y: number;
  width: number;
  height: number;
}

export interface RenderTree {
  root: RenderNode | null;
  slots: Map<number, SlotValue>;
  schemas: Map<number, DataSchema>;
  dataRows: Map<number, unknown[][]>; // schema slot -> rows
  nodeIndex: Map<number, RenderNode>;
  /** Per-slot version tracking (seq of last update). */
  slotVersions: Map<number, bigint>;
  /** Per-schema version tracking (seq of last update). */
  schemaVersions: Map<number, bigint>;
  /** Per-data-stream version tracking (seq of last update). */
  dataVersions: Map<number, bigint>;
}

// ── Backend interfaces ─────────────────────────────────────────────

/**
 * A protocol backend handles serialization of protocol messages.
 * Different backends implement different wire encodings (Candidate A/B/C).
 */
export interface ProtocolBackend {
  readonly name: string;
  readonly variant: string; // 'tree-patch' | 'slot-graph' | 'opcodes'

  /** Encode a high-level message to wire bytes. */
  encode(message: ProtocolMessage): Uint8Array;

  /** Decode wire bytes back to a high-level message. The type is in the frame's header. */
  decode(data: Uint8Array, type: MessageType): ProtocolMessage;

  /** Encode with frame header for the full wire format. */
  encodeFrame(message: ProtocolMessage, session?: SessionId, seq?: bigint): Uint8Array;

  /** Decode a complete frame (header + payload). */
  decodeFrame(data: Uint8Array): { header: FrameHeader; message: ProtocolMessage };
}

/**
 * A viewer backend maintains render state and produces outputs
 * (text projection, screenshots, metrics).
 */
export interface ViewerBackend {
  readonly name: string;

  /** Initialize with environment info. */
  init(env: EnvInfo): void;

  /** Process a decoded protocol message, updating internal state.
   *  When seq is provided, per-node/slot version checks discard stale updates. */
  processMessage(msg: ProtocolMessage, seq?: bigint): void;

  /** Get the current render tree state. */
  getTree(): RenderTree;

  /** Get the text projection of the current tree. */
  getTextProjection(): string;

  /** Capture a visual representation (format depends on viewer type). */
  screenshot(): Promise<ScreenshotResult>;

  /** Get current performance/state metrics. */
  getMetrics(): ViewerMetrics;

  /** Inject an input event (for automation). */
  sendInput(event: InputEvent): void;

  /** Register a callback for outbound messages (e.g. input events to app). */
  onMessage(handler: (msg: ProtocolMessage) => void): void;

  /** Tear down. */
  destroy(): void;
}

export interface ScreenshotResult {
  format: 'ansi' | 'html' | 'png' | 'text';
  data: string | Uint8Array;
  width: number;
  height: number;
}

export interface ViewerMetrics {
  messagesProcessed: number;
  bytesReceived: number;
  lastFrameTimeMs: number;
  peakFrameTimeMs: number;
  avgFrameTimeMs: number;
  memoryUsageBytes: number;
  treeNodeCount: number;
  treeDepth: number;
  slotCount: number;
  dataRowCount: number;
  frameTimesMs: number[]; // last N frame times for percentile analysis
}

// ── Output mode (how the app is rendering) ────────────────────────

import type { DataField, DataSchema, Row } from './data.js';
import type { OutputMode } from './transport.js';
export type { OutputMode } from './transport.js';

// ── Test app factory ───────────────────────────────────────────────

export interface AppConnection {
  /** Send a full render tree. */
  setTree(root: VNode): void;

  /** Send incremental patches. */
  patch(ops: PatchOp[]): void;

  /** Define a slot in the definition table. */
  defineSlot(slot: number, value: SlotValue): void;

  /**
   * Say what the rows of a slot are like. The slot starts again without rows,
   * so this is also how to replace them all.
   */
  defineSchema(slot: number, schema: DataSchema | readonly DataField[]): void;

  /** Add a row: its values in order or by name, or a record that is encoded already. */
  emitData(slot: number, row: Row | Uint8Array): void;

  /** Register resize handler. */
  onResize(handler: (width: number, height: number) => void): void;

  /**
   * Subscribe to viewer-owned cells (input cells 128–191, preference
   * cells 192–255). Subscribing to a preference cell is the elicitation:
   * the viewer answers under user policy. This is the ONLY way apps
   * receive input (input unification, 2026-07-06): the legacy INPUT
   * message is retired.
   */
  subscribe(cells: Array<number | Subscription>): void;

  /** Register a handler for UPDATE cell writes from the viewer. */
  onCellUpdate(handler: (update: CellUpdate) => void): void;

  /** Register a handler for ERROR messages from the viewer. */
  onError?(handler: (error: { code: string; message: string; slot?: number }) => void): void;

  /** Register a handler for ENV messages (continuous advisory signal). */
  onEnv?(handler: (env: EnvInfo) => void): void;

  /** The most recent ENV received, if any. */
  readonly env?: EnvInfo | null;

  /** Current viewport dimensions. */
  readonly width: number;
  readonly height: number;

  /**
   * The resolved output mode. Apps use this to adapt their UI to the
   * output context (text, ansi, viewer, headless).
   */
  readonly outputMode: OutputMode;
}

export interface AppFactory {
  readonly name: string;
  readonly description: string;
  /** Set up the app against a connection. */
  create(conn: AppConnection): AppInstance;
}

export interface AppInstance {
  /** Tear down. */
  destroy?(): void;
}

// ── Embeddable viewer ──────────────────────────────────────────────

/**
 * An embeddable viewer is linked directly into the app process.
 * No IPC, no serialization — the app passes VNodes directly and the
 * viewer maintains the render tree, computes layout, and produces
 * output (terminal ANSI, framebuffer, GPU surface, etc.).
 *
 * This is the interface that native Zig and Rust implementations target.
 * It extends ViewerBackend with direct-call methods that bypass
 * protocol encoding.
 *
 * Architecture:
 *   Socket viewer:    app → serialize → IPC → deserialize → viewer
 *   Embeddable viewer: app → viewer (direct function calls)
 */
export interface EmbeddableViewer extends ViewerBackend {
  /** Set the root tree directly (no serialization). */
  setTree(root: VNode): void;

  /** Apply patches directly. */
  applyPatches(ops: PatchOp[]): void;

  /** Define a slot directly. */
  defineSlot(slot: number, value: SlotValue): void;

  /** Query a computed layout rectangle for a node. */
  getLayout(nodeId: number): ComputedLayout | null;

  /** Render to the target output. Returns whether anything changed. */
  render(): boolean;

  /**
   * Rendering target configuration.
   * Native viewers set this to control where output goes.
   */
  readonly renderTarget: RenderTarget;
}

export type RenderTarget =
  | { type: 'ansi'; fd: number }         // ANSI terminal output
  | { type: 'framebuffer'; ptr: number }  // Raw framebuffer
  | { type: 'texture' }                   // GPU texture (wgpu surface)
  | { type: 'headless' }                  // No output (testing)
  | { type: 'html'; container: string };  // DOM element ID
