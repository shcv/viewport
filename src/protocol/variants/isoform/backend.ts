/**
 * TREE and PATCH in Isoform's tagged form, beside CBOR for comparison.
 *
 * `specs/schema/elements.json` describes the messages, and this file encodes
 * and decodes whatever it says. Property names are the schema's field names.
 * Two things are shaped differently from our types:
 *
 * - A property that takes two kinds of value has two fields: `background` for
 *   a color and `backgroundSlot` for a slot, `width` and `widthText`.
 * - Looks are messages of their own. Elements that look the same share one,
 *   by its number in the order sent. A tree starts the numbers over.
 * - Elements are columns: a list of IDs, one of types, and so on.
 *
 * So one backend serves one connection, in one direction. The other message
 * types are passed to the canonical CBOR encoding.
 */

import type {
  FrameHeader,
  NodeProps,
  NodeType,
  PatchOp,
  ProtocolBackend,
  ProtocolMessage,
  SessionId,
  VNode,
} from '../../../core/types.js';
import { MessageType, SESSION_NONE } from '../../../core/types.js';
import { encodeHeader, decodeHeader, HEADER_SIZE } from '../../../core/wire.js';
import { createCanonicalBackend } from '../../encoding.js';

// ── What is used of Isoform and of its JSON schemas ────────────────

interface TaggedWriter {
  fixed(id: number, bytes: Uint8Array): unknown;
  blob(id: number, encoding: 0, bytes: Uint8Array): unknown;
  finish(): Uint8Array;
}

interface TaggedReader {
  next(): { id: number; hint: number; payload: Uint8Array } | null;
}

/** The module `@isoform/runtime`. Passed in, so that this package does not depend on it yet. */
export interface IsoformRuntime {
  TaggedWriter: new () => TaggedWriter;
  TaggedReader: new (bytes: Uint8Array) => TaggedReader;
}

type Element =
  | { type: 'fixed'; width: number }
  | { type: 'bytes'; size_prefix: number }
  | { type: 'message'; message: string; size_prefix: number };

