/**
 * Native pixel viewer tests: layout engine (conforming reflow),
 * hit-testing, PNG output, and coordinate-driven input end-to-end.
 */

import { describe, it, expect } from 'vitest';
import { inflateSync } from 'node:zlib';
import type { RenderNode, NodeProps } from '../../src/core/types.js';
import {
  LayoutEngine,
  wrapText,
  hitTest,
  interactiveTargetAt,
} from '../../src/viewer/native/layout.js';
import { encodePng } from '../../src/viewer/native/png.js';
import { Framebuffer, toRGBA } from '../../src/viewer/native/raster.js';
import { createNativeViewer } from '../../src/viewer/native/viewer.js';
import { TestHarness } from '../../src/harness/harness.js';
import { createTreePatchBackend } from '../../src/protocol/variants/tree-patch/index.js';
import { counterApp } from '../../src/test-apps/counter.js';
import { statusBoardApp } from '../../src/test-apps/status-board.js';

function n(id: number, type: RenderNode['type'], props: NodeProps = {}, children: RenderNode[] = []): RenderNode {
  return { id, type, props, children, version: 0n };
}

describe('wrapText', () => {
  it('keeps short lines intact and honors hard breaks', () => {
    expect(wrapText('hello\nworld', 600, 12)).toEqual(['hello', 'world']);
  });

  it('greedily wraps words at the assigned width', () => {
    // 10 columns at scale 1: 60px / 6px per char
    expect(wrapText('aaa bbb ccc ddd', 60, 12)).toEqual(['aaa bbb', 'ccc ddd']);
  });

  it('hard-breaks single words longer than the line', () => {
    expect(wrapText('abcdefghijkl', 30, 12)).toEqual(['abcde', 'fghij', 'kl']);
  });
});

describe('LayoutEngine', () => {
  const engine = new LayoutEngine();

  it('honors explicit widths and gives flex children the remaining space', () => {
    const a = n(2, 'box', { width: 100 });
    const b = n(3, 'box', { flex: 1 });
    const c = n(4, 'box', { flex: 2 });
    const root = n(1, 'box', { direction: 'row' }, [a, b, c]);
    const result = engine.layout(root, 700, 100);

    expect(result.rects.get(2)).toMatchObject({ x: 0, width: 100 });
    expect(result.rects.get(3)).toMatchObject({ x: 100, width: 200 });
    expect(result.rects.get(4)).toMatchObject({ x: 300, width: 400 });
  });

  it('applies gap and padding', () => {
    const a = n(2, 'box', { flex: 1 });
    const b = n(3, 'box', { flex: 1 });
    const root = n(1, 'box', { direction: 'row', padding: 10, gap: 20 }, [a, b]);
    const result = engine.layout(root, 200, 100);

    // content = 180, minus gap 20 → 160 → 80 each
    expect(result.rects.get(2)).toMatchObject({ x: 10, y: 10, width: 80, height: 80 });
    expect(result.rects.get(3)).toMatchObject({ x: 110, width: 80 });
  });

  it('shrinks children proportionally when over-constrained', () => {
    const a = n(2, 'box', { width: 300 });
    const b = n(3, 'box', { width: 100 });
    const root = n(1, 'box', { direction: 'row' }, [a, b]);
    const result = engine.layout(root, 200, 100);

    expect(result.rects.get(2)!.width).toBe(150);
    expect(result.rects.get(3)!.width).toBe(50);
  });

  it('centers content with justify', () => {
    const a = n(2, 'box', { width: 50, height: 50 });
    const root = n(1, 'box', { direction: 'row', justify: 'center', align: 'center' }, [a]);
    const result = engine.layout(root, 200, 100);

    expect(result.rects.get(2)).toMatchObject({ x: 75, y: 25 });
  });

  it('wraps text: narrower rect means taller text block', () => {
    const wide = engine.layout(
      n(1, 'box', {}, [n(2, 'text', { content: 'aaa bbb ccc ddd eee fff' })]),
      600,
      400,
    );
    // 12px line height at scale 1, one line
    const wideRect = wide.rects.get(2)!;

    const narrow = engine.layout(
      n(1, 'box', { align: 'start' }, [n(2, 'text', { content: 'aaa bbb ccc ddd eee fff' })]),
      60,
      400,
    );
    const narrowRect = narrow.rects.get(2)!;
    expect(narrowRect.height).toBeGreaterThan(wideRect.height);
  });

  it('hit-tests to the deepest node and walks to the clickable ancestor', () => {
    const label = n(3, 'text', { content: 'Save' });
    const button = n(2, 'box', { interactive: 'clickable', width: 100, height: 40 }, [label]);
    const root = n(1, 'box', { padding: 10 }, [button]);
    const result = engine.layout(root, 300, 200);

    expect(hitTest(result, 20, 15)!.id).toBe(3);
    expect(interactiveTargetAt(result, 20, 15, 'clickable')!.id).toBe(2);
    expect(interactiveTargetAt(result, 290, 190, 'clickable')).toBeNull();
  });
});

