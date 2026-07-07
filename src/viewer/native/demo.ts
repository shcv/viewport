/**
 * Native viewer demo — renders the demo apps to PNG files through the
 * full pipeline (app → encode → decode → viewer → layout → raster).
 *
 *   npx tsx src/viewer/native/demo.ts [outDir]
 *
 * Writes light + dark renders of each app, plus an interaction frame
 * (hover/click driven purely by pixel coordinates via hit-testing).
 */

import { mkdirSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { TestHarness } from '../../harness/harness.js';
import { createTreePatchBackend } from '../../protocol/variants/tree-patch/index.js';
import { createNativeViewer, type NativeViewer } from './viewer.js';
import { encodePng } from './png.js';
import { counterApp } from '../../test-apps/counter.js';
import { statusBoard } from '../../test-apps/status-board.js';
import { settingsFormApp } from '../../test-apps/settings-form.js';
import { gitLogApp, realGitSource } from '../../test-apps/git-log.js';
import type { AppFactory } from '../../core/types.js';

const outDir = process.argv[2] ?? 'native-demo-out';
mkdirSync(outDir, { recursive: true });

function snap(viewer: NativeViewer, name: string): void {
  const fb = viewer.framebuffer();
  const png = encodePng(fb.width, fb.height, fb.data);
  const path = join(outDir, `${name}.png`);
  writeFileSync(path, png);
  console.log(`  ${path} (${fb.width}×${fb.height}, ${png.length} bytes)`);
}

function run(
  app: AppFactory,
  name: string,
  opts: { width?: number; height?: number; interact?: (viewer: NativeViewer, harness: TestHarness) => void } = {},
): void {
  console.log(`${name}:`);
  const viewer = createNativeViewer();
  const harness = new TestHarness({
    app,
    protocol: createTreePatchBackend(),
    viewer,
    env: { displayWidth: opts.width ?? 800, displayHeight: opts.height ?? 600 },
  });
  harness.start();

  snap(viewer, `${name}-light`);
  viewer.setTheme('dark');
  snap(viewer, `${name}-dark`);
  viewer.setTheme('light');

  opts.interact?.(viewer, harness);
  harness.stop();
}

run(counterApp, 'counter', {
  width: 480,
  height: 320,
  interact: (viewer, harness) => {
    // Drive the app by pixel coordinates alone: click "+" three times.
    const rect = viewer.getLayout(7)!;
    const cx = rect.x + rect.width / 2;
    const cy = rect.y + rect.height / 2;
    for (let i = 0; i < 3; i++) harness.sendInput({ kind: 'click', x: cx, y: cy, button: 0 });
    snap(viewer, 'counter-clicked-3x');
  },
});

run(statusBoard, 'status-board', {
  width: 900,
  height: 620,
  interact: (viewer, harness) => {
    // Hover the second service row (compound-state restyle, local only).
    harness.sendInput({ kind: 'hover', target: 111 });
    snap(viewer, 'status-board-hover');
  },
});

run(settingsFormApp, 'settings-form', {
  width: 560,
  height: 480,
  interact: (viewer, harness) => {
    harness.sendInput({ kind: 'value_change', target: 13, value: 'not-an-email' });
    harness.sendInput({ kind: 'click', target: 20 });
    snap(viewer, 'settings-form-invalid');
  },
});

run(gitLogApp(realGitSource(process.cwd(), 12)), 'git-log', { width: 1000, height: 640 });
run(gitLogApp(realGitSource(process.cwd(), 12)), 'git-log-narrow', { width: 420, height: 640 });

console.log('\nDone.');
