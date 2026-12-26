/**
 * Framebuffer — an RGBA pixel buffer with the drawing primitives the
 * native viewer needs: alpha-composited rect fills, borders, and bitmap
 * text. Unlike the terminal viewers there is no alpha-flattening special
 * case here: translucent slot values composite naturally, painter's
 * algorithm order.
 *
 * A clip-rect stack scopes drawing (scroll regions). All drawing is pure
 * CPU pixel work — no canvas, no GPU, no terminal — so output is
 * byte-deterministic across platforms.
 */

import type { Corners } from '../../core/types.js';
import { parseColor, colorToSrgb, type Color } from '../../core/color.js';
import { glyph, scaleFor, ADVANCE, LINE_HEIGHT, ASCENT_PAD, GLYPH_W, GLYPH_H, DESCENDERS } from './font.js';

export interface RGBA {
  r: number; // 0-255
  g: number;
  b: number;
  a: number; // 0-1
}

/** Parse any supported color string (hex, oklch, named, …) to RGBA. */
export function toRGBA(color: string): RGBA | null {
  const c: Color | null = parseColor(color);
  if (!c) return null;
  const { r, g, b } = colorToSrgb(c);
  return {
    r: Math.round(Math.min(1, Math.max(0, r)) * 255),
    g: Math.round(Math.min(1, Math.max(0, g)) * 255),
    b: Math.round(Math.min(1, Math.max(0, b)) * 255),
    a: c.alpha,
  };
}

interface Clip {
  x0: number;
  y0: number;
  x1: number;
  y1: number;
}

export class Framebuffer {
  /** The corners of the next boxes, if not all are round. */
  corners?: Corners;
  readonly width: number;
  readonly height: number;
  /** RGBA8, row-major. */
  readonly data: Uint8ClampedArray;

  private clips: Clip[] = [];

  constructor(width: number, height: number) {
    this.width = Math.max(1, Math.floor(width));
    this.height = Math.max(1, Math.floor(height));
    this.data = new Uint8ClampedArray(this.width * this.height * 4);
  }

  clear(color: RGBA): void {
    for (let i = 0; i < this.data.length; i += 4) {
      this.data[i] = color.r;
      this.data[i + 1] = color.g;
      this.data[i + 2] = color.b;
      this.data[i + 3] = 255;
    }
  }

  pushClip(x: number, y: number, w: number, h: number): void {
    const prev = this.clip();
    this.clips.push({
      x0: Math.max(prev.x0, Math.floor(x)),
      y0: Math.max(prev.y0, Math.floor(y)),
      x1: Math.min(prev.x1, Math.ceil(x + w)),
      y1: Math.min(prev.y1, Math.ceil(y + h)),
    });
  }

  popClip(): void {
    this.clips.pop();
  }

  private clip(): Clip {
    return this.clips[this.clips.length - 1] ?? { x0: 0, y0: 0, x1: this.width, y1: this.height };
  }

  /** Composite a single pixel (source-over). */
  blend(x: number, y: number, color: RGBA): void {
    const c = this.clip();
    if (x < c.x0 || x >= c.x1 || y < c.y0 || y >= c.y1) return;
    const i = (y * this.width + x) * 4;
    const a = color.a;
    if (a <= 0) return;
    if (a >= 1) {
      this.data[i] = color.r;
      this.data[i + 1] = color.g;
      this.data[i + 2] = color.b;
      this.data[i + 3] = 255;
      return;
    }
    this.data[i] = color.r * a + this.data[i] * (1 - a);
    this.data[i + 1] = color.g * a + this.data[i + 1] * (1 - a);
    this.data[i + 2] = color.b * a + this.data[i + 2] * (1 - a);
    this.data[i + 3] = 255;
  }

  fillRect(x: number, y: number, w: number, h: number, color: RGBA): void {
    const c = this.clip();
    const x0 = Math.max(c.x0, Math.floor(x));
    const y0 = Math.max(c.y0, Math.floor(y));
    const x1 = Math.min(c.x1, Math.ceil(x + w));
    const y1 = Math.min(c.y1, Math.ceil(y + h));
    for (let py = y0; py < y1; py++) {
      for (let px = x0; px < x1; px++) {
        this.blend(px, py, color);
      }
    }
  }