export interface ElementSchema {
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
  write(value: unknown): Uint8Array;
  /** Undefined for a name this build does not know. */
  read(bytes: Uint8Array): unknown;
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

const within = (lo: number, hi: number) => (n: number) => Number.isInteger(n) && n >= lo && n <= hi;

/** By `bind_type`, from Isoform's docs/bindings.md §2.1. */
const SCALARS: Record<number, Codec> = {
  1: { write: (v) => Uint8Array.of(v ? 1 : 0), read: (b) => b[0] !== 0 },
  2: number(1, (v, n) => v.setUint8(0, n), (v) => v.getUint8(0), within(0, 0xff)),
  3: number(2, (v, n) => v.setUint16(0, n, true), (v) => v.getUint16(0, true), within(0, 0xffff)),
  4: number(4, (v, n) => v.setUint32(0, n, true), (v) => v.getUint32(0, true), within(0, 0xffffffff)),
  8: number(4, (v, n) => v.setInt32(0, n, true), (v) => v.getInt32(0, true), within(-0x80000000, 0x7fffffff)),
  10: number(4, (v, n) => v.setFloat32(0, n, true), (v) => v.getFloat32(0, true), Number.isFinite),
  12: { write: (v) => utf8.encode(v as string), read: (b) => text.decode(b) },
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

/** The schema's messages as encoders and decoders of plain objects. */
class Messages {
  private readonly fields = new Map<string, Field[]>();

  constructor(
    schema: ElementSchema,
    private readonly runtime: IsoformRuntime,
  ) {
    for (const m of schema.messages) {
      const names = new Set(m.fields.map((f) => f.name));
      this.fields.set(
        m.name,
        m.fields.map((f): Field => {
          const rule = schema.profile.fields.find((r) => r.message === m.name && r.field_id === f.id);
          const { kind } = f;
          let codec: Codec;
          if (kind.type === 'message') codec = this.message(kind.message);
          else if (kind.type === 'list') codec = this.list(kind.element, f, rule && this.names(schema.profile.enums[rule.enum].variants));
          else if (rule) codec = this.names(schema.profile.enums[rule.enum].variants);
          else codec = SCALARS[f.bind_type!];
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
    if (name === 'Rule') {
      // The source is one of four fields.
      return {
        write: (v) => {
          const { source, ...rest } = v as Bag;
          return this.encode(name, { ...rest, ...(source as Bag) });
        },
        read: (b) => {
          const { axis, bound, scale, add, ...source } = this.decode(name, b);
          return { axis, bound, source, scale, add };
        },
      };
    }
    return { write: (v) => (v instanceof Uint8Array ? v : this.encode(name, v as Bag)), read: (b) => this.decode(name, b) };
  }

  private list(element: Element, f: ElementSchema['messages'][0]['fields'][0], names?: Codec): Codec {
    if (element.type === 'fixed') {
      if (f.element_packing) return numbers(f.element_packing === 'zigzag');
      const one = names ?? SCALARS[f.bind_type!];
      const { width } = element;
      const read = (b: Uint8Array) => {
        if (b.length % width) throw new Error('damaged list');
        return Array.from({ length: b.length / width }, (_, i) => one.read(b.subarray(i * width, (i + 1) * width)));
      };
      const write = (all: unknown[]) => {
        const out = new Bytes();
        for (const x of all) out.add(one.write(x));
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
      write: (v) => join((v as unknown[]).map((x) => one.write(x)), packed),
      read: (b) => split(b, packed).map((x) => one.read(x)),
    };
  }

  /** Properties that have no field in the message are ignored. A message inside it may be encoded already. */
  encode(name: string, value: Bag): Uint8Array {
    const w = new this.runtime.TaggedWriter();
    for (const f of this.fields.get(name)!) {
      const v = value[f.prop];
      if (v === undefined || (f.takes && typeof v !== f.takes)) {
        if (!f.optional) throw new Error(`${name}.${f.name} is missing`);
        continue;
      }
      const bytes = f.write(v);
      if (f.fixed) w.fixed(f.id, bytes);
      else w.blob(f.id, 0, bytes);
    }
    return w.finish();
  }

  /** Fields this build does not know are dropped. */
  decode(name: string, bytes: Uint8Array): Bag {
    const out: Bag = {};
    const r = new this.runtime.TaggedReader(bytes);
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
      if (f?.id !== rec.id) continue;
      i++;
      if (f.hint !== rec.hint) throw new Error(`${name}.${f.name} has the wrong form`);
      const v = f.read(rec.payload);
      if (v !== undefined) out[f.prop] = v;
    }
    skip(Infinity);
    return out;
  }
}

// ── Elements ───────────────────────────────────────────────────────

const count = (n: unknown) => (n as number | undefined) ?? 0;

export class IsoformBackend implements ProtocolBackend {
  readonly name = 'Isoform elements';
  readonly variant = 'isoform';
  private readonly messages: Messages;
  private readonly rest = createCanonicalBackend();
  /** Numbers of the looks sent, from 1, by their bytes. */
  private readonly sent = new Map<string, number>();
  private received: Bag[] = [];

  constructor(runtime: IsoformRuntime, schema: ElementSchema) {
    this.messages = new Messages(schema, runtime);
  }

  encode(message: ProtocolMessage): Uint8Array {
    if (message.type !== MessageType.TREE && message.type !== MessageType.PATCH) return this.rest.encode(message);
    if (message.type === MessageType.TREE) this.sent.clear();
    const looks: Uint8Array[] = [];
    const ids: number[] = [];
    const types: NodeType[] = [];
    const shown: number[] = [];
    const children: number[] = [];
    const own: Uint8Array[] = [];
    /** The ID after the last one. */
    let expected = 0;
    /** Undefined if it would be empty. */
    const part = (name: string, props: Bag) => {
      const bytes = this.messages.encode(name, props);
      return bytes.length ? bytes : undefined;
    };
    const add = (node: VNode) => {
      const look = part('Look', node.props);
      let number = 0;
      if (look) {
        const key = latin1.decode(look);
        number = this.sent.get(key) ?? 0;
        if (!number) {
          number = this.sent.size + 1;
          this.sent.set(key, number);
          looks.push(look);
        }
      }
      if (node.id !== node.id >>> 0) throw new Error(`${node.id} is not an ID`);
      ids.push((node.id - expected) >>> 0);
      expected = node.id + 1;
      types.push(node.type);
      shown.push(number);
      children.push(node.children?.length ?? 0);
      own.push(this.messages.encode('Own', node.textAlt === undefined ? node.props : { ...node.props, textAlt: node.textAlt }));
      node.children?.forEach(add);
    };
    let changes: Uint8Array[] = [];
    if (message.type === MessageType.TREE) add(message.root);
    else {
      changes = message.ops.map((op) => {
        if (op.childrenInsert) add(op.childrenInsert.node);
        if (op.replace) add(op.replace);
        return this.messages.encode('Change', {
          target: op.target,
          look: op.set && part('Look', op.set as Bag),
          own: op.set && part('Own', op.set as Bag),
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
    const some = <T>(list: T[]) => (list.length ? list : undefined);
    return this.messages.encode('Update', {
      looks: some(looks), ids: some(ids), types: some(types), shown: some(shown), children: some(children), own: some(own), changes: some(changes),
    });
  }

  private decodeUpdate(type: MessageType, bytes: Uint8Array): ProtocolMessage {
    const update = this.messages.decode('Update', bytes);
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
        if (c.moveFrom !== undefined) op.childrenMove = { from: c.moveFrom as number, to: count(c.moveTo) };
        if (c.remove) op.remove = true;
        if (c.replace) op.replace = take();
        if (c.transition !== undefined) op.transition = c.transition as number;
        return op;
      });
      message = { type: MessageType.PATCH, ops };
    }
    if (next !== ids.length) throw new Error('elements without a place');
    return message;
  }

  /** The type comes from the frame's header, so a bare payload is read as CBOR. */
  decode(data: Uint8Array): ProtocolMessage {
    return this.rest.decode(data);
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
    const { type } = header;
    const mine = type === MessageType.TREE || type === MessageType.PATCH;
    return { header, message: mine ? this.decodeUpdate(type, payload) : this.rest.decode(payload) };
  }
}

export function createIsoformBackend(runtime: IsoformRuntime, schema: ElementSchema): IsoformBackend {
  return new IsoformBackend(runtime, schema);
}
