/**
 * The wire format (src/protocol/encoding.ts): the shared payloads of
 * tests/golden/payloads.json, which Zig is tested against too, and every kind
 * of message there and back.
 */

import { describe, it, expect } from 'vitest';
import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { TaggedWriter } from '../../src/vendor/isoform/tagged.js';
import { SCHEMA } from '../../src/protocol/schema.js';
import { createCanonicalBackend } from '../../src/protocol/encoding.js';
import { MessageType } from '../../src/core/types.js';
import type { ProtocolMessage, VNode } from '../../src/core/types.js';

const GOLDEN_DIR = join(dirname(fileURLToPath(import.meta.url)), '../golden');

interface PayloadVector {
  name: string;
  message: ProtocolMessage;
  payload: string;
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

const encode = (m: ProtocolMessage) => createCanonicalBackend().encode(m);
const decode = (b: Uint8Array, type: MessageType) => createCanonicalBackend().decode(b, type);

describe('golden payloads', () => {
  const vectors = loadVectors();

  it('has vectors', () => {
    expect(vectors.length).toBeGreaterThan(0);
  });

  for (const v of vectors) {
    it(`encodes ${v.name}`, () => {
      expect(toHex(encode(v.message))).toBe(v.payload);
    });

    it(`decodes ${v.name}`, () => {
      expect(decode(fromHex(v.payload), v.message.type)).toEqual(v.message);
    });
  }

  it('uses the schema in specs', () => {
    const strip = (k: string, v: unknown) => (['doc', 'unknown_policy', 'signed', 'open'].includes(k) ? undefined : v);
    const { messages, profile } = JSON.parse(readFileSync(join(GOLDEN_DIR, '../../specs/schema/viewport.json'), 'utf8'), strip);
    expect(SCHEMA.messages).toEqual(messages);
    expect(SCHEMA.profile.fields).toEqual(profile.fields);
    for (const [name, e] of Object.entries(SCHEMA.profile.enums)) expect(e.variants).toEqual(profile.enums[name].variants);
  });
});

describe('every kind of message, there and back', () => {
  function roundTrip(message: ProtocolMessage): void {
    expect(decode(encode(message), message.type)).toEqual(message);
  }

  it('DEFINE — style slot with nested object value', () => {
    roundTrip({
      type: MessageType.DEFINE,
      slot: 5,
      value: { kind: 'style', color: '#e0e0e0', weight: 700, nested: { a: 1, b: [1, 2] } } as any,
    });
  });

  it('TREE — deep nesting with border/shadow/padding Maps must decode as objects', () => {
    roundTrip({
      type: MessageType.TREE,
      root: {
        id: 1,
        type: 'box',
        props: {
          border: { width: 2, color: '#000' },
          shadow: { x: 1, y: 1, blur: 4, color: '#0008' },
          padding: [1, 2],
        },
        children: [
          {
            id: 2,
            type: 'box',
            props: {
              border: { width: 1, color: 0x10 },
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
        { target: 1, set: { border: { width: 1, color: '#fff' } } },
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

  it('runs round trip through PATCH set as well as TREE', () => {
    roundTrip({
      type: MessageType.PATCH,
      ops: [
        {
          target: 1,
          set: {
            runs: [
              { text: 'a', color: '#f00' },
              { text: 'b', weight: 300, italic: true },
            ],
          },
        },
      ],
    });
  });

  it('node props named id/type/children/textAlt do not corrupt structure', () => {
    const message: ProtocolMessage = {
      type: MessageType.TREE,
      root: {
        id: 77,
        type: 'box',
        props: { id: 'should-not-clobber', type: 'should-not-clobber', children: 'should-not-clobber', textAlt: 'should-not-clobber', content: 'safe' } as any,
        children: [{ id: 78, type: 'text', props: { content: 'child' } }],
      },
    };
    const decoded = decode(encode(message), message.type) as any;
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

  it('passes on fields and names that a newer version sends', () => {
    // Field 200 of a look, and a cursor and a role with no name here yet.
    const look = new TaggedWriter().fixed(4, new Uint8Array([0, 0, 128, 64])).fixed(33, Uint8Array.of(99)).blob(200, 0, Uint8Array.of(1, 2, 3)).finish();
    const own = new TaggedWriter().fixed(5, Uint8Array.of(250)).fixed(300, Uint8Array.of(7, 0)).finish();
    const bytes = new TaggedWriter()
      .beginList(1, 0, { kind: 'varint', maxWidth: 4 }).itemBlob(look).endList()
      .blob(2, 0, Uint8Array.of(10)).blob(3, 0, Uint8Array.of(0)).blob(4, 0, Uint8Array.of(1)).blob(5, 0, Uint8Array.of(0))
      .beginList(6, 0, { kind: 'varint', maxWidth: 4 }).itemBlob(own).endList()
      .finish();
    const message = decode(bytes, MessageType.TREE);
    const { props } = (message as { root: VNode }).root;
    expect(props.gap).toBe(4);
    expect(props.cursor).toBeUndefined();
    expect(encode(message)).toEqual(bytes);
    // Setting the property here replaces the value that was not understood.
    props.cursor = 'text';
    const again = decode(encode(message), MessageType.TREE) as { root: VNode };
    expect(again.root.props.cursor).toBe('text');
  });

  it('DEFINE — kinds other than cells', () => {
    roundTrip({ type: MessageType.DEFINE, slot: 5, value: { kind: 'color', value: '#fff' } as any });
  });

  it('data of any shape, with keys in their order', () => {
    const row = [2n ** 63n, 2n ** 64n - 1n, -(2n ** 63n), 2 ** 53, 0.1, NaN, Infinity, new Uint8Array([1, 2]), [[], {}], { z: 1, a: [null, { b: true }] }];
    roundTrip({ type: MessageType.DATA, row });
    const back = decode(encode({ type: MessageType.DATA, row: [{ z: 1, a: 2, m: 3 }] }), MessageType.DATA) as { row: unknown[] };
    expect(Object.keys(back.row[0] as object)).toEqual(['z', 'a', 'm']);
    expect(() => encode({ type: MessageType.DATA, row: [2n ** 64n] })).toThrow();
    const nested = (n: number): unknown => (n ? [nested(n - 1)] : 1);
    roundTrip({ type: MessageType.DATA, row: [nested(60)] });
    expect(() => encode({ type: MessageType.DATA, row: [nested(70)] })).toThrow('too deep');
  });

  it('refuses a required value that it does not know', () => {
    const column = new TaggedWriter().fixed(1, new Uint8Array(4)).blob(2, 0, Uint8Array.of(120)).fixed(3, Uint8Array.of(99)).finish();
    const schema = new TaggedWriter().fixed(1, Uint8Array.of(5, 0, 0, 0)).beginList(2, 0, { kind: 'varint', maxWidth: 4 }).itemBlob(column).endList().finish();
    expect(() => decode(schema, MessageType.SCHEMA)).toThrow('not known here');
  });

  it('after an update that it cannot read, waits for a tree', () => {
    const app = createCanonicalBackend();
    const viewer = createCanonicalBackend();
    const root = (id: number, gap: number): VNode => ({ id, type: 'box', props: { gap } });
    const tree = app.encode({ type: MessageType.TREE, root: root(1, 1) });
    const insert = (id: number) => app.encode({ type: MessageType.PATCH, ops: [{ target: 1, childrenInsert: { index: 0, node: root(id, id) } }] });
    viewer.decode(tree, MessageType.TREE);
    expect(() => viewer.decode(insert(2).subarray(0, -1), MessageType.PATCH)).toThrow();
    const good = insert(3);
    expect(() => viewer.decode(good, MessageType.PATCH)).toThrow('new tree is needed');
    viewer.decode(app.encode({ type: MessageType.TREE, root: root(1, 1) }), MessageType.TREE);
    viewer.decode(insert(2), MessageType.PATCH);
  });

  it('trees nest 256 deep at most', () => {
    const deep = (n: number): VNode => ({ id: n, type: 'box', props: {}, ...(n > 1 ? { children: [deep(n - 1)] } : {}) });
    roundTrip({ type: MessageType.TREE, root: deep(256) });
    expect(() => encode({ type: MessageType.TREE, root: deep(257) })).toThrow('too deep');
  });

  it('refuses a whole number written as a fraction', () => {
    const three = new TaggedWriter().fixed(4, new Uint8Array(new Float64Array([3]).buffer)).finish();
    const row = new TaggedWriter().beginList(2, 0, { kind: 'varint', maxWidth: 4 }).itemBlob(three).endList().finish();
    expect(() => decode(row, MessageType.DATA)).toThrow('integer');
  });

  it('properties without a field are dropped on encode', () => {
    const message: ProtocolMessage = {
      type: MessageType.TREE,
      root: { id: 1, type: 'box', props: { totallyMadeUpProp: 'nope' } as any },
    };
    const decoded = decode(encode(message), message.type) as any;
    expect(decoded.root.props.totallyMadeUpProp).toBeUndefined();
  });
});

describe('looks', () => {
  const row = (id: number): VNode => ({ id, type: 'text', props: { content: `row ${id}`, size: 15, color: '#1c3650' } });
  const tree: ProtocolMessage = { type: MessageType.TREE, root: { id: 1, type: 'box', props: {}, children: [row(2), row(3)] } };
  const insert = (node: VNode): ProtocolMessage => ({ type: MessageType.PATCH, ops: [{ target: 1, childrenInsert: { index: 0, node } }] });

  it('are sent once, and start over with a new tree', () => {
    const [app, viewer] = [createCanonicalBackend(), createCanonicalBackend()];
    const sizes = [tree, insert(row(4)), tree, insert(row(5))].map((m) => {
      const frame = app.encodeFrame(m);
      expect(viewer.decodeFrame(frame).message).toEqual(m);
      return frame.length;
    });
    expect(sizes[2]).toBe(sizes[0]);
    expect(sizes[1]).toBeLessThan(24 + 45);
  });

  it('a message that cannot be sent changes nothing', () => {
    const [app, viewer] = [createCanonicalBackend(), createCanonicalBackend()];
    viewer.decodeFrame(app.encodeFrame(tree));
    const bad: VNode = { id: 9, type: 'box', props: { gap: 3 }, children: [{ id: -1, type: 'box', props: {} }] };
    expect(() => app.encodeFrame(insert(bad))).toThrow();
    expect(() => app.encodeFrame({ type: MessageType.TREE, root: bad })).toThrow();
    for (const m of [insert({ id: 10, type: 'box', props: { gap: 5 } }), insert(row(11))]) expect(viewer.decodeFrame(app.encodeFrame(m)).message).toEqual(m);
  });
});

it('damaged frames are errors or messages, never anything worse', () => {
  const frames = loadVectors().map((v) => createCanonicalBackend().encodeFrame(v.message));
  let seed = 7;
  const random = (n: number) => (seed = (seed * 48271) % 0x7fffffff) % n;
  let refused = 0;
  for (let i = 0; i < 10_000; i++) {
    const frame = frames[random(frames.length)].slice();
    for (let k = random(3); k >= 0; k--) frame[24 + random(frame.length - 24)] = random(256);
    try {
      const { message } = createCanonicalBackend().decodeFrame(frame);
      expect(message.type).toBe(frame[3]);
    } catch (e) {
      refused++;
      expect((e as Error).message).not.toMatch(/undefined|not a function|call stack|BigInt|Cannot/i);
    }
  }
  expect(refused).toBeGreaterThan(3000);
});
