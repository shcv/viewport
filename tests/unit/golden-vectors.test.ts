/**
 * Golden-vector conformance: the TS implementation must reproduce the
 * checked-in wire-format vectors byte-for-byte.
 *
 * The corpora under tests/golden/ are the cross-implementation contract:
 * the Zig test (zig/src/core/golden.zig) verifies against the same files.
 * If this test fails, either the wire format changed intentionally
 * (record the decision in specs/protocol.md, bump PROTOCOL_VERSION, and
 * regenerate with `npx tsx tests/golden/generate.ts`) or a regression
 * broke wire compatibility.
 */

import { describe, it, expect } from 'vitest';
import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { encodeHeader, decodeHeader, encodeFrame, FrameReader, HEADER_SIZE } from '../../src/core/wire.js';

const GOLDEN_DIR = join(dirname(fileURLToPath(import.meta.url)), '../golden');

interface HeaderVector {
  name: string;
  type: number;
  length: number;
  session: string;
  seq: string;
  hex: string;
}

interface FrameVector {
  name: string;
  type: number;
  session: string;
  seq: string;
  payload_hex: string;
  frame_hex: string;
}

function loadVectors<T>(file: string): T[] {
  const raw = JSON.parse(readFileSync(join(GOLDEN_DIR, file), 'utf8'));
  return raw.vectors as T[];
}

function fromHex(hex: string): Uint8Array {
  const bytes = new Uint8Array(hex.length / 2);
  for (let i = 0; i < bytes.length; i++) {
    bytes[i] = parseInt(hex.slice(i * 2, i * 2 + 2), 16);
  }
  return bytes;
}

function toHex(bytes: Uint8Array): string {
  return Array.from(bytes, (b) => b.toString(16).padStart(2, '0')).join('');
}

describe('golden frame headers', () => {
  const vectors = loadVectors<HeaderVector>('frame-headers.json');

  it('has vectors', () => {
    expect(vectors.length).toBeGreaterThan(0);
  });

  for (const v of vectors) {
    it(`encodes ${v.name}`, () => {
      const header = encodeHeader(v.type, v.length, BigInt(v.session), BigInt(v.seq));
      expect(header.length).toBe(HEADER_SIZE);
      expect(toHex(header)).toBe(v.hex);
    });

    it(`decodes ${v.name}`, () => {
      const decoded = decodeHeader(fromHex(v.hex));
      expect(decoded).not.toBeNull();
      expect(decoded!.type).toBe(v.type);
      expect(decoded!.length).toBe(v.length);
      expect(decoded!.session).toBe(BigInt(v.session));
      expect(decoded!.seq).toBe(BigInt(v.seq));
    });
  }
});

describe('golden frames', () => {
  const vectors = loadVectors<FrameVector>('frames.json');

  for (const v of vectors) {
    it(`encodes ${v.name}`, () => {
      const frame = encodeFrame(v.type, fromHex(v.payload_hex), BigInt(v.session), BigInt(v.seq));
      expect(toHex(frame)).toBe(v.frame_hex);
    });

    it(`stream-parses ${v.name} split across reads`, () => {
      const frame = fromHex(v.frame_hex);
      const reader = new FrameReader();
      // Feed in two chunks split inside the header to exercise buffering
      const split = Math.min(5, frame.length);
      const first = reader.feed(frame.slice(0, split));
      expect(first.length).toBe(0);
      const rest = reader.feed(frame.slice(split));
      expect(rest.length).toBe(1);
      expect(rest[0].header.type).toBe(v.type);
      expect(toHex(rest[0].payload)).toBe(v.payload_hex);
      expect(reader.pendingBytes).toBe(0);
    });
  }
});
