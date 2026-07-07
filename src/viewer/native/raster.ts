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
