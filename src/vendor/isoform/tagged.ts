/**
 * Tagged wire format structural reader and checked canonical writer (spec/tagged.md).
 */

import { type Budgets, IsoformError, MAX_FIELD_ID, resolveBudgets } from "./errors.ts";
import {
  ByteWriter,
  decodeVarintHeader,
  decodeVarintU64,
  fitsWidth,
  readU16Le,
  readU32Le,
  varintLen,
  writeLeBigInt,
  writeU16Le,
  writeU32Le,
  writeVarint,
  zigzagEncode,
} from "./varint.ts";

export const WireHint = {
  FIX1: 0,
  FIX2: 1,
  FIX4: 2,
  FIX8: 3,
  LEN_VARINT: 4,
  LEN_U16: 5,
  LEN_U32: 6,
} as const;

export type WireHint = (typeof WireHint)[keyof typeof WireHint];

export const WIRE_HINT_NAMES: Record<WireHint, string> = {
  [WireHint.FIX1]: "FIX1",
  [WireHint.FIX2]: "FIX2",
  [WireHint.FIX4]: "FIX4",
  [WireHint.FIX8]: "FIX8",
  [WireHint.LEN_VARINT]: "LEN_VARINT",
  [WireHint.LEN_U16]: "LEN_U16",
  [WireHint.LEN_U32]: "LEN_U32",
};

export const LenEncoding = {
  VARINT: 0,
  U16: 1,
  U32: 2,
} as const;

export type LenEncoding = (typeof LenEncoding)[keyof typeof LenEncoding];

export function lenEncodingToHint(enc: LenEncoding): WireHint {
  if (enc === LenEncoding.VARINT) return WireHint.LEN_VARINT;
  if (enc === LenEncoding.U16) return WireHint.LEN_U16;
  return WireHint.LEN_U32;
}

export function fixedWidthToHint(width: number): WireHint {
  switch (width) {
    case 1:
      return WireHint.FIX1;
    case 2:
      return WireHint.FIX2;
    case 4:
      return WireHint.FIX4;
    case 8:
      return WireHint.FIX8;
    default:
      throw new IsoformError("BadWidth", `invalid fixed width ${width}`);
  }
}

export interface TaggedField {
  readonly id: number;
  readonly hint: WireHint;
  readonly payload: Uint8Array;
  /** Exact raw record bytes (header + optional length prefix + payload). */
  readonly raw: Uint8Array;
}

/**
 * Single-pass, allocation-free structural cursor over a tagged message.
 * Never recurses and never allocates proportionally to claimed lengths.
 */
export class TaggedReader {
  private readonly buf: Uint8Array;
  private readonly end: number;
  private readonly budgets: Budgets;
  private pos: number;
  private lastId: number;
  private fieldCount: number;

  constructor(buf: Uint8Array, budgets?: Budgets) {
    const resolved = budgets ?? resolveBudgets();
    if (buf.byteLength > resolved.maxMessageSize) {
      throw new IsoformError(
        "BudgetSize",
        `message length ${buf.byteLength} exceeds maxMessageSize ${resolved.maxMessageSize}`,
      );
    }
    this.buf = buf;
    this.end = buf.byteLength;
    this.budgets = resolved;
    this.pos = 0;
    this.lastId = 0;
    this.fieldCount = 0;
  }

