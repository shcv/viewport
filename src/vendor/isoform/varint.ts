/**
 * LEB128 minimal varints, little-endian integer helpers, strict UTF-8,
 * hex conversion, and bounded byte buffer builder.
 */

import { IsoformError } from "./errors.ts";

const U64_MAX = 0xffff_ffff_ffff_ffffn;
const TEXT_DECODER = new TextDecoder("utf-8", { fatal: true });
const TEXT_ENCODER = new TextEncoder();

// ---- Minimal LEB128 varints (spec/tagged.md §3) ---------------------------

export function varintLen(value: number | bigint): number {
  let v = typeof value === "bigint" ? value : BigInt(value);
  if (v < 0n || v > U64_MAX) {
    throw new IsoformError("VarintRange", "varint value out of u64 range");
  }
  let n = 1;
  while (v >= 0x80n) {
    v >>= 7n;
    n++;
  }
  return n;
}

export function encodeVarint(value: number | bigint): Uint8Array {
  const len = varintLen(value);
  const out = new Uint8Array(len);
  writeVarint(out, 0, value);
  return out;
}

export function writeVarint(out: Uint8Array, offset: number, value: number | bigint): number {
  let v = typeof value === "bigint" ? value : BigInt(value);
  if (v < 0n || v > U64_MAX) {
    throw new IsoformError("VarintRange", "varint value out of u64 range");
  }
  let pos = offset;
  while (true) {
    const byte = Number(v & 0x7fn);
    v >>= 7n;
    if (v === 0n) {
      out[pos++] = byte;
      return pos - offset;
    }
    out[pos++] = byte | 0x80;
  }
}

export interface VarintResult<T> {
  readonly value: T;
  readonly next: number;
}

/**
 * Decode a minimal u64 LEB128 varint (up to 10 bytes, 10th byte <= 0x01).
 */
export function decodeVarintU64(
  buf: Uint8Array,
  offset: number,
  end: number,
): VarintResult<bigint> {
  let acc = 0n;
  for (let i = 0; i < 10; i++) {
    const idx = offset + i;
    if (idx >= end) {
      throw new IsoformError("Truncated", "varint truncated before terminator");
    }
    const b = buf[idx]!;
    if (i === 9 && b > 0x01) {
      throw new IsoformError("VarintRange", "u64 varint exceeds 2^64 - 1");
    }
    if (i > 0 && b === 0x00) {
      throw new IsoformError("VarintNonMinimal", "non-minimal varint encoding");
    }
    acc |= BigInt(b & 0x7f) << BigInt(i * 7);
    if ((b & 0x80) === 0) {
      return { value: acc, next: idx + 1 };
    }
  }
  throw new IsoformError("VarintRange", "varint exceeds 10 bytes");
}

/**
 * Decode a minimal u32 field-header LEB128 varint (up to 5 bytes, 5th byte <= 0x0f).
 */
export function decodeVarintHeader(
  buf: Uint8Array,
  offset: number,
  end: number,
): VarintResult<number> {
  let acc = 0;
  for (let i = 0; i < 5; i++) {
    const idx = offset + i;
    if (idx >= end) {
      throw new IsoformError("Truncated", "field header varint truncated");
    }
    const b = buf[idx]!;
    if (i === 4 && b > 0x0f) {
      throw new IsoformError("VarintRange", "field header varint exceeds 2^32 - 1");
    }
    if (i > 0 && b === 0x00) {
      throw new IsoformError("VarintNonMinimal", "non-minimal field header varint");
    }
    acc = (acc | ((b & 0x7f) << (i * 7))) >>> 0;
    if ((b & 0x80) === 0) {
      return { value: acc, next: idx + 1 };
    }
  }
  throw new IsoformError("VarintRange", "field header varint exceeds 5 bytes");
}

// ---- Little-endian integer helpers ----------------------------------------

export function readU16Le(buf: Uint8Array, offset: number): number {
  return buf[offset]! | (buf[offset + 1]! << 8);
}

export function readU32Le(buf: Uint8Array, offset: number): number {
  return (
    (buf[offset]! |
      (buf[offset + 1]! << 8) |
      (buf[offset + 2]! << 16) |
      (buf[offset + 3]! << 24)) >>>
    0
  );
}

