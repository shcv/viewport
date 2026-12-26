/**
 * The wire format: Isoform's tagged form, as `specs/schema/viewport.json`
 * describes it. See specs/protocol.md §1.3.
 *
 * This file encodes and decodes whatever the schema says. Property names are
 * the schema's field names. These are shaped differently from our types:
 *
 * - A property that takes two kinds of value has two fields: `background` for
 *   a color and `backgroundSlot` for a slot, `width` and `widthText`.
 * - Looks are messages of their own. Elements that look the same share one,
 *   by its number in the order sent. A tree starts the numbers over.
 * - Elements are columns: a list of IDs, one of types, and so on.
 *
 * Because of the looks, one backend serves one connection. It may be both ends
 * of it, since each direction has its own state. If a message cannot be
 * encoded, nothing has changed.
 */

import type {
  FrameHeader,
  NodeProps,
  NodeType,
  PatchOp,
  ProtocolBackend,
  ProtocolMessage,
  SessionId,
  SlotValue,
  VNode,
} from '../core/types.js';
import { CORNERS, FLAGS, MessageType, SESSION_NONE, type Corner } from '../core/types.js';
import { encodeHeader, decodeHeader, HEADER_SIZE } from '../core/wire.js';
import { resolveBudgets } from '../vendor/isoform/errors.js';
import { TaggedReader, TaggedWriter } from '../vendor/isoform/tagged.js';
import { decodeVarintU64, zigzagDecode } from '../vendor/isoform/varint.js';
import { SCHEMA } from './schema.js';

/** Larger messages are refused, as are values nested deeper. The same in Zig. */
const BUDGETS = resolveBudgets({ maxMessageSize: 64 * 2 ** 20 });
const MAX_DEPTH = 64;
const MAX_TREE_DEPTH = 256;

// ── The schema ─────────────────────────────────────────────────────

type Element =
  | { type: 'fixed'; width: number }
  | { type: 'bytes'; size_prefix: number }
  | { type: 'message'; message: string; size_prefix: number };

export interface Schema {
  messages: {
    name: string;
    fields: {
      id: number;
      name: string;
      optional: boolean;
      bind_type?: number;
      kind:
        | { type: 'fixed'; width: number }
        | { type: 'bytes'; length_encoding: string }
        | { type: 'message'; message: string; length_encoding: string }
        | { type: 'list'; element: Element; length_encoding: string };
      element_packing?: 'varint' | 'zigzag';
    }[];
  }[];
  profile: {
    enums: Record<string, { variants: Record<string, number> }>;
    fields: { message: string; field_id: number; enum: string }[];
  };
}

// ── Values ─────────────────────────────────────────────────────────

type Bag = Record<string, unknown>;

interface Codec {
  write(value: unknown, depth: number): Uint8Array;
  /** Undefined for a name this build does not know. */
  read(bytes: Uint8Array, depth: number): unknown;
}

interface Field extends Codec {
  id: number;
  name: string;
  /** The property. Two fields may share one. */
  prop: string;
  /** Which values of the property belong in this field, if it is shared. */
  takes?: 'string' | 'number';
  optional: boolean;
  fixed: boolean;
  hint: number;
}

const utf8 = new TextEncoder();
const text = new TextDecoder('utf-8', { fatal: true });
/** One character for each byte, for looking bytes up. */
const latin1 = new TextDecoder('latin1');
const view = (b: Uint8Array) => new DataView(b.buffer, b.byteOffset, b.byteLength);

function number(width: number, set: (v: DataView, n: number) => void, get: (v: DataView) => number, fits: (n: number) => boolean): Codec {
  return {
    write(value) {
      if (typeof value !== 'number' || !fits(value)) throw new Error(`${String(value)} does not fit`);
      const out = new Uint8Array(width);
      set(view(out), value);
      return out;
    },
    read: (b) => get(view(b)),
  };
}

/** The shortest number with the same 32 bits: 1.3, not 1.2999999523162842. */
function shortest(n: number): number {
  if (Number.isInteger(n * 256) || !Number.isFinite(n)) return n;
  for (let digits = 6; digits < 9; digits++) {
    const short = Number(n.toPrecision(digits));
    if (Math.fround(short) === n) return short;
  }
  return n;
}

const within = (lo: number, hi: number) => (n: number) => Number.isInteger(n) && n >= lo && n <= hi;

