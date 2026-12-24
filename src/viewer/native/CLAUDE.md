# Native Pixel Viewer

Renders the render tree to an RGBA framebuffer with **no terminal, DOM, or GPU
dependency** — pure TypeScript, zero external packages. It is three things at
once:

1. The **conforming-reflow reference**: the first TS viewer whose layout
   actually honors flex/width/wrap (the ANSI viewer clips and splits equally).
2. The **hit-testing reference**: it has real geometry, so pointer coordinates
   resolve to nodes and `clickAt(x, y)` drives apps with no node references.
3. The **deterministic substrate for pixel testing**: embedded bitmap font +
   CPU rasterization means identical trees render to identical bytes on every
   machine, so golden-PNG comparison in tests is exact byte equality — no
   perceptual-diff machinery.

Determinism is a deliberate property, not a limitation. Platform-font,
subpixel-AA rendering belongs to the Zig/GPU viewers (which will need
perceptual comparison). A GPU rasterizer is a swappable backend behind the
same layout engine — see design-decisions.md → *Input mechanics*.

## Files

| File | Contents |
|------|----------|
| `font.ts` | Embedded 5×7 ASCII-art bitmap font (ASCII 32–126 + box/arrow/check extras). `scaleFor(size)` integer-scales; descenders (`g j p q y`) drop 2px. |
| `raster.ts` | `Framebuffer`: RGBA buffer, clip-rect stack, source-over blending, `fillRect`/`strokeRect`/`drawText` (synthetic bold, underline, strikethrough). `toRGBA()` via core/color.ts. |
| `png.ts` | `encodePng(w, h, rgba)` — zero-dependency PNG writer (zlib deflateSync, filter 0). |
| `layout.ts` | `LayoutEngine.layout(root, w, h)` → rects + parents + paint order; writes `node.computedLayout`. Flex grow/shrink (flex-basis-0 for flex children; proportional shrink with a min-content floor — text never compresses in the column axis, only box/scroll do), justify/align, gaps, greedy word wrap. Also `hitTest` (deepest node in paint order) and `interactiveTargetAt` (nearest clickable/focusable ancestor). |
| `viewer.ts` | `NativeViewer implements ViewerBackend`. Message processing mirrors the headless viewer (per-slot version checks, ViewerCore for cells/states/themes). Paint: state-resolved backgrounds with real alpha, borders, wrapped/aligned/clipped text, input fields, separators, alt-text for image/canvas; scroll clips children. |
| `demo.ts` | `npm run native:demo [outDir]` — renders counter / status-board / settings-form / git-log (wide + narrow) in light + dark + interaction frames to PNGs. |

## Key entry points

```typescript
import { createNativeViewer, NativeViewer } from './index.js';

const viewer = createNativeViewer();          // ViewerBackend
viewer.processMessage(msg);
viewer.screenshot();                          // { format: 'png', data: Uint8Array }
viewer.framebuffer();                         // raw Framebuffer (RGBA)
viewer.getLayout(nodeId);                     // ComputedLayout rect
viewer.nodeAt(x, y);                          // hit-test: deepest node
viewer.clickTargetAt(x, y);                   // nearest interactive ancestor
viewer.setTheme('dark');                      // local re-resolve, no wire traffic
```

`sendInput` resolves missing targets by hit-testing: `click`/`pointer_down`/
`pointer_up` → nearest clickable ancestor at (x, y); `pointer_move`/`hover` →
deepest node; `focus` → nearest focusable.

## Testing

- `tests/unit/native-viewer.test.ts` — layout, wrap, flex, hit-testing, paint,
  PNG round-trip.
- `tests/integration/automation-pixel.test.ts` — `createPage` defaults,
  `expectScreenshot` golden flow, `clickAt` end-to-end.

When changing anything that affects pixels (font glyphs, layout constants,
color resolution), expect golden images to change: re-run with
`expectScreenshot(path, { update: true })` or delete the goldens, and eyeball
the regenerated PNGs before committing them.

## Constraints

- Layout units are logical pixels (`sizeUnit: 'px'`); framebuffer capped at
  4096×4096.
- Text measurement is pure computation over the embedded font metrics
  (ADVANCE=6, LINE_HEIGHT=12 at base size 12, integer scaling) — the same
  determinism the reflow-only design relies on (roadmap §5.5).
- No incremental repaint yet: every `render()` repaints the full framebuffer.
  Fine at these sizes; revisit if profiling says otherwise.
- Not drawn or laid out here, only in the Zig viewer: `wrap`, `shadow`,
  `align: 'baseline'`, `scrollLeft`, scroll bars and `rules`.
