/**
 * Self-contained pure-TypeScript unkeyed BLAKE3-256 (per official BLAKE3 spec).
 */

const IV = new Uint32Array([
  0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
  0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
]);

const MSG_PERM = new Uint8Array([
  2, 6, 3, 10, 7, 0, 4, 13, 1, 11, 12, 5, 9, 14, 15, 8,
]);

const CHUNK_START = 1 << 0;
const CHUNK_END = 1 << 1;
const PARENT = 1 << 2;
const ROOT = 1 << 3;

function rotr32(x: number, n: number): number {
  return ((x >>> n) | (x << (32 - n))) >>> 0;
}

function g(
  s: Uint32Array,
  a: number,
  b: number,
  c: number,
  d: number,
  mx: number,
  my: number,
): void {
  s[a] = (s[a]! + s[b]! + mx) >>> 0;
  s[d] = rotr32(s[d]! ^ s[a]!, 16);
  s[c] = (s[c]! + s[d]!) >>> 0;
  s[b] = rotr32(s[b]! ^ s[c]!, 12);
  s[a] = (s[a]! + s[b]! + my) >>> 0;
  s[d] = rotr32(s[d]! ^ s[a]!, 8);
  s[c] = (s[c]! + s[d]!) >>> 0;
  s[b] = rotr32(s[b]! ^ s[c]!, 7);
}

function compress(
  cv: Uint32Array,
  block: Uint8Array,
  blockOffset: number,
  blockLen: number,
  counter: bigint,
  flags: number,
): Uint32Array {
  const m = new Uint32Array(16);
  for (let i = 0; i < 16; i++) {
    const o = blockOffset + i * 4;
    m[i] =
      (block[o]! |
        (block[o + 1]! << 8) |
        (block[o + 2]! << 16) |
        (block[o + 3]! << 24)) >>>
      0;
  }

  const s = new Uint32Array(16);
  s.set(cv, 0);
  s[8] = IV[0]!;
  s[9] = IV[1]!;
  s[10] = IV[2]!;
  s[11] = IV[3]!;
  s[12] = Number(counter & 0xffff_ffffn);
  s[13] = Number((counter >> 32n) & 0xffff_ffffn);
  s[14] = blockLen >>> 0;
  s[15] = flags >>> 0;

  const perm = new Uint32Array(16);
  for (let r = 0; r < 7; r++) {
    g(s, 0, 4, 8, 12, m[0]!, m[1]!);
    g(s, 1, 5, 9, 13, m[2]!, m[3]!);
    g(s, 2, 6, 10, 14, m[4]!, m[5]!);
    g(s, 3, 7, 11, 15, m[6]!, m[7]!);
    g(s, 0, 5, 10, 15, m[8]!, m[9]!);
    g(s, 1, 6, 11, 12, m[10]!, m[11]!);
    g(s, 2, 7, 8, 13, m[12]!, m[13]!);
    g(s, 3, 4, 9, 14, m[14]!, m[15]!);
    if (r < 6) {
      for (let i = 0; i < 16; i++) {
        perm[i] = m[MSG_PERM[i]!]!;
      }
      m.set(perm);
    }
  }

  for (let i = 0; i < 8; i++) {
    s[i] = (s[i]! ^ s[i + 8]!) >>> 0;
    s[i + 8] = (s[i + 8]! ^ cv[i]!) >>> 0;
  }
  return s;
}

interface OutputNode {
  cv: Uint32Array;
  block: Uint8Array;
  blockLen: number;
  counter: bigint;
  flags: number;
}

function outputCv(o: OutputNode): Uint32Array {
  return compress(o.cv, o.block, 0, o.blockLen, o.counter, o.flags).slice(0, 8);
}

function parentOutput(left: Uint32Array, right: Uint32Array): OutputNode {
  const block = new Uint8Array(64);
  for (let i = 0; i < 8; i++) {
    const l = left[i]!;
    const r = right[i]!;
    block[i * 4] = l & 0xff;
    block[i * 4 + 1] = (l >>> 8) & 0xff;
    block[i * 4 + 2] = (l >>> 16) & 0xff;
    block[i * 4 + 3] = (l >>> 24) & 0xff;
    block[(i + 8) * 4] = r & 0xff;
    block[(i + 8) * 4 + 1] = (r >>> 8) & 0xff;
    block[(i + 8) * 4 + 2] = (r >>> 16) & 0xff;
    block[(i + 8) * 4 + 3] = (r >>> 24) & 0xff;
  }
  return {
    cv: IV.slice(),
    block,
    blockLen: 64,
    counter: 0n,
    flags: PARENT,
  };
}

function hashChunk(
  data: Uint8Array,
  offset: number,
  len: number,
  counter: bigint,
): OutputNode {
  let cv: Uint32Array = IV.slice();
  let pos = 0;
  let blocks = 0;
  while (len - pos > 64) {
    const flags = blocks === 0 ? CHUNK_START : 0;
    cv = compress(cv, data, offset + pos, 64, counter, flags).slice(0, 8);
    pos += 64;
    blocks++;
  }
  const block = new Uint8Array(64);
  const rem = len - pos;
  if (rem > 0) {
    block.set(data.subarray(offset + pos, offset + pos + rem), 0);
  }
  const flags = (blocks === 0 ? CHUNK_START : 0) | CHUNK_END;
  return { cv, block, blockLen: rem, counter, flags };
}

/**
 * Compute the default 32-byte unkeyed BLAKE3-256 digest of `data`.
 */
export function blake3_256(data: Uint8Array): Uint8Array {
  const stack: Uint32Array[] = [];
  let totalChunks = 0n;
  let pos = 0;
  const len = data.byteLength;

  while (len - pos > 1024) {
    let newCv = outputCv(hashChunk(data, pos, 1024, totalChunks));
    totalChunks += 1n;
    let t = totalChunks;
    while ((t & 1n) === 0n) {
      const left = stack.pop()!;
      newCv = outputCv(parentOutput(left, newCv));
      t >>= 1n;
    }
    stack.push(newCv);
    pos += 1024;
  }

  let root = hashChunk(data, pos, len - pos, totalChunks);
  while (stack.length > 0) {
    const right = outputCv(root);
    const left = stack.pop()!;
    root = parentOutput(left, right);
  }

  const words = compress(
    root.cv,
    root.block,
    0,
    root.blockLen,
    root.counter,
    root.flags | ROOT,
  );
  const out = new Uint8Array(32);
  for (let i = 0; i < 8; i++) {
    const w = words[i]!;
    out[i * 4] = w & 0xff;
    out[i * 4 + 1] = (w >>> 8) & 0xff;
    out[i * 4 + 2] = (w >>> 16) & 0xff;
    out[i * 4 + 3] = (w >>> 24) & 0xff;
  }
  return out;
}
