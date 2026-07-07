/**
 * Golden-vector generator for wire-format conformance.
 *
 * Generates the checked-in JSON corpora under tests/golden/ from the
 * TypeScript reference implementation. Both the TS test suite
 * (tests/unit/golden-vectors.test.ts) and the Zig implementation
 * (zig/src/core/golden.zig) verify against these vectors, pinning every
 * implementation to identical wire behavior.
 *
 * Regenerate with:  npx tsx tests/golden/generate.ts
 *
 * Vectors are deterministic — regeneration must be byte-identical unless
 * the wire format itself changes (which is a spec decision, recorded in
 * specs/protocol.md, and bumps PROTOCOL_VERSION).
 *
 * Scope (phase 1): frame headers and full frames with opaque payloads.
 * Canonical CBOR payload vectors are deferred to the encoder-hygiene work
 * (specs/roadmap.md §4) — the canonical encoder still has known round-trip
 * defects and pinning them now would freeze bugs.
 *
 * Also generates pixels.json (cross-implementation pixel-parity vectors,
 * see generate-pixels.ts and pixel-scenes.ts) as a side effect of import.
 */

import { writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { encodeHeader, encodeFrame } from '../../src/core/wire.js';
import { MessageType } from '../../src/core/types.js';
import './generate-pixels.js';
import './generate-payloads.js';

const OUT_DIR = dirname(fileURLToPath(import.meta.url));

function toHex(bytes: Uint8Array): string {
  return Array.from(bytes, (b) => b.toString(16).padStart(2, '0')).join('');
}

// ── Frame header vectors ───────────────────────────────────────────

interface HeaderVector {
  name: string;
  type: number;
  length: number;
  session: string; // hex string, u64
  seq: string; // hex string, u64
  hex: string; // expected 24-byte header
}

const headerCases: Array<{
  name: string;
  type: MessageType;
  length: number;
  session: bigint;
  seq: bigint;
}> = [
  { name: 'define-empty', type: MessageType.DEFINE, length: 0, session: 0n, seq: 0n },
  { name: 'tree-basic', type: MessageType.TREE, length: 256, session: 0x0102030405060708n, seq: 42n },
  { name: 'patch-seq', type: MessageType.PATCH, length: 12345, session: 0xdeadbeef12345678n, seq: 999n },
  { name: 'env-session-none', type: MessageType.ENV, length: 64, session: 0n, seq: 1n },
  { name: 'update-cell', type: MessageType.UPDATE, length: 17, session: 0x0186e17e5f3a0001n, seq: 7n },
  { name: 'subscribe-policy', type: MessageType.SUBSCRIBE, length: 33, session: 0x0186e17e5f3a0001n, seq: 8n },
  { name: 'error-report', type: MessageType.ERROR, length: 5, session: 0x0186e17e5f3a0001n, seq: 9n },
  {
    name: 'max-values',
    type: MessageType.SCHEMA,
    length: 0xffffffff,
    session: 0xffffffffffffffffn,
    seq: 0xffffffffffffffffn,
  },
];

const headerVectors: HeaderVector[] = headerCases.map((c) => ({
  name: c.name,
  type: c.type,
  length: c.length,
  session: '0x' + c.session.toString(16),
  seq: '0x' + c.seq.toString(16),
  hex: toHex(encodeHeader(c.type, c.length, c.session, c.seq)),
}));

// ── Full frame vectors (header + opaque payload bytes) ─────────────

interface FrameVector {
  name: string;
  type: number;
  session: string;
  seq: string;
  payload_hex: string;
  frame_hex: string;
}

const utf8 = new TextEncoder();

const frameCases: Array<{
  name: string;
  type: MessageType;
  session: bigint;
  seq: bigint;
  payload: Uint8Array;
}> = [
  {
    name: 'define-hello',
    type: MessageType.DEFINE,
    session: 0n,
    seq: 0n,
    payload: utf8.encode('hello viewport'),
  },
  {
    name: 'env-empty-payload',
    type: MessageType.ENV,
    session: 0x0102030405060708n,
    seq: 1n,
    payload: new Uint8Array(0),
  },
  {
    name: 'update-binary',
    type: MessageType.UPDATE,
    session: 0x0186e17e5f3a0001n,
    seq: 7n,
    payload: new Uint8Array([0x00, 0x01, 0x7f, 0x80, 0xfe, 0xff]),
  },
];

const frameVectors: FrameVector[] = frameCases.map((c) => ({
  name: c.name,
  type: c.type,
  session: '0x' + c.session.toString(16),
  seq: '0x' + c.seq.toString(16),
  payload_hex: toHex(c.payload),
  frame_hex: toHex(encodeFrame(c.type, c.payload, c.session, c.seq)),
}));

// ── Write corpora ──────────────────────────────────────────────────

function writeCorpus(file: string, description: string, vectors: unknown[]): void {
  const path = join(OUT_DIR, file);
  writeFileSync(path, JSON.stringify({ description, vectors }, null, 2) + '\n');
  console.log(`wrote ${path} (${vectors.length} vectors)`);
}

writeCorpus(
  'frame-headers.json',
  'Viewport wire-format v2 frame headers: 24 bytes = magic(2 BE) version(1) type(1) length(4 LE) session(8 LE) seq(8 LE). See specs/protocol.md.',
  headerVectors,
);

writeCorpus(
  'frames.json',
  'Viewport wire-format v2 full frames: 24-byte header + opaque payload bytes. Payloads are arbitrary bytes, not CBOR — canonical payload vectors come with the encoder-hygiene work.',
  frameVectors,
);
