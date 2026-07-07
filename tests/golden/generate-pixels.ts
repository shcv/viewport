/**
 * Pixel-parity golden-corpus generator. Renders every scene in
 * pixel-scenes.ts through the TypeScript native viewer and writes the
 * result (viewer-neutral tree + raw RGBA8 bytes, base64) to pixels.json.
 *
 * Regenerate with: npx tsx tests/golden/generate.ts (imports this module)
 * or directly:     npx tsx tests/golden/generate-pixels.ts
 *
 * Raw RGBA, not PNG, is the pinned artifact: the TS PNG encoder pipes
 * scanlines through Node's real zlib deflate while the Zig encoder (no
 * general-purpose inflate available there) uses stored/uncompressed
 * DEFLATE blocks — same pixels, different files. Comparing decoded RGBA
 * directly sidesteps needing a second DEFLATE implementation on either
 * side just to verify pixels.
 */

import { writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { SCENES, renderScene } from './pixel-scenes.js';

const OUT_DIR = dirname(fileURLToPath(import.meta.url));

const scenes = SCENES.map((scene) => {
  const fb = renderScene(scene);
  return {
    name: scene.name,
    width: scene.width,
    height: scene.height,
    theme: scene.theme ?? 'light',
    tree: scene.tree,
    rgba: Buffer.from(fb.data.buffer, fb.data.byteOffset, fb.data.byteLength).toString('base64'),
  };
});

const path = join(OUT_DIR, 'pixels.json');
writeFileSync(
  path,
  JSON.stringify(
    {
      description:
        'Cross-implementation pixel-parity vectors: viewer-neutral VNode trees rendered by the ' +
        'TypeScript native viewer (src/viewer/native/), pinned as raw RGBA8 bytes (base64, row-major, ' +
        'no padding). Both TS (tests/unit/golden-pixels.test.ts) and Zig ' +
        '(zig/src/viewer/golden_pixels.zig) must reproduce these bytes exactly at the given width x ' +
        'height and theme. Scenes/tree specs are defined in pixel-scenes.ts; never hand-edit this file ' +
        '— regenerate with `npx tsx tests/golden/generate.ts`.',
      scenes,
    },
    null,
    2,
  ) + '\n',
);
console.log(`wrote ${path} (${scenes.length} scenes)`);
