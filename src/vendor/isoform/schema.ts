/**
 * Schema artifact codec (v1), bootstrap meta-schema, BLAKE3 identity hashes,
 * and schema-aware tagged validation / decode / checked encode.
 *
 * Conforms to spec/schema.md and spec/tagged.md §6–§8.
 */

import { blake3_256 } from "./blake3.ts";
import { type Budgets, IsoformError, MAX_FIELD_ID, resolveBudgets } from "./errors.ts";
import {
  fixedWidthToHint,
  LenEncoding,
  lenEncodingToHint,
  type TaggedField,
  TaggedReader,
  TaggedWriter,
  WireHint,
} from "./tagged.ts";
import {
  ByteWriter,
  compareBytes,
  concatBytes,
  decodeUtf8Strict,
  decodeVarintU64,
  encodeUtf8,
  fitsWidth,
  isValidUtf8,
  readLeBigInt,
  readU16Le,
  readU32Le,
  writeLeBigInt,
  writeU16Le,
  writeU32Le,
  zigzagDecode,
  zigzagEncode,
} from "./varint.ts";

export const SCHEMA_VERSION = 1;

const LAYOUT_HASH_DOMAIN = encodeUtf8("isoform/layout/v1\n");
const ARTIFACT_HASH_DOMAIN = encodeUtf8("isoform/artifact/v1\n");

export const FieldKind = {
  FIXED: 0,
  BLOB: 1,
  REPETITION: 2,
} as const;

export type FieldKind = (typeof FieldKind)[keyof typeof FieldKind];

export const UnknownPolicy = {
  REJECT: 0,
  SKIP: 1,
} as const;

export type UnknownPolicy = (typeof UnknownPolicy)[keyof typeof UnknownPolicy];

export const ElementPacking = {
  NONE: 0,
  VARINT: 1,
  ZIGZAG: 2,
} as const;

export type ElementPacking = (typeof ElementPacking)[keyof typeof ElementPacking];

export interface FieldDesc {
  readonly id: number;
  readonly kind: FieldKind;
  readonly optional: boolean;
  /** Fixed payload width (1, 2, 4, or 8) when kind === FIXED. */
  readonly width?: number;
  /** Length prefix encoding when kind === BLOB or REPETITION. */
  readonly lenHint?: LenEncoding;
  /** Nested message type index when kind === BLOB. */
  readonly messageRef?: number;
  /** True for blob/message elements, false for fixed elements (kind === REPETITION). */
  readonly elementIsBlob?: boolean;
  /** Fixed element width or blob element size-prefix width (1, 2, 4, or 8). */
  readonly elementWidth?: number;
  /** Nested message type index for repetition elements when elementIsBlob === true. */
  readonly elementMessageRef?: number;
  /** Non-empty UTF-8 field name (metadata, omitted from layout projection). */
  readonly name: string;
  /** Optional bind_type u16 (metadata). */
  readonly bindType?: number;
  /** Optional UTF-8 documentation string (metadata). */
  readonly doc?: string;
  /** Effective positioned offset-slot width: 2, 4, or 8 (default 4). */
  readonly offsetWidth: number;
  /** Effective positioned out-of-line size-prefix width: 1, 2, 4, or 8. */
  readonly sizePrefix: number;
  /** Effective positioned out-of-line count-prefix width: 1, 2, 4, or 8 (default 4). */
  readonly countPrefix: number;
  /** Effective alignment: 1 (packed) or power of two in {2, 4, 8, 16, 32, 64, 128}. */
  readonly align: number;
  /** Effective indexed list offset width: 0 (packed) or 1, 2, 4, 8. */
  readonly elementOffsetWidth: number;
  /** Tagged-only element packing (FieldDesc ID 18): 0=unpacked, 1=varint, 2=zigzag. */
  readonly elementPacking: ElementPacking;
}

export interface FieldDescInput {
  readonly id: number;
  readonly kind: FieldKind;
  readonly optional: boolean;
  readonly width?: number | undefined;
  readonly lenHint?: LenEncoding | undefined;
  readonly messageRef?: number | undefined;
  readonly elementIsBlob?: boolean | undefined;
  readonly elementWidth?: number | undefined;
  readonly elementMessageRef?: number | undefined;
  readonly name: string;
  readonly bindType?: number | undefined;
  readonly doc?: string | undefined;
  readonly offsetWidth?: number | undefined;
  readonly sizePrefix?: number | undefined;
  readonly countPrefix?: number | undefined;
  readonly align?: number | undefined;
  readonly elementOffsetWidth?: number | undefined;
  readonly elementPacking?: ElementPacking | undefined;
}

export interface MessageDesc {
  readonly name: string;
  readonly skipUnknown: boolean;
  readonly doc?: string;
  readonly fields: readonly FieldDesc[];
}

export interface MetadataEntry {
  readonly key: string;
  readonly value: Uint8Array;
}

export interface Schema {
  readonly top: number;
  readonly messages: readonly MessageDesc[];
  readonly metadata: readonly MetadataEntry[];
  /** Canonical artifact bytes, retained when decoded via decodeArtifact. */
  readonly artifact?: Uint8Array;
}

function isWidth(w: number): boolean {
  return w === 1 || w === 2 || w === 4 || w === 8;
}

function isOffsetWidth(w: number): boolean {
  return w === 2 || w === 4 || w === 8;
}

function isAlign(a: number): boolean {
  return a === 2 || a === 4 || a === 8 || a === 16 || a === 32 || a === 64 || a === 128;
}

export function defaultSizePrefix(lenHint: LenEncoding): number {
  return lenHint === LenEncoding.U16 ? 2 : 4;
}

export function fieldWireHint(field: FieldDesc): WireHint {
  if (field.kind === FieldKind.FIXED) {
    return fixedWidthToHint(field.width!);
  }
  return lenEncodingToHint(field.lenHint!);
}

export function fieldMessageRef(field: FieldDesc): number | undefined {
  if (field.kind === FieldKind.BLOB) {
    return field.messageRef;
  }
  if (field.kind === FieldKind.REPETITION && field.elementIsBlob) {
    return field.elementMessageRef;
  }
  return undefined;
}

/**
 * Look up a message type index by its exact UTF-8 name.
 */
export function schemaTypeIndex(schema: Schema, name: string): number | undefined {
  for (let i = 0; i < schema.messages.length; i++) {
    if (schema.messages[i]!.name === name) return i;
  }
  return undefined;
}

/**
 * Binary-search a field descriptor by numeric ID inside a message.
 */
export function messageField(msg: MessageDesc, id: number): FieldDesc | undefined {
  let lo = 0;
  let hi = msg.fields.length;
  while (lo < hi) {
    const mid = (lo + hi) >>> 1;
    const f = msg.fields[mid]!;
    if (f.id < id) lo = mid + 1;
    else if (f.id > id) hi = mid;
    else return f;
  }
  return undefined;
}

/**
 * Helper to construct a normalized FieldDesc with effective positioned defaults.
 */
