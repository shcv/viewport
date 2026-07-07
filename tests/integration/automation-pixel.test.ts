/**
 * Pixel-level automation API tests: default native viewer, PNG
 * screenshots to disk, golden-image assertions, coordinate actions.
 */

import { describe, it, expect, afterEach } from 'vitest';
import { existsSync, readFileSync, rmSync, mkdtempSync } from 'node:fs';
import { join } from 'node:path';
import { tmpdir } from 'node:os';
import { createPage, type ViewportPage } from '../../src/automation/index.js';
import { counterApp } from '../../src/test-apps/counter.js';

describe('pixel automation', () => {
  let page: ViewportPage | null = null;
  const dir = mkdtempSync(join(tmpdir(), 'vp-auto-'));

  afterEach(() => {
    page?.close();
    page = null;
  });

  it('createPage defaults to the native viewer and writes PNG screenshots', async () => {
    page = createPage(counterApp, { width: 480, height: 320 });
    const path = join(dir, 'counter.png');
    const shot = await page.screenshot({ path });
    expect(shot.format).toBe('png');
    expect(existsSync(path)).toBe(true);
    expect([...readFileSync(path).subarray(0, 4)]).toEqual([0x89, 0x50, 0x4e, 0x47]);
  });

  it('clicks by pixel coordinates through hit-testing', async () => {
    page = createPage(counterApp, { width: 480, height: 320 });
    const rect = page.layout(7); // "+" button
    await page.clickAt(rect.x + rect.width / 2, rect.y + rect.height / 2);
    page.expectText('Count: 1');
  });

  it('golden-image assertion: creates on first run, matches on second, fails on drift', async () => {
    page = createPage(counterApp, { width: 480, height: 320 });
    const golden = join(dir, 'counter-golden.png');

    await page.expectScreenshot(golden); // creates
    expect(existsSync(golden)).toBe(true);
    await page.expectScreenshot(golden); // byte-identical re-render

    await page.click(7); // change the UI
    await expect(page.expectScreenshot(golden)).rejects.toThrow(/does not match/);
    expect(existsSync(join(dir, 'counter-golden.actual.png'))).toBe(true);
    rmSync(join(dir, 'counter-golden.actual.png'));

    await page.expectScreenshot(golden, { update: true }); // rewrite accepted
    await page.expectScreenshot(golden);
  });

  it('theme switch changes the render deterministically', async () => {
    page = createPage(counterApp, { width: 480, height: 320 });
    const light = (await page.screenshot()).data as Uint8Array;
    page.setTheme('dark');
    const dark = (await page.screenshot()).data as Uint8Array;
    expect(Buffer.from(light).equals(Buffer.from(dark))).toBe(false);
  });
});
