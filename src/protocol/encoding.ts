/**
 * Canonical Viewport Protocol Encoding.
 *
 * Evolved from Protocol C (opcode tuples) with these key changes:
 * - CBOR maps use well-defined integer keys (not ad-hoc string abbreviations)
 * - Integer keys are defined in src/core/prop-keys.ts and shared across languages
 * - CBOR encodes small integers (0-23) in 1 byte, making this more compact
 *   than even abbreviated string keys
 *
 * Wire format: [opcode, ...args] tuples encoded as CBOR arrays.
 * Property maps use integer keys from the NodeKey/PatchKey/InputKey/EnvKey enums.
 *
 * See specs/protocol.md → §1.3 "Canonical encoding" for the opcode table,
 * the EnvKey registry, and the unknown-field passthrough policy this file
 * implements (encoder-hygiene work, specs/roadmap.md §4/§8.2 item 5).
 */

import { encode, decode } from 'cborg';
import type {
  ProtocolBackend,
  ProtocolMessage,
  FrameHeader,
  VNode,
  PatchOp,
  SessionId,
  EnvInfo,
} from '../core/types.js';
import { MessageType, SESSION_NONE } from '../core/types.js';
import { encodeHeader, decodeHeader, HEADER_SIZE } from '../core/wire.js';
import {
  NodeKey,
  PatchKey,
  InputKey,
  SchemaKey,
  SlotKey,
  EnvKey,
  NODE_KEY_TO_PROP,
  PROP_TO_NODE_KEY,
  ENV_KEY_TO_FIELD,
  FIELD_TO_ENV_KEY,
  STRUCTURAL_PROP_NAMES,
  unknownPropName,
  isUnknownPropName,
  unknownPropKey,
} from '../core/prop-keys.js';

// ── Opcodes ────────────────────────────────────────────────────
//
// Payload opcodes are their OWN numbering, collision-free with respect to
// each other and never leaked from raw MessageType values. Previously the
// `default` branch of messageToTuple returned `[msg.type, msg]` for any
// message type without an explicit case — since MessageType.REGION (0x07)
// equals OP_ENV (7), an encoded REGION silently decoded as ENV. The fix:
// every message type constructible via ProtocolMessage has an explicit,
// exhaustive case (enforced by a `never` check in the switch's default),
// so no raw MessageType value ever reaches the wire as an opcode. REGION/
// AUDIO/CANVAS have no ProtocolMessage variant yet (see core/types.ts) and
// so are not encodable at all — add opcodes for them here when they gain one.
//
// Opcode → MessageType mapping (for reference; opcodes are NOT MessageType
// values and must not be compared against them):
//   OP_SET (0)        → DEFINE   (0x01)
//   OP_DEL (1)        → reserved (future slot deletion)
//   OP_PATCH (2)      → PATCH    (0x03)
//   OP_TREE (3)       → TREE     (0x02)
//   OP_DATA (4)       → DATA     (0x04)
//   OP_SCHEMA (5)     → SCHEMA   (0x0a)
//   OP_INPUT (6)      → INPUT    (0x05, retired; decode tolerance only)
//   OP_ENV (7)        → ENV      (0x06)
//   OP_ERROR (8)      → ERROR    (0x0b)
//   OP_UPDATE (9)     → UPDATE   (0x0c)
//   OP_SUBSCRIBE (10) → SUBSCRIBE(0x0d)

const OP_SET    = 0;  // DEFINE(slot, value)
const OP_DEL    = 1;  // reserved for future slot deletion
const OP_PATCH  = 2;  // PATCH(ops)
const OP_TREE   = 3;  // TREE(root)
const OP_DATA   = 4;  // DATA(schema?, row)
const OP_SCHEMA = 5;  // SCHEMA(slot, columns)
const OP_INPUT  = 6;  // INPUT(event) — retired, decode tolerance only
const OP_ENV    = 7;  // ENV(env)
const OP_ERROR     = 8;   // ERROR(code, message, slot?, node?)
const OP_UPDATE    = 9;   // UPDATE([[slot, value, seq, attach?], ...])
const OP_SUBSCRIBE = 10;  // SUBSCRIBE([[slot, maxRateHz?, debounceMs?, coalesce?, attach?], ...], unsubscribe[])

