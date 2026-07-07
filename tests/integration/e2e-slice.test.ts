/**
 * Vertical-slice proof: one app emission, three consumptions, over a REAL
 * transport (a Unix socket), with INPUT round-tripping back to the app.
 *
 * This is the test that defeats the "nothing crosses the wire" gap: the
 * app serializes frames, they cross a kernel socket, the viewer decodes
 * and renders them, an injected click is serialized back to the app, the
 * app patches its tree, and that patch crosses the wire again.
 */

import { describe, it, expect, afterEach } from 'vitest';
import { E2ESession } from '../../src/slice/session.js';
import { gitLogApp, type GitLogData } from '../../src/test-apps/git-log.js';

function fakeSource(): GitLogData {
  const commits = [
    { hash: 'aaa111deadbeef', shortHash: 'aaa111', subject: 'Add widget', author: 'Ada', date: '2026-01-01' },
    { hash: 'bbb222cafef00d', shortHash: 'bbb222', subject: 'Fix crash', author: 'Lin', date: '2026-01-02' },
    { hash: 'ccc333feedface', shortHash: 'ccc333', subject: 'Docs update', author: 'Sam', date: '2026-01-03' },
  ];
  return {
    repoLabel: 'demo',
    commits,
    getDiff: (hash) => `DIFF[${hash}]\n+ added line\n- removed line`,
  };
}

let session: E2ESession | null = null;
afterEach(async () => {
  await session?.close();
  session = null;
});

describe('vertical slice: git-log over a real socket', () => {
  it('renders the initial tree after crossing the wire', async () => {
    session = new E2ESession(gitLogApp(fakeSource()));
    await session.start();

    const projection = session.getTextProjection();
    expect(projection).toContain('Git Log — demo');
    expect(projection).toContain('Add widget');
    expect(projection).toContain('Fix crash');
    expect(projection).toContain('Docs update');

    // Bytes genuinely crossed the transport (not a direct processMessage call).
    expect(session.counters.appFramesSent).toBeGreaterThanOrEqual(1);
    expect(session.counters.viewerFramesReceived).toBeGreaterThanOrEqual(1);
  });

  it('consumption 1+2: the same emission yields a human render and a text projection', async () => {
    session = new E2ESession(gitLogApp(fakeSource()));
    await session.start();

    // (2) text projection — copy-paste / accessibility surface
    const projection = session.getTextProjection();
    expect(projection).toContain('DIFF[aaa111deadbeef]'); // default selection = commit 0

    // (1) human render — a screenshot off the same viewer state
    const shot = await session.screenshot();
    expect(shot.data.length).toBeGreaterThan(0);
  });

  it('consumption 3: an agent finds a commit by text, clicks it, and the diff round-trips back', async () => {
    session = new E2ESession(gitLogApp(fakeSource()));
    await session.start();

    // Before: commit 1's diff is not shown.
    expect(session.getTextProjection()).not.toContain('DIFF[bbb222cafef00d]');

    // Agent locates "Fix crash" and clicks it (id resolves to the clickable row).
    const clickedId = await session.clickByText('Fix crash');
    expect(clickedId).toBe(101); // COMMIT_ROW_BASE(100) + index 1

    // The click crossed the wire to the app, which patched the detail pane,
    // and that patch crossed back to the viewer.
    await session.waitForText('DIFF[bbb222cafef00d]');
    const projection = session.getTextProjection();
    expect(projection).toContain('bbb222 — Fix crash');
    expect(projection).toContain('DIFF[bbb222cafef00d]');
    // The previous selection's diff is gone (it was a PATCH(set), not an append).
    expect(projection).not.toContain('DIFF[aaa111deadbeef]');

    // The full UPDATE + PATCH round-trip actually moved bytes both directions.
    expect(session.counters.updateFramesSent).toBeGreaterThanOrEqual(1);
    expect(session.counters.appUpdateFramesReceived).toBeGreaterThanOrEqual(1);
    expect(session.counters.appFramesSent).toBeGreaterThanOrEqual(2); // TREE + PATCH
  });
});
