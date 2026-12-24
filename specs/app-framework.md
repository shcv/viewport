# Viewport as an Application Framework

**Status:** Direction adopted 2026-12-23. Items marked *Proposed* await a decision.
**Research:** [`research/ui-framework-survey.org`](research/ui-framework-survey.org)

## 1. Direction (adopted)

Viewport should be a good framework for building real applications, not only a protocol. **A large desktop application is its first real application and sets priorities for now.** App-drawn areas, text editing and
desktop controls come before Go realignment and further wire-format work.

The application needs one interface for desktop and browser, without Qt's window layer or Electron. It
embeds the viewer and calls it directly, so the unfinished wire format does not block it.

This narrows an earlier position. The roadmap (§2) deferred canvas because chasing capability would
cost Viewport its thinness. App-drawn areas are now in scope, but the content drawn in them is not.

## 2. Boundary

| Viewport owns | The application owns |
|---|---|
| Windows, input, focus, clipboard, cursors | House model, undo, files, sync |
| Layout, controls, popups, text and text editing | Plan drawing, snapping, selection handles |
| Themes, icons at any scale | 3D scenes, shaders, photo rendering |
| Accessibility tree, text projection, automation | Descriptions of what its drawings contain |
| Placing an app-drawn area among other content | Everything inside that area |

Rules:

1. No CAD or 3D concepts enter the protocol. If only the application could use a feature, it belongs there.
2. The application's core depends on neither Viewport nor Qt. An adapter connects them.
3. Pointer movement inside an app-drawn area goes straight to the embedded app, without the
   subscription layer's rate limits.
4. A drawing must supply text, and may supply a list of named objects with roles, bounds and actions.
   Otherwise the largest part of the screen is invisible to screen readers and agents.

## 3. What the framework needs

In order. State on 2026-12-23, evening. All of it is for embedded apps: none of the new properties
(roles, ranges, size rules, collections, named actions) are on the wire yet.

| # | Capability | State |
|---|---|---|
| 1 | Working build on current Zig, with GPU tests that run on this computer | Done (Zig 0.16) |
| 2 | C interface for embedding | Done: `include/viewport.h`, with an example in `examples/c` |
| 3 | App-drawn area | Lines, boxes, text and named objects work from C. The app's own GPU drawing works only from Rust |
| 4 | Modifier keys, touch, pen, pointer capture, cursors | Done, including pinch and pan |
| 5 | Text editing: caret, selection, clipboard, undo, IME, phone keyboards | Works on desktop and in browsers. Not tried on a real phone |
| 6 | Layers: menus, dropdowns, tooltips, dialogs, focus trapping | Dropdowns and modal dialogs. No menus or tooltips |
| 7 | Named actions, shared by keys, menus, buttons and agents | Done for Zig apps (`source/actions.zig`). In C, controls carry an action name and the app does the rest |
| 8 | Browser host | Done: `host/web/viewport.js`, `runtime/` |
| 9 | Accessibility: AccessKit on desktop, semantic HTML in browsers | Written. No screen reader has been tried |
| 10 | Grid layout, tables, trees and virtualized lists | Building blocks in `source/collection.zig` |
| 11 | Windows and macOS windows | The host uses winit, which supports both. Only Linux has been run |

## 4. Controls (adopted 2026-12-23)

**There is no fixed line between viewer and app controls.** Every standard control has an app-side
version, built by the component library from basic elements. A viewer may run any of them itself, and
says which. A light viewer runs none and still works.

| Layer | Contents | Who runs it |
|---|---|---|
| Basic elements | Layout, text, scroll, layers, images, app-drawn areas, pointer and key input, hover/press/focus states, text entry | Every interactive viewer |
| Standard controls | Button, toggle, choice, dropdown, menu, number field, slider, tabs, split pane, list, table, tree, dialog | The viewer if it offers to, otherwise the app |
| App controls | Anything else, such as a wall-type picker | The app |

Rules:

1. **Same meaning either way.** A control has the same ID, role, name, value, states and results
   whoever runs it. App code normally does not know or choose which version is in use (but see rule 4).
2. **One set of behaviour tests per control**, run against both versions. This is what makes it safe to
   have many implementations.
3. **Local versions exist for speed or platform feel.** Over a slow connection, an app-run dropdown waits
   for the network to open or move its highlight. A viewer-run one does not.
4. **The app can insist on its own version** when it needs a special look. It keeps the role and actions.
5. **Elements the library builds carry roles too**, so accessibility and agents work with a light viewer.
6. **Text entry stays a basic element**, as already decided. IME and phone keyboards need the local
   system, so an app-run version could not work properly.