// ── Backend ────────────────────────────────────────────────────

export class CanonicalBackend implements ProtocolBackend {
  readonly name = 'Canonical Encoding';
  readonly variant = 'canonical';

  encode(message: ProtocolMessage): Uint8Array {
    const tuple = this.messageToTuple(message);
    return encode(tuple) as Uint8Array;
  }

  decode(data: Uint8Array): ProtocolMessage {
    // useMaps: true makes cborg decode CBOR maps as JavaScript Map objects,
    // which is required to support integer keys on the wire. This produces
    // a graph with Maps at every level (nested props, dict rows, nested
    // slot values, ENV, ...); tupleToMessage works entirely against plain
    // objects, so the whole graph is normalized once, up front, rather than
    // patched per-prop at each call site (the previous per-field
    // `mapsToObjects` calls on `runs`/UPDATE were symptoms of this).
    const raw = decode(data, { useMaps: true });
    const tuple = deepMapsToObjects(raw) as unknown[];
    return this.tupleToMessage(tuple);
  }

  encodeFrame(message: ProtocolMessage, session: SessionId = SESSION_NONE, seq: bigint = 0n): Uint8Array {
    const payload = this.encode(message);
    const header = encodeHeader(message.type, payload.length, session, seq);
    const frame = new Uint8Array(HEADER_SIZE + payload.length);
    frame.set(header, 0);
    frame.set(payload, HEADER_SIZE);
    return frame;
  }

  decodeFrame(data: Uint8Array): { header: FrameHeader; message: ProtocolMessage } {
    const header = decodeHeader(data);
    if (!header) throw new Error('Invalid frame: bad magic bytes');
    const payload = data.slice(HEADER_SIZE, HEADER_SIZE + header.length);
    const message = this.decode(payload);
    return { header, message };
  }

  // ── Encode helpers ──────────────────────────────────────────

  private messageToTuple(msg: ProtocolMessage): unknown[] {
    switch (msg.type) {
      case MessageType.DEFINE:
        return [OP_SET, msg.slot, this.encodeSlotValue(msg.value as Record<string, unknown>)];

      case MessageType.TREE:
        return [OP_TREE, this.encodeNode(msg.root)];

      case MessageType.PATCH:
        return [OP_PATCH, msg.ops.map((op) => this.encodePatchOp(op))];

      case MessageType.DATA:
        return [OP_DATA, msg.schema ?? null, msg.row];

      case MessageType.SCHEMA:
        return [OP_SCHEMA, msg.slot, msg.columns.map((c) => this.encodeSchemaColumn(c as Record<string, unknown>))];

      case MessageType.INPUT:
        return [OP_INPUT, this.encodeInputEvent(msg.event as Record<string, unknown>)];

      case MessageType.ENV:
        return [OP_ENV, this.encodeEnv(msg.env)];

      case MessageType.ERROR:
        return [OP_ERROR, msg.code, msg.message, msg.slot ?? null, msg.node ?? null];

      case MessageType.UPDATE:
        return [OP_UPDATE, msg.updates.map((u) => [u.slot, u.value, u.seq, u.attach ?? null])];

      case MessageType.SUBSCRIBE:
        return [
          OP_SUBSCRIBE,
          msg.subscriptions.map((s) => [
            s.slot,
            s.maxRateHz ?? null,
            s.debounceMs ?? null,
            s.coalesce ?? null,
            s.attach ?? null,
          ]),
          msg.unsubscribe ?? [],
        ];

      default: {
        // Exhaustiveness check: every ProtocolMessage variant must have an
        // explicit case above. If this fires, TypeScript will also flag the
        // `never` mismatch at compile time — this throw is the runtime
        // backstop (e.g. a malformed object bypassing the type system).
        // REGION/AUDIO/CANVAS are not yet ProtocolMessage variants (see
        // core/types.ts), so they cannot reach this branch today; this is
        // intentionally NOT a silent passthrough of msg.type, since that
        // was the root cause of the REGION/ENV opcode collision.
        const exhaustive: never = msg;
        throw new Error(`Canonical encoder: unhandled message type ${(exhaustive as ProtocolMessage).type}`);
      }
    }
  }

