/**
 * Rows and what they are like. A SCHEMA message carries an Isoform schema, and
 * a DATA message records of it. Zig has the same in `core/data.zig`.
 *
 * Hints for viewers are metadata of the schema, which others can ignore.
 */

import {
  decodeArtifact,
  decodeTagged,
  encodeArtifact,
  encodeTagged,
  FieldKind,
  makeFieldDesc,
  messageField,
  type DecodedMessage,
  type DecodedValue,
  type FieldDesc,
  type Schema,
} from '../vendor/isoform/schema.js';
import { LenEncoding, TaggedReader, TaggedWriter } from '../vendor/isoform/tagged.js';

/** What a schema can carry besides its fields. */
export const HINTS = 'viewport.hints/1';
export const VIEW = 'viewport.view/1';
/** The type of a field with bytes that are JSON, which can have any shape. */
const JSON_BYTES = 256;
const MOST_FIELDS = 64;

/** `time` is in milliseconds since 1970, and `duration` in nanoseconds. */
export type DataType = 'string' | 'int' | 'float' | 'bool' | 'time' | 'duration' | 'bytes' | 'json';

/** How to write a value: a number of bytes, of a hundred, with a bar, or as a time. */
const SHOWS = ['auto', 'plain', 'size', 'percent', 'bar', 'time'] as const;

export interface DataField {
  name: string;
  type: DataType;
  title?: string;
  show?: Exclude<(typeof SHOWS)[number], 'auto'>;
  hidden?: boolean;
}

export interface DataSchema {
  /** As it is sent. */
  artifact: Uint8Array;
  fields: DataField[];
  sort?: { field: string; down?: boolean };
  /** A layout for the rows, as `vp.design` in Zig writes it. */
  view?: Uint8Array;
  schema: Schema;
}

export type Row = readonly unknown[] | Readonly<Record<string, unknown>>;

const utf8 = new TextEncoder();
const text = new TextDecoder('utf-8', { fatal: true });

const FORMS: Record<DataType, { bind: number | undefined; width?: number }> = {
  string: { bind: 12 },
  int: { bind: 9, width: 8 },
  float: { bind: 11, width: 8 },
  bool: { bind: 1, width: 1 },
  time: { bind: 129, width: 8 },
  duration: { bind: 131, width: 8 },
  bytes: { bind: undefined },
  json: { bind: JSON_BYTES },
};

function u32(n: number): Uint8Array {
  const out = new Uint8Array(4);
  new DataView(out.buffer).setUint32(0, n, true);
  return out;
}

function fromU32(b: Uint8Array): number {
  return b.length === 4 ? new DataView(b.buffer, b.byteOffset, 4).getUint32(0, true) : -1;
}

function join(parts: Uint8Array[]): Uint8Array {
  const out = new Uint8Array(parts.reduce((n, p) => n + 4 + p.length, 0));
  let at = 0;
  for (const p of parts) {
    out.set(u32(p.length), at);
    out.set(p, at + 4);
    at += 4 + p.length;
  }
  return out;
}

function split(bytes: Uint8Array): Uint8Array[] {
  const out: Uint8Array[] = [];
  for (let at = 0; at < bytes.length; ) {
    const n = fromU32(bytes.subarray(at, at + 4));
    if (n < 0 || at + 4 + n > bytes.length) throw new Error('a list that is cut off');
    out.push(bytes.subarray(at + 4, at + 4 + n));
    at += 4 + n;
  }
  return out;
}

