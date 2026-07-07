/**
 * Harness cell-carrier integration tests.
 *
 * The TestHarness routes the full cell event model through the
 * encode→decode pipeline: SUBSCRIBE flushes to the viewer, UPDATE/ERROR
 * flow back to the app, ENV is delivered on start and resize, and
 * sendInput enters through the viewer so input cells fire.
 *
 * settings-form registers NO legacy onInput handler — everything below
 * only works if the cell carrier is actually routed.
 */

import { describe, it, expect, afterEach } from 'vitest';
import { TestHarness } from '../../src/harness/harness.js';
import { createTreePatchBackend } from '../../src/protocol/variants/tree-patch/index.js';
import { createHeadlessViewer } from '../../src/viewer/headless/index.js';
import { settingsFormApp } from '../../src/test-apps/settings-form.js';
import { gitLogApp, type GitLogData } from '../../src/test-apps/git-log.js';
import { MessageType } from '../../src/core/types.js';
import type { AppFactory } from '../../src/core/types.js';

const NAME_INPUT = 11;
const EMAIL_INPUT = 13;
const SAVE_BUTTON = 20;

function fakeGit(): GitLogData {
  const commits = [
    { hash: 'aaa111deadbeef', shortHash: 'aaa111', subject: 'Add widget', author: 'Ada', date: '2026-01-01' },
    { hash: 'bbb222cafef00d', shortHash: 'bbb222', subject: 'Fix crash', author: 'Lin', date: '2026-01-02' },
  ];
  return { repoLabel: 'demo', commits, getDiff: (hash) => `DIFF[${hash}]` };
}

function startHarness(app: AppFactory, env?: { displayWidth: number; displayHeight: number }) {
  const harness = new TestHarness({
    app,
    protocol: createTreePatchBackend(),
    viewer: createHeadlessViewer(),
    env,
  });
  harness.start();
  return harness;
}

describe('TestHarness cell carrier', () => {
  let harness: TestHarness | null = null;

  afterEach(() => {
    harness?.stop();
    harness = null;
  });

  it('SUBSCRIBE crosses the pipeline and preference elicitation is answered', () => {
    harness = startHarness(settingsFormApp);
    // The color-scheme subscription was answered under viewer policy and
    // the app patched its note — no legacy input handler involved.
    expect(harness.getTextProjection()).toContain('Appearance: light');
    // The SUBSCRIBE message itself went app→viewer through encode/decode.
    const subs = harness.getMessageLog().filter(
      (m) => m.direction === 'app-to-viewer' && m.type === MessageType.SUBSCRIBE,
    );
    expect(subs.length).toBeGreaterThan(0);
  });

  it('input cells round-trip as UPDATE: text commit + click drive the form', () => {
    harness = startHarness(settingsFormApp);

    harness.sendInput({ kind: 'value_change', target: EMAIL_INPUT, value: 'not-an-email' });
    harness.sendInput({ kind: 'click', target: SAVE_BUTTON });
    expect(harness.getTextProjection()).toContain('Enter a valid email address');

    harness.sendInput({ kind: 'value_change', target: NAME_INPUT, value: 'Sam' });
    harness.sendInput({ kind: 'value_change', target: EMAIL_INPUT, value: 'sam@example.org' });
    harness.sendInput({ kind: 'click', target: SAVE_BUTTON });
    expect(harness.getTextProjection()).toContain('Saved Sam <sam@example.org>');

    // The UPDATE frames were recorded viewer→app.
    const updates = harness.getMessageLog().filter(
      (m) => m.direction === 'viewer-to-app' && m.type === MessageType.UPDATE,
    );
    expect(updates.length).toBeGreaterThan(0);
  });

  it('focused-node subscription reaches the app', () => {
    harness = startHarness(settingsFormApp);
    harness.sendInput({ kind: 'focus', target: NAME_INPUT });
    expect(harness.getTextProjection()).toContain('Editing display name');
  });

  it('ENV is delivered on start and resize flips the git-log breakpoint', () => {
    harness = startHarness(gitLogApp(fakeGit()), { displayWidth: 800, displayHeight: 600 });
    const bodyDirection = () => harness!.getTree().nodeIndex.get(4)!.props.direction;
    expect(bodyDirection()).toBe('row');

    harness.resize(400, 600);
    expect(bodyDirection()).toBe('column');
    expect(harness.getTextProjection()).toContain('Add widget');

    harness.resize(900, 600);
    expect(bodyDirection()).toBe('row');
  });
});
