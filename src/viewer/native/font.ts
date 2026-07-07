/**
 * Embedded 5×7 bitmap font for the native pixel viewer.
 *
 * Glyphs are authored as ASCII art ('X' = on) so they are reviewable and
 * testable without any binary blob or system font dependency. The glyph
 * cell is 6×12 px at scale 1 (5×7 ink + 1 px advance gap + leading);
 * larger font sizes render by integer scaling, which keeps the renderer
 * deterministic across platforms — a property the reflow-only contract
 * relies on (text measurement is pure computation, see roadmap §5.5).
 */

export const GLYPH_W = 5;
export const GLYPH_H = 7;
/** Horizontal advance per character at scale 1 (5 px ink + 1 px gap). */
export const ADVANCE = 6;
/** Line height at scale 1 (7 px ink + leading). */
export const LINE_HEIGHT = 12;
/** Ink starts this many pixels below the line top. */
export const ASCENT_PAD = 2;
/** The font is designed for this nominal px size. */
export const BASE_SIZE = 12;

/** Integer scale factor for a requested font size in px. */
export function scaleFor(size: number | undefined): number {
  if (!size || size <= 0) return 1;
  return Math.max(1, Math.round(size / BASE_SIZE));
}

/** Measured advance width of a string in px at the given scale. */
export function textWidth(text: string, scale = 1): number {
  return [...text].length * ADVANCE * scale;
}

const G: Record<string, string[]> = {};

function def(ch: string, rows: string[]): void {
  G[ch] = rows;
}

// ── Basic punctuation ───────────────────────────────────────────────

def(' ', ['.....', '.....', '.....', '.....', '.....', '.....', '.....']);
def('!', ['..X..', '..X..', '..X..', '..X..', '..X..', '.....', '..X..']);
def('"', ['.X.X.', '.X.X.', '.....', '.....', '.....', '.....', '.....']);
def('#', ['.X.X.', '.X.X.', 'XXXXX', '.X.X.', 'XXXXX', '.X.X.', '.X.X.']);
def('$', ['..X..', '.XXXX', 'X.X..', '.XXX.', '..X.X', 'XXXX.', '..X..']);
def('%', ['XX..X', 'XX..X', '...X.', '..X..', '.X...', 'X..XX', 'X..XX']);
def('&', ['.XX..', 'X..X.', 'X.X..', '.X...', 'X.X.X', 'X..X.', '.XX.X']);
def("'", ['..X..', '..X..', '.....', '.....', '.....', '.....', '.....']);
def('(', ['...X.', '..X..', '.X...', '.X...', '.X...', '..X..', '...X.']);
def(')', ['.X...', '..X..', '...X.', '...X.', '...X.', '..X..', '.X...']);
def('*', ['.....', '..X..', 'X.X.X', '.XXX.', 'X.X.X', '..X..', '.....']);
def('+', ['.....', '..X..', '..X..', 'XXXXX', '..X..', '..X..', '.....']);
def(',', ['.....', '.....', '.....', '.....', '..XX.', '..X..', '.X...']);
def('-', ['.....', '.....', '.....', '.XXX.', '.....', '.....', '.....']);
def('.', ['.....', '.....', '.....', '.....', '.....', '.XX..', '.XX..']);
def('/', ['....X', '....X', '...X.', '..X..', '.X...', 'X....', 'X....']);

// ── Digits ──────────────────────────────────────────────────────────