  /**
   * Read the next structural record, or return null at exact extent.
   */
  next(): TaggedField | null {
    if (this.pos === this.end) {
      return null;
    }
    if (this.fieldCount >= this.budgets.maxFields) {
      throw new IsoformError(
        "BudgetFields",
        `field count exceeds maxFields ${this.budgets.maxFields}`,
      );
    }

    const recordStart = this.pos;
    const hdr = decodeVarintHeader(this.buf, this.pos, this.end);
    const id = hdr.value >>> 3;
    const hintBits = hdr.value & 7;

    if (id === 0) {
      throw new IsoformError("IdZero", "field ID 0 is forbidden");
    }
    if (id <= this.lastId) {
      throw new IsoformError("IdOrder", `field ID ${id} is not greater than previous ${this.lastId}`);
    }
    if (hintBits === 7) {
      throw new IsoformError("HintReserved", "wire hint 7 is reserved");
    }

    let cursor = hdr.next;
    let remaining = this.end - cursor;
    let payloadLen: bigint;

    switch (hintBits) {
      case WireHint.FIX1:
        payloadLen = 1n;
        break;
      case WireHint.FIX2:
        payloadLen = 2n;
        break;
      case WireHint.FIX4:
        payloadLen = 4n;
        break;
      case WireHint.FIX8:
        payloadLen = 8n;
        break;
      case WireHint.LEN_VARINT: {
        const lenRes = decodeVarintU64(this.buf, cursor, this.end);
        payloadLen = lenRes.value;
        cursor = lenRes.next;
        remaining = this.end - cursor;
        break;
      }
      case WireHint.LEN_U16:
        if (remaining < 2) {
          throw new IsoformError("Truncated", "LEN_U16 prefix truncated");
        }
        payloadLen = BigInt(readU16Le(this.buf, cursor));
        cursor += 2;
        remaining -= 2;
        break;
      case WireHint.LEN_U32:
        if (remaining < 4) {
          throw new IsoformError("Truncated", "LEN_U32 prefix truncated");
        }
        payloadLen = BigInt(readU32Le(this.buf, cursor));
        cursor += 4;
        remaining -= 4;
        break;
      default:
        throw new IsoformError("HintReserved", "wire hint 7 is reserved");
    }

    // Spec §4: compare claim against remaining extent without adding to cursor.
    if (payloadLen > BigInt(remaining)) {
      throw new IsoformError("Truncated", "payload extends past message extent");
    }

    const plen = Number(payloadLen);
    const recordEnd = cursor + plen;
    const payload = this.buf.subarray(cursor, recordEnd);
    const raw = this.buf.subarray(recordStart, recordEnd);

    this.pos = recordEnd;
    this.lastId = id;
    this.fieldCount++;

    return {
      id,
      hint: hintBits as WireHint,
      payload,
      raw,
    };
  }
}

/**
 * Validate and collect every structural record in a tagged message.
 * Throws IsoformError without returning partial results on malformed input.
 */
export function parseTaggedFields(bytes: Uint8Array, budgets?: Budgets): TaggedField[] {
  const reader = new TaggedReader(bytes, budgets);
  const fields: TaggedField[] = [];
  let field = reader.next();
  while (field !== null) {
    fields.push(field);
    field = reader.next();
  }
  return fields;
}

export type ListItemPrefix =
  | { readonly kind: "fixed"; readonly width: 1 | 2 | 4 | 8 }
  | { readonly kind: "varint"; readonly maxWidth: 2 | 4 | 8 }
  | { readonly kind: "none" };

type WriterFrame =
  | {
      readonly kind: "msg";
      readonly encoding: LenEncoding;
      readonly prefixPos: number;
      readonly bodyStart: number;
      lastId: number;
    }
  | {
      readonly kind: "list";
      readonly encoding: LenEncoding;
      readonly prefixPos: number;
      readonly bodyStart: number;
      readonly itemPrefix: ListItemPrefix;
    }
  | {
      readonly kind: "item";
      readonly itemPrefix: ListItemPrefix;
      readonly prefixPos: number;
      readonly bodyStart: number;
      lastId: number;
    };

/**
 * Canonical tagged wire writer enforcing field ID range, strictly ascending
 * IDs, exact fixed widths, and LEN_U16/LEN_U32 length caps.
 *
 * Supports in-place nested message encoding via `begin(id, encoding)` / `end()`
 * and in-place repetition encoding via `beginList()` / `beginItem()` /
 * `endItem()` / `endList()` (plus `itemBlob`, `itemFixed`, `itemVarint`,
 * `itemZigZag`) using an optimistic 1-byte reservation for varint lengths.
 */