export function makeFieldDesc(input: FieldDescInput): FieldDesc {
  const lh = input.lenHint ?? LenEncoding.VARINT;
  const field: {
    id: number;
    kind: FieldKind;
    optional: boolean;
    width?: number;
    lenHint?: LenEncoding;
    messageRef?: number;
    elementIsBlob?: boolean;
    elementWidth?: number;
    elementMessageRef?: number;
    name: string;
    bindType?: number;
    doc?: string;
    offsetWidth: number;
    sizePrefix: number;
    countPrefix: number;
    align: number;
    elementOffsetWidth: number;
    elementPacking: ElementPacking;
  } = {
    id: input.id,
    kind: input.kind,
    optional: input.optional,
    name: input.name,
    offsetWidth: input.offsetWidth ?? 4,
    sizePrefix: input.kind === FieldKind.BLOB ? (input.sizePrefix ?? defaultSizePrefix(lh)) : 0,
    countPrefix: input.kind === FieldKind.REPETITION ? (input.countPrefix ?? 4) : 0,
    align: input.align ?? 1,
    elementOffsetWidth: input.elementOffsetWidth ?? 0,
    elementPacking: input.elementPacking ?? ElementPacking.NONE,
  };
  if (input.kind === FieldKind.FIXED && input.width !== undefined) field.width = input.width;
  if (input.kind !== FieldKind.FIXED && input.lenHint !== undefined) field.lenHint = input.lenHint;
  if (input.messageRef !== undefined) field.messageRef = input.messageRef;
  if (input.elementIsBlob !== undefined) field.elementIsBlob = input.elementIsBlob;
  if (input.elementWidth !== undefined) field.elementWidth = input.elementWidth;
  if (input.elementMessageRef !== undefined) field.elementMessageRef = input.elementMessageRef;
  if (input.bindType !== undefined) field.bindType = input.bindType;
  if (input.doc !== undefined) field.doc = input.doc;
  return field;
}

// ---- Low-level table scanner for meta-schema ------------------------------

function scanTable(
  bytes: Uint8Array,
  budgets: Budgets,
  expectedHints: readonly number[],
): (Uint8Array | undefined)[] {
  const maxId = expectedHints.length - 1;
  const slots: (Uint8Array | undefined)[] = new Array(maxId + 1);
  const reader = new TaggedReader(bytes, budgets);
  let field = reader.next();
  while (field !== null) {
    if (field.id > maxId || expectedHints[field.id]! < 0) {
      throw new IsoformError("UnknownField", `unknown meta-schema attribute ${field.id}`);
    }
    if (field.hint !== expectedHints[field.id]) {
      throw new IsoformError(
        "HintMismatch",
        `meta-schema attribute ${field.id} has hint ${field.hint}, expected ${expectedHints[field.id]}`,
      );
    }
    slots[field.id] = field.payload;
    field = reader.next();
  }
  return slots;
}

function walkLen4Repetition(bytes: Uint8Array, maxCount: bigint): Uint8Array[] {
  const items: Uint8Array[] = [];
  let pos = 0;
  const len = bytes.byteLength;
  while (pos < len) {
    if (BigInt(items.length) >= maxCount) {
      throw new IsoformError("BudgetCount", "repetition count exceeds maxCount");
    }
    if (len - pos < 4) {
      throw new IsoformError("RepWalk", "truncated 4-byte element prefix");
    }
    const sz = readU32Le(bytes, pos);
    pos += 4;
    if (sz > len - pos) {
      throw new IsoformError("RepWalk", "element extends past repetition payload");
    }
    items.push(bytes.subarray(pos, pos + sz));
    pos += sz;
  }
  return items;
}

const SCHEMA_HINTS = [
  -1,
  WireHint.FIX2,       // 1: version
  WireHint.FIX2,       // 2: top
  WireHint.LEN_VARINT, // 3: messages
  WireHint.LEN_VARINT, // 4: metadata
] as const;

// IDs 4, 6, 7 are reserved historical attributes (rejected as UnknownField).
const MSG_HINTS = [
  -1,
  WireHint.FIX1,       // 1: unknown_policy
  WireHint.LEN_VARINT, // 2: fields
  WireHint.LEN_VARINT, // 3: name
  -1,                  // 4: reserved
  WireHint.LEN_VARINT, // 5: doc
] as const;

const FIELD_HINTS = [
  -1,
  WireHint.FIX4,       // 1: id
  WireHint.FIX1,       // 2: kind
  WireHint.FIX1,       // 3: optional
  WireHint.FIX1,       // 4: width
  WireHint.FIX1,       // 5: len_hint
  WireHint.FIX2,       // 6: message_ref
  WireHint.FIX1,       // 7: element_kind
  WireHint.FIX1,       // 8: element_width
  WireHint.FIX2,       // 9: element_message_ref
  WireHint.LEN_VARINT, // 10: name
  WireHint.FIX2,       // 11: bind_type
  WireHint.LEN_VARINT, // 12: doc
  WireHint.FIX1,       // 13: offset_width
  WireHint.FIX1,       // 14: size_prefix
  WireHint.FIX1,       // 15: count_prefix
  WireHint.FIX1,       // 16: align
  WireHint.FIX1,       // 17: element_offset_width
  WireHint.FIX1,       // 18: element_packing
] as const;

const META_HINTS = [
  -1,
  WireHint.LEN_VARINT, // 1: key
  WireHint.LEN_VARINT, // 2: value
] as const;