def('0', ['.XXX.', 'X...X', 'X..XX', 'X.X.X', 'XX..X', 'X...X', '.XXX.']);
def('1', ['..X..', '.XX..', '..X..', '..X..', '..X..', '..X..', '.XXX.']);
def('2', ['.XXX.', 'X...X', '....X', '...X.', '..X..', '.X...', 'XXXXX']);
def('3', ['XXXXX', '...X.', '..X..', '...X.', '....X', 'X...X', '.XXX.']);
def('4', ['...X.', '..XX.', '.X.X.', 'X..X.', 'XXXXX', '...X.', '...X.']);
def('5', ['XXXXX', 'X....', 'XXXX.', '....X', '....X', 'X...X', '.XXX.']);
def('6', ['..XX.', '.X...', 'X....', 'XXXX.', 'X...X', 'X...X', '.XXX.']);
def('7', ['XXXXX', '....X', '...X.', '..X..', '..X..', '..X..', '..X..']);
def('8', ['.XXX.', 'X...X', 'X...X', '.XXX.', 'X...X', 'X...X', '.XXX.']);
def('9', ['.XXX.', 'X...X', 'X...X', '.XXXX', '....X', '...X.', '.XX..']);

def(':', ['.....', '.XX..', '.XX..', '.....', '.XX..', '.XX..', '.....']);
def(';', ['.....', '.XX..', '.XX..', '.....', '.XX..', '.X...', 'X....']);
def('<', ['...X.', '..X..', '.X...', 'X....', '.X...', '..X..', '...X.']);
def('=', ['.....', '.....', 'XXXXX', '.....', 'XXXXX', '.....', '.....']);
def('>', ['.X...', '..X..', '...X.', '....X', '...X.', '..X..', '.X...']);
def('?', ['.XXX.', 'X...X', '....X', '...X.', '..X..', '.....', '..X..']);
def('@', ['.XXX.', 'X...X', '....X', '.XX.X', 'X.X.X', 'X.X.X', '.XXX.']);

// ── Uppercase ───────────────────────────────────────────────────────

def('A', ['.XXX.', 'X...X', 'X...X', 'XXXXX', 'X...X', 'X...X', 'X...X']);
def('B', ['XXXX.', 'X...X', 'X...X', 'XXXX.', 'X...X', 'X...X', 'XXXX.']);
def('C', ['.XXX.', 'X...X', 'X....', 'X....', 'X....', 'X...X', '.XXX.']);
def('D', ['XXXX.', 'X...X', 'X...X', 'X...X', 'X...X', 'X...X', 'XXXX.']);
def('E', ['XXXXX', 'X....', 'X....', 'XXXX.', 'X....', 'X....', 'XXXXX']);
def('F', ['XXXXX', 'X....', 'X....', 'XXXX.', 'X....', 'X....', 'X....']);
def('G', ['.XXX.', 'X...X', 'X....', 'X.XXX', 'X...X', 'X...X', '.XXXX']);
def('H', ['X...X', 'X...X', 'X...X', 'XXXXX', 'X...X', 'X...X', 'X...X']);
def('I', ['.XXX.', '..X..', '..X..', '..X..', '..X..', '..X..', '.XXX.']);
def('J', ['..XXX', '...X.', '...X.', '...X.', '...X.', 'X..X.', '.XX..']);
def('K', ['X...X', 'X..X.', 'X.X..', 'XX...', 'X.X..', 'X..X.', 'X...X']);
def('L', ['X....', 'X....', 'X....', 'X....', 'X....', 'X....', 'XXXXX']);
def('M', ['X...X', 'XX.XX', 'X.X.X', 'X.X.X', 'X...X', 'X...X', 'X...X']);
def('N', ['X...X', 'XX..X', 'X.X.X', 'X..XX', 'X...X', 'X...X', 'X...X']);
def('O', ['.XXX.', 'X...X', 'X...X', 'X...X', 'X...X', 'X...X', '.XXX.']);
def('P', ['XXXX.', 'X...X', 'X...X', 'XXXX.', 'X....', 'X....', 'X....']);
def('Q', ['.XXX.', 'X...X', 'X...X', 'X...X', 'X.X.X', 'X..X.', '.XX.X']);
def('R', ['XXXX.', 'X...X', 'X...X', 'XXXX.', 'X.X..', 'X..X.', 'X...X']);
def('S', ['.XXXX', 'X....', 'X....', '.XXX.', '....X', '....X', 'XXXX.']);
def('T', ['XXXXX', '..X..', '..X..', '..X..', '..X..', '..X..', '..X..']);
def('U', ['X...X', 'X...X', 'X...X', 'X...X', 'X...X', 'X...X', '.XXX.']);
def('V', ['X...X', 'X...X', 'X...X', 'X...X', '.X.X.', '.X.X.', '..X..']);
def('W', ['X...X', 'X...X', 'X...X', 'X.X.X', 'X.X.X', 'XX.XX', 'X...X']);
def('X', ['X...X', 'X...X', '.X.X.', '..X..', '.X.X.', 'X...X', 'X...X']);
def('Y', ['X...X', 'X...X', '.X.X.', '..X..', '..X..', '..X..', '..X..']);
def('Z', ['XXXXX', '....X', '...X.', '..X..', '.X...', 'X....', 'XXXXX']);