  private encodeNode(node: VNode): Map<number, unknown> {
    const m = new Map<number, unknown>();
    m.set(NodeKey.ID, node.id);
    m.set(NodeKey.TYPE, node.type);

    for (const [key, value] of Object.entries(node.props)) {
      if (value === undefined) continue;
      if (STRUCTURAL_PROP_NAMES.has(key)) continue; // never encodable as a prop (see prop-keys.ts)
      if (isUnknownPropName(key)) {
        m.set(unknownPropKey(key), value); // passthrough: re-emit at its original integer key
        continue;
      }
      const intKey = PROP_TO_NODE_KEY[key];
      if (intKey !== undefined) {
        m.set(intKey, value);
      }
      // Unrecognized *string* props (no NodeKey registered) are dropped by
      // design — see prop-keys.ts's unknown-field passthrough comment.
    }

    if (node.children && node.children.length > 0) {
      m.set(NodeKey.CHILDREN, node.children.map((c) => this.encodeNode(c)));
    }

    if (node.textAlt !== undefined) {
      m.set(NodeKey.TEXT_ALT, node.textAlt);
    }

    return m;
  }

  private encodePatchOp(op: PatchOp): Map<number, unknown> {
    const m = new Map<number, unknown>();
    m.set(PatchKey.TARGET, op.target);

    if (op.set) {
      const setMap = new Map<number, unknown>();
      for (const [key, value] of Object.entries(op.set)) {
        if (value === undefined) continue;
        if (STRUCTURAL_PROP_NAMES.has(key)) continue;
        if (isUnknownPropName(key)) {
          setMap.set(unknownPropKey(key), value);
          continue;
        }
        const intKey = PROP_TO_NODE_KEY[key];
        if (intKey !== undefined) {
          setMap.set(intKey, value);
        }
      }
      m.set(PatchKey.SET, setMap);
    }

    if (op.remove) m.set(PatchKey.REMOVE, true);
    if (op.replace) m.set(PatchKey.REPLACE, this.encodeNode(op.replace));

    if (op.childrenInsert) {
      const ci = new Map<number, unknown>();
      ci.set(PatchKey.INDEX, op.childrenInsert.index);
      ci.set(PatchKey.NODE, this.encodeNode(op.childrenInsert.node));
      m.set(PatchKey.CHILDREN_INSERT, ci);
    }

    if (op.childrenRemove) {
      const cr = new Map<number, unknown>();
      cr.set(PatchKey.INDEX, op.childrenRemove.index);
      m.set(PatchKey.CHILDREN_REMOVE, cr);
    }

    if (op.childrenMove) {
      const cm = new Map<number, unknown>();
      cm.set(PatchKey.FROM, op.childrenMove.from);
      cm.set(PatchKey.TO, op.childrenMove.to);
      m.set(PatchKey.CHILDREN_MOVE, cm);
    }

    if (op.transition) m.set(PatchKey.TRANSITION, op.transition);

    return m;
  }

  private encodeInputEvent(event: Record<string, unknown>): Map<number, unknown> {
    const m = new Map<number, unknown>();
    if (event.target !== undefined) m.set(InputKey.TARGET, event.target);
    if (event.kind !== undefined) m.set(InputKey.KIND, event.kind);
    if (event.key !== undefined) m.set(InputKey.KEY, event.key);
    if (event.value !== undefined) m.set(InputKey.VALUE, event.value);
    if (event.x !== undefined) m.set(InputKey.X, event.x);
    if (event.y !== undefined) m.set(InputKey.Y, event.y);
    if (event.button !== undefined) m.set(InputKey.BUTTON, event.button);
    if (event.action !== undefined) m.set(InputKey.ACTION, event.action);
    if (event.scrollTop !== undefined) m.set(InputKey.SCROLL_TOP, event.scrollTop);
    if (event.scrollLeft !== undefined) m.set(InputKey.SCROLL_LEFT, event.scrollLeft);
    return m;
  }