export function readU64Le(buf: Uint8Array, offset: number): bigint {
  const lo = BigInt(readU32Le(buf, offset));
  const hi = BigInt(readU32Le(buf, offset + 4));
  return lo | (hi << 32n);
}

export function readLeBigInt(buf: Uint8Array, offset: number, width: number): bigint {
  let acc = 0n;
  for (let i = 0; i < width; i++) {
    acc |= BigInt(buf[offset + i]!) << BigInt(i * 8);
  }
  return acc;
}

export function fitsWidth(value: bigint, width: number): boolean {
  if (value < 0n) return false;
  if (width >= 8) return value <= U64_MAX;
  return value < 1n << BigInt(width * 8);
}

/**
 * Reversible ZigZag encoding of a `width`-byte unsigned word (`width` in {2, 4, 8}).
 */
export function zigzagEncode(word: bigint, width: number): bigint {
  const bits = BigInt(width * 8);
  const mask = (1n << bits) - 1n;
  const sign = (word >> (bits - 1n)) & 1n;
  const negMask = sign !== 0n ? mask : 0n;
  return ((word << 1n) & mask) ^ negMask;
}

/**
 * Inverse of `zigzagEncode`: maps `0..2^(8*width)` back to the `width`-byte word.
 */
export function zigzagDecode(z: bigint, width: number): bigint {
  const bits = BigInt(width * 8);
  const mask = (1n << bits) - 1n;
  const negMask = (z & 1n) !== 0n ? mask : 0n;
  return (z >> 1n) ^ negMask;
}

export function writeLeBigInt(
  out: Uint8Array,
  offset: number,
  width: number,
  value: bigint,
): void {
  if (!fitsWidth(value, width)) {
    throw new IsoformError("PrefixOverflow", `value ${value} overflows ${width}-byte prefix`);
  }
  for (let i = 0; i < width; i++) {
    out[offset + i] = Number((value >> BigInt(i * 8)) & 0xffn);
  }
}

export function writeU16Le(out: Uint8Array, offset: number, value: number): void {
  out[offset] = value & 0xff;
  out[offset + 1] = (value >>> 8) & 0xff;
}

export function writeU32Le(out: Uint8Array, offset: number, value: number): void {
  out[offset] = value & 0xff;
  out[offset + 1] = (value >>> 8) & 0xff;
  out[offset + 2] = (value >>> 16) & 0xff;
  out[offset + 3] = (value >>> 24) & 0xff;
}

// ---- UTF-8 & byte helpers -------------------------------------------------

export function decodeUtf8Strict(bytes: Uint8Array): string {
  try {
    return TEXT_DECODER.decode(bytes);
  } catch {
    throw new IsoformError("BadUtf8", "invalid UTF-8 byte sequence");
  }
}

export function isValidUtf8(bytes: Uint8Array): boolean {
  try {
    TEXT_DECODER.decode(bytes);
    return true;
  } catch {
    return false;
  }
}

export function encodeUtf8(str: string): Uint8Array {
  return TEXT_ENCODER.encode(str);
}

export function bytesEqual(a: Uint8Array, b: Uint8Array): boolean {
  if (a.byteLength !== b.byteLength) return false;
  for (let i = 0; i < a.byteLength; i++) {
    if (a[i] !== b[i]) return false;
  }
  return true;
}

export function compareBytes(a: Uint8Array, b: Uint8Array): number {
  const n = Math.min(a.byteLength, b.byteLength);
  for (let i = 0; i < n; i++) {
    const diff = a[i]! - b[i]!;
    if (diff !== 0) return diff;
  }
  return a.byteLength - b.byteLength;
}

export function concatBytes(parts: readonly Uint8Array[]): Uint8Array {
  let total = 0;
  for (let i = 0; i < parts.length; i++) {
    total += parts[i]!.byteLength;
  }
  const out = new Uint8Array(total);
  let pos = 0;
  for (let i = 0; i < parts.length; i++) {
    const p = parts[i]!;
    out.set(p, pos);
    pos += p.byteLength;
  }
  return out;
}

const HEX_DIGITS = "0123456789abcdef";

export function bytesToHex(bytes: Uint8Array): string {
  let out = "";
  for (let i = 0; i < bytes.byteLength; i++) {
    const b = bytes[i]!;
    out += HEX_DIGITS[b >>> 4]! + HEX_DIGITS[b & 0x0f]!;
  }
  return out;
}