/** By `bind_type`, from Isoform's docs/bindings.md §2.1. */
const SCALARS: Record<number, Codec> = {
  1: { write: (v) => Uint8Array.of(v ? 1 : 0), read: (b) => b[0] !== 0 },
  2: number(1, (v, n) => v.setUint8(0, n), (v) => v.getUint8(0), within(0, 0xff)),
  3: number(2, (v, n) => v.setUint16(0, n, true), (v) => v.getUint16(0, true), within(0, 0xffff)),
  4: number(4, (v, n) => v.setUint32(0, n, true), (v) => v.getUint32(0, true), within(0, 0xffffffff)),
  5: {
    write(value) {
      const out = new Uint8Array(8);
      if (BigInt.asUintN(64, value as bigint) !== value) throw new Error(`${String(value)} does not fit`);
      view(out).setBigUint64(0, value as bigint, true);
      return out;
    },
    read: (b) => view(b).getBigUint64(0, true),
  },
  8: number(4, (v, n) => v.setInt32(0, n, true), (v) => v.getInt32(0, true), within(-0x80000000, 0x7fffffff)),
  10: number(4, (v, n) => v.setFloat32(0, n, true), (v) => shortest(v.getFloat32(0, true)), Number.isFinite),
  11: number(8, (v, n) => v.setFloat64(0, n, true), (v) => v.getFloat64(0, true), () => true),
  0: { write: (v) => v as Uint8Array, read: (b) => b.slice() },
  12: { write: (v) => utf8.encode(v as string), read: (b) => text.decode(b) },
};

/** Two bits for each corner. */
const CORNER_BITS: Codec = {
  write(value) {
    const kinds = (value as readonly Corner[]).map((c) => CORNERS.indexOf(c));
    if (kinds.length !== 4 || kinds.includes(-1)) throw new Error(`not four corners: ${value}`);
    return Uint8Array.of(kinds.reduce((bits, kind, i) => bits | (kind << (2 * i)), 0));
  },
  // A kind from a newer version is a round corner.
  read: (b) => [0, 2, 4, 6].map((shift) => CORNERS[(b[0] >> shift) & 3] ?? 'round'),
};

/** Names as bits. A bit without a name stays a number. */
const FLAG_BITS: Codec = {
  write(value) {
    let bits = 0;
    for (const flag of value as (string | number)[]) {
      const bit = typeof flag === 'number' ? flag : (FLAGS as readonly string[]).indexOf(flag);
      if (!within(0, 15)(bit)) throw new Error(`no such flag: ${flag}`);
      bits |= 1 << bit;
    }
    return Uint8Array.of(bits & 0xff, bits >> 8);
  },
  read(b) {
    const bits = b[0] | (b[1] << 8);
    return Array.from({ length: 16 }, (_, i) => i).filter((i) => bits & (1 << i)).map((i) => FLAGS[i] ?? i);
  },
};

/** Bytes being written, for lists of many small items. */
class Bytes {
  private bytes = new Uint8Array(64);
  length = 0;

  private room(n: number) {
    if (this.length + n <= this.bytes.length) return;
    const bigger = new Uint8Array(Math.max(this.length + n, this.bytes.length * 2));
    bigger.set(this.bytes);
    this.bytes = bigger;
  }

  byte(n: number) {
    this.room(1);
    this.bytes[this.length++] = n;
  }

  /** Of 32 bits. */
  varint(n: number) {
    if (n !== n >>> 0) throw new Error(`${n} does not fit`);
    this.room(5);
    for (; n > 0x7f; n >>>= 7) this.bytes[this.length++] = (n & 0x7f) | 0x80;
    this.bytes[this.length++] = n;
  }

  add(part: Uint8Array) {
    this.room(part.length);
    this.bytes.set(part, this.length);
    this.length += part.length;
  }

  finish(): Uint8Array {
    return this.bytes.subarray(0, this.length);
  }
}

/** A varint below 2^32 in the fewest bytes, and where it ends. */
function varint(bytes: Uint8Array, at: number): [value: number, end: number] {
  let n = 0;
  for (let i = 0; i < 5 && at < bytes.length; i++) {
    const b = bytes[at++];
    n += (b & 0x7f) * 2 ** (7 * i);
    if (b > 0x7f) continue;
    if ((b === 0 && i > 0) || n > 0xffffffff) break;
    return [n, at];
  }
  throw new Error('damaged number');
}

const wide = (n: bigint) => {
  if (n < -(2n ** 63n)) throw new Error(`${n} does not fit`);
  return n;
};

