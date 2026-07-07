/**
 * Color math for expression cells.
 *
 * OKLCH is the working space for all color opcodes (perceptual lightness,
 * no HSL "muddy gray" mixing path). Wire representation of colors is a
 * string ('#rrggbb', '#rrggbbaa', 'oklch(L C H)', 'oklch(L C H / A)');
 * the evaluator parses to an internal Color and formats back at the end
 * of resolution.
 *
 * Conversion math follows Björn Ottosson's OKLab reference implementation.
 * Gamut mapping is chroma-reduction binary search in OKLCH (the CSS Color 4
 * approach), not naive RGB clipping.
 */

export interface Color {
  /** Perceptual lightness, 0–1. */
  l: number;
  /** Chroma, 0+ (sRGB gamut tops out around 0.37). */
  c: number;
  /** Hue in degrees, 0–360. */
  h: number;
  /** Alpha, 0–1. */
  alpha: number;
}

export function isColor(v: unknown): v is Color {
  return (
    typeof v === 'object' &&
    v !== null &&
    !Array.isArray(v) &&
    typeof (v as Color).l === 'number' &&
    typeof (v as Color).c === 'number' &&
    typeof (v as Color).h === 'number' &&
    typeof (v as Color).alpha === 'number'
  );
}

// ── Parsing ─────────────────────────────────────────────────────────

/** Parse a color string. Returns null if unrecognized. */
export function parseColor(s: string): Color | null {
  const str = s.trim();

  if (str.startsWith('#')) return parseHex(str);

  const oklchMatch = str.match(
    /^oklch\(\s*([\d.]+%?)\s+([\d.]+)\s+([\d.]+)\s*(?:\/\s*([\d.]+%?)\s*)?\)$/i,
  );
  if (oklchMatch) {
    const l = parseNumberOrPercent(oklchMatch[1]);
    const c = Number(oklchMatch[2]);
    const h = Number(oklchMatch[3]);
    const alpha = oklchMatch[4] !== undefined ? parseNumberOrPercent(oklchMatch[4]) : 1;
    if ([l, c, h, alpha].some(Number.isNaN)) return null;
    return { l, c, h, alpha };
  }

  const rgbMatch = str.match(
    /^rgba?\(\s*(\d+)\s*[, ]\s*(\d+)\s*[, ]\s*(\d+)\s*(?:[,/]\s*([\d.]+%?)\s*)?\)$/i,
  );
  if (rgbMatch) {
    const r = Number(rgbMatch[1]) / 255;
    const g = Number(rgbMatch[2]) / 255;
    const b = Number(rgbMatch[3]) / 255;
    const alpha = rgbMatch[4] !== undefined ? parseNumberOrPercent(rgbMatch[4]) : 1;
    return srgbToColor(r, g, b, alpha);
  }

  return null;
}

function parseNumberOrPercent(s: string): number {
  if (s.endsWith('%')) return Number(s.slice(0, -1)) / 100;
  return Number(s);
}

function parseHex(str: string): Color | null {
  const hex = str.slice(1);
  let r: number, g: number, b: number, a = 1;
  if (hex.length === 3 || hex.length === 4) {
    r = parseInt(hex[0] + hex[0], 16) / 255;
    g = parseInt(hex[1] + hex[1], 16) / 255;
    b = parseInt(hex[2] + hex[2], 16) / 255;
    if (hex.length === 4) a = parseInt(hex[3] + hex[3], 16) / 255;
  } else if (hex.length === 6 || hex.length === 8) {
    r = parseInt(hex.slice(0, 2), 16) / 255;
    g = parseInt(hex.slice(2, 4), 16) / 255;
    b = parseInt(hex.slice(4, 6), 16) / 255;
    if (hex.length === 8) a = parseInt(hex.slice(6, 8), 16) / 255;
  } else {
    return null;
  }
  if ([r, g, b, a].some(Number.isNaN)) return null;
  return srgbToColor(r, g, b, a);
}

// ── sRGB ↔ OKLCH ────────────────────────────────────────────────────

function srgbToLinear(c: number): number {
  return c <= 0.04045 ? c / 12.92 : Math.pow((c + 0.055) / 1.055, 2.4);
}

function linearToSrgb(c: number): number {
  return c <= 0.0031308 ? c * 12.92 : 1.055 * Math.pow(c, 1 / 2.4) - 0.055;
}