function hexNibble(code: number): number {
  if (code >= 0x30 && code <= 0x39) return code - 0x30;
  if (code >= 0x61 && code <= 0x66) return code - 0x61 + 10;
  if (code >= 0x41 && code <= 0x46) return code - 0x41 + 10;
  return -1;
}

export function hexToBytes(hex: string): Uint8Array | null {
  if (hex.length % 2 !== 0) return null;
  const out = new Uint8Array(hex.length / 2);
  for (let i = 0; i < out.byteLength; i++) {
    const hi = hexNibble(hex.charCodeAt(i * 2));
    const lo = hexNibble(hex.charCodeAt(i * 2 + 1));
    if (hi < 0 || lo < 0) return null;
    out[i] = (hi << 4) | lo;
  }
  return out;
}

// ---- Bounded growable byte buffer -----------------------------------------

export class ByteWriter {
  private buf: Uint8Array;
  private pos: number;
  private readonly limit: number | null;

  constructor(initialCapacity = 64, limit: number | null = null) {
    if (limit !== null && initialCapacity > limit) {
      initialCapacity = Math.max(0, limit);
    }
    this.buf = new Uint8Array(initialCapacity);
    this.pos = 0;
    this.limit = limit;
  }

  get length(): number {
    return this.pos;
  }

  get raw(): Uint8Array {
    return this.buf;
  }

  private ensure(target: number): void {
    if (this.limit !== null && target > this.limit) {
      throw new IsoformError("BudgetSize", `buffer size ${target} exceeds maxMessageSize ${this.limit}`);
    }
    if (target <= this.buf.byteLength) return;
    let nextCap = this.buf.byteLength > 0 ? this.buf.byteLength : 64;
    while (nextCap < target) {
      nextCap = nextCap * 2;
    }
    if (this.limit !== null && nextCap > this.limit) {
      nextCap = this.limit;
    }
    const next = new Uint8Array(nextCap);
    next.set(this.buf.subarray(0, this.pos));
    this.buf = next;
  }

  growZero(target: number): void {
    if (target < this.pos) {
      throw new IsoformError("InvalidArgument", "cannot shrink ByteWriter");
    }
    this.ensure(target);
    if (target > this.pos) {
      this.buf.fill(0, this.pos, target);
      this.pos = target;
    }
  }

  /** Shift bytes in [from, length) forward by `delta` bytes, leaving a gap to overwrite. */
  shiftRight(from: number, delta: number): void {
    if (delta <= 0) return;
    const target = this.pos + delta;
    if (!Number.isSafeInteger(target)) {
      throw new IsoformError("Overflow", "buffer length overflow");
    }
    this.ensure(target);
    this.buf.copyWithin(from + delta, from, this.pos);
    this.pos = target;
  }

  writeBytes(bytes: Uint8Array): void {
    const target = this.pos + bytes.byteLength;
    if (!Number.isSafeInteger(target)) {
      throw new IsoformError("Overflow", "buffer length overflow");
    }
    this.ensure(target);
    this.buf.set(bytes, this.pos);
    this.pos = target;
  }

  writeByte(b: number): void {
    const target = this.pos + 1;
    this.ensure(target);
    this.buf[this.pos++] = b & 0xff;
  }

  writeVarint(value: number | bigint): void {
    const n = varintLen(value);
    const target = this.pos + n;
    this.ensure(target);
    writeVarint(this.buf, this.pos, value);
    this.pos = target;
  }

  writeU16Le(value: number): void {
    const target = this.pos + 2;
    this.ensure(target);
    writeU16Le(this.buf, this.pos, value);
    this.pos = target;
  }

  writeU32Le(value: number): void {
    const target = this.pos + 4;
    this.ensure(target);
    writeU32Le(this.buf, this.pos, value);
    this.pos = target;
  }

  writeLeBigInt(width: number, value: bigint): void {
    if (!fitsWidth(value, width)) {
      throw new IsoformError("PrefixOverflow", `value ${value} overflows ${width}-byte prefix`);
    }
    const target = this.pos + width;
    this.ensure(target);
    writeLeBigInt(this.buf, this.pos, width, value);
    this.pos = target;
  }

  toUint8Array(): Uint8Array {
    return this.buf.slice(0, this.pos);
  }

  reset(): void {
    this.pos = 0;
  }
}