export class TaggedWriter {
  private readonly out: ByteWriter;
  private lastId: number;
  private readonly frames: WriterFrame[];

  constructor(initialCapacity = 64) {
    this.out = new ByteWriter(initialCapacity);
    this.lastId = 0;
    this.frames = [];
  }

  private currentMessageLastId(): number {
    if (this.frames.length === 0) return this.lastId;
    const top = this.frames[this.frames.length - 1]!;
    if (top.kind === "list") {
      throw new IsoformError("InvalidArgument", "field write not permitted inside a list frame");
    }
    return top.lastId;
  }

  private setCurrentMessageLastId(id: number): void {
    if (this.frames.length === 0) {
      this.lastId = id;
    } else {
      const top = this.frames[this.frames.length - 1]!;
      if (top.kind === "list") {
        throw new IsoformError("InvalidArgument", "field write not permitted inside a list frame");
      }
      top.lastId = id;
    }
  }

  private currentListFrame(): Extract<WriterFrame, { readonly kind: "list" }> {
    const top = this.frames[this.frames.length - 1];
    if (!top || top.kind !== "list") {
      throw new IsoformError("InvalidArgument", "list item operation requires an open beginList() frame");
    }
    return top;
  }

  private writeHeader(id: number, hint: WireHint): void {
    if (!Number.isInteger(id) || id < 1 || id > MAX_FIELD_ID) {
      throw new IsoformError("IdOutOfRange", `field ID ${id} outside [1, ${MAX_FIELD_ID}]`);
    }
    const prev = this.currentMessageLastId();
    if (id <= prev) {
      throw new IsoformError("IdNotAscending", `field ID ${id} must exceed previous ${prev}`);
    }
    const header = ((id << 3) | hint) >>> 0;
    this.out.writeVarint(header);
    this.setCurrentMessageLastId(id);
  }

  private patchLength(encoding: LenEncoding, prefixPos: number, bodyStart: number): void {
    const len = this.out.length - bodyStart;
    if (encoding === LenEncoding.VARINT) {
      const need = varintLen(len);
      if (need > 1) {
        this.out.shiftRight(bodyStart, need - 1);
      }
      writeVarint(this.out.raw, prefixPos, len);
    } else if (encoding === LenEncoding.U16) {
      if (len > 0xffff) {
        throw new IsoformError("LengthTooLarge", `nested length ${len} exceeds LEN_U16 ceiling`);
      }
      writeU16Le(this.out.raw, prefixPos, len);
    } else {
      if (len > 0xffff_ffff) {
        throw new IsoformError("LengthTooLarge", `nested length ${len} exceeds LEN_U32 ceiling`);
      }
      writeU32Le(this.out.raw, prefixPos, len);
    }
  }

  fixed(id: number, bytes: Uint8Array): this {
    const hint = fixedWidthToHint(bytes.byteLength);
    this.writeHeader(id, hint);
    this.out.writeBytes(bytes);
    return this;
  }

  blob(id: number, encoding: LenEncoding, bytes: Uint8Array): this {
    const len = bytes.byteLength;
    if (encoding === LenEncoding.U16 && len > 0xffff) {
      throw new IsoformError("LengthTooLarge", `blob length ${len} exceeds LEN_U16 ceiling`);
    }
    if (encoding === LenEncoding.U32 && len > 0xffff_ffff) {
      throw new IsoformError("LengthTooLarge", `blob length ${len} exceeds LEN_U32 ceiling`);
    }
    const hint = lenEncodingToHint(encoding);
    this.writeHeader(id, hint);
    if (encoding === LenEncoding.VARINT) {
      this.out.writeVarint(len);
    } else if (encoding === LenEncoding.U16) {
      this.out.writeU16Le(len);
    } else {
      this.out.writeU32Le(len);
    }
    this.out.writeBytes(bytes);
    return this;
  }

