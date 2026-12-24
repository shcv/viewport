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

function join(parts: Uint8Array[], prefix: number): Uint8Array {
  const out = new Uint8Array(parts.reduce((n, p) => n + p.length + prefix, 0));
  let at = 0;
  for (const p of parts) {
    if (prefix && p.length >= 2 ** (8 * prefix)) throw new Error('list item too long');
    for (let i = 0; i < prefix; i++) out[at++] = (p.length >>> (8 * i)) & 0xff;
    out.set(p, at);
    at += p.length;
  }
  return out;
}

function split(bytes: Uint8Array, prefix: number): Uint8Array[] {
  const out: Uint8Array[] = [];
  for (let at = 0; at < bytes.length; ) {
    let size = 0;
    if (at + prefix > bytes.length) throw new Error('damaged list');
    for (let i = 0; i < prefix; i++) size += bytes[at++] * 2 ** (8 * i);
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
          else if (kind.type === 'list') codec = this.list(kind.element, f.bind_type);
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

  private list(element: Element, bind?: number): Codec {
    if (element.type === 'fixed') {
      // Only sizes of sides, where a single number means all of them.
      const one = SCALARS[bind!];
      return {
        write: (v) => join((Array.isArray(v) ? v : [v]).map((x) => one.write(x)), 0),
        read: (b) => {
          if (b.length % element.width) throw new Error('damaged list');
          const all = Array.from({ length: b.length / element.width }, (_, i) =>
            one.read(b.subarray(i * element.width, (i + 1) * element.width)));
          return all.length === 1 ? all[0] : all;
        },
      };
    }
    const one = element.type === 'message' ? this.message(element.message) : SCALARS[bind!];
    return {
      write: (v) => join((v as unknown[]).map((x) => one.write(x)), element.size_prefix),
      read: (b) => split(b, element.size_prefix).map((x) => one.read(x)),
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
  /** Numbers of the looks sent, by their bytes. */
  private readonly sent = new Map<string, number>();
  private received: Bag[] = [];

  constructor(runtime: IsoformRuntime, schema: ElementSchema) {
    this.messages = new Messages(schema, runtime);
  }

  encode(message: ProtocolMessage): Uint8Array {
    if (message.type !== MessageType.TREE && message.type !== MessageType.PATCH) return this.rest.encode(message);
    if (message.type === MessageType.TREE) this.sent.clear();
    const looks: Uint8Array[] = [];
    const elements: Uint8Array[] = [];
    /** Undefined if it would be empty. */
    const part = (name: string, props: Bag) => {
      const bytes = this.messages.encode(name, props);
      return bytes.length ? bytes : undefined;
    };
    const add = (node: VNode) => {
      const look = part('Look', node.props);
      let number: number | undefined;
      if (look) {
        const key = latin1.decode(look);
        number = this.sent.get(key);
        if (number === undefined) {
          number = this.sent.size;
          this.sent.set(key, number);
          looks.push(look);
        }
      }
      elements.push(this.messages.encode('Element', {
        id: node.id,
        type: node.type,
        look: number,
        children: node.children?.length || undefined,
        own: part('Own', node.textAlt === undefined ? node.props : { ...node.props, textAlt: node.textAlt }),
      }));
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
    return this.messages.encode('Update', { looks: some(looks), elements: some(elements), changes: some(changes) });
  }

  private decodeUpdate(type: MessageType, bytes: Uint8Array): ProtocolMessage {
    const update = this.messages.decode('Update', bytes);
    if (type === MessageType.TREE) this.received = [];
    this.received.push(...((update.looks as Bag[] | undefined) ?? []));
    const elements = (update.elements as Bag[] | undefined) ?? [];
    let next = 0;
    /** The next element and all that is in it. */
    const take = (): VNode => {
      const open: { node: VNode; left: number }[] = [];
      for (;;) {
        const e = elements[next++];
        if (!e) throw new Error('an element is missing');
        const look = e.look === undefined ? {} : this.received[e.look as number];
        if (!look) throw new Error(`look ${String(e.look)} was not sent`);
        const { textAlt, ...own } = (e.own as Bag | undefined) ?? {};
        const node: VNode = { id: e.id as number, type: e.type as NodeType, props: { ...look, ...own } };
        if (!node.type) throw new Error('unknown type of element');
        if (textAlt !== undefined) node.textAlt = textAlt as string;
        const parent = open.at(-1);
        if (parent) {
          (parent.node.children ??= []).push(node);
          parent.left--;
        }
        open.push({ node, left: count(e.children) });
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
    if (next !== elements.length) throw new Error('elements without a place');
    return message;
  }

  /** The type comes from the frame's header, so a bare payload is read as CBOR. */
  decode(data: Uint8Array): ProtocolMessage {
    return this.rest.decode(data);
  }

  encodeFrame(message: ProtocolMessage, session: SessionId = SESSION_NONE, seq: bigint = 0n): Uint8Array {
    const payload = this.encode(message);
    return join([encodeHeader(message.type, payload.length, session, seq), payload], 0);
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