function parseFieldDesc(bytes: Uint8Array, budgets: Budgets, prevId: number): FieldDesc {
  const s = scanTable(bytes, budgets, FIELD_HINTS);
  if (!s[1] || !s[2] || !s[3]) {
    throw new IsoformError("RequiredMissing", "FieldDesc missing required attribute");
  }

  const id = readU32Le(s[1], 0);
  if (id === 0) throw new IsoformError("IdZero", "FieldDesc id is 0");
  if (id > MAX_FIELD_ID) throw new IsoformError("IdOutOfRange", `FieldDesc id ${id} out of range`);
  if (id <= prevId) throw new IsoformError("IdOrder", `FieldDesc id ${id} not greater than ${prevId}`);

  const kindVal = s[2][0]!;
  const optVal = s[3][0]!;
  if (kindVal > 2 || optVal > 1) {
    throw new IsoformError("BadEnum", "FieldDesc kind or optional out of range");
  }
  const kind = kindVal as FieldKind;
  const optional = optVal === 1;

  if (!s[10] || s[10].byteLength === 0 || !isValidUtf8(s[10])) {
    throw new IsoformError("NameMissing", "FieldDesc missing valid non-empty UTF-8 name");
  }
  const name = decodeUtf8Strict(s[10]);

  let bindType: number | undefined;
  if (s[11]) bindType = readU16Le(s[11], 0);

  let doc: string | undefined;
  if (s[12]) doc = decodeUtf8Strict(s[12]);

  let align = 1;
  if (s[16]) {
    const a = s[16][0]!;
    if (!isAlign(a)) throw new IsoformError("BadEnum", `FieldDesc align ${a} invalid`);
    align = a;
  }

  let width: number | undefined;
  let lenHint: LenEncoding | undefined;
  let messageRef: number | undefined;
  let elementIsBlob: boolean | undefined;
  let elementWidth: number | undefined;
  let elementMessageRef: number | undefined;
  let offsetWidth = 4;
  let sizePrefix = 0;
  let countPrefix = 0;
  let elementOffsetWidth = 0;
  let elementPacking: ElementPacking = ElementPacking.NONE;

  if (kind === FieldKind.FIXED) {
    if (
      !s[4] ||
      s[5] ||
      s[6] ||
      s[7] ||
      s[8] ||
      s[9] ||
      s[13] ||
      s[14] ||
      s[15] ||
      s[17] ||
      s[18]
    ) {
      throw new IsoformError("BadPresence", "invalid attribute presence on fixed FieldDesc");
    }
    const w = s[4][0]!;
    if (!isWidth(w)) throw new IsoformError("BadEnum", `FieldDesc width ${w} invalid`);
    width = w;
  } else if (kind === FieldKind.BLOB) {
    if (s[4] || !s[5] || s[7] || s[8] || s[9] || s[15] || s[17] || s[18]) {
      throw new IsoformError("BadPresence", "invalid attribute presence on blob FieldDesc");
    }
    const lh = s[5][0]!;
    if (lh > 2) throw new IsoformError("BadEnum", `FieldDesc len_hint ${lh} invalid`);
    lenHint = lh as LenEncoding;
    if (s[6]) messageRef = readU16Le(s[6], 0);
    if (s[13]) {
      const ow = s[13][0]!;
      if (!isOffsetWidth(ow)) throw new IsoformError("BadEnum", `offset_width ${ow} invalid`);
      if (ow === 4) throw new IsoformError("BadPresence", "default offset_width=4 must be omitted");
      offsetWidth = ow;
    }
    const defSp = defaultSizePrefix(lenHint);
    if (s[14]) {
      const sp = s[14][0]!;
      if (!isWidth(sp)) throw new IsoformError("BadEnum", `size_prefix ${sp} invalid`);
      if (sp === defSp) {
        throw new IsoformError("BadPresence", `default size_prefix=${defSp} must be omitted`);
      }
      sizePrefix = sp;
    } else {
      sizePrefix = defSp;
    }
  } else {
    if (s[4] || !s[5] || s[6] || !s[7] || !s[8] || s[14]) {
      throw new IsoformError("BadPresence", "invalid attribute presence on repetition FieldDesc");
    }
    const lh = s[5][0]!;
    const ek = s[7][0]!;
    const ew = s[8][0]!;
    if (lh > 2 || ek > 1 || !isWidth(ew)) {
      throw new IsoformError("BadEnum", "invalid repetition enum attribute");
    }
    lenHint = lh as LenEncoding;
    elementIsBlob = ek === 1;
    elementWidth = ew;
    if (!elementIsBlob) {
      if (s[9] || s[17]) {
        throw new IsoformError("BadPresence", "blob-element attribute present on fixed list");
      }
    } else {
      if (s[9]) elementMessageRef = readU16Le(s[9], 0);
      if (s[17]) {
        const eow = s[17][0]!;
        if (!isWidth(eow)) throw new IsoformError("BadEnum", `element_offset_width ${eow} invalid`);
        elementOffsetWidth = eow;
      }
    }
    if (s[13]) {
      const ow = s[13][0]!;
      if (!isOffsetWidth(ow)) throw new IsoformError("BadEnum", `offset_width ${ow} invalid`);
      if (ow === 4) throw new IsoformError("BadPresence", "default offset_width=4 must be omitted");
      offsetWidth = ow;
    }
    if (s[15]) {
      const cp = s[15][0]!;
      if (!isWidth(cp)) throw new IsoformError("BadEnum", `count_prefix ${cp} invalid`);
      if (cp === 4) throw new IsoformError("BadPresence", "default count_prefix=4 must be omitted");
      countPrefix = cp;
    } else {
      countPrefix = 4;
    }
    if (s[18]) {
      const ep = s[18][0]!;
      if (ep !== ElementPacking.VARINT && ep !== ElementPacking.ZIGZAG) {
        throw new IsoformError("BadEnum", `element_packing ${ep} invalid`);
      }
      if (elementWidth === 1 || (ep === ElementPacking.ZIGZAG && elementIsBlob)) {
        throw new IsoformError("BadPresence", "invalid element_packing for this repetition");
      }
      elementPacking = ep;
    }
  }

  return makeFieldDesc({
    id,
    kind,
    optional,
    width,
    lenHint,
    messageRef,
    elementIsBlob,
    elementWidth,
    elementMessageRef,
    name,
    bindType,
    doc,
    offsetWidth,
    sizePrefix,
    countPrefix,
    align,
    elementOffsetWidth,
    elementPacking,
  });
}

function checkCanonicalPreorder(messages: readonly MessageDesc[], top: number): void {
  const mcount = messages.length;
  if (top >= mcount) throw new IsoformError("BadRef", `top index ${top} out of range`);
  if (top !== 0) throw new IsoformError("BadOrder", `top index ${top} must be 0`);

  // Iterative DFS matching spec/schema.md §3 item 8 (never recurses on graph depth).
  const seen = new Uint8Array(mcount);
  const stackIdx = new Uint16Array(mcount);
  const stackNext = new Uint32Array(mcount);
  let sp = 1;
  let visited = 1;
  stackIdx[0] = 0;
  stackNext[0] = 0;
  seen[0] = 1;

  while (sp > 0) {
    const cur = stackIdx[sp - 1]!;
    const nxt = stackNext[sp - 1]!;
    const fields = messages[cur]!.fields;
    if (nxt === fields.length) {
      sp--;
      continue;
    }
    stackNext[sp - 1] = nxt + 1;
    const ref = fieldMessageRef(fields[nxt]!);
    if (ref !== undefined && seen[ref] === 0) {
      if (ref !== visited) {
        throw new IsoformError("BadOrder", "messages not in canonical first-visit preorder");
      }
      seen[ref] = 1;
      stackIdx[sp] = ref;
      stackNext[sp] = 0;
      sp++;
      visited++;
    }
  }
  if (visited !== mcount) {
    throw new IsoformError("BadOrder", "schema contains unreachable messages");
  }
}

/**
 * Decode and fully validate a canonical version-1 binary schema artifact.
 * Copies input bytes so the returned Schema owns an immutable snapshot.
 */
export function decodeArtifact(bytes: Uint8Array, budgets?: Budgets): Schema {
  const resolved = budgets ?? resolveBudgets();
  if (bytes.byteLength > resolved.maxMessageSize) {
    throw new IsoformError("BudgetSize", "schema artifact exceeds maxMessageSize");
  }
  const owned = bytes.slice();
  const maxCount = BigInt(resolved.maxCount);

  const top = scanTable(owned, resolved, SCHEMA_HINTS);
  if (!top[1] || !top[2] || !top[3]) {
    throw new IsoformError("RequiredMissing", "Schema missing required attribute");
  }
  const version = readU16Le(top[1], 0);
  if (version !== SCHEMA_VERSION) {
    throw new IsoformError("BadVersion", `unsupported schema version ${version}`);
  }
  const topIdx = readU16Le(top[2], 0);
  if (resolved.maxDepth < 1) {
    throw new IsoformError("BudgetDepth", "maxDepth too small for schema artifact");
  }

  const rawMessages = walkLen4Repetition(top[3], maxCount);
  if (rawMessages.length === 0 || rawMessages.length > 65536) {
    throw new IsoformError("BadRef", `invalid message count ${rawMessages.length}`);
  }

  const messages: MessageDesc[] = [];
  for (let mi = 0; mi < rawMessages.length; mi++) {
    const ms = scanTable(rawMessages[mi]!, resolved, MSG_HINTS);
    if (!ms[1] || !ms[2]) {
      throw new IsoformError("RequiredMissing", "MessageDesc missing required attribute");
    }
    const pol = ms[1][0]!;
    if (pol > 1) {
      throw new IsoformError("BadEnum", `MessageDesc unknown_policy ${pol} invalid`);
    }
    if (resolved.maxDepth < 2) {
      throw new IsoformError("BudgetDepth", "maxDepth too small for MessageDesc");
    }

    const rawFields = walkLen4Repetition(ms[2], maxCount);
    const fields: FieldDesc[] = [];
    const seenNames = new Set<string>();
    let prevId = 0;
    for (let fi = 0; fi < rawFields.length; fi++) {
      const f = parseFieldDesc(rawFields[fi]!, resolved, prevId);
      prevId = f.id;
      if (seenNames.has(f.name)) {
        throw new IsoformError("NameDup", `duplicate field name ${JSON.stringify(f.name)}`);
      }
      seenNames.add(f.name);
      fields.push(f);
    }

    if (!ms[3] || ms[3].byteLength === 0 || !isValidUtf8(ms[3])) {
      throw new IsoformError("NameMissing", "MessageDesc missing valid non-empty UTF-8 name");
    }
    const name = decodeUtf8Strict(ms[3]);
    let doc: string | undefined;
    if (ms[5]) doc = decodeUtf8Strict(ms[5]);

    const md: { name: string; skipUnknown: boolean; doc?: string; fields: FieldDesc[] } = {
      name,
      skipUnknown: pol === 1,
      fields,
    };
    if (doc !== undefined) md.doc = doc;
    messages.push(md);
  }

  const msgNames = new Set<string>();
  for (let mi = 0; mi < messages.length; mi++) {
    const m = messages[mi]!;
    if (msgNames.has(m.name)) {
      throw new IsoformError("NameDup", `duplicate message name ${JSON.stringify(m.name)}`);
    }
    msgNames.add(m.name);
    for (let fi = 0; fi < m.fields.length; fi++) {
      const ref = fieldMessageRef(m.fields[fi]!);
      if (ref !== undefined && ref >= messages.length) {
        throw new IsoformError("BadRef", `field message ref ${ref} out of range`);
      }
    }
  }
  checkCanonicalPreorder(messages, topIdx);

  const metadata: MetadataEntry[] = [];
  if (top[4]) {
    if (top[4].byteLength === 0) {
      throw new IsoformError("BadPresence", "empty Schema.metadata list must be omitted");
    }
    const rawMeta = walkLen4Repetition(top[4], maxCount);
    let prevKey: Uint8Array | undefined;
    for (let ei = 0; ei < rawMeta.length; ei++) {
      const ms = scanTable(rawMeta[ei]!, resolved, META_HINTS);
      if (!ms[1] || !ms[2]) {
        throw new IsoformError("RequiredMissing", "Metadata entry missing key or value");
      }
      if (ms[1].byteLength === 0) {
        throw new IsoformError("NameMissing", "Metadata key must be non-empty");
      }
      const key = decodeUtf8Strict(ms[1]);
      if (prevKey !== undefined && compareBytes(prevKey, ms[1]) >= 0) {
        throw new IsoformError("BadOrder", "Schema.metadata keys must be strictly ascending");
      }
      prevKey = ms[1];
      metadata.push({ key, value: ms[2].slice() });
    }
  }

  return {
    top: topIdx,
    messages,
    metadata,
    artifact: owned,
  };
}

