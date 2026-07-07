/**
 * MVP end-to-end tests — the settled design decisions running over a REAL
 * Unix socket:
 *
 *   - Standard tokens + theme switch + per-slot user override, all local
 *     (zero wire traffic), including derived-cell propagation.
 *   - Compound state values (hover viewer-set, current/invalid app-set).
 *   - DEFINE failure semantics: cycles and reserved-range writes fail
 *     atomically and report via ERROR frames back to the app.
 *   - The cell event model: SUBSCRIBE → input cells → UPDATE frames
 *     (settings-form registers no legacy input handler at all).
 *   - Preference elicitation as subscription (color-scheme).
 *   - ENV over the wire: optimistic startup + resize as a continuous
 *     advisory signal driving app-side structural adaptation.
 */

import { describe, it, expect, afterEach } from 'vitest';
import { E2ESession } from '../../src/slice/session.js';
import { gitLogApp, type GitLogData } from '../../src/test-apps/git-log.js';
import { statusBoardApp, DEMO_SERVICES } from '../../src/test-apps/status-board.js';
import { settingsFormApp } from '../../src/test-apps/settings-form.js';
import { defineApp } from '../../src/app-sdk/app.js';
import { column, text } from '../../src/app-sdk/components.js';
import { TokenSlot, PreferenceCell } from '../../src/core/slots.js';
import { createAnsiViewer } from '../../src/viewer/ansi/index.js';

function fakeGit(): GitLogData {
  const commits = [
    { hash: 'aaa111deadbeef', shortHash: 'aaa111', subject: 'Add widget', author: 'Ada', date: '2026-01-01' },
    { hash: 'bbb222cafef00d', shortHash: 'bbb222', subject: 'Fix crash', author: 'Lin', date: '2026-01-02' },
  ];
  return { repoLabel: 'demo', commits, getDiff: (hash) => `DIFF[${hash}]` };
}

let session: E2ESession | null = null;
afterEach(async () => {
  await session?.close();
  session = null;
});

// Node/slot IDs from the demo apps (kept in sync manually).
const SB_ROW_BASE = 100;
const SB_SLOT_ROW_BG = 300;
const SF_EMAIL_INPUT = 13;
const SF_EMAIL_LABEL = 12;
const SF_SAVE_BUTTON = 20;

describe('theming: tokens, themes, overrides (all viewer-local)', () => {
  it('theme switch re-skins with zero wire traffic', async () => {
    session = new E2ESession(statusBoardApp(), { viewer: createAnsiViewer() });
    await session.start();
    const core = session.core!;

    const framesBefore = session.counters.appFramesSent;
    const lightSurface = core.slots.resolve(TokenSlot.SURFACE);
    const lightShot = (await session.screenshot()).data as string;

    session.setTheme('dark');
    const darkSurface = core.slots.resolve(TokenSlot.SURFACE);
    const darkShot = (await session.screenshot()).data as string;

    expect(lightSurface).not.toBe(darkSurface);
    expect(lightShot).not.toBe(darkShot);
    // Token values are viewer-private: the theme change never crossed the wire.
    expect(session.counters.appFramesSent).toBe(framesBefore);
  });

  it('app-derived palette cells re-derive from the active theme', async () => {
    session = new E2ESession(statusBoardApp());
    await session.start();
    const core = session.core!;

    // SLOT_ROW_BG(default) → ref surface: follows the theme.
    const light = core.slots.resolve(SB_SLOT_ROW_BG);
    session.setTheme('dark');
    const dark = core.slots.resolve(SB_SLOT_ROW_BG);
    expect(light).not.toBe(dark);
  });

  it('user override on accent propagates to the derived text-on-accent cell', async () => {
    session = new E2ESession(statusBoardApp());
    await session.start();
    const core = session.core!;

    expect(core.slots.resolve(TokenSlot.TEXT_ON_ACCENT)).toBe('#ffffff'); // dark accent → white text
    session.setUserOverride(TokenSlot.ACCENT, '#f2f2ff'); // very light accent
    expect(core.slots.resolve(TokenSlot.TEXT_ON_ACCENT)).toBe('#000000');
    session.setUserOverride(TokenSlot.ACCENT, null);
    expect(core.slots.resolve(TokenSlot.TEXT_ON_ACCENT)).toBe('#ffffff');
  });
});

describe('compound state values over the wire', () => {
  it('viewer-set hover and app-set current resolve through one compound cell', async () => {
    session = new E2ESession(statusBoardApp());
    await session.start();
    const core = session.core!;
    const tree = session.getTree();

    const row0 = tree.nodeIndex.get(SB_ROW_BASE)!;
    const row1 = tree.nodeIndex.get(SB_ROW_BASE + 1)!;

    // Row 0 starts current (accent-tinted), row 1 default (surface).
    const bg0 = core.resolveProp(row0, 'background');
    const bg1 = core.resolveProp(row1, 'background');
    expect(bg0).not.toBe(bg1);

    // Hover row 1 (viewer-set state, resolved locally — no app involvement).
    const framesBefore = session.counters.appUpdateFramesReceived;
    await session.hover(SB_ROW_BASE + 1);
    const bg1Hover = core.resolveProp(session.getTree().nodeIndex.get(SB_ROW_BASE + 1)!, 'background');
    expect(bg1Hover).not.toBe(bg1);

    // Click row 1: the app moves `current` via PATCH(set states) over the wire.
    await session.click(SB_ROW_BASE + 1);
    await session.waitForText(DEMO_SERVICES[1].detail);
    const newTree = session.getTree();
    expect(newTree.nodeIndex.get(SB_ROW_BASE)!.props.states).toEqual([]);
    expect(newTree.nodeIndex.get(SB_ROW_BASE + 1)!.props.states).toEqual(['current']);
    expect(session.counters.appUpdateFramesReceived).toBeGreaterThan(framesBefore);
  });
});

