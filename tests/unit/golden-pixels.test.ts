/**
 * Pixel-parity golden-vector conformance (TS side): re-renders every scene
 * in tests/golden/pixel-scenes.ts through the native viewer and checks the
 * raw RGBA bytes against the checked-in tests/golden/pixels.json corpus.
 *
 * This guards against regressions/nondeterminism in the TS native viewer
 * itself. The cross-implementation claim — that Zig produces the same
 * bytes — is checked by zig/src/viewer/golden_pixels.zig, which parses
 * pixels.json's `tree` field directly (see tests/golden/README.org).
 */

import { describe, it, expect } from 'vitest';
import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { SCENES, renderScene } from '../golden/pixel-scenes.js';

const GOLDEN_DIR = join(dirname(fileURLToPath(import.meta.url)), '../golden');

interface PixelVector {
  name: string;
  width: number;
  height: number;
  theme: 'light' | 'dark';
  rgba: string;
}

interface PixelCorpus {
  description: string;
  scenes: PixelVector[];
}

const corpus: PixelCorpus = JSON.parse(readFileSync(join(GOLDEN_DIR, 'pixels.json'), 'utf8'));

describe('golden pixel vectors', () => {
  it('the corpus has one vector per defined scene, in order', () => {
    expect(corpus.scenes.map((s) => s.name)).toEqual(SCENES.map((s) => s.name));
  });

  for (const scene of SCENES) {
    it(`${scene.name}: re-rendering matches the checked-in corpus`, () => {
      const vector = corpus.scenes.find((s) => s.name === scene.name);
      expect(vector, `no corpus vector named ${scene.name}`).toBeDefined();

      const fb = renderScene(scene);
      expect(fb.width).toBe(vector!.width);
      expect(fb.height).toBe(vector!.height);

      const expected = Buffer.from(vector!.rgba, 'base64');
      const actual = Buffer.from(fb.data.buffer, fb.data.byteOffset, fb.data.byteLength);
      expect(actual.equals(expected)).toBe(true);
    });
  }
});