describe('PNG encoder', () => {
  it('produces a valid PNG structure with correct dimensions', () => {
    const fb = new Framebuffer(3, 2);
    fb.clear({ r: 10, g: 20, b: 30, a: 1 });
    const png = encodePng(fb.width, fb.height, fb.data);

    // Signature
    expect([...png.slice(0, 8)]).toEqual([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
    // IHDR dims
    const view = new DataView(png.buffer, png.byteOffset);
    expect(view.getUint32(16)).toBe(3);
    expect(view.getUint32(20)).toBe(2);

    // IDAT inflates to (stride+1)*height bytes with our pixel values
    const idatStart = 8 + 25; // signature + IHDR chunk (12 + 13)
    const idatLen = view.getUint32(idatStart);
    const raw = inflateSync(png.slice(idatStart + 8, idatStart + 8 + idatLen));
    expect(raw.length).toBe((3 * 4 + 1) * 2);
    expect(raw[1]).toBe(10); // r of first pixel (after filter byte)
    expect(raw[2]).toBe(20);
    expect(raw[3]).toBe(30);
  });
});

describe('Framebuffer', () => {
  it('composites translucent fills over the backdrop', () => {
    const fb = new Framebuffer(1, 1);
    fb.clear({ r: 0, g: 0, b: 0, a: 1 });
    fb.fillRect(0, 0, 1, 1, { r: 255, g: 255, b: 255, a: 0.5 });
    expect(fb.data[0]).toBeGreaterThan(120);
    expect(fb.data[0]).toBeLessThan(135);
  });

  it('respects the clip stack', () => {
    const fb = new Framebuffer(4, 4);
    fb.clear({ r: 0, g: 0, b: 0, a: 1 });
    fb.pushClip(0, 0, 2, 2);
    fb.fillRect(0, 0, 4, 4, { r: 255, g: 0, b: 0, a: 1 });
    fb.popClip();
    expect(fb.data[0]).toBe(255); // inside clip
    expect(fb.data[(3 * 4 + 3) * 4]).toBe(0); // outside clip
  });
});

describe('NativeViewer end-to-end', () => {
  function startCounter() {
    const viewer = createNativeViewer();
    const harness = new TestHarness({
      app: counterApp,
      protocol: createTreePatchBackend(),
      viewer,
    });
    harness.start();
    return { viewer, harness };
  }

  it('produces a PNG screenshot from a real app', async () => {
    const { harness } = startCounter();
    const shot = await harness.screenshot();
    expect(shot.format).toBe('png');
    const data = shot.data as Uint8Array;
    expect([...data.slice(0, 4)]).toEqual([0x89, 0x50, 0x4e, 0x47]);
    harness.stop();
  });

  it('drives an app by pixel coordinates alone (hit-testing)', () => {
    const { viewer, harness } = startCounter();

    // Find the "+" button's rect purely through the layout engine.
    const INC_BTN = 7;
    const rect = viewer.getLayout(INC_BTN);
    expect(rect).not.toBeNull();
    const cx = rect!.x + rect!.width / 2;
    const cy = rect!.y + rect!.height / 2;
    expect(viewer.clickTargetAt(cx, cy)).toBe(INC_BTN);

    // Click with coordinates only — no target id supplied.
    harness.sendInput({ kind: 'click', x: cx, y: cy, button: 0 });
    expect(harness.getTextProjection()).toContain('Count: 1');
    harness.stop();
  });

  it('re-skins on theme switch with zero wire frames', async () => {
    const viewer = createNativeViewer();
    const harness = new TestHarness({
      app: statusBoardApp(),
      protocol: createTreePatchBackend(),
      viewer,
    });
    harness.start();

    const light = viewer.framebuffer();
    const lightPixel = [light.data[0], light.data[1], light.data[2]];

    const framesBefore = harness.getMessageLog().filter((m) => m.direction === 'app-to-viewer').length;
    viewer.setTheme('dark');
    const dark = viewer.framebuffer();
    const darkPixel = [dark.data[0], dark.data[1], dark.data[2]];
    const framesAfter = harness.getMessageLog().filter((m) => m.direction === 'app-to-viewer').length;

    expect(framesAfter).toBe(framesBefore);
    expect(darkPixel).not.toEqual(lightPixel);
    harness.stop();
  });
});
