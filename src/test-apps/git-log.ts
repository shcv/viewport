/**
 * git-log — a commit browser + diff viewer.
 *
 * This is the vertical-slice flagship app. It exists to prove the
 * "tri-consumption" thesis end-to-end over a real transport:
 *
 *   one emission  →  (1) a human render
 *                    (2) a clean copy-paste / a11y text projection
 *                    (3) an agent-drivable surface (click a commit → see its diff)
 *
 * The app is deliberately data-source-agnostic: it takes a `GitLogData`
 * provider so tests can inject fixed commits (deterministic) while the
 * live demo reads real `git log` / `git show` output from a repo.
 *
 * Protocol features exercised: TREE (initial), PATCH(set) (on selection),
 * INPUT(click) round-trip, scroll region, nested flex layout, text
 * projection of the whole tree.
 */

import { execFileSync } from 'node:child_process';
import * as path from 'node:path';
import { defineApp } from '../app-sdk/app.js';
import { cellInput } from '../app-sdk/input.js';
import {
  box,
  column,
  text,
  scroll,
  separator,
  clickable,
  heading,
} from '../app-sdk/components.js';
import type { AppFactory, TextRun } from '../core/types.js';
import { TokenSlot } from '../core/slots.js';

// ── Data model ─────────────────────────────────────────────────────

export interface Commit {
  hash: string;
  shortHash: string;
  subject: string;
  author: string;
  date: string;
}

export interface GitLogData {
  /** Label shown in the header (e.g. the repo name). */
  repoLabel: string;
  /** Commits, newest first. */
  commits: Commit[];
  /** Fetch the diff text for a commit hash. */
  getDiff(hash: string): string;
}

// ── Stable node IDs ────────────────────────────────────────────────
//
// Fixed IDs make the tree patchable and the clickable targets stable so
// an agent (or the viewer) can address them. Commit row i is a clickable
// box with id COMMIT_ROW_BASE + i; the detail pane is patched by id.

const ROOT = 1;
const HEADING = 2;
const RULE = 3;
const BODY = 4;
const LIST = 10;
const DETAIL = 20;
const DETAIL_TITLE = 21;
const DETAIL_BODY = 22;
const COMMIT_ROW_BASE = 100; // clickable box for commit i
const COMMIT_TEXT_BASE = 300; // text inside commit row i

// ── Diff → inline runs ──────────────────────────────────────────────
//
// One run per diff line, colored by its leading marker through the
// standard status tokens (never a literal color — status-board does the
// same). Each run's text keeps its trailing '\n' so the runs concatenate
// back to exactly `diffText` for projection purposes (see
// core/text-runs.ts → textOf); wrapping/line-splitting stays the
// viewer's job (layer 1: styled runs, not a diff-specific text model).

function diffLineRun(line: string, isLast: boolean): TextRun {
  const text = isLast ? line : `${line}\n`;
  if (line.startsWith('+') && !line.startsWith('+++')) return { text, color: TokenSlot.SUCCESS };
  if (line.startsWith('-') && !line.startsWith('---')) return { text, color: TokenSlot.ERROR };
  if (line.startsWith('@@')) return { text, color: TokenSlot.INFO, weight: 'bold' };
  if (line.startsWith('diff ') || line.startsWith('index ') || line.startsWith('+++') || line.startsWith('---')) {
    return { text, color: TokenSlot.TEXT_SECONDARY };
  }
  return { text };
}

function diffToRuns(diffText: string): TextRun[] {
  const lines = diffText.split('\n');
  return lines.map((line, i) => diffLineRun(line, i === lines.length - 1));
}

// ── App ────────────────────────────────────────────────────────────