function appendLen4(bw: ByteWriter, item: Uint8Array): void {
  if (item.byteLength > 0xffff_ffff) {
    throw new IsoformError("Overflow", "repetition element exceeds u32 prefix");
  }
  bw.writeU32Le(item.byteLength);
  bw.writeBytes(item);
}

function encodeFieldDesc(
  f: FieldDesc,
  stripMetadata: boolean,
  remap: Int32Array | null,
): Uint8Array {
  const w = new TaggedWriter();
  const idBuf = new Uint8Array(4);
  writeU32Le(idBuf, 0, f.id);
  w.fixed(1, idBuf);
  w.fixed(2, Uint8Array.of(f.kind));
  w.fixed(3, Uint8Array.of(f.optional ? 1 : 0));

  if (f.kind === FieldKind.FIXED) {
    if (f.width === undefined || !isWidth(f.width)) {
      throw new IsoformError("BadEnum", `invalid fixed width ${f.width}`);
    }
    w.fixed(4, Uint8Array.of(f.width));
  } else if (f.kind === FieldKind.BLOB) {
    if (f.lenHint === undefined || f.lenHint > 2) {
      throw new IsoformError("BadEnum", `invalid lenHint ${f.lenHint}`);
    }
    w.fixed(5, Uint8Array.of(f.lenHint));
    if (f.messageRef !== undefined) {
      const target = remap ? remap[f.messageRef]! : f.messageRef;
      const rbuf = new Uint8Array(2);
      writeU16Le(rbuf, 0, target);
      w.fixed(6, rbuf);
    }
  } else {
    if (f.lenHint === undefined || f.lenHint > 2) {
      throw new IsoformError("BadEnum", `invalid lenHint ${f.lenHint}`);
    }
    if (f.elementWidth === undefined || !isWidth(f.elementWidth)) {
      throw new IsoformError("BadEnum", `invalid elementWidth ${f.elementWidth}`);
    }
    w.fixed(5, Uint8Array.of(f.lenHint));
    w.fixed(7, Uint8Array.of(f.elementIsBlob ? 1 : 0));
    w.fixed(8, Uint8Array.of(f.elementWidth));
    if (f.elementIsBlob && f.elementMessageRef !== undefined) {
      const target = remap ? remap[f.elementMessageRef]! : f.elementMessageRef;
      const rbuf = new Uint8Array(2);
      writeU16Le(rbuf, 0, target);
      w.fixed(9, rbuf);
    }
  }

  if (!stripMetadata) {
    const nameBytes = encodeUtf8(f.name);
    if (nameBytes.byteLength === 0) {
      throw new IsoformError("NameMissing", "FieldDesc name must be non-empty");
    }
    w.blob(10, LenEncoding.VARINT, nameBytes);
    if (f.bindType !== undefined) {
      if (!Number.isInteger(f.bindType) || f.bindType < 0 || f.bindType > 0xffff) {
        throw new IsoformError("InvalidArgument", "bindType out of u16 range");
      }
      const bbuf = new Uint8Array(2);
      writeU16Le(bbuf, 0, f.bindType);
      w.fixed(11, bbuf);
    }
    if (f.doc !== undefined) {
      w.blob(12, LenEncoding.VARINT, encodeUtf8(f.doc));
    }
  }

  // Canonical omission of default positioned attributes (spec/schema.md §2.4).
  if (f.kind !== FieldKind.FIXED) {
    if (!isOffsetWidth(f.offsetWidth)) {
      throw new IsoformError("BadEnum", `invalid offsetWidth ${f.offsetWidth}`);
    }
    if (f.offsetWidth !== 4) {
      w.fixed(13, Uint8Array.of(f.offsetWidth));
    }
  }
  if (f.kind === FieldKind.BLOB) {
    if (!isWidth(f.sizePrefix)) {
      throw new IsoformError("BadEnum", `invalid sizePrefix ${f.sizePrefix}`);
    }
    if (f.sizePrefix !== defaultSizePrefix(f.lenHint!)) {
      w.fixed(14, Uint8Array.of(f.sizePrefix));
    }
  }
  if (f.kind === FieldKind.REPETITION) {
    if (!isWidth(f.countPrefix)) {
      throw new IsoformError("BadEnum", `invalid countPrefix ${f.countPrefix}`);
    }
    if (f.countPrefix !== 4) {
      w.fixed(15, Uint8Array.of(f.countPrefix));
    }
  }
  if (f.align !== 1) {
    if (!isAlign(f.align)) {
      throw new IsoformError("BadEnum", `invalid align ${f.align}`);
    }
    w.fixed(16, Uint8Array.of(f.align));
  }
  if (f.kind === FieldKind.REPETITION && f.elementIsBlob && f.elementOffsetWidth !== 0) {
    if (!isWidth(f.elementOffsetWidth)) {
      throw new IsoformError("BadEnum", `invalid elementOffsetWidth ${f.elementOffsetWidth}`);
    }
    w.fixed(17, Uint8Array.of(f.elementOffsetWidth));
  }
  if (f.kind === FieldKind.REPETITION && f.elementPacking !== ElementPacking.NONE) {
    if (
      f.elementPacking !== ElementPacking.VARINT &&
      f.elementPacking !== ElementPacking.ZIGZAG
    ) {
      throw new IsoformError("BadEnum", `invalid elementPacking ${f.elementPacking}`);
    }
    if (
      f.elementWidth === 1 ||
      (f.elementPacking === ElementPacking.ZIGZAG && f.elementIsBlob)
    ) {
      throw new IsoformError("BadPresence", "invalid elementPacking for repetition");
    }
    w.fixed(18, Uint8Array.of(f.elementPacking));
  }

  return w.finish();
}

