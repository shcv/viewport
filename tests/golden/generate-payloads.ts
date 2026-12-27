/**
 * Payloads of the wire format: `message` is a ProtocolMessage as JSON, and
 * `payload` the exact bytes it must give on a new connection, in hex, as are
 * the bytes in a message. The Zig
 * implementation is tested against the same file.
 *
 * Regenerate with `npx tsx tests/golden/generate-payloads.ts`. The bytes may
 * change only with the format, which is a decision for specs/protocol.md.
 */

import { writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { createCanonicalBackend } from '../../src/protocol/encoding.js';
import { dataSchema, encodeRow } from '../../src/core/data.js';
import { MessageType } from '../../src/core/types.js';
import type { ProtocolMessage } from '../../src/core/types.js';

const OUT_DIR = dirname(fileURLToPath(import.meta.url));

function toHex(bytes: Uint8Array): string {
  return Array.from(bytes, (b) => b.toString(16).padStart(2, '0')).join('');
}

const ROWS = dataSchema(
  [
    { name: 'id', type: 'int' },
    { name: 'sha', type: 'string', title: 'Commit' },
    { name: 'at', type: 'time' },
    { name: 'ok', type: 'bool', hidden: true },
    { name: 'more', type: 'json' },
  ],
  { field: 'at', down: true },
);

interface PayloadVector {
  name: string;
  message: unknown;
  payload: string;
}

const cases: Array<{ name: string; message: ProtocolMessage }> = [
  // ── TREE: nested nodes, props incl. runs/border/padding/states ────
  {
    name: 'tree-nested-styled',
    message: {
      type: MessageType.TREE,
      root: {
        id: 1,
        type: 'box',
        props: {
          direction: 'column',
          gap: 4,
          padding: [1, 2, 3, 4],
          border: { width: 1, color: '#333333' },
          background: '#ffffff',
          states: ['selected', 'hover'],
        },
        children: [
          {
            id: 2,
            type: 'text',
            props: {
              content: 'plain fallback',
              runs: [
                { text: 'added ', color: '#22c55e', weight: 700 },
                { text: 'removed', color: '#ef4444', decoration: 'strikethrough' },
              ],
            },
          },
          {
            id: 3,
            type: 'box',
            props: {
              shadow: { x: 0, y: 2, blur: 8, color: '#00000055' },
              effect: { slot: 300, on: 'text', values: [0.5, 2] },
              borderRadius: 6,
              corners: ['cut', 'round', 'square', 'round'],
            },
            textAlt: 'a decorative box',
          },
        ],
      },
    },
  },

  // ── TREE: size rules, controls, pictures and accessibility data ───
  {
    name: 'tree-controls',
    message: {
      type: MessageType.TREE,
      root: {
        id: 1,
        type: 'box',
        props: {
          direction: 'row',
          border: { width: [0, 0, 1, 0], color: 4 },
          role: 'grid',
          collection: { rows: 40, columns: 2, sort: 'ascending' },
        },
        children: [
          {
            id: 2,
            type: 'text',
            props: {
              content: 'Width',
              face: 'mono',
              weight: 650,
              textOverflow: 'ellipsis',
              lineHeight: 1.5,
              rules: [
                { axis: 'width', bound: 'equal', source: { naturalOf: 3 }, scale: 1, add: 0 },
                { axis: 'height', bound: 'at-least', source: { units: 20.5 }, scale: 0.5, add: -4 },
              ],
            },
          },
          {
            id: 3,
            type: 'input',
            props: { value: '3.25', inputMode: 'decimal', maxLength: 12, flags: ['preserve-focus'], tabIndex: -1 },
          },
          { id: 4, type: 'image', props: { picture: 'chevron-down', fit: 'cover', name: 'Open' } },
          { id: 5, type: 'image', props: { picture: 300 } },
          {
            id: 6,
            type: 'box',
            props: {
              role: 'slider',
              description: 'Ceiling height',
              action: 'set-height',
              flags: ['toggle'],
              cursor: 'ew-resize',
              range: { min: 0, max: 4, step: 0.25, value: 2.5, split: { track: 1, stacked: false } },
            },
          },
          { id: 7, type: 'scroll', props: { extent: { width: 200, height: 9000, x: 0, y: 400 }, scrollTop: 120, schema: 256 } },
          {
            id: 8,
            type: 'box',
            props: {
              role: 'tooltip',
              pose: { opacity: 0.5, x: -4, scale: 1.25 },
              transition: { duration: 120, easing: 'in-out', glide: true },
              enter: { opacity: 0, y: 8 },
              exit: { opacity: 0 },
              layer: 50,
              place: { side: 'above', align: 'end', gap: 6, anchor: 6, x: 3, y: 2.5 },
              flags: ['pass-through', 15],
              source: 6,
            },
          },
          { id: 10, type: 'box', props: { background: '#ff0000', shape: { points: [0, 0, 24, 0.5, 24, 24, -3.25, 24, 1, 2, 3, 4], steps: ['line', 'cubic', 'close', 'move', 'line'], width: 24, height: 20 } } },
          { id: 9, type: 'box', props: { layer: 30, place: { side: 'over', align: 'center', alignY: 'fill', anchor: 0 }, flags: ['modal'] } },
        ],
      },
    },
  },

  // ── PATCH: set + every structural op ───────────────────────────────
  {
    name: 'patch-set-and-structural',
    message: {
      type: MessageType.PATCH,
      ops: [
        { target: 2, set: { content: 'updated text', color: '#000000' } },
        { target: 3, remove: true },
        {
          target: 1,
          childrenInsert: {
            index: 1,
            node: { id: 4, type: 'separator', props: {} },
          },
        },
        { target: 1, childrenRemove: { index: 0 } },
        { target: 1, childrenMove: { from: 2, to: 0 } },
        {
          target: 5,
          replace: { id: 5, type: 'text', props: { content: 'replaced' } },
          transition: 40,
        },
      ],
    },
  },

  // ── PATCH: only the message it answers ─────────────────────────────
  { name: 'patch-answers', message: { type: MessageType.PATCH, ops: [], answers: 0xfffffff0 } },

  // ── DEFINE: nested/compound cell value ─────────────────────────────
  {
    name: 'define-compound-cell',
    message: {
      type: MessageType.DEFINE,
      slot: 10,
      value: {
        kind: 'cell',
        value: {
          states: {
            hover: '#f59e0b',
            selected: ['add', '#3b82f6', 0.1],
            default: '#1f2937',
          },
        },
      },
    },
  },
  {
    name: 'define-expression-cell',
    message: {
      type: MessageType.DEFINE,
      slot: 11,
      value: {
        kind: 'cell',
        value: ['if', ['ref', 200], '#ffffff', '#000000'],
      },
    },
  },

  // ── DATA: two records of the schema below ────────────────────────────────
  {
    name: 'data-records',
    message: {
      type: MessageType.DATA,
      schema: 20,
      records: [encodeRow(ROWS, [1, 'abc123', 1720310400000, true, null]), encodeRow(ROWS, { id: -(2 ** 40), more: { a: [1, null] } })],
    },
  },

  // ── ENV: integer-keyed! full field set ─────────────────────────────
  {
    name: 'env-full',
    message: {
      type: MessageType.ENV,
      env: {
        viewportVersion: 2,
        sizeUnit: 'px',
        displayWidth: 2560,
        displayHeight: 1440,
        pixelDensity: 2,
        physicalWidthMm: 597,
        physicalHeightMm: 336,
        gpu: true,
        gpuApi: 'webgpu',
        colorDepth: 10,
        videoDecode: ['h264', 'av1'],
        remote: false,
        latencyMs: 0,
        textMetrics: 'canonical',
      },
    },
  },
  {
    name: 'env-minimal',
    message: {
      type: MessageType.ENV,
      env: {
        viewportVersion: 2,
        displayWidth: 80,
        displayHeight: 24,
        pixelDensity: 1,
        gpu: false,
        colorDepth: 8,
        remote: false,
        latencyMs: 12,
      },
    },
  },

  // ── ERROR ───────────────────────────────────────────────────────────
  {
    name: 'error-define-cycle',
    message: {
      type: MessageType.ERROR,
      code: 'define_cycle',
      message: 'defining slot 300 would create a dependency cycle through slot 301',
      slot: 300,
    },
  },
  {
    name: 'error-minimal',
    message: {
      type: MessageType.ERROR,
      code: 'subscribe_invalid',
      message: 'slot 5 is not subscribable',
    },
  },

  // ── UPDATE: with attach ─────────────────────────────────────────────
  {
    name: 'update-with-attach',
    message: {
      type: MessageType.UPDATE,
      updates: [
        {
          slot: 130,
          value: 'click',
          seq: 42,
          attach: { 140: 100, 141: 200 },
        },
        { slot: 132, value: 'a', seq: 43 },
      ],
    },
  },

  // ── SUBSCRIBE: with policy fields ────────────────────────────────────
  {
    name: 'subscribe-with-policy',
    message: {
      type: MessageType.SUBSCRIBE,
      subscriptions: [
        { slot: 130, attach: [140, 141] },
        { slot: 150, maxRateHz: 30 },
        { slot: 151, debounceMs: 150, coalesce: 'batch' },
      ],
      unsubscribe: [160, 161],
    },
  },

  // The order of states says which wins, so it must survive.
  {
    name: 'define-ordered-states',
    message: { type: MessageType.DEFINE, slot: 12, value: { kind: 'cell', value: { states: { selected: 1, hover: -2, default: 0.5 } } } },
  },
  {
    name: 'define-kinds-of-value',
    message: { type: MessageType.DEFINE, slot: 20, value: { kind: 'cell', value: ['list', false, 0, -1, 63, 64, 9007199254740991, -9007199254740991, 1.5, 1e300, '', '日本'] } },
  },

  // ── Runs, explicit round-trip ────────────────────────────
  {
    // IDs out of order and up to the largest.
    name: 'tree-ids',
    message: {
      type: MessageType.TREE,
      root: {
        id: 300, type: 'box', props: {},
        children: [4294967295, 5, 4, 2147483648, 2147483647].map((id) => ({ id, type: 'text' as const, props: { content: 'x' } })),
      },
    },
  },
  {
    name: 'tree-runs-only',
    message: {
      type: MessageType.TREE,
      root: {
        id: 1,
        type: 'text',
        props: {
          runs: [
            { text: 'hello ' },
            { text: 'world', italic: true, decoration: 'underline' },
          ],
        },
      },
    },
  },

  // ── SCHEMA ────────────────────────────────────────────────────────
  {
    name: 'schema-rows',
    message: { type: MessageType.SCHEMA, slot: 20, schema: ROWS.artifact },
  },

  // ── PICTURE ───────────────────────────────────────────────────────
  {
    name: 'picture',
    message: { type: MessageType.PICTURE, slot: 300, width: 2, height: 1, pixels: new Uint8Array([255, 0, 0, 255, 0, 0, 0, 0]) },
  },
  { name: 'picture-gone', message: { type: MessageType.PICTURE, slot: 300, width: 0, height: 0 } },
];

const vectors: PayloadVector[] = cases.map(({ name, message }) => ({
  name,
  message: message as unknown,
  payload: toHex(createCanonicalBackend().encode(message)),
}));

const path = join(OUT_DIR, 'payloads.json');
writeFileSync(
  path,
  JSON.stringify(
    {
      description:
        'Messages and their payloads as specs/schema/viewport.json describes them, each on a new connection. ' +
        'Made by generate-payloads.ts. Never edit this file by hand.',
      vectors,
    },
    (_, v) => (v instanceof Uint8Array ? toHex(v) : v),
    2,
  ) + '\n',
);
console.log(`wrote ${path} (${vectors.length} vectors)`);