/** Build the git-log app around a data provider. */
export function gitLogApp(data: GitLogData): AppFactory {
  return defineApp({
    name: 'git-log',
    description: 'Browse git commits and view diffs',
    setup(conn) {
      let selected = 0;

      const detailTitle = (i: number): string => {
        const c = data.commits[i];
        return c
          ? `${c.shortHash} — ${c.subject}   (${c.author}, ${c.date})`
          : '(no commit selected)';
      };
      const detailBody = (i: number): TextRun[] => {
        const c = data.commits[i];
        return c ? diffToRuns(data.getDiff(c.hash)) : [];
      };

      // Two runs: a muted short hash, then the subject in the node's
      // default color — a label + colored value on one line.
      const commitRow = (c: Commit, i: number) =>
        clickable({ id: COMMIT_ROW_BASE + i, direction: 'row', gap: 1, padding: [0, 1] }, [
          text({
            id: COMMIT_TEXT_BASE + i,
            runs: [
              { text: c.shortHash, color: TokenSlot.TEXT_SECONDARY },
              { text: `  ${c.subject}` },
            ],
          }),
        ]);

      // Structural adaptation is the app's job (reflow-only viewer): when
      // the viewport is narrow, the two-pane row collapses to a stacked
      // column. The threshold is an app decision over raw ENV dimensions.
      const NARROW_WIDTH = 500;
      const narrow = () => conn.width < NARROW_WIDTH;

      const build = () =>
        column({ id: ROOT, padding: 1, gap: 1 }, [
          heading(`Git Log — ${data.repoLabel}`, HEADING),
          separator(RULE),
          box({ id: BODY, direction: narrow() ? 'column' : 'row', gap: 2, flex: 1 }, [
            scroll(
              { id: LIST, direction: 'column', minWidth: narrow() ? undefined : 44 },
              data.commits.map((c, i) => commitRow(c, i)),
            ),
            column({ id: DETAIL, gap: 1, flex: 1 }, [
              text({ id: DETAIL_TITLE, content: detailTitle(selected), weight: 'bold' }),
              text({ id: DETAIL_BODY, runs: detailBody(selected) }),
            ]),
          ]),
        ]);

      let wasNarrow = narrow();
      conn.setTree(build());

      // Resize is just another ENV: rebuild only when the breakpoint
      // predicate actually flips (fine reflow within a class is the
      // viewer's job).
      conn.onResize(() => {
        if (narrow() !== wasNarrow) {
          wasNarrow = narrow();
          conn.setTree(build());
        }
      });

      cellInput(conn).onClick((click) => {
        if (
          typeof click.target === 'number' &&
          click.target >= COMMIT_ROW_BASE &&
          click.target < COMMIT_ROW_BASE + data.commits.length
        ) {
          selected = click.target - COMMIT_ROW_BASE;
          // Two pure `set` patches to distinct targets — coalesces cleanly
          // into one PATCH message on flush.
          conn.patch([
            { target: DETAIL_TITLE, set: { content: detailTitle(selected) } },
            { target: DETAIL_BODY, set: { runs: detailBody(selected) } },
          ]);
        }
      });
    },
  });
}

// ── Real git data source (for the live demo) ───────────────────────

const UNIT = '\x1f'; // ASCII unit separator, safe field delimiter

/**
 * Read real commits from a git repository via `git log` / `git show`.
 * Falls back to an empty commit list if `cwd` is not a git repo.
 */
export function realGitSource(cwd: string, limit = 20): GitLogData {
  let commits: Commit[] = [];
  try {
    const out = execFileSync(
      'git',
      ['-C', cwd, 'log', `-n${limit}`, `--pretty=format:%H${UNIT}%h${UNIT}%s${UNIT}%an${UNIT}%ad`, '--date=short'],
      { encoding: 'utf8' },
    );
    commits = out
      .split('\n')
      .filter(Boolean)
      .map((line) => {
        const [hash, shortHash, subject, author, date] = line.split(UNIT);
        return { hash, shortHash, subject, author, date };
      });
  } catch {
    commits = [];
  }

  return {
    repoLabel: path.basename(path.resolve(cwd)),
    commits,
    getDiff(hash: string): string {
      try {
        const diff = execFileSync(
          'git',
          ['-C', cwd, 'show', '--stat', '--patch', '--no-color', hash],
          { encoding: 'utf8', maxBuffer: 16 * 1024 * 1024 },
        );
        // Cap so a huge commit doesn't dominate the demo.
        return diff.length > 6000 ? `${diff.slice(0, 6000)}\n… (truncated)` : diff;
      } catch (err) {
        return `(could not read diff for ${hash}: ${(err as Error).message})`;
      }
    },
  };
}
