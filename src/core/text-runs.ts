/**
 * Text-run helpers — shared logic for the inline-run text model (layer 1;
 * see design-decisions.md → Open Questions → "Text layout model
 * (pretext-level)" → Inline model).
 *
 * A text node's content is either a plain `content: string` or an array
 * of styled `runs: TextRun[]` (mutually exclusive; `runs` wins when
 * present). Everything that only needs the plain characters — text
 * projection, wrapping/measurement, hit-testing, quality checks — goes
 * through `textOf()`. Renderers that paint per-run styling use
 * `sliceRuns()` to map a character range (e.g. one wrapped line) back
 * onto the runs that cover it, splitting a run if the range falls
 * mid-run.
 */

import type { NodeProps, TextRun } from './types.js';

/** Plain-text content of a text node: runs joined, or the content string. */
export function textOf(props: Pick<NodeProps, 'content' | 'runs'>): string {
  if (props.runs) return props.runs.map((r) => r.text).join('');
  return props.content ?? '';
}

/** Absolute start offset of each run within the joined plain text. */
function runOffsets(runs: TextRun[]): number[] {
  const offsets: number[] = [];
  let pos = 0;
  for (const run of runs) {
    offsets.push(pos);
    pos += run.text.length;
  }
  return offsets;
}

export interface RunSegment {
  text: string;
  run: TextRun;
}

/**
 * The runs (or partial runs) covering the [start, end) character range of
 * the joined plain text. A run whose text straddles the range boundary is
 * sliced to just the overlapping substring, so this works for both hard
 * line breaks that fall on run boundaries and mid-run wrap points.
 */
export function sliceRuns(runs: TextRun[], start: number, end: number): RunSegment[] {
  const offsets = runOffsets(runs);
  const segments: RunSegment[] = [];
  for (let i = 0; i < runs.length; i++) {
    const run = runs[i];
    const runStart = offsets[i];
    const runEnd = runStart + run.text.length;
    const segStart = Math.max(start, runStart);
    const segEnd = Math.min(end, runEnd);
    if (segStart < segEnd) {
      segments.push({ text: run.text.slice(segStart - runStart, segEnd - runStart), run });
    }
  }
  return segments;
}

export interface LineOffset {
  start: number;
  end: number;
}

/** Line offsets for a plain text split on '\n' only (no word wrap). */
export function hardLineOffsets(text: string): LineOffset[] {
  const lines: LineOffset[] = [];
  let start = 0;
  for (const line of text.split('\n')) {
    lines.push({ start, end: start + line.length });
    start += line.length + 1;
  }
  return lines;
}

/** The text a field shows: its value, or a star for each character of a password. */
export function shownValue(props: Pick<NodeProps, 'value' | 'flags'>): string | undefined {
  return props.flags?.includes('secret') ? props.value?.replace(/./gsu, '*') : props.value;
}

/** For renderers with only two weights. */
export function isBold(weight: number | undefined): boolean {
  return (weight ?? 400) >= 600;
}