A viewer lists the controls it runs in `VIEWPORT_FEATURES` and `ENV`. The app does not wait: with no
list, it sends its own versions. The library does this, not the app author.

**The application needs only the app-side versions.** It embeds the viewer, so there is no network delay.
Viewer-run controls can wait until a remote app needs them.

Open: the wire form of a viewer-run control, whether a running control can switch sides when `ENV`
arrives late, and how versions of a control are named.

State on 2026-12-23, in Zig (`source/`), app-side: button, list item, text field, checkbox, dropdown,
slider, split pane and dialog.

- **Looks live in slots that depend on state,** all derived from the theme. The viewer restyles on hover,
  press and focus by itself, and dark mode or a user's accent color needs nothing from the app.
- **The viewer draws the keyboard focus outline,** so no app can leave it out.
- Text on buttons and fields has a contrast of at least 4.5 in both themes. A test checks it.
- Not done: menus, tooltips, tabs, a number field, and running the same behaviour tests on a viewer-run
  version.
- The TypeScript viewer does not draw the focus outline, ignores styling on text fields, and gives the
  hover state to the innermost element, so a button stops looking hovered over its label.

## 5. Graphics and languages (adopted 2026-12-23)

**One renderer interface, wgpu, everywhere.** It runs on Vulkan, Metal, Direct 3D or OpenGL on desktop,
and on WebGPU with a WebGL2 fallback in browsers. The application's 3D view moves to it too.

- Shared shaders stay within WebGL2's limits: no compute and no storage buffers. The application's Vulkan
  photo renderer stays desktop-only.
- wgpu's C version has open issues for browser builds, so a small Rust layer wraps the Rust version.
- **Rust stays behind a C interface and holds only graphics.** No Viewport or the application logic goes in it,
  so it can be replaced. Concerns about Rust are dependency management and slow builds.
- Languages can change later.

- One frame was drawn with Vulkan and OpenGL on desktop, WebGPU and WebGL2 in Chromium, and WebGL2 in
  Firefox. The interface pixels are identical in the first four. The model differs slightly: 1.2% of its
  pixels by more than 2 levels with WebGPU, 0.02% with OpenGL or WebGL2. Firefox was checked by eye.
- The browser program is 2.3 MB, or 0.64 MB with Brotli (0.82 MB with gzip), against a 2 MB target.
  The sample house adds 0.3 MB with gzip.
- A full release build takes 20–30 seconds. After an edit: 11 seconds for release, under 1 for debug.
- One test machine only (Linux, AMD). Not tried: Windows, macOS, phones, Safari, or a desktop window.
  The model uses a simplified shader, not the application's full set of materials.

Found on the way:

- `Viewer` cannot be built for the browser, because it still contains the older desktop-only wgpu
  bindings. Embedded apps use `embedded.Viewer` instead, which has no platform code. The older window
  and graphics code is to be retired.
- The interface ignored display scaling, so it was half size on a double-density screen. Fixed the same
  day in the demo: layout uses logical units, and drawing scales them to whole pixels.
- Text used the bitmap test font. Replaced the same day by the text engine in §10. With it and the built-in
  font, the browser program is 1.03 MB with Brotli.
- `gfx/` is reached from C through `runtime/` (`include/viewport_runtime.h`): text, offscreen drawing, a
  desktop window and a browser build.
- An app can draw its own 3D view under the interface (approved in the plan of 2026-12-23). It implements
  `Painter` in a Rust crate built on `viewport-runtime`, which becomes the one library it links. Viewport
  passes the painter along and knows nothing about its content; the app controls it through its own C
  functions. `examples/painter` does this for desktop and browsers. Rejected: 3D features in Viewport,
  and exposing wgpu through a C interface, which would tie apps to one wgpu C header and does not exist
  for browsers built without Emscripten.
- With controls, editing and the sample panels, the browser program is 1.1 MB with Brotli.

## 6. Proposed design

Each item is a recommendation. They are to be decided one at a time.

- **App API.** The interface is a function of app data, as in Dear ImGui and GPUI, with stable IDs and no
  widget handles. The library compares the result with the last one and sends only changes.
- **Actions.** Commands are named and routed by focus. An agent calls `wall.split` just as a key does.
- **App-drawn areas.** Two kinds: a *surface*, which the embedded app renders with the GPU, and a retained
  *vector scene*, which can also cross the wire. The application's demo uses the surface. Its core's planned
  list of shapes and text could later feed a vector scene, but should not wait for one.
- **Layers.** Popups attach to a node and sit in a separate layer. General absolute positioning stays out.
- **Browser text entry.** A hidden text field mirrors the text near the caret, as GPUI does.

## 10. Fonts and text (adopted 2026-12-23)