  /**
   * Begin writing a nested tagged message (or blob) in place.
   * For `LenEncoding.VARINT`, reserves 1 byte optimistically; payloads <= 127
   * bytes patch in place with zero copy or shift.
   */
  begin(id: number, encoding: LenEncoding = LenEncoding.VARINT): this {
    const hint = lenEncodingToHint(encoding);
    this.writeHeader(id, hint);
    const prefixPos = this.out.length;
    const reserve = encoding === LenEncoding.VARINT ? 1 : encoding === LenEncoding.U16 ? 2 : 4;
    this.out.growZero(prefixPos + reserve);
    this.frames.push({
      kind: "msg",
      encoding,
      prefixPos,
      bodyStart: prefixPos + reserve,
      lastId: 0,
    });
    return this;
  }

  /**
   * Close the innermost frame opened by `begin()` and write its final length prefix.
   */
  end(): this {
    const frame = this.frames[this.frames.length - 1];
    if (!frame || frame.kind !== "msg") {
      throw new IsoformError("InvalidArgument", "end() called with no open begin() frame");
    }
    this.patchLength(frame.encoding, frame.prefixPos, frame.bodyStart);
    this.frames.pop();
    return this;
  }

  /**
   * Begin writing a repetition field payload in place.
   */
  beginList(
    id: number,
    encoding: LenEncoding = LenEncoding.VARINT,
    itemPrefix: ListItemPrefix = { kind: "none" },
  ): this {
    const hint = lenEncodingToHint(encoding);
    this.writeHeader(id, hint);
    const prefixPos = this.out.length;
    const reserve = encoding === LenEncoding.VARINT ? 1 : encoding === LenEncoding.U16 ? 2 : 4;
    this.out.growZero(prefixPos + reserve);
    this.frames.push({
      kind: "list",
      encoding,
      prefixPos,
      bodyStart: prefixPos + reserve,
      itemPrefix,
    });
    return this;
  }

  /**
   * Close the innermost frame opened by `beginList()`.
   */
  endList(): this {
    const frame = this.frames[this.frames.length - 1];
    if (!frame || frame.kind !== "list") {
      throw new IsoformError("InvalidArgument", "endList() called with no open beginList() frame");
    }
    this.patchLength(frame.encoding, frame.prefixPos, frame.bodyStart);
    this.frames.pop();
    return this;
  }

  /**
   * Begin writing one length-prefixed message item in place inside `beginList()`.
   */
  beginItem(): this {
    const list = this.currentListFrame();
    if (list.itemPrefix.kind === "none") {
      throw new IsoformError("InvalidArgument", "beginItem() requires a prefixed list frame");
    }
    const prefixPos = this.out.length;
    const reserve = list.itemPrefix.kind === "varint" ? 1 : list.itemPrefix.width;
    this.out.growZero(prefixPos + reserve);
    this.frames.push({
      kind: "item",
      itemPrefix: list.itemPrefix,
      prefixPos,
      bodyStart: prefixPos + reserve,
      lastId: 0,
    });
    return this;
  }

  /**
   * Close the innermost item opened by `beginItem()` and patch its length prefix.
   */
  endItem(): this {
    const frame = this.frames[this.frames.length - 1];
    if (!frame || frame.kind !== "item") {
      throw new IsoformError("InvalidArgument", "endItem() called with no open beginItem() frame");
    }
    const len = BigInt(this.out.length - frame.bodyStart);
    if (frame.itemPrefix.kind === "varint") {
      if (!fitsWidth(len, frame.itemPrefix.maxWidth)) {
        throw new IsoformError("LengthTooLarge", `item length ${len} exceeds ${frame.itemPrefix.maxWidth}-byte limit`);
      }
      const need = varintLen(len);
      if (need > 1) {
        this.out.shiftRight(frame.bodyStart, need - 1);
      }
      writeVarint(this.out.raw, frame.prefixPos, len);
    } else if (frame.itemPrefix.kind === "fixed") {
      if (!fitsWidth(len, frame.itemPrefix.width)) {
        throw new IsoformError("LengthTooLarge", `item length ${len} exceeds ${frame.itemPrefix.width}-byte prefix`);
      }
      writeLeBigInt(this.out.raw, frame.prefixPos, frame.itemPrefix.width, len);
    } else {
      throw new IsoformError("InvalidArgument", "invalid list item frame");
    }
    this.frames.pop();
    return this;
  }