  private encodeSchemaColumn(col: Record<string, unknown>): Map<number, unknown> {
    const m = new Map<number, unknown>();
    if (col.id !== undefined) m.set(SchemaKey.ID, col.id);
    if (col.name !== undefined) m.set(SchemaKey.NAME, col.name);
    if (col.type !== undefined) m.set(SchemaKey.TYPE, col.type);
    if (col.unit !== undefined) m.set(SchemaKey.UNIT, col.unit);
    if (col.format !== undefined) m.set(SchemaKey.FORMAT, col.format);
    return m;
  }

  private encodeSlotValue(val: Record<string, unknown>): Map<number | string, unknown> {
    // Slot values have a `kind` field that gets integer key 0.
    // All other fields keep their string keys (open-ended), at every
    // nesting depth — a CellValue's compound `states` map or an
    // expression's nested args are encoded as-is and normalized back on
    // decode by the same deep Map→object pass as everything else.
    const m = new Map<number | string, unknown>();
    for (const [key, value] of Object.entries(val)) {
      if (value === undefined) continue;
      if (key === 'kind') {
        m.set(SlotKey.KIND, value);
      } else {
        m.set(key, value);
      }
    }
    return m;
  }

  private encodeEnv(env: EnvInfo): Map<number, unknown> {
    const m = new Map<number, unknown>();
    for (const [field, value] of Object.entries(env)) {
      if (value === undefined) continue;
      const intKey = FIELD_TO_ENV_KEY[field];
      if (intKey !== undefined) {
        m.set(intKey, value);
      }
      // Unrecognized EnvInfo fields (shouldn't occur — EnvKey covers every
      // field in core/types.ts) are dropped by the same policy as node props.
    }
    return m;
  }

  // ── Decode helpers ──────────────────────────────────────────

  private tupleToMessage(tuple: unknown[]): ProtocolMessage {
    const op = tuple[0] as number;

    switch (op) {
      case OP_SET:
        return {
          type: MessageType.DEFINE,
          slot: tuple[1] as number,
          value: this.decodeSlotValue(tuple[2] as Record<string, unknown>),
        };

      case OP_TREE:
        return {
          type: MessageType.TREE,
          root: this.decodeNode(tuple[1] as Record<string, unknown>),
        };

      case OP_PATCH:
        return {
          type: MessageType.PATCH,
          ops: (tuple[1] as unknown[]).map((o) => this.decodePatchOp(o as Record<string, unknown>)),
        };

      case OP_DATA:
        return {
          type: MessageType.DATA,
          ...(tuple[1] !== null ? { schema: tuple[1] as number } : {}),
          row: tuple[2] as unknown[],
        };

      case OP_SCHEMA:
        return {
          type: MessageType.SCHEMA,
          slot: tuple[1] as number,
          columns: (tuple[2] as unknown[]).map((c) => this.decodeSchemaColumn(c as Record<string, unknown>)) as any,
        };

      case OP_INPUT:
        return {
          type: MessageType.INPUT,
          event: this.decodeInputEvent(tuple[1] as Record<string, unknown>) as any,
        };

      case OP_ENV:
        return {
          type: MessageType.ENV,
          env: this.decodeEnv(tuple[1] as Record<string, unknown>),
        };

      case OP_ERROR:
        return {
          type: MessageType.ERROR,
          code: tuple[1] as string,
          message: tuple[2] as string,
          ...(tuple[3] !== null ? { slot: tuple[3] as number } : {}),
          ...(tuple[4] !== null ? { node: tuple[4] as number } : {}),
        };

      case OP_UPDATE:
        return {
          type: MessageType.UPDATE,
          updates: (tuple[1] as [number, unknown, number, unknown][]).map(
            ([slot, value, seq, attach]) => ({
              slot,
              value,
              seq,
              ...(attach != null ? { attach: attach as Record<number, unknown> } : {}),
            }),
          ),
        };

      case OP_SUBSCRIBE: {
        const unsubscribe = tuple[2] as number[];
        type SubTuple = [number, number | null, number | null, string | null, number[] | null];
        return {
          type: MessageType.SUBSCRIBE,
          subscriptions: (tuple[1] as SubTuple[]).map(
            ([slot, maxRateHz, debounceMs, coalesce, attach]) => ({
              slot,
              ...(maxRateHz != null ? { maxRateHz } : {}),
              ...(debounceMs != null ? { debounceMs } : {}),
              ...(coalesce != null ? { coalesce: coalesce as 'latest' | 'batch' } : {}),
              ...(attach != null ? { attach } : {}),
            }),
          ),
          ...(unsubscribe.length > 0 ? { unsubscribe } : {}),
        };
      }

      default:
        throw new Error(`Unknown opcode: ${op}`);
    }
  }

