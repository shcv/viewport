/**
 * Isoform elements against canonical CBOR: bytes, and time to encode and
 * decode. "Same shape" is CBOR with the same columns, shared looks and numbered
 * names, which tells the format's share of the difference from the schema's.
 * Run with `npx tsx tests/benchmarks/isoform.ts`; needs Isoform beside this
 * checkout, or at ISOFORM_DIR.
 */
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { deflateRawSync } from 'node:zlib';
import { encode as cbor } from 'cborg';
import { MessageType, type ProtocolBackend, type ProtocolMessage, type VNode } from '../../src/core/types.js';
import { createCanonicalBackend } from '../../src/protocol/encoding.js';
import { createIsoformBackend } from '../../src/protocol/variants/isoform/index.js';
import { ALL_APPS } from '../../src/test-apps/index.js';
import { createPage } from '../../src/automation/page.js';

const runtime = await import(resolve(process.env.ISOFORM_DIR ?? '../isoform', 'ts/src/index.ts'));
const schema = JSON.parse(readFileSync('specs/schema/elements.json', 'utf8'));
const isoform = () => createIsoformBackend(runtime, schema);

/** A table as an app would build it: 5 elements in a row, 4 looks. */
function row(i: number): VNode {
  const id = 10 + i * 5;
  const cell = (k: number, content: string, props = {}): VNode => ({
    id: id + k, type: 'text', props: { content, size: 15, color: 12, lineHeight: 1.3, textOverflow: 'ellipsis', flex: 1, ...props },
  });
  return {
    id, type: 'box',
    props: { direction: 'row', gap: 8, padding: [6, 12], align: 'center', background: 3, borderRadius: 6, border: { width: 1, color: 10 }, interactive: 'clickable', role: 'row', name: `Wall ${i}` },
    children: [cell(1, `Wall ${i}`, { weight: 600 }), cell(2, `${2400 + i} mm`, { textAlign: 'right' }), cell(3, 'Brick'), cell(4, 'Exterior')],
  };
}
const table = (n: number): ProtocolMessage => ({
  type: MessageType.TREE, root: { id: 1, type: 'scroll', props: { scrollTop: 0 }, children: Array.from({ length: n }, (_, i) => row(i)) },
});

const cases: [string, ProtocolMessage[]][] = Object.entries(ALL_APPS).map(([name, app]) => {
  const page = createPage(app as never);
  const root = page.viewer.getTree().root!;
  const strip = (n: { id: number; type: VNode['type']; props: VNode['props']; children: unknown[] }): VNode =>
    ({ id: n.id, type: n.type, props: n.props, children: n.children.map((c) => strip(c as never)) });
  const tree: ProtocolMessage = { type: MessageType.TREE, root: strip(root as never) };
  page.close();
  return [name, [tree]];
});
cases.push(['table, 1000 rows', [table(1000)]]);
cases.push(['then 1 new row', [table(20), { type: MessageType.PATCH, ops: [{ target: 1, childrenInsert: { index: 3, node: row(5000) } }] }]]);
cases.push(['then 1 new text', [table(20), { type: MessageType.PATCH, ops: [{ target: 12, set: { content: '2512 mm' } }] }]]);

function measure(make: () => ProtocolBackend, messages: ProtocolMessage[]) {
  const last = messages.length - 1;
  const send = () => { const b = make(); return messages.map((m) => b.encodeFrame(m)); };
  const frames = send();
  const time = (f: () => void) => {
    const runs: number[] = [];
    const until = performance.now() + 250;
    while (performance.now() < until || runs.length < 5) { const t = performance.now(); f(); runs.push(performance.now() - t); }
    return runs.sort((a, b) => a - b)[runs.length >> 1];
  };
  const payload = frames[last].subarray(24);
  return {
    bytes: payload.length,
    packed: deflateRawSync(payload).length,
    encode: time(send),
    decode: time(() => { const b = make(); frames.forEach((f) => b.decodeFrame(f)); }),
  };
}

/** The same messages, with the same numbers for fields and names, in CBOR. */
function reshaped(message: string, value: Record<string, unknown>): Map<number, unknown> {
  const out = new Map<number, unknown>();
  for (const f of schema.messages.find((m: { name: string }) => m.name === message).fields) {
    const v = message === 'Rule' ? (value.source as Record<string, unknown>)[f.name] ?? value[f.name] : value[f.name];
    if (v === undefined) continue;
    const rule = schema.profile.fields.find((r: { message: string; field_id: number }) => r.message === message && r.field_id === f.id);
    const inner = f.kind.message ?? f.kind.element?.message;
    out.set(f.id, inner ? (f.kind.element ? (v as never[]).map((x) => reshaped(inner, x)) : reshaped(inner, v as never))
      : rule && Array.isArray(v) ? Uint8Array.from(v, (x) => schema.profile.enums[rule.enum].variants[x])
      : rule && typeof v === 'string' ? schema.profile.enums[rule.enum].variants[v]
      : f.element_packing === 'zigzag' ? (v as number[]).map((x) => x | 0) : v);
  }
  return out;
}

function sameShape(messages: ProtocolMessage[]): number {
  const source = isoform();
  const frames = messages.map((m) => source.encodeFrame(m));
  const inside = (source as unknown as { messages: { decode(name: string, b: Uint8Array): Record<string, unknown> } }).messages;
  return cbor(reshaped('Update', inside.decode('Update', frames.at(-1)!.subarray(24)))).length;
}

const pad = (s: unknown, n: number) => String(s).padStart(n);
console.log('payload'.padEnd(18), pad('CBOR', 8), pad('same shape', 11), pad('Isoform', 8), ' deflated:', pad('CBOR', 7), pad('Isoform', 8), '  encode ms:   CBOR  Isoform   decode ms:   CBOR  Isoform');
for (const [name, messages] of cases) {
  const [c, i] = [measure(createCanonicalBackend, messages), measure(isoform, messages)];
  console.log(name.padEnd(18), pad(c.bytes, 8), pad(sameShape(messages), 11), pad(i.bytes, 8), '          ', pad(c.packed, 7), pad(i.packed, 8),
    '             ', pad(c.encode.toFixed(2), 6), pad(i.encode.toFixed(2), 8), '             ', pad(c.decode.toFixed(2), 6), pad(i.decode.toFixed(2), 8));
}
