/**
 * Elements in Isoform's form, against the same messages as CBOR. Needs a
 * checkout of Isoform beside this one, or at ISOFORM_DIR.
 */
import { describe, it, expect } from 'vitest';
import { existsSync, readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { MessageType, type ProtocolMessage, type VNode } from '../../src/core/types.js';
import { createIsoformBackend, type ElementSchema, type IsoformRuntime } from '../../src/protocol/variants/isoform/index.js';
import { createCanonicalBackend } from '../../src/protocol/encoding.js';

const runtimePath = resolve(process.env.ISOFORM_DIR ?? '../isoform', 'ts/src/index.ts');
const present = existsSync(runtimePath);
const schema = JSON.parse(readFileSync('specs/schema/elements.json', 'utf8')) as ElementSchema;
const runtime = present ? ((await import(/* @vite-ignore */ runtimePath)) as IsoformRuntime) : (undefined as never);
const vectors = (JSON.parse(readFileSync('tests/golden/payloads.json', 'utf8')) as {
  vectors: { name: string; message: ProtocolMessage }[];
}).vectors.filter((v) => v.message.type === MessageType.TREE || v.message.type === MessageType.PATCH);

const golden: Record<string, string> = Object.fromEntries(
  JSON.parse(readFileSync('tests/golden/elements.json', 'utf8')).vectors.map((v: { name: string; isoform: string }) => [v.name, v.isoform]));

/** What a trip as f32 and without unregistered properties leaves. */
const rounded = (v: unknown): unknown =>
  typeof v === 'number' ? Math.fround(v)
    : Array.isArray(v) ? v.map(rounded)
      : v && typeof v === 'object' ? Object.fromEntries(Object.entries(v).map(([k, x]) => [k, rounded(x)])) : v;

describe.skipIf(!present)('isoform elements', () => {
  const pair = () => [createIsoformBackend(runtime, schema), createIsoformBackend(runtime, schema)] as const;

  it.each(vectors.map((v) => [v.name, v.message] as const))('carries %s', (name, message) => {
    const [source, viewer] = pair();
    const cbor = createCanonicalBackend();
    const back = viewer.decodeFrame(source.encodeFrame(message)).message;
    expect(Buffer.from(createIsoformBackend(runtime, schema).encode(message)).toString('hex')).toBe(golden[name]);
    expect(rounded(back)).toEqual(rounded(cbor.decode(cbor.encode(message))));
  });

  it('sends a look once, and starts over with a new tree', () => {
    const [source, viewer] = pair();
    const row = (id: number): VNode => ({ id, type: 'text', props: { content: `row ${id}`, size: 15, color: '#1c3650' } });
    const tree: ProtocolMessage = { type: MessageType.TREE, root: { id: 1, type: 'box', props: {}, children: [row(2), row(3)] } };
    const insert = (id: number): ProtocolMessage =>
      ({ type: MessageType.PATCH, ops: [{ target: 1, childrenInsert: { index: 0, node: row(id) } }] });
    const sizes = [tree, insert(4), tree, insert(5)].map((m) => {
      const frame = source.encodeFrame(m);
      expect(viewer.decodeFrame(frame).message).toEqual(m);
      return frame.length;
    });
    expect(sizes[2]).toBe(sizes[0]);
    expect(sizes[1]).toBeLessThan(24 + 45);
  });

  it('damaged frames are errors or messages, never anything worse', () => {
    const [source] = pair();
    const frames = vectors.map((v) => source.encodeFrame(v.message));
    let seed = 7;
    const random = (n: number) => (seed = (seed * 48271) % 0x7fffffff) % n;
    for (let i = 0; i < 5000; i++) {
      const frame = frames[random(frames.length)].slice();
      for (let k = random(3); k >= 0; k--) frame[24 + random(frame.length - 24)] = random(256);
      try {
        const { message } = createIsoformBackend(runtime, schema).decodeFrame(frame);
        expect([MessageType.TREE, MessageType.PATCH]).toContain(message.type);
      } catch (e) {
        expect(e).toBeInstanceOf(Error);
        expect((e as Error).message).not.toMatch(/undefined|not a function|call stack/i);
      }
    }
  });
});