  private decodeNode(m: Record<string, unknown>): VNode {
    const id = m[NodeKey.ID] as number;
    const type = m[NodeKey.TYPE] as string;
    const textAlt = m[NodeKey.TEXT_ALT] as string | undefined;
    const childrenRaw = m[NodeKey.CHILDREN] as Record<string, unknown>[] | undefined;

    const props: Record<string, unknown> = {};
    for (const [keyStr, value] of Object.entries(m)) {
      const key = Number(keyStr);
      if (key === NodeKey.ID || key === NodeKey.TYPE || key === NodeKey.CHILDREN || key === NodeKey.TEXT_ALT) continue;
      const propName = NODE_KEY_TO_PROP[key];
      if (propName) {
        props[propName] = value;
      } else {
        // Unknown-field passthrough: keep it, reversibly, under a reserved
        // name so a decode→re-encode round trip reproduces it exactly.
        props[unknownPropName(key)] = value;
      }
    }

    const node: VNode = { id, type: type as any, props };
    if (childrenRaw) {
      node.children = childrenRaw.map((c) => this.decodeNode(c));
    }
    if (textAlt !== undefined) {
      node.textAlt = textAlt;
    }
    return node;
  }

  private decodePatchOp(m: Record<string, unknown>): PatchOp {
    const op: PatchOp = { target: m[PatchKey.TARGET] as number };

    const setMap = m[PatchKey.SET] as Record<string, unknown> | undefined;
    if (setMap) {
      const set: Record<string, unknown> = {};
      for (const [keyStr, value] of Object.entries(setMap)) {
        const key = Number(keyStr);
        const propName = NODE_KEY_TO_PROP[key];
        set[propName ?? unknownPropName(key)] = value;
      }
      op.set = set;
    }

    if (m[PatchKey.REMOVE]) op.remove = true;

    const replaceMap = m[PatchKey.REPLACE] as Record<string, unknown> | undefined;
    if (replaceMap) op.replace = this.decodeNode(replaceMap);

    const ciMap = m[PatchKey.CHILDREN_INSERT] as Record<string, unknown> | undefined;
    if (ciMap) {
      op.childrenInsert = {
        index: ciMap[PatchKey.INDEX] as number,
        node: this.decodeNode(ciMap[PatchKey.NODE] as Record<string, unknown>),
      };
    }

    const crMap = m[PatchKey.CHILDREN_REMOVE] as Record<string, unknown> | undefined;
    if (crMap) {
      op.childrenRemove = { index: crMap[PatchKey.INDEX] as number };
    }

    const cmMap = m[PatchKey.CHILDREN_MOVE] as Record<string, unknown> | undefined;
    if (cmMap) {
      op.childrenMove = {
        from: cmMap[PatchKey.FROM] as number,
        to: cmMap[PatchKey.TO] as number,
      };
    }

    const transition = m[PatchKey.TRANSITION] as number | undefined;
    if (transition !== undefined) op.transition = transition;

    return op;
  }