  itemBlob(bytes: Uint8Array): this {
    const list = this.currentListFrame();
    const len = BigInt(bytes.byteLength);
    if (list.itemPrefix.kind === "varint") {
      if (!fitsWidth(len, list.itemPrefix.maxWidth)) {
        throw new IsoformError("LengthTooLarge", `item length ${len} exceeds ${list.itemPrefix.maxWidth}-byte limit`);
      }
      this.out.writeVarint(len);
    } else if (list.itemPrefix.kind === "fixed") {
      if (!fitsWidth(len, list.itemPrefix.width)) {
        throw new IsoformError("LengthTooLarge", `item length ${len} exceeds ${list.itemPrefix.width}-byte prefix`);
      }
      this.out.writeLeBigInt(list.itemPrefix.width, len);
    } else {
      throw new IsoformError("InvalidArgument", "itemBlob() requires a prefixed list frame");
    }
    this.out.writeBytes(bytes);
    return this;
  }

  itemFixed(bytes: Uint8Array): this {
    const list = this.currentListFrame();
    if (list.itemPrefix.kind !== "none") {
      throw new IsoformError("InvalidArgument", "itemFixed() requires an unprefixed list frame");
    }
    this.out.writeBytes(bytes);
    return this;
  }

  itemVarint(value: number | bigint, width: 2 | 4 | 8): this {
    const list = this.currentListFrame();
    if (list.itemPrefix.kind !== "none") {
      throw new IsoformError("InvalidArgument", "itemVarint() requires an unprefixed list frame");
    }
    const v = typeof value === "bigint" ? value : BigInt(value);
    if (!fitsWidth(v, width)) {
      throw new IsoformError("LengthTooLarge", `value ${v} exceeds ${width}-byte width`);
    }
    this.out.writeVarint(v);
    return this;
  }

  itemZigZag(word: number | bigint, width: 2 | 4 | 8): this {
    const list = this.currentListFrame();
    if (list.itemPrefix.kind !== "none") {
      throw new IsoformError("InvalidArgument", "itemZigZag() requires an unprefixed list frame");
    }
    const w = typeof word === "bigint" ? word : BigInt(word);
    if (!fitsWidth(w, width)) {
      throw new IsoformError("LengthTooLarge", `word ${w} exceeds ${width}-byte width`);
    }
    this.out.writeVarint(zigzagEncode(w, width));
    return this;
  }

  rawRecord(id: number, raw: Uint8Array): this {
    if (!Number.isInteger(id) || id < 1 || id > MAX_FIELD_ID) {
      throw new IsoformError("IdOutOfRange", `field ID ${id} outside [1, ${MAX_FIELD_ID}]`);
    }
    const prev = this.currentMessageLastId();
    if (id <= prev) {
      throw new IsoformError("IdNotAscending", `field ID ${id} must exceed previous ${prev}`);
    }
    this.out.writeBytes(raw);
    this.setCurrentMessageLastId(id);
    return this;
  }

  finish(): Uint8Array {
    if (this.frames.length !== 0) {
      throw new IsoformError("InvalidArgument", "finish() called with unclosed frame");
    }
    const bytes = this.out.toUint8Array();
    this.out.reset();
    this.lastId = 0;
    return bytes;
  }
}
