/**
 * Text model layer 1: inline runs.
 *
 * Covers the core helpers (textOf/sliceRuns/hardLineOffsets), text
 * projection joining runs to plain text, PATCH/TREE round-trip of a
 * `runs` prop across all four protocol backends (tree-patch, slot-graph,
 * opcodes, canonical), and native/ANSI viewer rendering of per-run
 * styling.
 */

import { describe, it, expect } from 'vitest';
import type { ProtocolBackend, RenderNode, TextRun, VNode } from '../../src/core/types.js';
import { MessageType } from '../../src/core/types.js';
import { textOf, sliceRuns, hardLineOffsets } from '../../src/core/text-runs.js';
import { textProjection } from '../../src/core/text-projection.js';
import { createRenderTree, setTreeRoot } from '../../src/core/tree.js';
import { createTreePatchBackend } from '../../src/protocol/variants/tree-patch/index.js';
import { createSlotGraphBackend } from '../../src/protocol/variants/slot-graph/index.js';
import { createOpcodeBackend } from '../../src/protocol/variants/opcodes/index.js';
import { createCanonicalBackend } from '../../src/protocol/encoding.js';
import { createNativeViewer } from '../../src/viewer/native/index.js';
import { createAnsiViewer } from '../../src/viewer/ansi/index.js';
import { createHeadlessViewer } from '../../src/viewer/headless/index.js';
import { createDomViewer } from '../../src/viewer/dom/index.js';

const SAMPLE_RUNS: TextRun[] = [
  { text: 'removed ', color: '#ff0000' },
  { text: 'added', color: '#00aa00', weight: 700 },
];

// ── core/text-runs.ts ───────────────────────────────────────────────

describe('textOf', () => {
  it('joins runs when present', () => {
    expect(textOf({ runs: SAMPLE_RUNS })).toBe('removed added');
  });

  it('falls back to content when runs is absent', () => {
    expect(textOf({ content: 'plain text' })).toBe('plain text');
  });

  it('runs wins over content when both are present', () => {
    expect(textOf({ content: 'ignored', runs: SAMPLE_RUNS })).toBe('removed added');
  });

  it('returns empty string when neither is set', () => {
    expect(textOf({})).toBe('');
  });
});

describe('sliceRuns', () => {
  it('slices a single run within its bounds', () => {
    const segs = sliceRuns(SAMPLE_RUNS, 0, 7);
    expect(segs).toEqual([{ text: 'removed', run: SAMPLE_RUNS[0] }]);
  });

  it('splits a run mid-text when the range straddles a boundary', () => {
    // "removed " (0-8) + "added" (8-13); ask for [4, 11) -> "ved " + "add"
    const segs = sliceRuns(SAMPLE_RUNS, 4, 11);
    expect(segs).toEqual([
      { text: 'ved ', run: SAMPLE_RUNS[0] },
      { text: 'add', run: SAMPLE_RUNS[1] },
    ]);
  });

  it('returns no segments for an empty range', () => {
    expect(sliceRuns(SAMPLE_RUNS, 3, 3)).toEqual([]);
  });
});

describe('hardLineOffsets', () => {
  it('finds line boundaries around embedded newlines', () => {
    expect(hardLineOffsets('foo\nbar\nbaz')).toEqual([
      { start: 0, end: 3 },
      { start: 4, end: 7 },
      { start: 8, end: 11 },
    ]);
  });

  it('handles text with no newlines as a single line', () => {
    expect(hardLineOffsets('hello')).toEqual([{ start: 0, end: 5 }]);
  });
});

// ── Text projection ───────────────────────────────────────────────