/** As a number if it is exact. */
const narrow = (n: bigint) => (n >= -MAX_SAFE && n <= MAX_SAFE ? Number(n) : n);
const MAX_SAFE = BigInt(Number.MAX_SAFE_INTEGER);

/** A list of one signed integer of 64 bits, which is written elsewhere. */
const INTEGER: Codec = {
  write: () => {
    throw new Error('unreachable');
  },
  read(bytes) {
    const { value, next } = decodeVarintU64(bytes, 0, bytes.length);
    if (next !== bytes.length) throw new Error('not one number');
    return narrow(BigInt.asIntN(64, zigzagDecode(value, 8)));
  },
};

/** 32-bit numbers. Zigzag puts small negative ones, modulo 2^32, among the small. */
function numbers(zigzag: boolean): Codec {
  return {
    write(value) {
      const out = new Bytes();
      for (const n of value as number[]) out.varint(zigzag ? ((n << 1) ^ (n >> 31)) >>> 0 : n);
      return out.finish();
    },
    read(bytes) {
      const out: number[] = [];
      for (let at = 0, n; at < bytes.length; ) {
        [n, at] = varint(bytes, at);
        out.push(zigzag ? ((n >>> 1) ^ -(n & 1)) >>> 0 : n);
      }
      return out;
    },
  };
}

function join(parts: Uint8Array[], packed: boolean): Uint8Array {
  const out = new Bytes();
  for (const p of parts) {
    if (packed) out.varint(p.length);
    else if (p.length > 0xff) throw new Error('list item too long');
    else out.byte(p.length);
    out.add(p);
  }
  return out.finish();
}

function split(bytes: Uint8Array, packed: boolean): Uint8Array[] {
  const out: Uint8Array[] = [];
  for (let at = 0, size; at < bytes.length; ) {
    [size, at] = packed ? varint(bytes, at) : [bytes[at], at + 1];
    if (size > bytes.length - at) throw new Error('damaged list');
    out.push(bytes.subarray(at, (at += size)));
  }
  return out;
}

/** A field that this build does not know, or whose value it does not know, is
 * kept as a property with this name, to be passed on as it came. */
const unknownName = (message: string, id: number) => `$unknown:${message}:${id}`;

/** The schema's messages as encoders and decoders of plain objects. */
class Messages {
  private readonly fields = new Map<string, Field[]>();

  constructor(schema: Schema) {
    for (const m of schema.messages) {
      const names = new Set(m.fields.map((f) => f.name));
      this.fields.set(
        m.name,
        m.fields.map((f): Field => {
          const rule = schema.profile.fields.find((r) => r.message === m.name && r.field_id === f.id);
          const { kind } = f;
          let codec: Codec;
          if (f.name === 'flags') codec = FLAG_BITS;
          else if (f.name === 'corners') codec = CORNER_BITS;
          else if (kind.type === 'message') codec = this.message(kind.message);
          else if (kind.type === 'list') codec = this.list(kind.element, f, rule && this.names(schema.profile.enums[rule.enum].variants));
          else if (rule) codec = this.names(schema.profile.enums[rule.enum].variants);
          else codec = SCALARS[f.bind_type ?? 0];
          const short = f.name.replace(/(Slot|Text)$/, '');
          const second = short !== f.name && names.has(short);
          const shared = second || names.has(f.name + 'Slot') || names.has(f.name + 'Text');
          const isText = kind.type === 'bytes' || rule !== undefined;
          return {
            ...codec,
            id: f.id,
            name: f.name,
            prop: second ? short : f.name,
            takes: shared ? (isText ? 'string' : 'number') : undefined,
            optional: f.optional,
            fixed: kind.type === 'fixed',
            hint: kind.type === 'fixed' ? Math.log2(kind.width) : 4,
          };
        }),
      );
    }
  }

  private names(variants: Record<string, number>): Codec {
    const byValue = new Map(Object.entries(variants).map(([k, v]) => [v, k]));
    return {
      write(value) {
        const n = variants[value as string];
        if (n === undefined) throw new Error(`no such name: ${String(value)}`);
        return Uint8Array.of(n);
      },
      read: (b) => byValue.get(b[0]),
    };
  }