function encodeMessageDesc(
  m: MessageDesc,
  stripMetadata: boolean,
  remap: Int32Array | null,
): Uint8Array {
  const flds = new ByteWriter();
  let prevId = 0;
  const seenNames = new Set<string>();
  for (let i = 0; i < m.fields.length; i++) {
    const f = m.fields[i]!;
    if (f.id === 0) throw new IsoformError("IdZero", "field id 0");
    if (f.id > MAX_FIELD_ID) throw new IsoformError("IdOutOfRange", `field id ${f.id} out of range`);
    if (f.id <= prevId) throw new IsoformError("IdOrder", `field id ${f.id} not ascending`);
    prevId = f.id;
    if (!stripMetadata) {
      if (f.name.length === 0) throw new IsoformError("NameMissing", "empty field name");
      if (seenNames.has(f.name)) throw new IsoformError("NameDup", `duplicate field name ${f.name}`);
      seenNames.add(f.name);
    }
    appendLen4(flds, encodeFieldDesc(f, stripMetadata, remap));
  }

  const w = new TaggedWriter();
  w.fixed(1, Uint8Array.of(m.skipUnknown ? 1 : 0));
  w.blob(2, LenEncoding.VARINT, flds.toUint8Array());
  if (!stripMetadata) {
    const nameBytes = encodeUtf8(m.name);
    if (nameBytes.byteLength === 0) {
      throw new IsoformError("NameMissing", "MessageDesc name must be non-empty");
    }
    w.blob(3, LenEncoding.VARINT, nameBytes);
    if (m.doc !== undefined) {
      w.blob(5, LenEncoding.VARINT, encodeUtf8(m.doc));
    }
  }
  return w.finish();
}

/**
 * Encode a Schema into its canonical version-1 binary artifact bytes.
 */
export function encodeArtifact(schema: Schema): Uint8Array {
  const mcount = schema.messages.length;
  if (mcount === 0 || mcount > 65536) {
    throw new IsoformError("BadRef", `invalid message count ${mcount}`);
  }
  const msgNames = new Set<string>();
  for (let i = 0; i < mcount; i++) {
    const m = schema.messages[i]!;
    if (m.name.length === 0) throw new IsoformError("NameMissing", "empty message name");
    if (msgNames.has(m.name)) throw new IsoformError("NameDup", `duplicate message name ${m.name}`);
    msgNames.add(m.name);
    for (let fi = 0; fi < m.fields.length; fi++) {
      const ref = fieldMessageRef(m.fields[fi]!);
      if (ref !== undefined && (ref < 0 || ref >= mcount)) {
        throw new IsoformError("BadRef", `message ref ${ref} out of range`);
      }
    }
  }
  checkCanonicalPreorder(schema.messages, schema.top);

  const msgs = new ByteWriter();
  for (let i = 0; i < mcount; i++) {
    appendLen4(msgs, encodeMessageDesc(schema.messages[i]!, false, null));
  }

  const w = new TaggedWriter();
  const ver = new Uint8Array(2);
  writeU16Le(ver, 0, SCHEMA_VERSION);
  const top = new Uint8Array(2);
  writeU16Le(top, 0, schema.top);
  w.fixed(1, ver);
  w.fixed(2, top);
  w.blob(3, LenEncoding.VARINT, msgs.toUint8Array());

  if (schema.metadata.length > 0) {
    const metaBuf = new ByteWriter();
    let prevKey: Uint8Array | undefined;
    for (let i = 0; i < schema.metadata.length; i++) {
      const entry = schema.metadata[i]!;
      const keyBytes = encodeUtf8(entry.key);
      if (keyBytes.byteLength === 0) {
        throw new IsoformError("NameMissing", "Metadata key must be non-empty");
      }
      if (prevKey !== undefined && compareBytes(prevKey, keyBytes) >= 0) {
        throw new IsoformError("BadOrder", "Schema.metadata keys must be strictly ascending");
      }
      prevKey = keyBytes;
      const ew = new TaggedWriter();
      ew.blob(1, LenEncoding.VARINT, keyBytes);
      ew.blob(2, LenEncoding.VARINT, entry.value);
      appendLen4(metaBuf, ew.finish());
    }
    w.blob(4, LenEncoding.VARINT, metaBuf.toUint8Array());
  }

  return w.finish();
}

/**
 * Compute the metadata-free canonical layout projection of type `typeIdx`
 * (spec/schema.md §4.1). Iterative walk; safe for arbitrarily deep graphs.
 */
export function layoutProjection(schema: Schema, typeIdx: number): Uint8Array {
  const n = schema.messages.length;
  if (typeIdx < 0 || typeIdx >= n) {
    throw new IsoformError("UnknownType", `unknown message type index ${typeIdx}`);
  }

  const order: number[] = [typeIdx];
  const remap = new Int32Array(n);
  remap.fill(-1);
  remap[typeIdx] = 0;

  const stackIdx = [typeIdx];
  const stackNext = [0];
  while (stackIdx.length > 0) {
    const cur = stackIdx[stackIdx.length - 1]!;
    const nxt = stackNext[stackNext.length - 1]!;
    const fields = schema.messages[cur]!.fields;
    if (nxt === fields.length) {
      stackIdx.pop();
      stackNext.pop();
      continue;
    }
    stackNext[stackNext.length - 1] = nxt + 1;
    const ref = fieldMessageRef(fields[nxt]!);
    if (ref !== undefined && remap[ref]! < 0) {
      remap[ref] = order.length;
      order.push(ref);
      stackIdx.push(ref);
      stackNext.push(0);
    }
  }

  const msgs = new ByteWriter();
  for (let i = 0; i < order.length; i++) {
    appendLen4(msgs, encodeMessageDesc(schema.messages[order[i]!]!, true, remap));
  }

  const w = new TaggedWriter();
  const ver = new Uint8Array(2);
  writeU16Le(ver, 0, SCHEMA_VERSION);
  const top = new Uint8Array(2);
  writeU16Le(top, 0, 0);
  w.fixed(1, ver);
  w.fixed(2, top);
  w.blob(3, LenEncoding.VARINT, msgs.toUint8Array());
  return w.finish();
}

/**
 * Compute BLAKE3-256("isoform/layout/v1\n" || layoutProjection(schema, typeIdx)).
 */
export function layoutHash(schema: Schema, typeIdx: number): Uint8Array {
  const proj = layoutProjection(schema, typeIdx);
  return blake3_256(concatBytes([LAYOUT_HASH_DOMAIN, proj]));
}

/**
 * Compute BLAKE3-256("isoform/artifact/v1\n" || canonicalArtifactBytes).
 */
export function artifactHash(schema: Schema): Uint8Array {
  const bytes = schema.artifact ?? encodeArtifact(schema);
  return blake3_256(concatBytes([ARTIFACT_HASH_DOMAIN, bytes]));
}

/**
 * The self-describing v1 bootstrap meta-schema (spec/schema.md §5),
 * including FieldDesc IDs 1–17 and Schema.metadata (Metadata).
 */