/** Convert sRGB (0–1 components) to an OKLCH Color. */
export function srgbToColor(r: number, g: number, b: number, alpha = 1): Color {
  const lr = srgbToLinear(r);
  const lg = srgbToLinear(g);
  const lb = srgbToLinear(b);

  const l_ = 0.4122214708 * lr + 0.5363325363 * lg + 0.0514459929 * lb;
  const m_ = 0.2119034982 * lr + 0.6806995451 * lg + 0.1073969566 * lb;
  const s_ = 0.0883024619 * lr + 0.2817188376 * lg + 0.6299787005 * lb;

  const l3 = Math.cbrt(l_);
  const m3 = Math.cbrt(m_);
  const s3 = Math.cbrt(s_);

  const L = 0.2104542553 * l3 + 0.793617785 * m3 - 0.0040720468 * s3;
  const A = 1.9779984951 * l3 - 2.428592205 * m3 + 0.4505937099 * s3;
  const B = 0.0259040371 * l3 + 0.7827717662 * m3 - 0.808675766 * s3;

  const c = Math.sqrt(A * A + B * B);
  let h = (Math.atan2(B, A) * 180) / Math.PI;
  if (h < 0) h += 360;

  return { l: L, c, h, alpha };
}

/** Convert an OKLCH Color to sRGB components (0–1, possibly out of gamut). */
export function colorToSrgb(color: Color): { r: number; g: number; b: number } {
  const hRad = (color.h * Math.PI) / 180;
  const A = color.c * Math.cos(hRad);
  const B = color.c * Math.sin(hRad);
  const L = color.l;

  const l3 = L + 0.3963377774 * A + 0.2158037573 * B;
  const m3 = L - 0.1055613458 * A - 0.0638541728 * B;
  const s3 = L - 0.0894841775 * A - 1.291485548 * B;

  const l_ = l3 * l3 * l3;
  const m_ = m3 * m3 * m3;
  const s_ = s3 * s3 * s3;

  const lr = 4.0767416621 * l_ - 3.3077115913 * m_ + 0.2309699292 * s_;
  const lg = -1.2684380046 * l_ + 2.6097574011 * m_ - 0.3413193965 * s_;
  const lb = -0.0041960863 * l_ - 0.7034186147 * m_ + 1.707614701 * s_;

  return { r: linearToSrgb(lr), g: linearToSrgb(lg), b: linearToSrgb(lb) };
}

/** Is the color representable in sRGB without clipping? */
function inSrgbGamut(color: Color): boolean {
  const { r, g, b } = colorToSrgb(color);
  const eps = 1e-6;
  return r >= -eps && r <= 1 + eps && g >= -eps && g <= 1 + eps && b >= -eps && b <= 1 + eps;
}

/**
 * Map a color into sRGB gamut by binary-searching chroma downward
 * (hue-preserving, per CSS Color 4), rather than clipping RGB channels.
 */
export function clampToGamut(color: Color): Color {
  if (color.l <= 0) return { l: 0, c: 0, h: color.h, alpha: color.alpha };
  if (color.l >= 1) return { l: 1, c: 0, h: color.h, alpha: color.alpha };
  if (inSrgbGamut(color)) return color;

  let lo = 0;
  let hi = color.c;
  for (let i = 0; i < 20; i++) {
    const mid = (lo + hi) / 2;
    if (inSrgbGamut({ ...color, c: mid })) lo = mid;
    else hi = mid;
  }
  return { ...color, c: lo };
}

// ── Formatting ──────────────────────────────────────────────────────

/** Format as '#rrggbb' or '#rrggbbaa' (gamut-mapped into sRGB). */
export function formatColor(color: Color): string {
  const mapped = clampToGamut(color);
  const { r, g, b } = colorToSrgb(mapped);
  const to255 = (v: number) => Math.max(0, Math.min(255, Math.round(v * 255)));
  const hex = (v: number) => to255(v).toString(16).padStart(2, '0');
  const base = `#${hex(r)}${hex(g)}${hex(b)}`;
  if (mapped.alpha < 1) return `${base}${hex(mapped.alpha)}`;
  return base;
}

// ── Contrast ────────────────────────────────────────────────────────

export type ContrastAlgorithm = 'wcag2';

/** WCAG 2.x relative luminance of a color (alpha ignored). */
function relativeLuminance(color: Color): number {
  const { r, g, b } = colorToSrgb(clampToGamut(color));
  const clamp01 = (v: number) => Math.max(0, Math.min(1, v));
  return (
    0.2126 * srgbToLinear(clamp01(r)) +
    0.7152 * srgbToLinear(clamp01(g)) +
    0.0722 * srgbToLinear(clamp01(b))
  );
}

/**
 * Contrast ratio between two colors. The algorithm is a named, swappable
 * parameter (the CSS `contrast-color()` hedge): only 'wcag2' is
 * implemented today; APCA / WCAG3 can be added without changing callers.
 * Returns null for an unknown algorithm.
 */
export function contrastRatio(
  a: Color,
  b: Color,
  algorithm: ContrastAlgorithm = 'wcag2',
): number | null {
  if (algorithm !== 'wcag2') return null;
  const la = relativeLuminance(a);
  const lb = relativeLuminance(b);
  const [hi, lo] = la >= lb ? [la, lb] : [lb, la];
  return (hi + 0.05) / (lo + 0.05);
}