  private message(name: string): Codec {
    if (name === 'Value') return { write: (v, depth) => this.encodeValue(v, depth + 1), read: (b, depth) => this.decodeValue(b, depth + 1) };
    if (name === 'Rule') {
      // The source is one of four fields.
      return {
        write: (v, depth) => {
          const { source, ...rest } = v as Bag;
          return this.encode(name, { ...rest, ...(source as Bag) }, depth);
        },
        read: (b, depth) => {
          const { axis, bound, scale, add, ...source } = this.decode(name, b, depth);
          return { axis, bound, source, scale, add };
        },
      };
    }
    return {
      write: (v, depth) => (v instanceof Uint8Array ? v : this.encode(name, v as Bag, depth)),
      read: (b, depth) => this.decode(name, b, depth),
    };
  }

  /** Data of any shape. */
  private encodeValue(v: unknown, depth: number): Uint8Array {
    if (depth > MAX_DEPTH) throw new Error('value nested too deep');
    if (v === null || v === undefined) return new Uint8Array(0);
    if (typeof v === 'boolean') return this.encode('Value', { flag: v }, depth);
    if (typeof v === 'string') return this.encode('Value', { text: v }, depth);
    if (typeof v === 'bigint' || Number.isSafeInteger(v)) {
      const n = BigInt(v as number | bigint);
      if (n >= 2n ** 63n) return this.encode('Value', { unsigned: n }, depth);
      return new TaggedWriter().beginList(2).itemZigZag(BigInt.asUintN(64, wide(n)), 8).endList().finish();
    }
    if (typeof v === 'number') return this.encode('Value', { number: v }, depth);
    if (v instanceof Uint8Array) return this.encode('Value', { bytes: v }, depth);
    if (Array.isArray(v)) return this.encode('Value', { list: v }, depth);
    if (typeof v !== 'object') throw new Error(`a ${typeof v} cannot be sent`);
    const map = Object.entries(v).filter(([, value]) => value !== undefined).map(([key, value]) => ({ key, value }));
    return this.encode('Value', { map }, depth);
  }

  private decodeValue(bytes: Uint8Array, depth: number): unknown {
    if (depth > MAX_DEPTH) throw new Error('value nested too deep');
    if (!bytes.length) return null;
    const [[kind, value], ...more] = Object.entries(this.decode('Value', bytes, depth));
    if (more.length || kind.startsWith('$')) throw new Error('not one value');
    if (kind === 'number' && Number.isSafeInteger(value)) throw new Error('a whole number must be an integer');
    if (kind !== 'map') return value;
    const out: Bag = {};
    for (const entry of value as { key: string; value: unknown }[]) {
      if (Object.hasOwn(out, entry.key)) throw new Error('key given twice');
      // Not by assigning, which "__proto__" would subvert.
      Object.defineProperty(out, entry.key, { value: entry.value, enumerable: true, configurable: true, writable: true });
    }
    return out;
  }

  private list(element: Element, f: Schema['messages'][0]['fields'][0], names?: Codec): Codec {
    if (element.type === 'fixed') {
      if (f.element_packing) return element.width === 8 ? INTEGER : numbers(f.element_packing === 'zigzag');
      const one = names ?? SCALARS[f.bind_type!];
      const { width } = element;
      const read = (b: Uint8Array) => {
        if (b.length % width) throw new Error('damaged list');
        return Array.from({ length: b.length / width }, (_, i) => one.read(b.subarray(i * width, (i + 1) * width), 0));
      };
      const write = (all: unknown[]) => {
        const out = new Bytes();
        for (const x of all) out.add(one.write(x, 0));
        return out.finish();
      };
      if (names) return { write: (v) => write(v as unknown[]), read };
      // Sizes of sides, where a single number means all of them.
      return {
        write: (v) => write(Array.isArray(v) ? v : [v]),
        read: (b) => {
          const all = read(b);
          return all.length === 1 ? all[0] : all;
        },
      };
    }
    const one = element.type === 'message' ? this.message(element.message) : SCALARS[f.bind_type!];
    const packed = f.element_packing === 'varint';
    if (!packed && element.size_prefix !== 1) throw new Error(`${f.name}: sizes must be varints or one byte`);
    return {
      write: (v, depth) => join((v as unknown[]).map((x) => one.write(x, depth)), packed),
      read: (b, depth) => split(b, packed).map((x) => one.read(x, depth)),
    };
  }