describe('text projection with runs', () => {
  function textNode(id: number, runs: TextRun[]): RenderNode {
    return { id, type: 'text', props: { runs }, children: [], version: 0n };
  }

  it('projects a runs-node as its joined plain text', () => {
    const tree = createRenderTree();
    const root: VNode = {
      id: 1,
      type: 'box',
      props: { direction: 'column' },
      children: [{ id: 2, type: 'text', props: { runs: SAMPLE_RUNS } }],
    };
    setTreeRoot(tree, root, 1n);
    expect(textProjection(tree)).toBe('removed added');
  });

  it('a multi-line diff-style runs node projects with its embedded newlines intact', () => {
    const diffRuns: TextRun[] = [
      { text: '-old\n', color: '#ff0000' },
      { text: '+new', color: '#00aa00' },
    ];
    const node = textNode(1, diffRuns);
    expect(textOf(node.props)).toBe('-old\n+new');
  });
});

// ── Protocol round-trip across all four backends ────────────────────

describe('runs round-trip across protocol variants', () => {
  const backends: Array<{ name: string; create: () => ProtocolBackend }> = [
    { name: 'tree-patch', create: createTreePatchBackend },
    { name: 'slot-graph', create: createSlotGraphBackend },
    { name: 'opcodes', create: createOpcodeBackend },
    { name: 'canonical', create: createCanonicalBackend },
  ];

  for (const { name, create } of backends) {
    it(`${name}: TREE with a runs-node round-trips`, () => {
      const backend = create();
      const root: VNode = {
        id: 1,
        type: 'box',
        props: {},
        children: [{ id: 2, type: 'text', props: { runs: SAMPLE_RUNS } }],
      };
      const bytes = backend.encode({ type: MessageType.TREE, root });
      const decoded = backend.decode(bytes, MessageType.TREE);
      expect(decoded.type).toBe(MessageType.TREE);
      if (decoded.type !== MessageType.TREE) throw new Error('unreachable');
      const textChild = decoded.root.children![0];
      expect(textChild.props.runs).toEqual(SAMPLE_RUNS);
    });

    it(`${name}: PATCH(set: {runs}) round-trips`, () => {
      const backend = create();
      const bytes = backend.encode({
        type: MessageType.PATCH,
        ops: [{ target: 2, set: { runs: SAMPLE_RUNS } }],
      });
      const decoded = backend.decode(bytes, MessageType.PATCH);
      expect(decoded.type).toBe(MessageType.PATCH);
      if (decoded.type !== MessageType.PATCH) throw new Error('unreachable');
      expect(decoded.ops[0].target).toBe(2);
      expect(decoded.ops[0].set?.runs).toEqual(SAMPLE_RUNS);
    });

    it(`${name}: full encodeFrame/decodeFrame round-trip preserves runs`, () => {
      const backend = create();
      const frame = backend.encodeFrame({
        type: MessageType.TREE,
        root: { id: 1, type: 'text', props: { runs: SAMPLE_RUNS } },
      });
      const { message } = backend.decodeFrame(frame);
      if (message.type !== MessageType.TREE) throw new Error('unreachable');
      expect(message.root.props.runs).toEqual(SAMPLE_RUNS);
    });
  }
});

// ── Native pixel viewer: per-run color rendering ────────────────────