describe('DEFINE failure semantics (atomic + ERROR frames)', () => {
  it('a dependency cycle fails atomically and reports ERROR to the app', async () => {
    const errors: Array<{ code: string; slot?: number }> = [];
    const app = defineApp({
      name: 'cycle-app',
      description: 'defines a cycle',
      setup(conn) {
        conn.onError?.((e) => errors.push(e));
        conn.setTree(column({ id: 1 }, [text({ id: 2, content: 'cycle test' })]));
        conn.defineSlot(400, { kind: 'cell', value: 7 });
        conn.defineSlot(401, { kind: 'cell', value: ['add', ['ref', 400], 1] });
      },
    });
    session = new E2ESession(app);
    await session.start();
    const core = session.core!;
    expect(core.slots.resolve(401)).toBe(8);

    // Now the app tries to close the loop 400 → 401 → 400.
    session['conn'].defineSlot(400, { kind: 'cell', value: ['add', ['ref', 401], 1] });
    session['pump']();
    await new Promise((r) => setTimeout(r, 50));

    expect(errors.some((e) => e.code === 'define_cycle' && e.slot === 400)).toBe(true);
    // Atomic: the previous value survived.
    expect(core.slots.resolve(400)).toBe(7);
    expect(core.slots.resolve(401)).toBe(8);
  });

  it('an app DEFINE into the reserved range is rejected with ERROR', async () => {
    const errors: Array<{ code: string; slot?: number }> = [];
    const app = defineApp({
      name: 'reserved-app',
      description: 'writes into the standard token range',
      setup(conn) {
        conn.onError?.((e) => errors.push(e));
        conn.setTree(column({ id: 1 }, [text({ id: 2, content: 'reserved test' })]));
        conn.defineSlot(TokenSlot.ACCENT, { kind: 'cell', value: '#ff0000' });
      },
    });
    session = new E2ESession(app);
    await session.start();

    expect(errors.some((e) => e.code === 'slot_reserved' && e.slot === TokenSlot.ACCENT)).toBe(true);
    // The viewer's theme value is untouched.
    expect(session.core!.slots.resolve(TokenSlot.ACCENT)).toBe('#3355cc');
  });
});

describe('cell event model: SUBSCRIBE → UPDATE (no legacy input handler)', () => {
  it('preference elicitation answers on subscribe and updates on change', async () => {
    session = new E2ESession(settingsFormApp);
    await session.start();

    // The subscription answer arrived with the viewer's policy default.
    await session.waitForText('Appearance: light');

    // A viewer-side preference change reaches the subscribed app.
    await session.setPreference(PreferenceCell.COLOR_SCHEME, 'dark');
    await session.waitForText('Appearance: dark');
  });

  it('text-commit + click cells drive the form end-to-end', async () => {
    session = new E2ESession(settingsFormApp);
    await session.start();

    await session.type(SF_EMAIL_INPUT, 'not-an-email');
    await session.click(SF_SAVE_BUTTON);
    await session.waitForText('Enter a valid email address');
    // The invalid app-set state landed on the label node.
    expect(
      session.getTree().nodeIndex.get(SF_EMAIL_LABEL)!.props.states,
    ).toEqual(['invalid']);

    await session.type(SF_EMAIL_INPUT, 'sam@example.org');
    await session.click(SF_SAVE_BUTTON);
    await session.waitForText('Saved anonymous <sam@example.org>');
    expect(session.getTree().nodeIndex.get(SF_EMAIL_LABEL)!.props.states).toEqual([]);
  });

  it('focus cell updates flow to the app', async () => {
    session = new E2ESession(settingsFormApp);
    await session.start();
    await session.focus(SF_EMAIL_INPUT);
    await session.waitForText('Editing email');
  });
});

describe('ENV over the wire: optimistic startup + resize adaptation', () => {
  it('the app receives ENV after its optimistic first render', async () => {
    session = new E2ESession(gitLogApp(fakeGit()), { width: 800, height: 600 });
    await session.start();
    const env = session['conn'].env;
    expect(env?.displayWidth).toBe(800);
    expect(env?.sizeUnit).toBe('px');
  });

  it('resize crosses the wire and flips the app breakpoint (row ↔ column)', async () => {
    session = new E2ESession(gitLogApp(fakeGit()), { width: 800, height: 600 });
    await session.start();

    const bodyDirection = () => session!.getTree().nodeIndex.get(4)!.props.direction;
    expect(bodyDirection()).toBe('row');

    await session.resize(400, 600);
    await new Promise((r) => setTimeout(r, 50));
    expect(bodyDirection()).toBe('column');
    // Content survived the structural rebuild.
    expect(session.getTextProjection()).toContain('Add widget');

    await session.resize(900, 600);
    await new Promise((r) => setTimeout(r, 50));
    expect(bodyDirection()).toBe('row');
  });
});