export function bootstrapSchema(): Schema {
  const fixed = (id: number, name: string, width: number, optional: boolean): FieldDesc =>
    makeFieldDesc({ id, name, kind: FieldKind.FIXED, width, optional });
  const blobVar = (id: number, name: string, optional: boolean): FieldDesc =>
    makeFieldDesc({ id, name, kind: FieldKind.BLOB, lenHint: LenEncoding.VARINT, optional });
  const msgList = (id: number, name: string, ref: number, optional: boolean): FieldDesc =>
    makeFieldDesc({
      id,
      name,
      kind: FieldKind.REPETITION,
      lenHint: LenEncoding.VARINT,
      elementIsBlob: true,
      elementWidth: 4,
      elementMessageRef: ref,
      optional,
    });

  const schemaDesc: MessageDesc = {
    name: "Schema",
    skipUnknown: false,
    fields: [
      fixed(1, "version", 2, false),
      fixed(2, "top", 2, false),
      msgList(3, "messages", 1, false),
      msgList(4, "metadata", 3, true),
    ],
  };

  const messageDesc: MessageDesc = {
    name: "MessageDesc",
    skipUnknown: false,
    fields: [
      fixed(1, "unknown_policy", 1, false),
      msgList(2, "fields", 2, false),
      blobVar(3, "name", true),
      blobVar(5, "doc", true),
    ],
  };

  const fieldDesc: MessageDesc = {
    name: "FieldDesc",
    skipUnknown: false,
    fields: [
      fixed(1, "id", 4, false),
      fixed(2, "kind", 1, false),
      fixed(3, "optional", 1, false),
      fixed(4, "width", 1, true),
      fixed(5, "len_hint", 1, true),
      fixed(6, "message_ref", 2, true),
      fixed(7, "element_kind", 1, true),
      fixed(8, "element_width", 1, true),
      fixed(9, "element_message_ref", 2, true),
      blobVar(10, "name", true),
      fixed(11, "bind_type", 2, true),
      blobVar(12, "doc", true),
      fixed(13, "offset_width", 1, true),
      fixed(14, "size_prefix", 1, true),
      fixed(15, "count_prefix", 1, true),
      fixed(16, "align", 1, true),
      fixed(17, "element_offset_width", 1, true),
      fixed(18, "element_packing", 1, true),
    ],
  };

  const metadataDesc: MessageDesc = {
    name: "Metadata",
    skipUnknown: false,
    fields: [
      blobVar(1, "key", false),
      blobVar(2, "value", false),
    ],
  };

  const base: Schema = {
    top: 0,
    messages: [schemaDesc, messageDesc, fieldDesc, metadataDesc],
    metadata: [],
  };
  return { ...base, artifact: encodeArtifact(base) };
}

// ---- Schema-aware tagged validation, decode & checked encode --------------

export type DecodedValue =
  | Uint8Array
  | DecodedMessage
  | readonly Uint8Array[]
  | readonly DecodedMessage[];

export interface DecodedMessage {
  /** Present known fields keyed by numeric field ID, in ascending ID order. */
  readonly fields: Map<number, DecodedValue>;
  /** Retained unknown records (empty when unknown_policy is reject). */
  readonly unknowns: readonly TaggedField[];
}

function validateTaggedRec(
  schema: Schema,
  typeIdx: number,
  bytes: Uint8Array,
  budgets: Budgets,
  depth: number,
): void {
  if (typeIdx < 0 || typeIdx >= schema.messages.length) {
    throw new IsoformError("UnknownType", `unknown message type index ${typeIdx}`);
  }
  const msg = schema.messages[typeIdx]!;
  const maxCount = BigInt(budgets.maxCount);
  const reader = new TaggedReader(bytes, budgets);

  let fi = 0;
  let rec = reader.next();
  while (rec !== null) {
    while (fi < msg.fields.length && msg.fields[fi]!.id < rec.id) {
      if (!msg.fields[fi]!.optional) {
        throw new IsoformError("RequiredMissing", `missing required field ${msg.fields[fi]!.id}`);
      }
      fi++;
    }
    if (fi === msg.fields.length || msg.fields[fi]!.id !== rec.id) {
      if (!msg.skipUnknown) {
        throw new IsoformError("UnknownField", `unknown field ${rec.id}`);
      }
      rec = reader.next();
      continue;
    }

    const f = msg.fields[fi++]!;
    if (rec.hint !== fieldWireHint(f)) {
      throw new IsoformError(
        "HintMismatch",
        `field ${f.id} wire hint ${rec.hint} != expected ${fieldWireHint(f)}`,
      );
    }

    if (f.kind === FieldKind.BLOB && f.messageRef !== undefined) {
      if (depth >= budgets.maxDepth) {
        throw new IsoformError("BudgetDepth", "message nesting exceeds maxDepth");
      }
      validateTaggedRec(schema, f.messageRef, rec.payload, budgets, depth + 1);
    } else if (f.kind === FieldKind.REPETITION) {
      const ew = f.elementWidth!;
      if (!f.elementIsBlob) {
        if (f.elementPacking === ElementPacking.NONE) {
          if (rec.payload.byteLength % ew !== 0) {
            throw new IsoformError("RepDivisibility", "fixed repetition not divisible by element width");
          }
          const count = BigInt(rec.payload.byteLength / ew);
          if (count > maxCount) {
            throw new IsoformError("BudgetCount", "repetition count exceeds maxCount");
          }
        } else {
          let pos = 0;
          let count = 0n;
          const len = rec.payload.byteLength;
          while (pos < len) {
            if (count >= maxCount) {
              throw new IsoformError("BudgetCount", "repetition count exceeds maxCount");
            }
            let dec;
            try {
              dec = decodeVarintU64(rec.payload, pos, len);
            } catch (e) {
              if (e instanceof IsoformError && e.category === "Truncated") {
                throw new IsoformError("RepWalk", "packed fixed element varint truncated");
              }
              throw e;
            }
            if (!fitsWidth(dec.value, ew)) {
              throw new IsoformError("VarintRange", "packed fixed element exceeds element_width");
            }
            pos = dec.next;
            count += 1n;
          }
        }
      } else {
        let pos = 0;
        let count = 0n;
        const len = rec.payload.byteLength;
        while (pos < len) {
          if (count >= maxCount) {
            throw new IsoformError("BudgetCount", "repetition count exceeds maxCount");
          }
          let esz: bigint;
          if (f.elementPacking === ElementPacking.VARINT) {
            let dec;
            try {
              dec = decodeVarintU64(rec.payload, pos, len);
            } catch (e) {
              if (e instanceof IsoformError && e.category === "Truncated") {
                throw new IsoformError("RepWalk", "repetition element size varint truncated");
              }
              throw e;
            }
            esz = dec.value;
            pos = dec.next;
          } else {
            if (len - pos < ew) {
              throw new IsoformError("RepWalk", "repetition element size prefix truncated");
            }
            esz = readLeBigInt(rec.payload, pos, ew);
            pos += ew;
          }
          if (esz > BigInt(len - pos)) {
            throw new IsoformError("RepWalk", "repetition element extends past payload");
          }
          if (f.elementPacking === ElementPacking.VARINT && !fitsWidth(esz, ew)) {
            throw new IsoformError("HintOverflow", "repetition element size exceeds element_width");
          }
          const elen = Number(esz);
          if (f.elementMessageRef !== undefined) {
            if (depth >= budgets.maxDepth) {
              throw new IsoformError("BudgetDepth", "message nesting exceeds maxDepth");
            }
            validateTaggedRec(
              schema,
              f.elementMessageRef,
              rec.payload.subarray(pos, pos + elen),
              budgets,
              depth + 1,
            );
          }
          pos += elen;
          count += 1n;
        }
      }
    }

    rec = reader.next();
  }

  while (fi < msg.fields.length) {
    if (!msg.fields[fi]!.optional) {
      throw new IsoformError("RequiredMissing", `missing required field ${msg.fields[fi]!.id}`);
    }
    fi++;
  }
}

