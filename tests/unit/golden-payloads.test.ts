/**
 * Golden-vector conformance for the canonical CBOR payload encoding
 * (src/protocol/encoding.ts). Extends golden-vectors.test.ts's frame-level
 * corpus to payload bytes, now that the encoder's round-trip defects are
 * fixed (encoder-hygiene work, specs/roadmap.md §4/§8.2 item 5).
 *
 * Two things are verified per vector:
 *   - encode(message) produces the pinned `cbor` bytes exactly
 *   - decode(cbor) deep-equals the pinned `message` exactly
 *
 * If this test fails, either the canonical encoding changed intentionally
 * (record the decision in specs/protocol.md and regenerate with
 * `npx tsx tests/golden/generate.ts`) or a regression broke wire
 * compatibility with the Zig implementation that consumes this same corpus.
 */

import { describe, it, expect } from 'vitest';
import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { encode as cborEncode } from 'cborg';
import { createCanonicalBackend } from '../../src/protocol/encoding.js';
import { MessageType } from '../../src/core/types.js';
import type { ProtocolMessage } from '../../src/core/types.js';

const GOLDEN_DIR = join(dirname(fileURLToPath(import.meta.url)), '../golden');

interface PayloadVector {
  name: string;
  message: ProtocolMessage;
  cbor: string;
}