/** The schema of rows with these fields, numbered from one. */
export function dataSchema(fields: readonly DataField[], sort?: DataSchema['sort']): DataSchema {
  if (fields.length === 0 || fields.length > MOST_FIELDS) throw new Error(`rows have 1 to ${MOST_FIELDS} fields`);
  const hints: Uint8Array[] = [];
  const descriptions = fields.map((f, i) => {
    const { bind, width } = FORMS[f.type];
    if (f.show || f.title !== undefined || f.hidden) {
      const w = new TaggedWriter().fixed(1, u32(i + 1));
      if (f.show) w.fixed(2, Uint8Array.of(SHOWS.indexOf(f.show)));
      if (f.title !== undefined) w.blob(3, LenEncoding.VARINT, utf8.encode(f.title));
      if (f.hidden) w.fixed(4, Uint8Array.of(1));
      hints.push(w.finish());
    }
    return makeFieldDesc({
      id: i + 1,
      name: f.name || '?',
      optional: true,
      bindType: bind,
      ...(width ? { kind: FieldKind.FIXED, width } : { kind: FieldKind.BLOB, lenHint: LenEncoding.VARINT }),
    });
  });
  const metadata = [];
  if (hints.length > 0 || sort) {
    const w = new TaggedWriter();
    if (hints.length > 0) w.blob(1, LenEncoding.VARINT, join(hints));
    if (sort) {
      const at = fields.findIndex((f) => f.name === sort.field);
      if (at < 0) throw new Error(`there is no field ${sort.field}`);
      w.fixed(2, u32(at + 1));
      if (sort.down) w.fixed(3, Uint8Array.of(1));
    }
    metadata.push({ key: HINTS, value: w.finish() });
  }
  return readSchema(encodeArtifact({ top: 0, messages: [{ name: 'Row', skipUnknown: true, fields: descriptions }], metadata }));
}

/** Read a schema that may come from anywhere. */
export function readSchema(artifact: Uint8Array): DataSchema {
  const schema = decodeArtifact(artifact);
  const top = schema.messages[0]!;
  if (top.fields.length === 0 || top.fields.length > MOST_FIELDS) throw new Error(`rows have 1 to ${MOST_FIELDS} fields`);
  const out: DataSchema = { artifact, schema, fields: top.fields.map((f) => ({ name: f.name, type: typeOf(f) })) };
  for (const { key, value } of schema.metadata) {
    if (key === VIEW) out.view = value;
    // Without them it still shows.
    if (key === HINTS) try { readHints(out, value); } catch { /* damaged */ }
  }
  return out;
}

function typeOf(f: FieldDesc): DataType {
  if (f.kind === FieldKind.REPETITION || f.messageRef !== undefined) return 'json';
  if (f.kind === FieldKind.BLOB) return f.bindType === 12 || f.bindType === 128 ? 'string' : f.bindType === JSON_BYTES ? 'json' : 'bytes';
  switch (f.bindType) {
    case 1: return 'bool';
    case 10: case 11: return 'float';
    case 129: case 130: return 'time';
    case 131: return 'duration';
    default: return 'int';
  }
}

function readHints(to: DataSchema, bytes: Uint8Array): void {
  const at = (id: number) => to.schema.messages[0]!.fields.findIndex((f) => f.id === id);
  const top = new TaggedReader(bytes);
  for (let part = top.next(); part; part = top.next()) {
    if (part.id === 1) {
      for (const one of split(part.payload)) {
        const r = new TaggedReader(one);
        let f: DataField | undefined;
        for (let p = r.next(); p; p = r.next()) {
          if (p.id === 1) f = to.fields[at(fromU32(p.payload))];
          if (!f) break;
          if (p.id === 2) {
            const show = SHOWS[p.payload[0] ?? 0];
            if (show && show !== 'auto') f.show = show;
          }
          if (p.id === 3) f.title = text.decode(p.payload);
          if (p.id === 4 && p.payload[0] === 1) f.hidden = true;
        }
      }
    }
    if (part.id === 2) {
      const f = to.fields[at(fromU32(part.payload))];
      if (f) to.sort = { field: f.name };
    }
    if (part.id === 3 && to.sort && part.payload[0] === 1) to.sort.down = true;
  }
}

// ── Records ────────────────────────────────────────────────────────

/**
 * The record of a row: its values in order, or by the names of the fields.
 * Null and undefined are left out. Fields with a message or list of their own
 * are not for this: encode such a record with Isoform and send it as it is.
 */
