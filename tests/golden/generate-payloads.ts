/**
 * Canonical CBOR payload golden-vector generator.
 *
 * Extends the wire-format corpus (frame-headers.json, frames.json) to the
 * canonical encoder's payload bytes, now that its round-trip defects are
 * fixed (encoder-hygiene work, specs/roadmap.md §4/§8.2 item 5). Each
 * vector pins:
 *
 *   - `message`: the ProtocolMessage as plain JSON (bigints as decimal
 *     strings where they occur; none of the covered messages use bigint
 *     fields today, but the shape is reserved for when one does),
 *   - `cbor`: the exact bytes createCanonicalBackend().encode(message)
 *     must produce, as lowercase hex.
 *
 * A Zig CBOR implementation is written against these immediately after
 * this corpus lands — favor explicit, boring hex over cleverness.
 *
 * Regenerate with: npx tsx tests/golden/generate.ts (imports this module)
 * or directly:     npx tsx tests/golden/generate-payloads.ts
 *
 * Deterministic: regeneration must be byte-identical. Never hand-edit
 * payloads.json.
 */

import { writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { createCanonicalBackend } from '../../src/protocol/encoding.js';
import { MessageType } from '../../src/core/types.js';
import type { ProtocolMessage } from '../../src/core/types.js';

const OUT_DIR = dirname(fileURLToPath(import.meta.url));
const backend = createCanonicalBackend();

function toHex(bytes: Uint8Array): string {
  return Array.from(bytes, (b) => b.toString(16).padStart(2, '0')).join('');
}

interface PayloadVector {
  name: string;
  message: unknown;
  cbor: string;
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
              borderRadius: 6,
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
            props: { value: '3.25', inputMode: 'decimal', maxLength: 12, secret: false, preserveFocus: true, tabIndex: -1 },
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
              toggle: true,
              cursor: 'ew-resize',
              range: { min: 0, max: 4, step: 0.25, value: 2.5, split: { track: 1, stacked: false } },
            },
          },
          { id: 7, type: 'scroll', props: { extent: { width: 200, height: 9000, x: 0, y: 400 }, scrollTop: 120, schema: 256 } },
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

  // ── DATA: positional row + dict row ────────────────────────────────
  {
    name: 'data-positional-row',
    message: {
      type: MessageType.DATA,
      schema: 20,
      row: [1, 'abc123', 1720310400, true],
    },
  },
  {
    name: 'data-dict-row',
    message: {
      type: MessageType.DATA,
      row: { id: 7, name: 'origin/main', ahead: 3, behind: 0 },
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
        { slot: 150, maxRateHz: 30, coalesce: 'latest' },
        { slot: 151, debounceMs: 150, coalesce: 'batch' },
      ],
      unsubscribe: [160, 161],
    },
  },

  // ── RUNS (NodeKey 53) explicit round-trip ────────────────────────────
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
    name: 'schema-columns',
    message: {
      type: MessageType.SCHEMA,
      slot: 20,
      columns: [
        { id: 0, name: 'id', type: 'uint64' },
        { id: 1, name: 'sha', type: 'string' },
        { id: 2, name: 'timestamp', type: 'timestamp', unit: 's', format: 'relative_time' },
      ],
    },
  },
];

const vectors: PayloadVector[] = cases.map(({ name, message }) => ({
  name,
  message: message as unknown,
  cbor: toHex(backend.encode(message)),
}));

const path = join(OUT_DIR, 'payloads.json');
writeFileSync(
  path,
  JSON.stringify(
    {
      description:
        'Canonical CBOR payload vectors: [opcode, ...args] tuples with integer-keyed prop maps ' +
        '(src/core/prop-keys.ts), produced by src/protocol/encoding.ts (CanonicalBackend). Each ' +
        'vector pins `message` (ProtocolMessage as plain JSON) to exact `cbor` bytes (lowercase hex). ' +
        'This is the cross-language contract for the canonical wire encoding — the Zig implementation ' +
        'reproduces these bytes exactly. Regenerate with `npx tsx tests/golden/generate.ts`; ' +
        'regeneration must be byte-identical unless the canonical encoding itself changes (a spec ' +
        'decision recorded in specs/protocol.md). Never hand-edit this file.',
      vectors,
    },
    null,
    2,
  ) + '\n',
);
console.log(`wrote ${path} (${vectors.length} vectors)`);