function loadVectors(): PayloadVector[] {
  const raw = JSON.parse(readFileSync(join(GOLDEN_DIR, 'payloads.json'), 'utf8'));
  return raw.vectors as PayloadVector[];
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

const backend = createCanonicalBackend();

describe('golden canonical CBOR payloads', () => {
  const vectors = loadVectors();

  it('has vectors', () => {
    expect(vectors.length).toBeGreaterThan(0);
  });

  for (const v of vectors) {
    it(`encodes ${v.name}`, () => {
      expect(toHex(backend.encode(v.message))).toBe(v.cbor);
    });

    it(`decodes ${v.name}`, () => {
      expect(backend.decode(fromHex(v.cbor))).toEqual(v.message);
    });
  }

  it('covers RUNS (NodeKey 53)', () => {
    expect(vectors.some((v) => v.name === 'tree-runs-only')).toBe(true);
  });

  it('covers ENV with integer keys', () => {
    expect(vectors.some((v) => v.name.startsWith('env-'))).toBe(true);
  });
});

describe('canonical encoder — full message-type round-trip (deep-equal)', () => {
  // Beyond the pinned golden vectors: every ProtocolMessage variant
  // (including ERROR/UPDATE/SUBSCRIBE) must round-trip exactly. These
  // cases specifically probe the fixed defects: Map-vs-object at every
  // nesting depth, EnvKey coverage, structural-key safety, and the
  // opcode/MessageType collision (REGION used to decode as ENV).

  function roundTrip(message: ProtocolMessage): void {
    const encoded = backend.encode(message);
    const decoded = backend.decode(encoded);
    expect(decoded).toEqual(message);
  }

  it('DEFINE — style slot with nested object value', () => {
    roundTrip({
      type: MessageType.DEFINE,
      slot: 5,
      value: { kind: 'style', color: '#e0e0e0', weight: 'bold', nested: { a: 1, b: [1, 2] } } as any,
    });
  });

  it('TREE — deep nesting with border/shadow/padding Maps must decode as objects', () => {
    roundTrip({
      type: MessageType.TREE,
      root: {
        id: 1,
        type: 'box',
        props: {
          border: { width: 2, color: '#000', style: 'dashed' },
          shadow: { x: 1, y: 1, blur: 4, color: '#0008' },
          padding: [1, 2],
          margin: 3,
        },
        children: [
          {
            id: 2,
            type: 'box',
            props: {
              border: { width: 1, color: 0x10, style: 'solid' },
            },
            children: [{ id: 3, type: 'text', props: { content: 'leaf' } }],
          },
        ],
      },
    });
  });

  it('PATCH — set + all structural ops in one message', () => {
    roundTrip({
      type: MessageType.PATCH,
      ops: [
        { target: 1, set: { border: { width: 1, color: '#fff', style: 'solid' } } },
        { target: 2, childrenInsert: { index: 0, node: { id: 9, type: 'text', props: { content: 'x' } } } },
        { target: 3, childrenRemove: { index: 1 } },
        { target: 4, childrenMove: { from: 0, to: 2 } },
        { target: 5, remove: true },
        { target: 6, replace: { id: 6, type: 'text', props: {} }, transition: 7 },
      ],
    });
  });

  it('DATA — dict row with nested value', () => {
    roundTrip({
      type: MessageType.DATA,
      schema: 5,
      row: { a: 1, b: { c: 2 } },
    });
  });

  it('DATA — positional row', () => {
    roundTrip({ type: MessageType.DATA, row: [1, 2, 3] });
  });

  it('SCHEMA — columns round trip', () => {
    roundTrip({
      type: MessageType.SCHEMA,
      slot: 20,
      columns: [{ id: 0, name: 'x', type: 'string' }],
    });
  });

  it('ENV — every field populated', () => {
    roundTrip({
      type: MessageType.ENV,
      env: {
        viewportVersion: 2,
        sizeUnit: 'cell',
        displayWidth: 120,
        displayHeight: 40,
        pixelDensity: 1,
        physicalWidthMm: 300,
        physicalHeightMm: 150,
        gpu: false,
        gpuApi: undefined,
        colorDepth: 8,
        videoDecode: ['av1'],
        remote: true,
        latencyMs: 30,
      } as any,
    });
  });

  it('ENV — REGION does not leak through as ENV (opcode collision fixed)', () => {
    // REGION (MessageType 0x07) previously collided with the canonical
    // encoder's OP_ENV (7) via the old `default: return [msg.type, msg]`
    // fallback. REGION has no ProtocolMessage payload shape yet (see
    // core/types.ts), so this asserts the *other* half of the fix: a real
    // ENV message must still decode as ENV, never anything else, and the
    // MessageType numeric value (6) must not be confused with the opcode.
    const env = {
      type: MessageType.ENV,
      env: {
        viewportVersion: 2,
        displayWidth: 80,
        displayHeight: 24,
        pixelDensity: 1,
        gpu: false,
        colorDepth: 8,
        remote: false,
        latencyMs: 0,
      },
    } as ProtocolMessage;
    const decoded = backend.decode(backend.encode(env));
    expect(decoded.type).toBe(MessageType.ENV);
  });

  it('ERROR — full fields', () => {
    roundTrip({
      type: MessageType.ERROR,
      code: 'define_invalid',
      message: 'bad arity for opcode "if"',
      slot: 12,
      node: 3,
    });
  });

  it('ERROR — minimal (no slot/node)', () => {
    roundTrip({
      type: MessageType.ERROR,
      code: 'slot_reserved',
      message: 'app DEFINE into reserved range',
    });
  });

  it('UPDATE — multiple updates, nested attach and value', () => {
    roundTrip({
      type: MessageType.UPDATE,
      updates: [
        { slot: 1, value: { x: 1, y: 2 }, seq: 1, attach: { 2: 'a', 3: { nested: true } } },
        { slot: 2, value: 'plain', seq: 2 },
      ],
    });
  });

  it('SUBSCRIBE — full policy fields + unsubscribe', () => {
    roundTrip({
      type: MessageType.SUBSCRIBE,
      subscriptions: [
        { slot: 1, maxRateHz: 60, debounceMs: 10, coalesce: 'batch', attach: [2, 3] },
        { slot: 4 },
      ],
      unsubscribe: [5, 6],
    });
  });

  it('SUBSCRIBE — no subscriptions, only unsubscribe', () => {
    roundTrip({
      type: MessageType.SUBSCRIBE,
      subscriptions: [],
      unsubscribe: [1],
    });
  });

  it('RUNS (NodeKey 53) round trips through PATCH set as well as TREE', () => {
    roundTrip({
      type: MessageType.PATCH,
      ops: [
        {
          target: 1,
          set: {
            runs: [
              { text: 'a', color: '#f00' },
              { text: 'b', weight: 'light', italic: true },
            ],
          },
        },
      ],
    });
  });

  it('node props named id/type/children/textAlt do not corrupt structure', () => {
    // NodeProps is an open `[key: string]: unknown` bag; STRUCTURAL_PROP_NAMES
    // (prop-keys.ts) makes these four names unrepresentable as props by
    // construction — encodeNode skips them rather than clobbering the
    // structural NodeKey.ID/TYPE/CHILDREN/TEXT_ALT map slots.
    const message: ProtocolMessage = {
      type: MessageType.TREE,
      root: {
        id: 77,
        type: 'box',
        props: { id: 'should-not-clobber', type: 'should-not-clobber', children: 'should-not-clobber', textAlt: 'should-not-clobber', content: 'safe' } as any,
        children: [{ id: 78, type: 'text', props: { content: 'child' } }],
      },
    };
    const decoded = backend.decode(backend.encode(message)) as any;
    expect(decoded.root.id).toBe(77);
    expect(decoded.root.type).toBe('box');
    expect(decoded.root.children).toHaveLength(1);
    expect(decoded.root.children[0].id).toBe(78);
    expect(decoded.root.props.id).toBeUndefined();
    expect(decoded.root.props.type).toBeUndefined();
    expect(decoded.root.props.children).toBeUndefined();
    expect(decoded.root.props.textAlt).toBeUndefined();
    expect(decoded.root.props.content).toBe('safe');
  });

  it('unknown integer NodeKey survives decode and re-encode (passthrough)', () => {
    // Simulate a message from a newer peer carrying a NodeKey this build
    // doesn't recognize (append-only forward-compat, specs/protocol.md).
    const rawTuple = [3, new Map<number, unknown>([[0, 5], [1, 'box'], [777, { future: 'field' }]])];
    const rawBytes = cborEncode(rawTuple) as Uint8Array;

    const decoded = backend.decode(rawBytes) as any;
    expect(decoded.type).toBe(MessageType.TREE);
    expect(decoded.root.id).toBe(5);
    expect(decoded.root.props['$unknown:777']).toEqual({ future: 'field' });

    // Re-encoding must put the unrecognized field back at its original key.
    const reEncoded = backend.encode(decoded);
    const reDecoded = backend.decode(reEncoded) as any;
    expect(reDecoded.root.props['$unknown:777']).toEqual({ future: 'field' });
  });

  it('unrecognized string prop names (no NodeKey) are dropped on encode', () => {
    const message: ProtocolMessage = {
      type: MessageType.TREE,
      root: { id: 1, type: 'box', props: { totallyMadeUpProp: 'nope' } as any },
    };
    const decoded = backend.decode(backend.encode(message)) as any;
    expect(decoded.root.props.totallyMadeUpProp).toBeUndefined();
  });
});