export function encodeRow(s: DataSchema, row: Row): Uint8Array {
  if (Array.isArray(row) && row.length !== s.fields.length) throw new Error(`a row of ${row.length} values for ${s.fields.length} fields`);
  const fields = new Map<number, DecodedValue>();
  s.schema.messages[0]!.fields.forEach((f, i) => {
    const v = Array.isArray(row) ? row[i] : (row as Record<string, unknown>)[f.name];
    if (v === null || v === undefined) return;
    try {
      fields.set(f.id, encodeField(f, v));
    } catch (e) {
      throw new Error(`${f.name}: ${(e as Error).message}`);
    }
  });
  return encodeTagged(s.schema, 0, { fields, unknowns: [] });
}

function encodeField(f: FieldDesc, v: unknown): Uint8Array {
  const wrong = () => new Error(`${typeof v} in a field of type ${typeOf(f)}`);
  if (f.kind === FieldKind.REPETITION || f.messageRef !== undefined) throw new Error('has a shape of its own');
  if (f.kind === FieldKind.BLOB) {
    if (f.bindType === JSON_BYTES) return utf8.encode(JSON.stringify(v));
    if (f.bindType === 12 && typeof v === 'string') return utf8.encode(v);
    if (f.bindType === undefined && v instanceof Uint8Array) return v;
    throw wrong();
  }
  const width = f.width!;
  const out = new Uint8Array(width);
  const to = new DataView(out.buffer);
  if (f.bindType === 1) {
    if (typeof v !== 'boolean') throw wrong();
    out[0] = v ? 1 : 0;
    return out;
  }
  if (typeof v !== 'number' && typeof v !== 'bigint') throw wrong();
  if (f.bindType === 10 || f.bindType === 11) {
    if (width === 4) to.setFloat32(0, Number(v), true);
    else to.setFloat64(0, Number(v), true);
    return out;
  }
  let n = BigInt(v);
  if (f.bindType === 130) n *= 1_000_000n;
  const bits = BigInt(width * 8);
  const low = signed(f) ? -(1n << (bits - 1n)) : 0n;
  if (n < low || n >= low + (1n << bits)) throw new Error(`${n} does not fit`);
  for (let i = 0; i < width; i++) out[i] = Number((n >> BigInt(8 * i)) & 0xffn);
  return out;
}

const signed = (f: FieldDesc) => f.bindType !== undefined && ((f.bindType >= 6 && f.bindType <= 9) || f.bindType >= 129);

/** The values of a record, which may come from anywhere. What is missing is null. */
export function decodeRow(s: DataSchema, record: Uint8Array): unknown[] {
  const m = decodeTagged(s.schema, 0, record);
  return s.schema.messages[0]!.fields.map((f) => decodeField(s.schema, f, m.fields.get(f.id)));
}

function decodeField(s: Schema, f: FieldDesc, v: DecodedValue | undefined): unknown {
  if (v === undefined) return null;
  if (f.kind === FieldKind.REPETITION) {
    return (v as readonly (Uint8Array | DecodedMessage)[]).map((x) => (x instanceof Uint8Array ? decodeBytes(f, x, !f.elementIsBlob) : decodeInner(s, f.elementMessageRef!, x)));
  }
  return v instanceof Uint8Array ? decodeBytes(f, v, f.kind === FieldKind.FIXED) : decodeInner(s, f.messageRef!, v as DecodedMessage);
}

function decodeInner(s: Schema, type: number, m: DecodedMessage): Record<string, unknown> {
  return Object.fromEntries([...m.fields].map(([id, v]) => {
    const f = messageField(s.messages[type]!, id)!;
    return [f.name, decodeField(s, f, v)];
  }));
}

