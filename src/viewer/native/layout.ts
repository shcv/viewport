/**
 * Native layout engine — the reference implementation of the viewer's
 * half of the reflow-only contract (specs/design-decisions.md →
 * "Rendering responsibility").
 *
 * The app declares layout *intent* (direction, gap, padding, flex,
 * width/height, min/max, justify, align, wrap); this engine turns intent
 * into geometry:
 *
 *   - flex-like main-axis distribution: explicit size ?? intrinsic
 *     measure as the basis, positive free space to flex children,
 *     negative free space shrinks proportionally,
 *   - real text wrapping (greedy word wrap at the assigned width —
 *     the ANSI viewer clips; this is the conforming behavior),
 *   - justify/align content distribution,
 *   - scroll offset + virtual extent for scroll nodes.
 *
 * Text measurement is pure computation over the embedded bitmap font
 * (roadmap §5.5): the same numbers are reproducible app-side without a
 * viewer round-trip.
 *
 * Results are written to node.computedLayout (absolute px, border box)
 * and indexed for hit-testing: pointer (x, y) → deepest node → nearest
 * interactive ancestor.
 */

import type { ComputedLayout, RenderNode } from '../../core/types.js';
import { scaleFor, textWidth, LINE_HEIGHT, ADVANCE } from './font.js';
import { borderSides } from '../../core/layout.js';
import { textOf, shownValue } from '../../core/text-runs.js';

export const SEPARATOR_HEIGHT = 5;
const INPUT_PAD_X = 4;
const INPUT_PAD_Y = 3;
const INPUT_BORDER = 1;

interface Insets {
  top: number;
  right: number;
  bottom: number;
  left: number;
}

export interface LayoutResult {
  /** nodeId → absolute border-box rect. */
  rects: Map<number, ComputedLayout>;
  /** nodeId → parent node (for hit-test ancestor walks). */
  parents: Map<number, RenderNode>;
  /** Nodes in paint order (parents before children). */
  paintOrder: RenderNode[];
}

// ── Text wrapping ───────────────────────────────────────────────────

export interface WrappedLine {
  text: string;
  /** Start offset (inclusive) of this line within the joined plain text. */
  start: number;
}

/**
 * Greedy word wrap, same algorithm as `wrapText`, but also reporting each
 * output line's start offset in `content`. This is what lets a caller with
 * per-run styling (see core/text-runs.ts → sliceRuns) map a wrapped line
 * back onto the runs that cover it, without changing wrap behavior.
 */
export function wrapTextWithOffsets(
  content: string,
  maxWidth: number,
  size: number | undefined,
): WrappedLine[] {
  const scale = scaleFor(size);
  const charW = ADVANCE * scale;
  const cols = Math.max(1, Math.floor(maxWidth / charW));
  const out: WrappedLine[] = [];
  let hardStart = 0;

  for (const hard of content.split('\n')) {
    if (hard.length <= cols) {
      out.push({ text: hard, start: hardStart });
    } else {
      const words = hard.split(' ');
      let line = '';
      let lineStart = hardStart;
      let wordPos = 0;
      for (const word of words) {
        const candidate = line.length === 0 ? word : `${line} ${word}`;
        if (candidate.length <= cols) {
          if (line.length === 0) lineStart = hardStart + wordPos;
          line = candidate;
          wordPos += word.length + 1;
          continue;
        }
        if (line.length > 0) out.push({ text: line, start: lineStart });
        // A single word longer than the line hard-breaks.
        let rest = word;
        let restStart = hardStart + wordPos;
        while (rest.length > cols) {
          out.push({ text: rest.slice(0, cols), start: restStart });
          rest = rest.slice(cols);
          restStart += cols;
        }
        line = rest;
        lineStart = restStart;
        wordPos += word.length + 1;
      }
      out.push({ text: line, start: lineStart });
    }
    hardStart += hard.length + 1; // +1 skips the consumed '\n'
  }
  return out;
}

/** Greedy word wrap. Explicit '\n' always breaks. */
export function wrapText(content: string, maxWidth: number, size: number | undefined): string[] {
  return wrapTextWithOffsets(content, maxWidth, size).map((l) => l.text);
}