def('[', ['.XXX.', '.X...', '.X...', '.X...', '.X...', '.X...', '.XXX.']);
def('\\', ['X....', 'X....', '.X...', '..X..', '...X.', '....X', '....X']);
def(']', ['.XXX.', '...X.', '...X.', '...X.', '...X.', '...X.', '.XXX.']);
def('^', ['..X..', '.X.X.', 'X...X', '.....', '.....', '.....', '.....']);
def('_', ['.....', '.....', '.....', '.....', '.....', '.....', 'XXXXX']);
def('`', ['.X...', '..X..', '.....', '.....', '.....', '.....', '.....']);

// ── Lowercase ───────────────────────────────────────────────────────

def('a', ['.....', '.....', '.XXX.', '....X', '.XXXX', 'X...X', '.XXXX']);
def('b', ['X....', 'X....', 'XXXX.', 'X...X', 'X...X', 'X...X', 'XXXX.']);
def('c', ['.....', '.....', '.XXX.', 'X....', 'X....', 'X...X', '.XXX.']);
def('d', ['....X', '....X', '.XXXX', 'X...X', 'X...X', 'X...X', '.XXXX']);
def('e', ['.....', '.....', '.XXX.', 'X...X', 'XXXXX', 'X....', '.XXX.']);
def('f', ['..XX.', '.X..X', '.X...', 'XXX..', '.X...', '.X...', '.X...']);
def('g', ['.....', '.XXXX', 'X...X', 'X...X', '.XXXX', '....X', '.XXX.']);
def('h', ['X....', 'X....', 'XXXX.', 'X...X', 'X...X', 'X...X', 'X...X']);
def('i', ['..X..', '.....', '.XX..', '..X..', '..X..', '..X..', '.XXX.']);
def('j', ['...X.', '.....', '..XX.', '...X.', '...X.', 'X..X.', '.XX..']);
def('k', ['X....', 'X....', 'X..X.', 'X.X..', 'XX...', 'X.X..', 'X..X.']);
def('l', ['.XX..', '..X..', '..X..', '..X..', '..X..', '..X..', '.XXX.']);
def('m', ['.....', '.....', 'XX.X.', 'X.X.X', 'X.X.X', 'X.X.X', 'X.X.X']);
def('n', ['.....', '.....', 'XXXX.', 'X...X', 'X...X', 'X...X', 'X...X']);
def('o', ['.....', '.....', '.XXX.', 'X...X', 'X...X', 'X...X', '.XXX.']);
def('p', ['.....', 'XXXX.', 'X...X', 'X...X', 'XXXX.', 'X....', 'X....']);
def('q', ['.....', '.XXXX', 'X...X', 'X...X', '.XXXX', '....X', '....X']);
def('r', ['.....', '.....', 'X.XX.', 'XX..X', 'X....', 'X....', 'X....']);
def('s', ['.....', '.....', '.XXXX', 'X....', '.XXX.', '....X', 'XXXX.']);
def('t', ['.X...', '.X...', 'XXX..', '.X...', '.X...', '.X..X', '..XX.']);
def('u', ['.....', '.....', 'X...X', 'X...X', 'X...X', 'X..XX', '.XX.X']);
def('v', ['.....', '.....', 'X...X', 'X...X', 'X...X', '.X.X.', '..X..']);
def('w', ['.....', '.....', 'X...X', 'X...X', 'X.X.X', 'X.X.X', '.X.X.']);
def('x', ['.....', '.....', 'X...X', '.X.X.', '..X..', '.X.X.', 'X...X']);
def('y', ['.....', '.....', 'X...X', 'X...X', '.XXXX', '....X', '.XXX.']);
def('z', ['.....', '.....', 'XXXXX', '...X.', '..X..', '.X...', 'XXXXX']);

