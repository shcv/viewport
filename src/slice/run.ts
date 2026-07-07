/**
 * Live vertical-slice demo.
 *
 *   npx tsx src/slice/run.ts [path-to-repo]
 *
 * Reads REAL commits from a git repo, renders the git-log app to an ANSI
 * viewer over a real Unix socket, then demonstrates all three consumptions
 * off the same emission:
 *
 *   (1) human render      — the ANSI screenshot
 *   (2) text projection   — copy-paste / accessibility text
 *   (3) agent drive       — programmatically select a commit; the click
 *                           round-trips to the app, which patches the diff
 *                           pane, and the update round-trips back.
 */

import { createAnsiViewer } from '../viewer/ansi/index.js';
import { E2ESession } from './session.js';
import { gitLogApp, realGitSource } from '../test-apps/git-log.js';

function rule(title: string): void {
  console.log(`\n${'━'.repeat(78)}\n${title}\n${'━'.repeat(78)}`);
}

async function main(): Promise<void> {
  const repo = process.argv[2] ?? process.cwd();
  const source = realGitSource(repo, 12);

  if (source.commits.length === 0) {
    console.error(`No commits found in ${repo} (is it a git repository?).`);
    process.exit(1);
  }

  const session = new E2ESession(gitLogApp(source), {
    viewer: createAnsiViewer(),
    width: 760, // ≈ 95 cells wide
    height: 360, // ≈ 22 rows tall
  });
  await session.start();

  rule('(1) HUMAN RENDER — ANSI screenshot (initial: commit 0 selected)');
  console.log((await session.screenshot()).data);

  rule('(2) TEXT PROJECTION — copy-paste / accessibility (same emission)');
  console.log(session.getTextProjection().slice(0, 1400));

  // (3) Agent drive: select the second commit by its short hash.
  const target = source.commits[Math.min(1, source.commits.length - 1)];
  rule(`(3) AGENT DRIVE — locate & click commit ${target.shortHash} ("${target.subject}")`);
  const clickedId = await session.clickByText(target.shortHash);
  await session.waitForText(target.hash); // git show prints the full hash in the diff
  console.log(`Clicked clickable node #${clickedId}; diff round-tripped back.\n`);
  console.log((await session.screenshot()).data);

  rule('BYTES ACTUALLY CROSSED THE WIRE (not a direct call)');
  console.log(session.counters);

  await session.close();
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