export function measureTextBlock(
  content: string,
  maxWidth: number,
  size: number | undefined,
): { width: number; height: number; lines: string[] } {
  const lines = wrapText(content, maxWidth, size);
  const scale = scaleFor(size);
  const width = Math.max(0, ...lines.map((l) => textWidth(l, scale)));
  return { width, height: lines.length * LINE_HEIGHT * scale, lines };
}

// ── Prop helpers ────────────────────────────────────────────────────

function insetsOf(node: RenderNode): Insets {
  const p = node.props.padding;
  let pad: Insets = { top: 0, right: 0, bottom: 0, left: 0 };
  if (typeof p === 'number') pad = { top: p, right: p, bottom: p, left: p };
  else if (Array.isArray(p) && p.length === 2) pad = { top: p[0], right: p[1], bottom: p[0], left: p[1] };
  else if (Array.isArray(p) && p.length === 4) pad = { top: p[0], right: p[1], bottom: p[2], left: p[3] };

  const lines = borderSides(node.props.border);
  const px = (w: number) => (w > 0 ? Math.max(1, Math.round(w)) : 0);
  return {
    top: pad.top + px(lines.top),
    right: pad.right + px(lines.right),
    bottom: pad.bottom + px(lines.bottom),
    left: pad.left + px(lines.left),
  };
}

/** Resolve a width/height prop (number px or 'N%' of the container). */
function explicitSize(v: number | string | undefined, container: number): number | null {
  if (typeof v === 'number') return v;
  if (typeof v === 'string' && v.endsWith('%')) {
    const pct = parseFloat(v);
    if (!Number.isNaN(pct)) return (pct / 100) * container;
  }
  return null;
}

function clampAxis(v: number, min: number | undefined, max: number | undefined): number {
  if (min !== undefined) v = Math.max(v, min);
  if (max !== undefined) v = Math.min(v, max);
  return Math.max(0, v);
}

// ── Engine ──────────────────────────────────────────────────────────

export class LayoutEngine {
  private rects = new Map<number, ComputedLayout>();
  private parents = new Map<number, RenderNode>();
  private paintOrder: RenderNode[] = [];

  /** Lay out the tree into a viewport of width × height px. */
  layout(root: RenderNode, width: number, height: number): LayoutResult {
    this.rects = new Map();
    this.parents = new Map();
    this.paintOrder = [];
    this.arrange(root, 0, 0, width, height);
    return { rects: this.rects, parents: this.parents, paintOrder: this.paintOrder };
  }

  // ── Measure: intrinsic size within an available width ─────────────

  measure(node: RenderNode, availW: number, availH: number): { w: number; h: number } {
    const ew = explicitSize(node.props.width, availW);
    const eh = explicitSize(node.props.height, availH);
    if (ew !== null && eh !== null) return { w: ew, h: eh };

    let w: number;
    let h: number;

    switch (node.type) {
      case 'text': {
        const m = measureTextBlock(textOf(node.props), ew ?? availW, node.props.size);
        w = m.width;
        h = m.height;
        break;
      }
      case 'separator':
        w = availW;
        h = SEPARATOR_HEIGHT;
        break;
      case 'input': {
        const lines = node.props.flags?.includes('multiline') ? 3 : 1;
        const label = shownValue(node.props) || node.props.placeholder || '';
        w = Math.max(
          textWidth(label, scaleFor(node.props.size)) + 2 * (INPUT_PAD_X + INPUT_BORDER),
          80,
        );
        h = lines * LINE_HEIGHT * scaleFor(node.props.size) + 2 * (INPUT_PAD_Y + INPUT_BORDER);
        break;
      }
      case 'image':
      case 'canvas':
        w = 80;
        h = 40;
        break;
      case 'scroll':
      case 'box':
      default: {
        const ins = insetsOf(node);
        const innerW = (ew ?? availW) - ins.left - ins.right;
        const innerH = (eh ?? availH) - ins.top - ins.bottom;
        const gap = node.props.gap ?? 0;
        const row = node.props.direction === 'row';
        const gaps = gap * Math.max(0, node.children.length - 1);
        let mainSum = 0;
        let crossMax = 0;
        if (row) {
          // Intrinsic width: sum of intrinsic child widths. Height: the
          // tallest child at its *distributed* width — a wrapped text
          // child makes the row taller, so siblings below never overlap.
          for (const child of node.children) {
            mainSum += this.measure(child, innerW, innerH).w;
          }
          const sizes = this.mainSizes(node.children, innerW - gaps, true, innerH);
          for (let i = 0; i < node.children.length; i++) {
            crossMax = Math.max(crossMax, this.measure(node.children[i], sizes[i], innerH).h);
          }
        } else {
          for (const child of node.children) {
            const m = this.measure(child, innerW, innerH);
            mainSum += m.h;
            crossMax = Math.max(crossMax, m.w);
          }
        }
        mainSum += gaps;
        w = (row ? mainSum : crossMax) + ins.left + ins.right;
        h = (row ? crossMax : mainSum) + ins.top + ins.bottom;
        break;
      }
    }

    if (ew !== null) w = ew;
    if (eh !== null) h = eh;
    return {
      w: clampAxis(w, node.props.minWidth, node.props.maxWidth),
      h: clampAxis(h, node.props.minHeight, node.props.maxHeight),
    };
  }