/**
 * Validate tagged bytes against a schema message type (spec/tagged.md §5–§7).
 */
export function validateTagged(
  schema: Schema,
  typeIdx: number,
  bytes: Uint8Array,
  budgets?: Budgets,
): void {
  validateTaggedRec(schema, typeIdx, bytes, budgets ?? resolveBudgets(), 0);
}

function decodeTaggedRec(
  schema: Schema,
  typeIdx: number,
  bytes: Uint8Array,
  budgets: Budgets,
  depth: number,
): DecodedMessage {
  if (typeIdx < 0 || typeIdx >= schema.messages.length) {
    throw new IsoformError("UnknownType", `unknown message type index ${typeIdx}`);
  }
  const msg = schema.messages[typeIdx]!;
  const maxCount = BigInt(budgets.maxCount);
  const reader = new TaggedReader(bytes, budgets);
  const fields = new Map<number, DecodedValue>();
  const unknowns: TaggedField[] = [];

  let fi = 0;
  let rec = reader.next();
  while (rec !== null) {
    while (fi < msg.fields.length && msg.fields[fi]!.id < rec.id) {
      if (!msg.fields[fi]!.optional) {
        throw new IsoformError("RequiredMissing", `missing required field ${msg.fields[fi]!.id}`);
      }
      fi++;
    }
    if (fi === msg.fields.length || msg.fields[fi]!.id !== rec.id) {
      if (!msg.skipUnknown) {
        throw new IsoformError("UnknownField", `unknown field ${rec.id}`);
      }
      unknowns.push({
        id: rec.id,
        hint: rec.hint,
        payload: rec.payload.slice(),
        raw: rec.raw.slice(),
      });
      rec = reader.next();
      continue;
    }

    const f = msg.fields[fi++]!;
    if (rec.hint !== fieldWireHint(f)) {
      throw new IsoformError(
        "HintMismatch",
        `field ${f.id} wire hint ${rec.hint} != expected ${fieldWireHint(f)}`,
      );
    }

    if (f.kind === FieldKind.FIXED) {
      fields.set(f.id, rec.payload.slice());
    } else if (f.kind === FieldKind.BLOB) {
      if (f.messageRef !== undefined) {
        if (depth >= budgets.maxDepth) {
          throw new IsoformError("BudgetDepth", "message nesting exceeds maxDepth");
        }
        fields.set(f.id, decodeTaggedRec(schema, f.messageRef, rec.payload, budgets, depth + 1));
      } else {
        fields.set(f.id, rec.payload.slice());
      }
    } else {
      const ew = f.elementWidth!;
      if (!f.elementIsBlob) {
        if (f.elementPacking === ElementPacking.NONE) {
          if (rec.payload.byteLength % ew !== 0) {
            throw new IsoformError("RepDivisibility", "fixed repetition not divisible by element width");
          }
          const count = rec.payload.byteLength / ew;
          if (BigInt(count) > maxCount) {
            throw new IsoformError("BudgetCount", "repetition count exceeds maxCount");
          }
          const elems: Uint8Array[] = [];
          for (let i = 0; i < count; i++) {
            elems.push(rec.payload.slice(i * ew, (i + 1) * ew));
          }
          fields.set(f.id, elems);
        } else {
          const elems: Uint8Array[] = [];
          let pos = 0;
          const len = rec.payload.byteLength;
          while (pos < len) {
            if (BigInt(elems.length) >= maxCount) {
              throw new IsoformError("BudgetCount", "repetition count exceeds maxCount");
            }
            let dec;
            try {
              dec = decodeVarintU64(rec.payload, pos, len);
            } catch (e) {
              if (e instanceof IsoformError && e.category === "Truncated") {
                throw new IsoformError("RepWalk", "packed fixed element varint truncated");
              }
              throw e;
            }
            if (!fitsWidth(dec.value, ew)) {
              throw new IsoformError("VarintRange", "packed fixed element exceeds element_width");
            }
            const word =
              f.elementPacking === ElementPacking.VARINT
                ? dec.value
                : zigzagDecode(dec.value, ew);
            const buf = new Uint8Array(ew);
            writeLeBigInt(buf, 0, ew, word);
            elems.push(buf);
            pos = dec.next;
          }
          fields.set(f.id, elems);
        }
      } else if (f.elementMessageRef !== undefined) {
        const elems: DecodedMessage[] = [];
        let pos = 0;
        const len = rec.payload.byteLength;
        while (pos < len) {
          if (BigInt(elems.length) >= maxCount) {
            throw new IsoformError("BudgetCount", "repetition count exceeds maxCount");
          }
          let esz: bigint;
          if (f.elementPacking === ElementPacking.VARINT) {
            let dec;
            try {
              dec = decodeVarintU64(rec.payload, pos, len);
            } catch (e) {
              if (e instanceof IsoformError && e.category === "Truncated") {
                throw new IsoformError("RepWalk", "repetition element size varint truncated");
              }
              throw e;
            }
            esz = dec.value;
            pos = dec.next;
          } else {
            if (len - pos < ew) {
              throw new IsoformError("RepWalk", "repetition element size prefix truncated");
            }
            esz = readLeBigInt(rec.payload, pos, ew);
            pos += ew;
          }
          if (esz > BigInt(len - pos)) {
            throw new IsoformError("RepWalk", "repetition element extends past payload");
          }
          if (f.elementPacking === ElementPacking.VARINT && !fitsWidth(esz, ew)) {
            throw new IsoformError("HintOverflow", "repetition element size exceeds element_width");
          }
          const elen = Number(esz);
          if (depth >= budgets.maxDepth) {
            throw new IsoformError("BudgetDepth", "message nesting exceeds maxDepth");
          }
          elems.push(
            decodeTaggedRec(
              schema,
              f.elementMessageRef,
              rec.payload.subarray(pos, pos + elen),
              budgets,
              depth + 1,
            ),
          );
          pos += elen;
        }
        fields.set(f.id, elems);
      } else {
        const elems: Uint8Array[] = [];
        let pos = 0;
        const len = rec.payload.byteLength;
        while (pos < len) {
          if (BigInt(elems.length) >= maxCount) {
            throw new IsoformError("BudgetCount", "repetition count exceeds maxCount");
          }
          let esz: bigint;
          if (f.elementPacking === ElementPacking.VARINT) {
            let dec;
            try {
              dec = decodeVarintU64(rec.payload, pos, len);
            } catch (e) {
              if (e instanceof IsoformError && e.category === "Truncated") {
                throw new IsoformError("RepWalk", "repetition element size varint truncated");
              }
              throw e;
            }
            esz = dec.value;
            pos = dec.next;
          } else {
            if (len - pos < ew) {
              throw new IsoformError("RepWalk", "repetition element size prefix truncated");
            }
            esz = readLeBigInt(rec.payload, pos, ew);
            pos += ew;
          }
          if (esz > BigInt(len - pos)) {
            throw new IsoformError("RepWalk", "repetition element extends past payload");
          }
          if (f.elementPacking === ElementPacking.VARINT && !fitsWidth(esz, ew)) {
            throw new IsoformError("HintOverflow", "repetition element size exceeds element_width");
          }
          const elen = Number(esz);
          elems.push(rec.payload.slice(pos, pos + elen));
          pos += elen;
        }
        fields.set(f.id, elems);
      }
    }

    rec = reader.next();
  }

  while (fi < msg.fields.length) {
    if (!msg.fields[fi]!.optional) {
      throw new IsoformError("RequiredMissing", `missing required field ${msg.fields[fi]!.id}`);
    }
    fi++;
  }

  return { fields, unknowns };
}

