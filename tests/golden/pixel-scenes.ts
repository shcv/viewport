/**
 * Pixel-parity scene definitions — the cross-implementation contract for
 * `tests/golden/pixels.json` (see README.org). Each scene is a small,
 * viewer-neutral `VNode` tree plus a viewport size (and optional theme);
 * both the TypeScript native viewer (via `renderScene` below) and the Zig
 * viewer (`zig/src/viewer/golden_pixels.zig`, which parses `pixels.json`'s
 * `tree` field directly) must render it to identical RGBA bytes.
 *
 * Prop subset is deliberately narrow — only fields both `src/viewer/native/`
 * and `zig/src/viewer/paint.zig`+`layout.zig` support identically: literal
 * hex colors only (no numeric slot refs on `color`/`background`/
 * `border.color` — Zig's `NodeProps` doesn't carry the slot-ref union for
 * those fields yet, see zig/CLAUDE.md "Token-color fallback deviation").
 * Theme-token resolution (SURFACE, BORDER, SURFACE_RAISED, TEXT_PRIMARY/
 * SECONDARY) is still exercised via the built-in paths that always go
 * through the slot table regardless of node props: the canvas clear,
 * `separator`, and `input` painting.
 */

import { MessageType, type VNode } from '../../src/core/types.js';
import { createNativeViewer } from '../../src/viewer/native/viewer.js';
import type { Framebuffer } from '../../src/viewer/native/raster.js';

export interface SceneSpec {
  name: string;
  width: number;
  height: number;
  /** Defaults to 'light' (the viewer's own default theme) when omitted. */
  theme?: 'light' | 'dark';
  tree: VNode;
}

