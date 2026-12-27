import { describe, expect, it } from 'vitest';
import { dataSchema, decodeRow, encodeRow, HINTS, readSchema, words } from '../../src/core/data.js';
import { applyData, applySchema, createRenderTree } from '../../src/core/tree.js';
import { textProjection } from '../../src/core/text-projection.js';
import { MessageType, type ProtocolMessage } from '../../src/core/types.js';
import { SourceState } from '../../src/source/state.js';
import { ElementPacking, encodeArtifact, encodeTagged, FieldKind, makeFieldDesc } from '../../src/vendor/isoform/schema.js';

const files = dataSchema([
  { name: 'name', type: 'string', title: 'File' },
  { name: 'size', type: 'int', show: 'size' },
  { name: 'at', type: 'time' },
  { name: 'secret', type: 'bool', hidden: true },
  { name: 'more', type: 'json' },
], { field: 'size', down: true });

describe('schemas', () => {
  it('keep names, types and hints', () => {
    const back = readSchema(files.artifact);
    expect(back.fields).toEqual(files.fields);
    expect(back.sort).toEqual({ field: 'size', down: true });
  });

  it('damaged: refused, or read without harm', () => {
    for (let i = 0; i < files.artifact.length; i++) {
      const bad = files.artifact.slice();
      bad[i]! ^= 0x15;
      try { readSchema(bad); } catch (e) { expect(e).toBeInstanceOf(Error); }
      // Cut before the hints it is still whole.
      try { expect(readSchema(files.artifact.slice(0, i)).fields).toHaveLength(5); } catch (e) { expect(e).toBeInstanceOf(Error); }
    }
  });

  it('show without hints that make no sense', () => {
    const { schema } = files;
    const back = readSchema(encodeArtifact({ top: 0, messages: schema.messages, metadata: [{ key: HINTS, value: Uint8Array.of(1, 2, 3) }] }));
    expect(back.fields[0]).toEqual({ name: 'name', type: 'string' });
  });
});

describe('rows', () => {
  it('in order or by name', () => {
    const row = ['a', 48231, 1798331465000, true, { x: [1, null] }];
    expect(decodeRow(files, encodeRow(files, row))).toEqual(row);
    expect(decodeRow(files, encodeRow(files, { size: -5, other: 1 }))).toEqual([null, -5, null, null, null]);
    expect(decodeRow(files, encodeRow(files, ['', 2n ** 62n, null, null, null]))[1]).toBe(2n ** 62n);
  });

  it('that do not fit are refused', () => {
    expect(() => encodeRow(files, ['a'])).toThrow('1 values for 5');
    expect(() => encodeRow(files, { name: 1 })).toThrow('name: number');
    expect(() => encodeRow(files, { size: 1.5 })).toThrow();
    expect(() => encodeRow(files, { size: 2n ** 63n })).toThrow('fit');
  });

  it('of a schema made elsewhere, with a message and a list inside', () => {
    const varint = 0;
    const own = readSchema(encodeArtifact({
      top: 0,
      metadata: [],
      messages: [
        { name: 'Row', skipUnknown: true, fields: [
          makeFieldDesc({ id: 1, name: 'port', kind: FieldKind.FIXED, width: 2, bindType: 3, optional: false }),
          makeFieldDesc({ id: 4, name: 'owner', kind: FieldKind.BLOB, lenHint: varint, messageRef: 1, optional: true }),
          makeFieldDesc({ id: 5, name: 'ids', kind: FieldKind.REPETITION, lenHint: varint, elementIsBlob: false, elementWidth: 4, bindType: 4, optional: true, elementPacking: ElementPacking.NONE }),
        ] },
        { name: 'Owner', skipUnknown: true, fields: [makeFieldDesc({ id: 1, name: 'name', kind: FieldKind.BLOB, lenHint: varint, bindType: 12, optional: false })] },
      ],
    }));
    const record = encodeTagged(own.schema, 0, { unknowns: [], fields: new Map<number, any>([
      [1, Uint8Array.of(0xff, 0xff)],
      [4, { unknowns: [], fields: new Map([[1, Uint8Array.of(104, 105)]]) }],
      [5, [Uint8Array.of(7, 0, 0, 0), Uint8Array.of(0, 1, 0, 0)]],
    ]) });
    expect(decodeRow(own, record)).toEqual([65535, { name: 'hi' }, [7, 256]]);
    expect(() => encodeRow(own, { port: 1, owner: {} })).toThrow('shape of its own');
    expect(() => encodeRow(own, { port: 70000 })).toThrow('fit');
  });

  it('as words', () => {
    const say = (v: unknown, f: object) => words(v, { name: 'x', type: 'int', ...f });
    expect(say(48231, { show: 'size' })).toBe('48.2 kB');
    expect(say(999_999, { show: 'size' })).toBe('1.0 MB');
    expect(say(1798331465000, { type: 'time' })).toBe('2026-12-27 00:31:05Z');
    expect(say(1798331465, { show: 'time' })).toBe('2026-12-27 00:31:05Z');
    expect(say(125e9, { type: 'duration' })).toBe('2 min 5 s');
    expect(say('a\u001b[31m', { type: 'string' })).toBe('a [31m');
  });
});

describe('an app and a viewer', () => {
  it('a new schema starts without rows', () => {
    const app = new SourceState();
    const tree = createRenderTree();
    let seq = 0n;
    const send = () => {
      const messages: ProtocolMessage[] = app.flush();
      seq++;
      for (const m of messages) {
        if (m.type === MessageType.SCHEMA) applySchema(tree, m, seq);
        if (m.type === MessageType.DATA) applyData(tree, m, seq);
      }
      return messages.length;
    };
    expect(() => app.emitData(9, ['x'])).toThrow('no schema');
    app.defineSchema(9, [{ name: 'old', type: 'string' }]);
    app.emitData(9, ['lost']);
    app.defineSchema(9, [{ name: 'n', type: 'int', show: 'size' }]);
    app.emitData(9, [1000]);
    app.emitData(9, [2000]);
    expect(send()).toBe(2);
    app.emitData(9, [3000]);
    expect(send()).toBe(1);
    expect(tree.dataRows.get(9)).toEqual([[1000], [2000], [3000]]);
    tree.root = { id: 1, type: 'scroll', props: { schema: 9 }, children: [] } as any;
    expect(textProjection(tree)).toBe('n\n1.0 kB\n2.0 kB\n3.0 kB');
    expect(() => applyData(tree, { type: MessageType.DATA, schema: 9, records: [Uint8Array.of(1)] }, 9n)).toThrow();
    expect(tree.dataRows.get(9)).toHaveLength(3);
  });
});