  // ── Arrange: assign a border-box rect, then place children ────────

  private arrange(node: RenderNode, x: number, y: number, w: number, h: number): void {
    const rect: ComputedLayout = { x, y, width: w, height: h };
    node.computedLayout = rect;
    this.rects.set(node.id, rect);
    this.paintOrder.push(node);

    if (node.type !== 'box' && node.type !== 'scroll') return;
    if (node.children.length === 0) return;

    const ins = insetsOf(node);
    const cx = x + ins.left;
    const cy = y + ins.top;
    const cw = Math.max(0, w - ins.left - ins.right);
    const ch = Math.max(0, h - ins.top - ins.bottom);

    for (const child of node.children) this.parents.set(child.id, node);

    if (node.type === 'scroll') {
      this.arrangeScroll(node, cx, cy, cw, ch);
      return;
    }

    const row = node.props.direction === 'row';
    const gap = node.props.gap ?? 0;
    const main = row ? cw : ch;
    const kids = node.children;

    const gaps = gap * (kids.length - 1);
    const sizes = this.mainSizes(kids, main - gaps, row, row ? ch : cw);

    // Justify: place leftover space (only when nothing flexed).
    let cursor = row ? cx : cy;
    let between = gap;
    const leftover = main - gaps - sizes.reduce((a, b) => a + b, 0);
    if (leftover > 0) {
      switch (node.props.justify) {
        case 'center':
          cursor += leftover / 2;
          break;
        case 'end':
          cursor += leftover;
          break;
        case 'between':
          if (kids.length > 1) between = gap + leftover / (kids.length - 1);
          break;
        case 'around':
          between = gap + leftover / kids.length;
          cursor += (between - gap) / 2;
          break;
        case 'evenly':
          between = gap + leftover / (kids.length + 1);
          cursor += between - gap;
          break;
      }
    }

    // Cross axis: stretch by default; start/center/end use intrinsic.
    const align = node.props.align ?? 'stretch';
    for (let i = 0; i < kids.length; i++) {
      const child = kids[i];
      const mainSize = Math.round(sizes[i]);
      const crossAvail = row ? ch : cw;

      let crossSize: number;
      const explicitCross = explicitSize(row ? child.props.height : child.props.width, crossAvail);
      if (explicitCross !== null) {
        crossSize = explicitCross;
      } else if (align === 'stretch') {
        crossSize = crossAvail;
      } else {
        const m = this.measure(child, row ? mainSize : crossAvail, row ? crossAvail : mainSize);
        crossSize = row ? m.h : m.w;
      }
      crossSize = clampAxis(
        crossSize,
        row ? child.props.minHeight : child.props.minWidth,
        row ? child.props.maxHeight : child.props.maxWidth,
      );
      crossSize = Math.min(crossSize, crossAvail);

      let crossOffset = 0;
      if (align === 'center') crossOffset = (crossAvail - crossSize) / 2;
      else if (align === 'end') crossOffset = crossAvail - crossSize;

      if (row) {
        this.arrange(child, Math.round(cursor), Math.round(cy + crossOffset), mainSize, Math.round(crossSize));
      } else {
        this.arrange(child, Math.round(cx + crossOffset), Math.round(cursor), Math.round(crossSize), mainSize);
      }
      cursor += sizes[i] + (i < kids.length - 1 ? between : 0);
    }
  }