  /** Stroke a rectangle border of the given width, inset into the rect. */
  strokeRect(x: number, y: number, w: number, h: number, width: number, color: RGBA): void {
    const bw = Math.max(1, Math.round(width));
    this.fillRect(x, y, w, bw, color); // top
    this.fillRect(x, y + h - bw, w, bw, color); // bottom
    this.fillRect(x, y + bw, bw, h - 2 * bw, color); // left
    this.fillRect(x + w - bw, y + bw, bw, h - 2 * bw, color); // right
  }

  /**
   * Fill a rounded rectangle using an antialiased signed-distance-field
   * coverage mask (the Inigo Quilez rounded-box SDF). `radius` is clamped
   * to `min(w, h) / 2` so radii larger than the box degenerate to a
   * stadium/circle shape instead of overshooting. `radius <= 0` falls back
   * to the plain (unantialiased) `fillRect` path — this keeps every
   * existing non-rounded scene byte-identical to before this method
   * existed.
   *
   * Coverage math (must match zig/src/viewer/raster.zig's `fillRoundedRect`
   * operation-for-operation — this is the cross-implementation parity
   * contract, see zig/CLAUDE.md's GPU section):
   *   - box half-extents `hw = w/2`, `hh = h/2`, center `(cx, cy)`.
   *   - per-pixel-center `(px, py) = (x0 + i + 0.5, y0 + j + 0.5)`.
   *   - `qx = |px - cx| - (hw - r)`, `qy = |py - cy| - (hh - r)`.
   *   - `d = length(max(qx, 0), max(qy, 0)) + min(max(qx, qy), 0) - r`
   *     (signed distance to the rounded-rect boundary; negative inside).
   *   - `coverage = clamp(0.5 - d, 0, 1)` (half-pixel-wide AA ramp).
   *   - final alpha = `color.a * coverage`, composited via the same
   *     `blend()` this class always uses (source-over, output alpha
   *     pinned to 255) — so a coverage of 1 must produce *exactly* the
   *     same bytes as `fillRect`'s unantialiased interior pixels; this
   *     falls out of `blend()` being called either way, not a separate
   *     code path.
   * All math is done in f64 (native JS numbers) — Zig's mirror uses f64
   * explicitly for this reason.
   */
  fillRoundedRect(x: number, y: number, w: number, h: number, radius: number, color: RGBA): void {
    if (radius <= 0) {
      this.fillRect(x, y, w, h, color);
      return;
    }
    if (this.corners) return this.cornered(x, y, w, h, radius, 'fill', 0, color);
    const c = this.clip();
    const x0 = Math.max(c.x0, Math.floor(x));
    const y0 = Math.max(c.y0, Math.floor(y));
    const x1 = Math.min(c.x1, Math.ceil(x + w));
    const y1 = Math.min(c.y1, Math.ceil(y + h));
    const hw = w / 2;
    const hh = h / 2;
    const r = Math.min(radius, Math.min(hw, hh));
    const cx = x + hw;
    const cy = y + hh;
    const baseAlpha = color.a;
    for (let py = y0; py < y1; py++) {
      const py5 = py + 0.5;
      const dy = Math.abs(py5 - cy) - (hh - r);
      for (let px = x0; px < x1; px++) {
        const px5 = px + 0.5;
        const dx = Math.abs(px5 - cx) - (hw - r);
        const qxPos = Math.max(dx, 0);
        const qyPos = Math.max(dy, 0);
        const d = Math.sqrt(qxPos * qxPos + qyPos * qyPos) + Math.min(Math.max(dx, dy), 0) - r;
        const coverage = Math.min(1, Math.max(0, 0.5 - d));
        if (coverage <= 0) continue;
        this.blend(px, py, { r: color.r, g: color.g, b: color.b, a: baseAlpha * coverage });
      }
    }
  }