Fonts follow the pattern used for controls: the app can supply everything, and the viewer can use its own.

1. **Named faces.** The app names what text is for (`body`, `heading`, `code`) and gives family
   preferences, weight, size and an optional parent face. The viewer picks the actual font.
2. **Pushed fonts.** The app may offer a font package, identified by a hash of its content. The viewer
   fetches it if needed, may cache it, and may decline it. Fonts are untrusted input to the viewer, and
   the app needs a license that allows sending them.
3. **A built-in font in every viewer**, so text always works.
4. Sending drawn glyphs to very thin viewers stays possible but is not planned.

**Who wins:** the user's settings, then the app's face, then the viewer's default. An app can mark a face
**exact** when another font would break it, such as icons or drawing symbols.

To avoid the escalation caused by CSS's `!important`:

- `exact` is a fact about a face, not a priority. It has no levels, and apps have no way to outrank users.
- General user settings, such as "use this font for everything", skip the family of exact faces. Size and
  scale settings still apply to them.
- A user who names one exact face in their settings can still replace it. Nothing is locked.
- Each property has one winner, and the viewer can show which layer supplied it.

### Layout consistency (adopted 2026-12-23)

- One text engine on every platform. The same font file then gives the same line breaks everywhere.
- Text is measured in logical units without fitting to pixels, so display scale does not move line breaks.
- A face sets its own line height. Replacing its font does not change the height of rows and controls.
- A replacement font is scaled so its lowercase letters match the height of the font it replaces.
- Widths tied to text are given in characters, not pixels.
- Drawings and printed sheets use exact faces and the app's own positions.

### Text engine (adopted 2026-12-23)

The engine is in Rust (`text/`), using HarfRust for fonts and shaping and Zeno for drawing. It sits behind
a C function table, so layout stays in Zig and neither side links the other by name. This widens the
"graphics only" rule for Rust in §5 to cover text. It suits pushed fonts, which are untrusted files.

A text is **prepared** once (shaped and measured) and then **wrapped** to any width with plain arithmetic,
an idea taken from Pretext. Resizing does no font work.

Rejected: FreeType and HarfBuzz in browsers too (C code reading untrusted files, and our own browser
builds of both).

State on 2026-12-23: working in the demo on desktop and in browsers, with bold, right-to-left order,
display scaling and a built-in Inter (Latin, Greek, Cyrillic). Not done yet:

- Pushing a font from the app over the wire, and a place to store user settings. Named faces and the order
  above work (`viewer/faces.zig`), and report which layer supplied each property.
- Text mixing weights is measured as if all of it were bold, so it never overflows but may wrap early.
- Flowing text around a shape.
- `Viewer` itself still uses the bitmap font; only the demo turns the engine on.

## 11. Sizes and constraints (adopted 2026-12-23; built in Zig)

**Sizes are cells in a graph, and a size may have several sources.** Each source narrows the range of
allowed sizes, much as propagators do. The designer picks the direction: text can set its box, or the box
can limit its text. The graph must have no loops.

| Source | Example |
|---|---|
| Content | A button fits its label |
| Container | A panel fills what is left |
| Another element | Labels in a form share a width |
| A value | At least 120 |

- **Two cells per element:** what its content needs, and its final size. Labels can then share the widest
  one's width without a loop, because each reads what the others *need*.
- **Loops are found from the tree and its rules alone,** before any text is measured and at any window size.
  The report names the elements around the loop.
- **Sources that disagree** are reported with the rule and the amount. The rule listed first is kept.
- **Too little room** is reported with the amount missing. Elements without rules give way first.
- Running apps never fail: the offending rule is dropped and the rest still holds.
- When a box limits its text, the designer picks what happens: wrap, cut with "…", scroll, or shrink to a
  stated minimum.
- The viewer does the solving, so resizing needs no trip to the app.

State on 2026-12-23, in Zig (`viewer/constraints.zig`):

- `Plan.build` makes the graph and finds loops. An app can call it in a test, so a loop fails its build.
  Trees built from live data are checked again at each layout.
- `LayoutEngine.leastWidth` finds the narrowest window where all rules hold.
- Heights work the same way and are solved after widths, so wrapped text sets its own height. A rule only
  refers to sizes on its own axis.
- `assertStatic` checks a fixed layout inside the compiler.
- Not done: rules on the wire, and the other viewers.

**Keep the graph free of loops.** Most needs should be expressible as directed rules, sometimes by reversing the
direction. Record cases that are not, and change the model only when a real one justifies it.

Rejected: a general solver such as Apple's Auto Layout. Conflicts are harder to trace, and text height
depends on width in a way its equations do not fit. One could be added later inside a single container.