  /**
   * Main-axis sizes for a box's children within `main` px:
   * explicit size ?? (flex → basis 0, like CSS `flex: N`) ?? intrinsic.
   * Positive free space goes to flex children by weight; negative free
   * space shrinks non-flex children proportionally (flex-shrink analog).
   */
  private mainSizes(kids: RenderNode[], main: number, row: boolean, crossAvail: number): number[] {
    const gapless = main;
    const basis = kids.map((child) => {
      const explicit = explicitSize(row ? child.props.width : child.props.height, gapless);
      if (explicit !== null) {
        return clampAxis(
          explicit,
          row ? child.props.minWidth : child.props.minHeight,
          row ? child.props.maxWidth : child.props.maxHeight,
        );
      }
      if ((child.props.flex ?? 0) > 0) return 0;
      const m = this.measure(child, row ? main : crossAvail, row ? crossAvail : main);
      return row ? m.w : m.h;
    });

    const sizes = [...basis];
    const free = main - basis.reduce((a, b) => a + b, 0);
    const flexTotal = kids.reduce((sum, k) => sum + (k.props.flex ?? 0), 0);

    if (free > 0 && flexTotal > 0) {
      for (let i = 0; i < kids.length; i++) {
        const f = kids[i].props.flex ?? 0;
        if (f > 0) {
          sizes[i] += (free * f) / flexTotal;
          sizes[i] = clampAxis(
            sizes[i],
            row ? kids[i].props.minWidth : kids[i].props.minHeight,
            row ? kids[i].props.maxWidth : kids[i].props.maxHeight,
          );
        }
      }
    } else if (free < 0) {
      // Shrink only what can actually compress (the min-content floor):
      // horizontally anything re-wraps or clips, but a text block's
      // wrapped height is irreducible — vertically only containers give
      // way. Non-compressible children keep their basis and content
      // overflows the container, as in CSS.
      // Areas that scroll give way before anything else, the last one first.
      let over = -free;
      if (!row) {
        for (let i = sizes.length - 1; i >= 0; i--) {
          if (kids[i].type !== 'scroll') continue;
          const less = Math.min(over, sizes[i]);
          sizes[i] -= less;
          over -= less;
        }
      }
      if (over <= 0) return sizes;
      const compressible = kids.map((k) => row || k.type === 'box');
      const compTotal = basis.reduce((sum, b, i) => sum + (compressible[i] ? b : 0), 0);
      if (compTotal > 0) {
        const scale = Math.max(0, (compTotal - over) / compTotal);
        for (let i = 0; i < sizes.length; i++) {
          if (compressible[i]) sizes[i] = basis[i] * scale;
        }
      }
    }
    return sizes;
  }

  /** Scroll: children stack vertically at their intrinsic heights,
   *  offset by scrollTop; the renderer clips to the scroll rect. */
  private arrangeScroll(node: RenderNode, cx: number, cy: number, cw: number, ch: number): void {
    const gap = node.props.gap ?? 0;
    let yCursor = cy - (node.props.scrollTop ?? 0);
    for (const child of node.children) {
      const m = this.measure(child, cw, ch);
      this.arrange(child, cx, Math.round(yCursor), cw, Math.round(m.h));
      yCursor += m.h + gap;
    }
  }
}

// ── Hit testing ─────────────────────────────────────────────────────

function contains(rect: ComputedLayout, x: number, y: number): boolean {
  return x >= rect.x && x < rect.x + rect.width && y >= rect.y && y < rect.y + rect.height;
}

/** Deepest (topmost-painted) node containing the point. */
export function hitTest(result: LayoutResult, x: number, y: number): RenderNode | null {
  let best: RenderNode | null = null;
  for (const node of result.paintOrder) {
    const rect = result.rects.get(node.id);
    if (rect && contains(rect, x, y)) best = node;
  }
  return best;
}

/**
 * The input-routing target at a point: the nearest ancestor (inclusive)
 * of the hit node with the requested interactive behavior.
 */
export function interactiveTargetAt(
  result: LayoutResult,
  x: number,
  y: number,
  behavior: 'clickable' | 'focusable' = 'clickable',
): RenderNode | null {
  let node = hitTest(result, x, y);
  while (node) {
    if (node.props.interactive === behavior) return node;
    node = result.parents.get(node.id) ?? null;
  }
  return null;
}