export const SCENES: SceneSpec[] = [
  {
    name: 'plain-text',
    width: 140,
    height: 60,
    tree: {
      id: 1,
      type: 'box',
      props: { background: '#ffffff', padding: 8 },
      children: [
        { id: 2, type: 'text', props: { content: 'Hello, Viewport!', color: '#202020', size: 12 } },
      ],
    },
  },
  {
    name: 'text-runs',
    width: 160,
    height: 40,
    tree: {
      id: 1,
      type: 'box',
      props: { background: '#ffffff', padding: 6 },
      children: [
        {
          id: 2,
          type: 'text',
          props: {
            runs: [
              { text: 'Hello ', color: '#cc2222' },
              { text: 'World', color: '#2255cc', weight: 700 },
            ],
          },
        },
      ],
    },
  },
  {
    name: 'box-border-padding',
    width: 160,
    height: 50,
    tree: {
      id: 1,
      type: 'box',
      props: { background: '#eef2ff', border: { width: 2, color: '#334455' }, padding: 8 },
      children: [
        { id: 2, type: 'text', props: { content: 'Bordered box', color: '#112233' } },
      ],
    },
  },
  {
    name: 'row-flex-gap',
    width: 150,
    height: 50,
    tree: {
      id: 1,
      type: 'box',
      props: { background: '#ffffff', direction: 'row', gap: 6, padding: 6 },
      children: [
        { id: 2, type: 'box', props: { background: '#e33333', width: 30 } },
        { id: 3, type: 'box', props: { background: '#33aa33', width: 30 } },
        { id: 4, type: 'box', props: { background: '#3355cc', width: 30 } },
      ],
    },
  },
  {
    name: 'column-flex-grow',
    width: 120,
    height: 90,
    tree: {
      id: 1,
      type: 'box',
      props: { background: '#ffffff', direction: 'column', padding: 4, gap: 4 },
      children: [
        { id: 2, type: 'box', props: { background: '#ffaa00', flex: 1 } },
        { id: 3, type: 'box', props: { background: '#00aaff', flex: 2 } },
      ],
    },
  },
  {
    name: 'word-wrap',
    width: 100,
    height: 70,
    tree: {
      id: 1,
      type: 'box',
      props: { background: '#ffffff', padding: 4 },
      children: [
        {
          id: 2,
          type: 'text',
          props: { content: 'The quick brown fox jumps over the lazy dog', color: '#111111', size: 12 },
        },
      ],
    },
  },
  {
    name: 'separator-dark',
    width: 140,
    height: 60,
    theme: 'dark',
    tree: {
      // No explicit background: exercises the SURFACE/BORDER theme
      // tokens (dark theme) rather than a literal color.
      id: 1,
      type: 'box',
      props: { direction: 'column', padding: 6, gap: 4 },
      children: [
        { id: 2, type: 'text', props: { content: 'Above', color: '#ececf1' } },
        { id: 3, type: 'separator', props: {} },
        { id: 4, type: 'text', props: { content: 'Below', color: '#ececf1' } },
      ],
    },
  },
  {
    name: 'rounded-corners',
    width: 200,
    height: 70,
    tree: {
      id: 1,
      type: 'box',
      props: { background: '#ffffff', direction: 'row', gap: 8, padding: 8 },
      children: [
        // Modest radius: fill + border both rounded, radius well under
        // half of either dimension.
        {
          id: 2,
          type: 'box',
          props: {
            background: '#3355cc',
            border: { width: 2, color: '#112244' },
            borderRadius: 6,
            width: 40,
            height: 40,
          },
        },
        // Radius > half the height: must clamp to a stadium/pill shape,
        // not overshoot into a self-intersecting SDF.
        {
          id: 3,
          type: 'box',
          props: {
            background: '#cc3355',
            border: { width: 3, color: '#440011' },
            borderRadius: 100,
            width: 60,
            height: 24,
          },
        },
        // Fill-only, larger radius, no border — exercises the plain
        // fillRoundedRect path with no ring subtraction.
        {
          id: 4,
          type: 'box',
          props: { background: '#33aa66', borderRadius: 12, width: 36, height: 36 },
        },
      ],
    },
  },
  {
    name: 'corners',
    width: 160,
    height: 60,
    tree: {
      id: 1,
      type: 'box',
      props: { background: '#ffffff', direction: 'row', gap: 8, padding: 8 },
      children: [
        // Every kind on one box, with a solid border.
        {
          id: 2,
          type: 'box',
          props: { background: '#3355cc', border: { width: 2, color: '#112244' }, borderRadius: 9, corners: ['cut', 'round', 'square', 'cut'], width: 40, height: 40 },
        },
        // The radius is more than half the height.
        {
          id: 3,
          type: 'box',
          props: { background: '#cc3355', borderRadius: 100, corners: ['cut', 'cut', 'cut', 'cut'], width: 50, height: 24 },
        },
        // Only a line.
        {
          id: 4,
          type: 'box',
          props: { border: { width: 3, color: '#33aa66' }, borderRadius: 10, corners: ['round', 'round', 'square', 'square'], width: 36, height: 36 },
        },
      ],
    },
  },
  {
    name: 'input-field',
    width: 160,
    height: 90,
    tree: {
      // Neither input sets `color`: exercises SURFACE_RAISED/BORDER/
      // TEXT_PRIMARY (filled)/TEXT_SECONDARY (placeholder) theme tokens.
      id: 1,
      type: 'box',
      props: { background: '#ffffff', direction: 'column', padding: 6, gap: 6 },
      children: [
        { id: 2, type: 'input', props: { value: '', placeholder: 'Type here...' } },
        { id: 3, type: 'input', props: { value: 'filled value' } },
      ],
    },
  },
];

/** Render one scene through the full native-viewer pipeline (message → tree → layout → paint). */
export function renderScene(scene: SceneSpec): Framebuffer {
  const viewer = createNativeViewer();
  viewer.init({ displayWidth: scene.width, displayHeight: scene.height });
  if (scene.theme === 'dark') viewer.setTheme('dark');
  viewer.processMessage({ type: MessageType.TREE, root: scene.tree }, 1n);
  return viewer.framebuffer();
}