  private decodeInputEvent(m: Record<string, unknown>): Record<string, unknown> {
    const event: Record<string, unknown> = {};
    if (InputKey.TARGET in m) event.target = m[InputKey.TARGET];
    if (InputKey.KIND in m) event.kind = m[InputKey.KIND];
    if (InputKey.KEY in m) event.key = m[InputKey.KEY];
    if (InputKey.VALUE in m) event.value = m[InputKey.VALUE];
    if (InputKey.X in m) event.x = m[InputKey.X];
    if (InputKey.Y in m) event.y = m[InputKey.Y];
    if (InputKey.BUTTON in m) event.button = m[InputKey.BUTTON];
    if (InputKey.ACTION in m) event.action = m[InputKey.ACTION];
    if (InputKey.SCROLL_TOP in m) event.scrollTop = m[InputKey.SCROLL_TOP];
    if (InputKey.SCROLL_LEFT in m) event.scrollLeft = m[InputKey.SCROLL_LEFT];
    return event;
  }

  private decodeSchemaColumn(m: Record<string, unknown>): Record<string, unknown> {
    const col: Record<string, unknown> = {};
    if (SchemaKey.ID in m) col.id = m[SchemaKey.ID];
    if (SchemaKey.NAME in m) col.name = m[SchemaKey.NAME];
    if (SchemaKey.TYPE in m) col.type = m[SchemaKey.TYPE];
    if (SchemaKey.UNIT in m) col.unit = m[SchemaKey.UNIT];
    if (SchemaKey.FORMAT in m) col.format = m[SchemaKey.FORMAT];
    return col;
  }

  private decodeSlotValue(m: Record<string, unknown>): Record<string, unknown> {
    const val: Record<string, unknown> = {};
    for (const [key, value] of Object.entries(m)) {
      if (key === String(SlotKey.KIND)) {
        val.kind = value;
      } else {
        val[key] = value;
      }
    }
    return val as any;
  }

  private decodeEnv(m: Record<string, unknown>): EnvInfo {
    const env: Record<string, unknown> = {};
    for (const [keyStr, value] of Object.entries(m)) {
      const key = Number(keyStr);
      const field = ENV_KEY_TO_FIELD[key];
      if (field) {
        env[field] = value;
      }
      // Unknown EnvKey integers: no EnvInfo field exists to hold them
      // (EnvInfo is a closed interface, unlike NodeProps), so — unlike node
      // props — there is no passthrough slot; they are dropped. This is
      // consistent with the general policy: passthrough is only meaningful
      // where the decoded shape has an open extension point.
    }
    return env as unknown as EnvInfo;
  }
}

/**
 * Recursively convert cborg's useMaps:true output (Map at every nesting
 * level) back to plain objects, at full depth. This replaces the previous
 * per-prop `mapsToObjects` patches applied only to `runs` and UPDATE
 * values — those were symptomatic fixes for what is really a systemic
 * property of decoding with useMaps: true. Map keys are stringified (CBOR
 * map keys here are always small integers or, for open-ended slot
 * values/ENV-adjacent structures, strings) so every downstream decode
 * helper can do plain `Object.entries`/bracket lookups uniformly.
 */
function deepMapsToObjects(value: unknown): unknown {
  if (value instanceof Map) {
    const obj: Record<string, unknown> = {};
    for (const [k, v] of value) obj[String(k)] = deepMapsToObjects(v);
    return obj;
  }
  if (Array.isArray(value)) return value.map(deepMapsToObjects);
  return value;
}

/** Create a new canonical encoding backend instance. */
export function createCanonicalBackend(): ProtocolBackend {
  return new CanonicalBackend();
}