  /** A box whose corners are not all round. Matches raster.zig's `cornered`. */
  private cornered(x: number, y: number, w: number, h: number, radius: number, what: 'fill' | 'under' | 'line', width: number, color: RGBA): void {
    const c = this.clip();
    const hw = w / 2;
    const hh = h / 2;
    const r = Math.min(radius, hw, hh);
    const line = Math.max(1, Math.round(width));
    const clamp = (v: number) => Math.min(1, Math.max(0, v));
    const box = (qx: number, qy: number) => Math.sqrt(Math.max(qx, 0) ** 2 + Math.max(qy, 0) ** 2) + Math.min(Math.max(qx, qy), 0);
    for (let py = Math.max(c.y0, Math.floor(y)); py < Math.min(c.y1, Math.ceil(y + h)); py++) {
      const dy = py + 0.5 - (y + hh);
      for (let px = Math.max(c.x0, Math.floor(x)); px < Math.min(c.x1, Math.ceil(x + w)); px++) {
        const dx = px + 0.5 - (x + hw);
        const kind = this.corners![dy < 0 ? (dx < 0 ? 0 : 1) : dx < 0 ? 3 : 2];
        const qx = Math.abs(dx) - hw;
        const qy = Math.abs(dy) - hh;
        const d = kind === 'cut' ? Math.max(qx, qy, (qx + qy + r) * Math.SQRT1_2) : kind === 'square' ? box(qx, qy) : box(qx + r, qy + r) - r;
        const covered = what === 'under' ? (d + line < 0.5 ? 1 : 0) : clamp(0.5 - d) * (what === 'line' ? clamp(0.5 + d + line) : 1);
        if (covered > 0) this.blend(px, py, { r: color.r, g: color.g, b: color.b, a: color.a * covered });
      }
    }
  }

  /**
   * The filling of a box with a solid border, up to the border's inner edge.
   * `strokeRoundedRect` smooths that edge and the outer one. Were the filling
   * smoothed as well, pixels on the corner would be covered twice. Matches
   * raster.zig's `fillInsideBorder`.
   */
  fillInsideBorder(x: number, y: number, w: number, h: number, radius: number, width: number, color: RGBA): void {
    if (this.corners) return this.cornered(x, y, w, h, radius, 'under', width, color);
    const c = this.clip();
    const bw = Math.max(1, Math.round(width));
    const hw = w / 2;
    const hh = h / 2;
    const r = Math.max(0, Math.min(radius, hw, hh) - bw);
    const innerHw = Math.max(0, hw - bw);
    const innerHh = Math.max(0, hh - bw);
    for (let py = Math.max(c.y0, Math.floor(y)); py < Math.min(c.y1, Math.ceil(y + h)); py++) {
      const dy = Math.abs(py + 0.5 - (y + hh)) - (innerHh - r);
      for (let px = Math.max(c.x0, Math.floor(x)); px < Math.min(c.x1, Math.ceil(x + w)); px++) {
        const dx = Math.abs(px + 0.5 - (x + hw)) - (innerHw - r);
        const qx = Math.max(dx, 0);
        const qy = Math.max(dy, 0);
        if (Math.sqrt(qx * qx + qy * qy) + Math.min(Math.max(dx, dy), 0) - r < 0.5) this.blend(px, py, color);
      }
    }
  }