/**
 * Schema-aware decode of tagged bytes into a DecodedMessage (copies payloads).
 */
export function decodeTagged(
  schema: Schema,
  typeIdx: number,
  bytes: Uint8Array,
  budgets?: Budgets,
): DecodedMessage {
  return decodeTaggedRec(schema, typeIdx, bytes, budgets ?? resolveBudgets(), 0);
}

function encodeTaggedRec(
  schema: Schema,
  typeIdx: number,
  message: DecodedMessage,
  budgets: Budgets,
  depth: number,
): Uint8Array {
  if (typeIdx < 0 || typeIdx >= schema.messages.length) {
    throw new IsoformError("UnknownType", `unknown message type index ${typeIdx}`);
  }
  const msg = schema.messages[typeIdx]!;
  const maxCount = BigInt(budgets.maxCount);

  if (message.unknowns.length > 0 && !msg.skipUnknown) {
    throw new IsoformError("UnknownField", "unknown records not allowed under reject policy");
  }

  // Validate unknown fields: ascending IDs, no duplicates, no collisions with known IDs.
  const knownIds = new Set(msg.fields.map((f) => f.id));
  const unknownsById: TaggedField[] = [];
  let prevUnknownId = 0;
  for (let i = 0; i < message.unknowns.length; i++) {
    const u = message.unknowns[i]!;
    if (knownIds.has(u.id)) {
      throw new IsoformError("IdOrder", `retained unknown id ${u.id} collides with known field`);
    }
    if (u.id <= prevUnknownId) {
      throw new IsoformError("IdOrder", `retained unknown id ${u.id} not strictly ascending`);
    }
    prevUnknownId = u.id;
    unknownsById.push(u);
  }

  // Reject any unexpected field key in `message.fields`.
  for (const id of message.fields.keys()) {
    if (!knownIds.has(id)) {
      throw new IsoformError("UnknownField", `unknown field id ${id} in message`);
    }
  }

  const writer = new TaggedWriter();
  let fi = 0;
  let ui = 0;
  let recordCount = 0;

  while (fi < msg.fields.length || ui < unknownsById.length) {
    const nextKnownId = fi < msg.fields.length ? msg.fields[fi]!.id : Infinity;
    const nextUnknownId = ui < unknownsById.length ? unknownsById[ui]!.id : Infinity;

    if (nextUnknownId < nextKnownId) {
      if (recordCount >= budgets.maxFields) {
        throw new IsoformError("BudgetFields", "encoded field count exceeds maxFields");
      }
      const u = unknownsById[ui++]!;
      writer.rawRecord(u.id, u.raw);
      recordCount++;
      continue;
    }

    const f = msg.fields[fi++]!;
    const val = message.fields.get(f.id);
    if (val === undefined) {
      if (!f.optional) {
        throw new IsoformError("RequiredMissing", `missing required field ${f.id}`);
      }
      continue;
    }
    if (recordCount >= budgets.maxFields) {
      throw new IsoformError("BudgetFields", "encoded field count exceeds maxFields");
    }

    if (f.kind === FieldKind.FIXED) {
      if (!(val instanceof Uint8Array)) {
        throw new IsoformError("InvalidArgument", `field ${f.id} expects Uint8Array`);
      }
      if (val.byteLength !== f.width!) {
        throw new IsoformError("BadWidth", `field ${f.id} expects width ${f.width}`);
      }
      writer.fixed(f.id, val);
    } else if (f.kind === FieldKind.BLOB) {
      if (f.messageRef !== undefined) {
        if (val instanceof Uint8Array || Array.isArray(val)) {
          throw new IsoformError("InvalidArgument", `field ${f.id} expects DecodedMessage`);
        }
        if (depth >= budgets.maxDepth) {
          throw new IsoformError("BudgetDepth", "message nesting exceeds maxDepth");
        }
        const nested = encodeTaggedRec(schema, f.messageRef, val as DecodedMessage, budgets, depth + 1);
        writer.blob(f.id, f.lenHint!, nested);
      } else {
        if (!(val instanceof Uint8Array)) {
          throw new IsoformError("InvalidArgument", `field ${f.id} expects Uint8Array`);
        }
        writer.blob(f.id, f.lenHint!, val);
      }
    } else {
      if (!Array.isArray(val)) {
        throw new IsoformError("InvalidArgument", `repetition field ${f.id} expects array`);
      }
      if (BigInt(val.length) > maxCount) {
        throw new IsoformError("BudgetCount", "repetition count exceeds maxCount");
      }
      const ew = f.elementWidth!;
      const bw = new ByteWriter();
      if (!f.elementIsBlob) {
        for (let i = 0; i < val.length; i++) {
          const elem = val[i];
          if (!(elem instanceof Uint8Array) || elem.byteLength !== ew) {
            throw new IsoformError("BadWidth", `fixed element expects width ${ew}`);
          }
          if (f.elementPacking === ElementPacking.NONE) {
            bw.writeBytes(elem);
          } else {
            const word = readLeBigInt(elem, 0, ew);
            const packed =
              f.elementPacking === ElementPacking.VARINT ? word : zigzagEncode(word, ew);
            bw.writeVarint(packed);
          }
        }
      } else if (f.elementMessageRef !== undefined) {
        for (let i = 0; i < val.length; i++) {
          const elem = val[i];
          if (elem instanceof Uint8Array || Array.isArray(elem)) {
            throw new IsoformError("InvalidArgument", "message element expects DecodedMessage");
          }
          if (depth >= budgets.maxDepth) {
            throw new IsoformError("BudgetDepth", "message nesting exceeds maxDepth");
          }
          const nested = encodeTaggedRec(
            schema,
            f.elementMessageRef,
            elem as DecodedMessage,
            budgets,
            depth + 1,
          );
          const nlen = BigInt(nested.byteLength);
          if (!fitsWidth(nlen, ew)) {
            throw new IsoformError("PrefixOverflow", `element length ${nlen} exceeds ${ew}-byte limit`);
          }
          if (f.elementPacking === ElementPacking.VARINT) {
            bw.writeVarint(nlen);
          } else {
            bw.writeLeBigInt(ew, nlen);
          }
          bw.writeBytes(nested);
        }
      } else {
        for (let i = 0; i < val.length; i++) {
          const elem = val[i];
          if (!(elem instanceof Uint8Array)) {
            throw new IsoformError("InvalidArgument", "blob element expects Uint8Array");
          }
          const elen = BigInt(elem.byteLength);
          if (!fitsWidth(elen, ew)) {
            throw new IsoformError("PrefixOverflow", `element length ${elen} exceeds ${ew}-byte limit`);
          }
          if (f.elementPacking === ElementPacking.VARINT) {
            bw.writeVarint(elen);
          } else {
            bw.writeLeBigInt(ew, elen);
          }
          bw.writeBytes(elem);
        }
      }
      writer.blob(f.id, f.lenHint!, bw.toUint8Array());
    }
    recordCount++;
  }

  const out = writer.finish();
  if (out.byteLength > budgets.maxMessageSize) {
    throw new IsoformError("BudgetSize", "encoded message exceeds maxMessageSize");
  }
  return out;
}

/**
 * Checked canonical encode of a DecodedMessage under a Schema.
 */
export function encodeTagged(
  schema: Schema,
  typeIdx: number,
  message: DecodedMessage,
  budgets?: Budgets,
): Uint8Array {
  return encodeTaggedRec(schema, typeIdx, message, budgets ?? resolveBudgets(), 0);
}