  /** Properties that have no field in the message are ignored. A message inside it may be encoded already. */
  encode(name: string, value: Bag, depth = 0): Uint8Array {
    const known = this.fields.get(name)!;
    const passed = Object.keys(value).filter((k) => k.startsWith(`$unknown:${name}:`)).map((k) => ({ id: Number(k.slice(k.lastIndexOf(':') + 1)), k }));
    passed.sort((a, b) => a.id - b.id);
    const w = new TaggedWriter();
    const pass = (until: number) => {
      while (passed.length && passed[0].id < until) {
        const { id, k } = passed.shift()!;
        w.rawRecord(id, value[k] as Uint8Array);
      }
    };
    for (const f of known) {
      const v = value[f.prop];
      if (v === undefined || (f.takes && typeof v !== f.takes)) {
        if (!f.optional) throw new Error(`${name}.${f.name} is missing`);
        continue;
      }
      if (passed.length) {
        pass(f.id);
        // A value it did not know has been replaced.
        if (passed[0]?.id === f.id) passed.shift();
      }
      const bytes = f.write(v, depth);
      if (f.fixed) w.fixed(f.id, bytes);
      else w.blob(f.id, 0, bytes);
    }
    pass(Infinity);
    return w.finish();
  }

  decode(name: string, bytes: Uint8Array, depth = 0): Bag {
    const out: Bag = {};
    const r = new TaggedReader(bytes, BUDGETS);
    const fields = this.fields.get(name)!;
    let i = 0;
    const skip = (until: number) => {
      for (; i < fields.length && fields[i].id < until; i++) {
        if (!fields[i].optional) throw new Error(`${name}.${fields[i].name} is missing`);
      }
    };
    for (let rec = r.next(); rec; rec = r.next()) {
      skip(rec.id);
      const f = fields[i];
      let v: unknown;
      if (f?.id === rec.id) {
        i++;
        if (f.hint !== rec.hint) throw new Error(`${name}.${f.name} has the wrong form`);
        v = f.read(rec.payload, depth);
        if (v !== undefined) {
          out[f.prop] = v;
          continue;
        }
        if (!f.optional) throw new Error(`${name}.${f.name} has a value not known here`);
      }
      out[unknownName(name, rec.id)] = rec.raw;
    }
    skip(Infinity);
    return out;
  }
}

// ── Messages ───────────────────────────────────────────────────────

const messages = new Messages(SCHEMA);
/** The message that is the content of each type. */
const CONTENT = new Map(SCHEMA.messages.find((m) => m.name === 'Message')!.fields.map((f) => [f.id, (f.kind as { message: string }).message]));
/** Undefined if it would be empty, for leaving out. */
const some = <T extends { length: number }>(list: T | undefined) => (list?.length ? list : undefined);

export class CanonicalBackend implements ProtocolBackend {
  readonly name = 'Canonical Encoding';
  readonly variant = 'canonical';
  /** Numbers of the looks sent, from 1, by their bytes. */
  private sent = new Map<string, number>();
  private received: Bag[] = [];
  /** An update could not be read, so looks may be missing until the next tree. */
  private needsTree = false;

  encode(message: ProtocolMessage): Uint8Array {
    if (message.type === MessageType.TREE || message.type === MessageType.PATCH) return this.encodeElements(message);
    const name = CONTENT.get(message.type);
    if (!name) throw new Error(`Canonical encoder: unhandled message type ${(message as ProtocolMessage).type}`);
    return messages.encode(name, toContent(message));
  }