  /**
   * Stroke a rounded-rect border ring via two SDF evaluations (outer minus
   * inner), inset into the rect by `width`. Mirrors `strokeRect`'s square
   * counterpart, and `fillRoundedRect`'s coverage math/rounding exactly —
   * see that method's doc comment for the shared formula both
   * implementations must match.
   */
  strokeRoundedRect(x: number, y: number, w: number, h: number, radius: number, width: number, color: RGBA): void {
    if (radius <= 0) {
      this.strokeRect(x, y, w, h, width, color);
      return;
    }
    if (this.corners) return this.cornered(x, y, w, h, radius, 'line', width, color);
    const c = this.clip();
    const x0 = Math.max(c.x0, Math.floor(x));
    const y0 = Math.max(c.y0, Math.floor(y));
    const x1 = Math.min(c.x1, Math.ceil(x + w));
    const y1 = Math.min(c.y1, Math.ceil(y + h));
    const bw = Math.max(1, Math.round(width));
    const hw = w / 2;
    const hh = h / 2;
    const rOuter = Math.min(radius, Math.min(hw, hh));
    const rInner = Math.max(0, rOuter - bw);
    const innerHw = Math.max(0, hw - bw);
    const innerHh = Math.max(0, hh - bw);
    const cx = x + hw;
    const cy = y + hh;
    const baseAlpha = color.a;
    for (let py = y0; py < y1; py++) {
      const py5 = py + 0.5;
      const dyOuter = Math.abs(py5 - cy) - (hh - rOuter);
      const dyInner = Math.abs(py5 - cy) - (innerHh - rInner);
      for (let px = x0; px < x1; px++) {
        const px5 = px + 0.5;
        const dxOuter = Math.abs(px5 - cx) - (hw - rOuter);
        const qxOuter = Math.max(dxOuter, 0);
        const qyOuter = Math.max(dyOuter, 0);
        const dOuter =
          Math.sqrt(qxOuter * qxOuter + qyOuter * qyOuter) + Math.min(Math.max(dxOuter, dyOuter), 0) - rOuter;
        const outerCoverage = Math.min(1, Math.max(0, 0.5 - dOuter));
        if (outerCoverage <= 0) continue;

        const dxInner = Math.abs(px5 - cx) - (innerHw - rInner);
        const qxInner = Math.max(dxInner, 0);
        const qyInner = Math.max(dyInner, 0);
        const dInner =
          Math.sqrt(qxInner * qxInner + qyInner * qyInner) + Math.min(Math.max(dxInner, dyInner), 0) - rInner;
        // Inside the inner region (dInner < 0) has zero ring coverage;
        // right at/outside its edge, ramp back up to full ring coverage.
        const innerExclusion = Math.min(1, Math.max(0, 0.5 + dInner));
        const coverage = outerCoverage * innerExclusion;
        if (coverage <= 0) continue;
        this.blend(px, py, { r: color.r, g: color.g, b: color.b, a: baseAlpha * coverage });
      }
    }
  }

  /**
   * Draw one line of text at (x, y) = top-left of the line box.
   * `bold` renders a second pass offset 1px right (synthetic bold).
   * Returns the advance width in px.
   */
  drawText(
    x: number,
    y: number,
    text: string,
    size: number | undefined,
    color: RGBA,
    opts: { bold?: boolean; underline?: boolean; strikethrough?: boolean } = {},
  ): number {
    const s = scaleFor(size);
    let cx = Math.round(x);
    const top = Math.round(y) + ASCENT_PAD * s;
    for (const ch of text) {
      const rows = glyph(ch);
      const drop = DESCENDERS.has(ch) ? 2 * s : 0;
      for (let gy = 0; gy < GLYPH_H; gy++) {
        const row = rows[gy];
        for (let gx = 0; gx < GLYPH_W; gx++) {
          if (row[gx] !== 'X') continue;
          this.fillRect(cx + gx * s, top + drop + gy * s, s, s, color);
          if (opts.bold) this.fillRect(cx + gx * s + 1, top + drop + gy * s, s, s, color);
        }
      }
      cx += ADVANCE * s;
    }
    const advance = cx - Math.round(x);
    if (opts.underline) {
      this.fillRect(x, y + (ASCENT_PAD + GLYPH_H) * s + 1, advance, s, color);
    }
    if (opts.strikethrough) {
      this.fillRect(x, y + (ASCENT_PAD + Math.floor(GLYPH_H / 2)) * s, advance, s, color);
    }
    return advance;
  }

  lineHeight(size: number | undefined): number {
    return LINE_HEIGHT * scaleFor(size);
  }
}