describe('native viewer renders per-run styling', () => {
  function paintRuns(runs: TextRun[]) {
    const viewer = createNativeViewer();
    viewer.init({
      viewportVersion: 2,
      sizeUnit: 'px',
      displayWidth: 300,
      displayHeight: 60,
      pixelDensity: 1,
      gpu: false,
      colorDepth: 8,
      remote: false,
      latencyMs: 0,
    });
    viewer.processMessage({
      type: MessageType.TREE,
      root: {
        id: 1,
        type: 'box',
        props: { padding: 2 },
        children: [{ id: 2, type: 'text', props: { runs } }],
      },
    });
    return viewer.framebuffer();
  }

  function hasPixel(
    fb: ReturnType<ReturnType<typeof createNativeViewer>['framebuffer']>,
    match: (r: number, g: number, b: number) => boolean,
  ): boolean {
    for (let y = 0; y < fb.height; y++) {
      for (let x = 0; x < fb.width; x++) {
        const i = (y * fb.width + x) * 4;
        if (match(fb.data[i], fb.data[i + 1], fb.data[i + 2])) return true;
      }
    }
    return false;
  }

  it('two runs in one text node paint with their own distinct colors', () => {
    const fb = paintRuns(SAMPLE_RUNS);
    expect(hasPixel(fb, (r, g, b) => r > 200 && g < 60 && b < 60)).toBe(true); // red run
    expect(hasPixel(fb, (r, g, b) => g > 100 && r < 60 && b < 60)).toBe(true); // green run
  });

  it('a run with no color falls back to the node color', () => {
    const runs: TextRun[] = [{ text: 'a' }, { text: 'b', color: '#0000ff' }];
    const viewer = createNativeViewer();
    viewer.init({
      viewportVersion: 2,
      sizeUnit: 'px',
      displayWidth: 200,
      displayHeight: 40,
      pixelDensity: 1,
      gpu: false,
      colorDepth: 8,
      remote: false,
      latencyMs: 0,
    });
    viewer.processMessage({
      type: MessageType.TREE,
      root: { id: 1, type: 'text', props: { runs, color: '#ff8800' } },
    });
    const fb = viewer.framebuffer();
    expect(hasPixel(fb, (r, g, b) => r > 200 && g > 100 && g < 180 && b < 60)).toBe(true); // node-fallback orange
    expect(hasPixel(fb, (r, g, b) => b > 200 && r < 60 && g < 60)).toBe(true); // explicit blue
  });
});

// ── ANSI viewer: at-minimum styled-run projection ───────────────────

describe('ANSI viewer renders runs with distinct SGR styling', () => {
  it('emits different color escapes for each run', async () => {
    const viewer = createAnsiViewer();
    viewer.init({
      viewportVersion: 2,
      sizeUnit: 'cell',
      displayWidth: 400, // AnsiViewer derives columns as displayWidth/8
      displayHeight: 200,
      pixelDensity: 1,
      gpu: false,
      colorDepth: 24,
      remote: false,
      latencyMs: 0,
    });
    viewer.processMessage({
      type: MessageType.TREE,
      root: { id: 1, type: 'text', props: { runs: SAMPLE_RUNS } },
    });
    const shot = await viewer.screenshot();
    const out = shot.data as string;
    expect(out).toContain('removed');
    expect(out).toContain('added');
    // Distinct 24-bit SGR color sequences for red (255,0,0) and green (0,170,0).
    expect(out).toMatch(/38;2;255;0;0/);
    expect(out).toMatch(/38;2;0;170;0/);
  });

  it('text projection still joins runs to plain text', () => {
    const viewer = createAnsiViewer();
    viewer.init({
      viewportVersion: 2,
      sizeUnit: 'cell',
      displayWidth: 400, // AnsiViewer derives columns as displayWidth/8
      displayHeight: 200,
      pixelDensity: 1,
      gpu: false,
      colorDepth: 24,
      remote: false,
      latencyMs: 0,
    });
    viewer.processMessage({
      type: MessageType.TREE,
      root: { id: 1, type: 'text', props: { runs: SAMPLE_RUNS } },
    });
    expect(viewer.getTextProjection()).toBe('removed added');
  });
});

describe('secret fields', () => {
  it('no viewer or projection shows the value', async () => {
    const root: VNode = {
      id: 1,
      type: 'input',
      props: { value: 'høter2', flags: ['secret', 'multiline'] },
    };
    const tree = createRenderTree();
    setTreeRoot(tree, root);
    expect(textProjection(tree)).toBe('******');
    for (const viewer of [createAnsiViewer(), createNativeViewer(), createHeadlessViewer(), createDomViewer()]) {
      viewer.init({ displayWidth: 200, displayHeight: 100 } as never);
      viewer.processMessage({ type: MessageType.TREE, root });
      expect(viewer.getTextProjection()).not.toContain('høter2');
    }
    const ansi = createAnsiViewer();
    ansi.init({ displayWidth: 200, displayHeight: 100 } as never);
    ansi.processMessage({ type: MessageType.TREE, root });
    const shot = await ansi.screenshot();
    expect(shot.data.toString()).toContain('******');
    expect(shot.data.toString()).not.toContain('høter2');
  });
});