  private encodeElements(message: ProtocolMessage & { type: MessageType.TREE | MessageType.PATCH }): Uint8Array {
    const sent = message.type === MessageType.TREE ? new Map<string, number>() : this.sent;
    const added: string[] = [];
    const looks: Uint8Array[] = [];
    const ids: number[] = [];
    const types: NodeType[] = [];
    const shown: number[] = [];
    const children: number[] = [];
    const own: Uint8Array[] = [];
    /** The ID after the last one. */
    let expected = 0;
    const add = (node: VNode, depth: number) => {
      if (depth > MAX_TREE_DEPTH) throw new Error('tree nested too deep');
      const look = messages.encode('Look', node.props);
      let number = 0;
      if (look.length) {
        const key = latin1.decode(look);
        number = sent.get(key) ?? 0;
        if (!number) {
          number = sent.size + 1;
          sent.set(key, number);
          added.push(key);
          looks.push(look);
        }
      }
      if (node.id !== node.id >>> 0) throw new Error(`${node.id} is not an ID`);
      ids.push((node.id - expected) >>> 0);
      expected = node.id + 1;
      types.push(node.type);
      shown.push(number);
      children.push(node.children?.length ?? 0);
      const { textAlt: _, ...props } = node.props;
      own.push(messages.encode('Own', node.textAlt === undefined ? props : { ...props, textAlt: node.textAlt }));
      node.children?.forEach((child) => add(child, depth + 1));
    };
    try {
      let changes: Uint8Array[] = [];
      if (message.type === MessageType.TREE) add(message.root, 1);
      else {
        changes = message.ops.map((op) => {
          if (op.childrenInsert) add(op.childrenInsert.node, 1);
          if (op.replace) add(op.replace, 1);
          return messages.encode('Change', {
            target: op.target,
            look: op.set && some(messages.encode('Look', op.set)),
            own: op.set && some(messages.encode('Own', op.set)),
            insert: op.childrenInsert?.index,
            removeChild: op.childrenRemove?.index,
            moveFrom: op.childrenMove?.from,
            moveTo: op.childrenMove?.to,
            remove: op.remove || undefined,
            replace: op.replace ? true : undefined,
            transition: op.transition,
          });
        });
      }
      const out = messages.encode('Elements', {
        looks: some(looks), ids: some(ids), types: some(types), shown: some(shown), children: some(children), own: some(own), changes: some(changes),
        answers: message.type === MessageType.PATCH ? message.answers : undefined,
      });
      this.sent = sent;
      return out;
    } catch (error) {
      for (const key of added) sent.delete(key);
      throw error;
    }
  }

  decode(data: Uint8Array, type: MessageType): ProtocolMessage {
    if (type === MessageType.TREE || type === MessageType.PATCH) return this.decodeElements(type, data);
    const name = CONTENT.get(type);
    if (!name) throw new Error(`unknown message type ${type}`);
    return fromContent(type, messages.decode(name, data));
  }

  private decodeElements(type: MessageType, bytes: Uint8Array): ProtocolMessage {
    if (this.needsTree && type === MessageType.PATCH) throw new Error('an earlier update could not be read, so a new tree is needed');
    this.needsTree = true;
    const update = messages.decode('Elements', bytes);
    if (type === MessageType.TREE) this.received = [];
    this.received.push(...((update.looks as Bag[] | undefined) ?? []));
    const column = <T>(name: string) => (update[name] as T[] | undefined) ?? [];
    const [ids, types, shown, children, own] = [
      column<number>('ids'), column<NodeType | undefined>('types'), column<number>('shown'), column<number>('children'), column<Bag>('own'),
    ];
    if ([types, shown, children, own].some((c) => c.length !== ids.length)) throw new Error('columns of different lengths');
    let next = 0;
    let expected = 0;
    /** The next element and all that is in it. */
    const take = (): VNode => {
      const open: { node: VNode; left: number }[] = [];
      for (;;) {
        if (next === ids.length) throw new Error('an element is missing');
        const look = shown[next] ? this.received[shown[next] - 1] : {};
        if (!look) throw new Error(`look ${shown[next] - 1} was not sent`);
        const type = types[next];
        if (!type) throw new Error('unknown type of element');
        const { textAlt, ...rest } = own[next];
        const node: VNode = { id: (ids[next] + expected) >>> 0, type, props: { ...look, ...rest } };
        expected = node.id + 1;
        if (textAlt !== undefined) node.textAlt = textAlt as string;
        const parent = open.at(-1);
        if (parent) {
          (parent.node.children ??= []).push(node);
          parent.left--;
        }
        if (open.length === MAX_TREE_DEPTH) throw new Error('tree nested too deep');
        open.push({ node, left: children[next++] });
        while (open.at(-1)?.left === 0) if (open.length === 1) return open[0].node; else open.pop();
      }
    };
    let message: ProtocolMessage;
    if (type === MessageType.TREE) message = { type, root: take() };
    else {
      const ops = ((update.changes as Bag[] | undefined) ?? []).map((c): PatchOp => {
        const op: PatchOp = { target: c.target as number };
        if (c.look || c.own) op.set = { ...(c.look as NodeProps), ...(c.own as NodeProps) };
        if (c.insert !== undefined) op.childrenInsert = { index: c.insert as number, node: take() };
        if (c.removeChild !== undefined) op.childrenRemove = { index: c.removeChild as number };
        if ((c.moveFrom === undefined) !== (c.moveTo === undefined)) throw new Error('a move needs both places');
        if (c.moveFrom !== undefined) op.childrenMove = { from: c.moveFrom as number, to: c.moveTo as number };
        if (c.remove) op.remove = true;
        if (c.replace) op.replace = take();
        if (c.transition !== undefined) op.transition = c.transition as number;
        return op;
      });
      message = { type: MessageType.PATCH, ops };
      if (update.answers !== undefined) message.answers = update.answers as number;
    }
    if (next !== ids.length) throw new Error('elements without a place');
    this.needsTree = false;
    return message;
  }