def('{', ['...XX', '..X..', '..X..', '.X...', '..X..', '..X..', '...XX']);
def('|', ['..X..', '..X..', '..X..', '..X..', '..X..', '..X..', '..X..']);
def('}', ['XX...', '..X..', '..X..', '...X.', '..X..', '..X..', 'XX...']);
def('~', ['.....', '.....', '.X...', 'X.X.X', '...X.', '.....', '.....']);

// ── Useful non-ASCII extras (status glyphs, rules, ellipsis) ────────

def('—', ['.....', '.....', '.....', 'XXXXX', '.....', '.....', '.....']);
def('–', ['.....', '.....', '.....', '.XXX.', '.....', '.....', '.....']);
def('•', ['.....', '.....', '.XX..', 'XXXX.', 'XXXX.', '.XX..', '.....']);
def('✖', ['.....', 'X...X', '.X.X.', '..X..', '.X.X.', 'X...X', '.....']);
def('◌', ['.....', '.X.X.', 'X...X', '.....', 'X...X', '.X.X.', '.....']);
def('●', ['.....', '.XXX.', 'XXXXX', 'XXXXX', 'XXXXX', '.XXX.', '.....']);
def('○', ['.....', '.XXX.', 'X...X', 'X...X', 'X...X', '.XXX.', '.....']);
def('─', ['.....', '.....', '.....', 'XXXXX', '.....', '.....', '.....']);
def('│', ['..X..', '..X..', '..X..', '..X..', '..X..', '..X..', '..X..']);
def('·', ['.....', '.....', '.....', '.XX..', '.XX..', '.....', '.....']);
def('…', ['.....', '.....', '.....', '.....', '.....', 'X.X.X', 'X.X.X']);
def('→', ['.....', '..X..', '...X.', 'XXXXX', '...X.', '..X..', '.....']);
def('←', ['.....', '..X..', '.X...', 'XXXXX', '.X...', '..X..', '.....']);
def('↑', ['..X..', '.XXX.', 'X.X.X', '..X..', '..X..', '..X..', '.....']);
def('↓', ['.....', '..X..', '..X..', '..X..', 'X.X.X', '.XXX.', '..X..']);
def('✓', ['.....', '....X', '....X', '...X.', 'X.X..', 'XX...', '.X...']);
def('✗', ['.....', 'X...X', '.X.X.', '..X..', '.X.X.', 'X...X', '.....']);
def('▲', ['.....', '..X..', '..X..', '.XXX.', '.XXX.', 'XXXXX', '.....']);
def('▼', ['.....', 'XXXXX', '.XXX.', '.XXX.', '..X..', '..X..', '.....']);

/** Glyph used for characters the font doesn't cover. */
const FALLBACK = ['XXXXX', 'X...X', 'X...X', 'X...X', 'X...X', 'X...X', 'XXXXX'];

/**
 * Lowercase letters whose tails should drop below the baseline. Their
 * glyphs are authored within the 7-row cell; rendering shifts them down
 * 2 px (at scale 1) into the leading so 'p'/'g'/'y' don't read as caps.
 */
export const DESCENDERS: ReadonlySet<string> = new Set(['g', 'j', 'p', 'q', 'y']);

/**
 * Bitmap rows for a character: GLYPH_H strings of GLYPH_W where 'X' is on.
 */
export function glyph(ch: string): string[] {
  return G[ch] ?? FALLBACK;
}

/** Whether the font has real coverage for a character. */
export function hasGlyph(ch: string): boolean {
  return ch in G;
}