function decodeBytes(f: FieldDesc, b: Uint8Array, fixed: boolean): unknown {
  if (!fixed) {
    try {
      if (f.bindType === 12) return text.decode(b);
      if (f.bindType === JSON_BYTES) return JSON.parse(text.decode(b));
    } catch {
      return b;
    }
    if (f.bindType === 128 && b.length === 16) {
      return Array.from(b, (x, i) => ([4, 6, 8, 10].includes(i) ? '-' : '') + x.toString(16).padStart(2, '0')).join('');
    }
    return b;
  }
  const from = new DataView(b.buffer, b.byteOffset, b.byteLength);
  if (f.bindType === 1) return b[0] !== 0;
  if (f.bindType === 10 && b.length === 4) return from.getFloat32(0, true);
  if (f.bindType === 11 && b.length === 8) return from.getFloat64(0, true);
  let n = 0n;
  for (let i = b.length; i-- > 0; ) n = (n << 8n) | BigInt(b[i]!);
  if (signed(f)) n = BigInt.asIntN(b.length * 8, n);
  if (f.bindType === 130) n = (n - (((n % 1_000_000n) + 1_000_000n) % 1_000_000n)) / 1_000_000n;
  return n >= Number.MIN_SAFE_INTEGER && n <= Number.MAX_SAFE_INTEGER ? Number(n) : n;
}

// ── As text ────────────────────────────────────────────────────────

/** A value as people read it, on one line. Times are in UTC. The same as Zig's `words`. */
export function words(v: unknown, f: DataField): string {
  if (v === null || v === undefined) return '';
  let s = String(v);
  if (typeof v === 'boolean') s = v ? 'yes' : 'no';
  else if (v instanceof Uint8Array) s = `${v.length} bytes`;
  else if (typeof v === 'object') s = JSON.stringify(v);
  else if (typeof v === 'number' || typeof v === 'bigint') {
    const n = Number(v);
    if (f.type === 'time' || f.show === 'time') s = time(f.type === 'time' ? n : toMs(n));
    else if (f.type === 'duration') s = duration(n);
    else if (f.show === 'size') s = size(n);
    else if (f.show === 'percent') s = `${n.toFixed(1)} %`;
    else if (f.show === 'bar' && f.type === 'float') s = n.toFixed(1);
  }
  // Nothing that a terminal could take for more than text.
  return s.replace(/[\u0000-\u001f\u007f-\u009f]/g, ' ');
}

const toMs = (n: number) => (Math.abs(n) < 1e11 ? n * 1000 : Math.abs(n) < 1e14 ? n : Math.abs(n) < 1e17 ? n / 1e3 : n / 1e6);

function time(ms: number): string {
  if (!(ms >= 0 && ms <= 253_402_300_799_999)) return `${ms} ms`;
  return new Date(ms).toISOString().slice(0, 19).replace('T', ' ') + 'Z';
}

function duration(ns: number): string {
  const n = Math.abs(ns);
  const s = Math.floor(n / 1e9);
  const sign = ns < 0 ? '-' : '';
  if (n < 1e3) return `${sign}${n} ns`;
  if (n < 1e6) return `${sign}${Math.floor(n / 1e3)} µs`;
  if (s < 1) return `${sign}${Math.floor(n / 1e6)} ms`;
  if (s < 60) return `${sign}${s}.${Math.floor(n / 1e8) % 10} s`;
  if (s < 3600) return `${sign}${Math.floor(s / 60)} min ${s % 60} s`;
  if (s < 86400) return `${sign}${Math.floor(s / 3600)} h ${Math.floor(s / 60) % 60} min`;
  return `${sign}${Math.floor(s / 86400)} d ${Math.floor(s / 3600) % 24} h`;
}

function size(bytes: number): string {
  const units = ['B', 'kB', 'MB', 'GB', 'TB', 'PB'];
  let n = bytes;
  let unit = 0;
  for (; Math.abs(n) >= 999.5 && unit + 1 < units.length; unit++) n /= 1000;
  return `${n.toFixed(unit === 0 || Math.abs(n) >= 99.95 ? 0 : 1)} ${units[unit]}`;
}