  encodeFrame(message: ProtocolMessage, session: SessionId = SESSION_NONE, seq: bigint = 0n): Uint8Array {
    const payload = this.encode(message);
    const out = new Bytes();
    out.add(encodeHeader(message.type, payload.length, session, seq));
    out.add(payload);
    return out.finish();
  }

  decodeFrame(data: Uint8Array): { header: FrameHeader; message: ProtocolMessage } {
    const header = decodeHeader(data);
    if (!header) throw new Error('Invalid frame: bad magic bytes');
    const payload = data.subarray(HEADER_SIZE, HEADER_SIZE + header.length);
    return { header, message: this.decode(payload, header.type) };
  }
}

/** Create the backend of one connection. */
export function createCanonicalBackend(): ProtocolBackend {
  return new CanonicalBackend();
}

/** Most messages have the schema's shape already. */
function toContent(m: ProtocolMessage): Bag {
  switch (m.type) {
    case MessageType.DEFINE: {
      const { kind, value, ...more } = m.value as { kind: string; value?: unknown };
      const cell = kind === 'cell' && value !== undefined && Object.keys(more).length === 0;
      return cell ? { slot: m.slot, cell: value } : { slot: m.slot, other: m.value };
    }
    case MessageType.DATA:
      if (Array.isArray(m.row)) return { schema: m.schema, row: some(m.row) };
      return { schema: m.schema, row: some(Object.values(m.row)), names: some(Object.keys(m.row)) };
    case MessageType.SCHEMA:
      return { slot: m.slot, columns: some(m.columns) };
    case MessageType.ENV:
      return { ...m.env };
    case MessageType.UPDATE:
      return {
        updates: some(m.updates.map((u) => ({
          ...u,
          value: u.value ?? null,
          attach: u.attach && some(Object.entries(u.attach).map(([slot, value]) => ({ slot: Number(slot), value: value ?? null }))),
        }))),
      };
    case MessageType.SUBSCRIBE:
      return {
        subscriptions: some(m.subscriptions.map((s) => ({ ...s, coalesce: s.coalesce === 'latest' ? undefined : s.coalesce, attach: s.attach && some(s.attach) }))),
        unsubscribe: m.unsubscribe && some(m.unsubscribe),
      };
    default:
      return { ...m };
  }
}

function fromContent(type: MessageType, c: Bag): ProtocolMessage {
  switch (type) {
    case MessageType.DEFINE: {
      const value = 'cell' in c ? { kind: 'cell', value: c.cell } : c.other;
      if (typeof (value as SlotValue | null)?.kind !== 'string') throw new Error('a slot needs a kind of value');
      return { type, slot: c.slot as number, value: value as SlotValue };
    }
    case MessageType.DATA: {
      const values = (c.row as unknown[] | undefined) ?? [];
      const names = c.names as string[] | undefined;
      if (names && names.length !== values.length) throw new Error('names and values of different lengths');
      const row = names ? Object.fromEntries(names.map((n, i) => [n, values[i]])) : values;
      return { type, ...(c.schema === undefined ? {} : { schema: c.schema as number }), row };
    }
    case MessageType.SCHEMA:
      return { type, columns: [], ...c } as unknown as ProtocolMessage;
    case MessageType.ENV:
      return { type, env: c } as unknown as ProtocolMessage;
    case MessageType.UPDATE:
      return {
        type,
        updates: ((c.updates as Bag[] | undefined) ?? []).map((u) => {
          const attach = u.attach as { slot: number; value: unknown }[] | undefined;
          return { ...u, ...(attach ? { attach: Object.fromEntries(attach.map((a) => [a.slot, a.value])) } : {}) };
        }),
      } as unknown as ProtocolMessage;
    default:
      return { type, ...(type === MessageType.SUBSCRIBE ? { subscriptions: [] } : {}), ...c } as unknown as ProtocolMessage;
  }
}
