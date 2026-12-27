# Viewport as an Application Framework

**Status:** Direction adopted 2026-12-23. Items marked *Proposed* await a decision.
**Research:** [`research/ui-framework-survey.org`](research/ui-framework-survey.org)

## 1. Direction (adopted)

Viewport should be a good framework for building real applications, not only a protocol. **Large desktop
applications set priorities for now**: programs for drawing, design and engineering, with one interface for
desktop and browser and no Electron. App-drawn areas, text editing and desktop controls come before further
wire-format work. Such an app embeds the viewer and calls it directly.

**Viewport does not name or contain its applications.** What one of them needs arrives here as a general
feature with a neutral example, or not at all.

This narrows an earlier position. The roadmap (§2) deferred canvas because chasing capability would
cost Viewport its thinness. App-drawn areas are now in scope, but the content drawn in them is not.

## 2. Boundary

| Viewport owns | The application owns |
|---|---|
| Windows, input, focus, clipboard, cursors | Its data, undo, files, sync |
| Layout, controls, popups, text and text editing | Drawing, snapping, selection handles |
| Themes, icons at any scale | 3D scenes, shaders, photo rendering |
| Accessibility tree, text projection, automation | Descriptions of what its drawings contain |
| Placing an app-drawn area among other content | Everything inside that area |

Rules:

1. No CAD or 3D concepts enter the protocol. If only one application could use a feature, it belongs there.
2. An app's core need not know Viewport. It can run in a process or browser worker of its own, so that the
   interface answers during slow work.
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
| 6 | Layers: menus, dropdowns, tooltips, dialogs, focus trapping | Done: menus, choices, tooltips, dialogs, notices (`source/widgets.zig`) |
| 7 | Named actions, shared by keys, menus, buttons and agents | Done. An element carries its action name and its keys. `ui.asked` gives the app names that have no element |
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
| App controls | Anything else, such as a picker for materials | The app |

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

**An embedded app needs only the app-side versions**, since there is no network delay.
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
and on WebGPU with a WebGL2 fallback in browsers.

- Shared shaders stay within WebGL2's limits: no compute and no storage buffers.
- wgpu's C version has open issues for browser builds, so a small Rust layer wraps the Rust version.
- **Rust stays behind a C interface and holds only graphics.** No application logic goes in it,
  so it can be replaced. Concerns about Rust are dependency management and slow builds.
- Languages can change later.

**Tested (2026-12-23): it works, so no other fallback is needed.** One codebase drew Viewport's interface around
a lit 3D model with Vulkan and OpenGL on desktop, WebGPU and WebGL2 in Chromium, and WebGL2 in Firefox. The interface
pixels are identical in the first four. Firefox was checked by eye. One test machine only (Linux, AMD). A full release
build takes 20 to 30 seconds. The browser program was 0.64 MB with Brotli against a target of 2 MB.

Found on the way:

- `Viewer` could not be built for the browser, because it contained the older desktop-only wgpu
  bindings. Embedded apps use `embedded.Viewer`, which has no platform code. The older window and
  graphics code was removed the same day.
- The interface ignored display scaling, so it was half size on a double-density screen. Fixed the same
  day: layout uses logical units, and drawing scales them to whole pixels.
- Text used the bitmap test font. Replaced the same day by the text engine in §8. With it and the built-in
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
- **Actions.** Commands are named and routed by focus. An agent calls `shape.split` just as a key does.
- **App-drawn areas.** Two kinds: a *surface*, which the embedded app renders with the GPU, and a retained
  *vector scene*, which can also cross the wire. Only the surface is built.
- **Layers.** An element can have a layer and a place beside another one (§10). General absolute positioning stays out.
- **Browser text entry.** A hidden text field mirrors the text near the caret, as GPUI does.

## 7. When it is good enough

For one screen with app-drawn areas, a panel of fields and undo, from the same code on desktop and in a browser:

1. Dragging something updates every view at the display's refresh rate on desktop, and at 30 frames per second or
   better on a mid-range phone.
2. A number field handles selection, copy and paste, undo and an invalid value. Phone keyboards and one composed
   language, such as Japanese, work.
3. A dropdown works by mouse, touch and keyboard, and can extend beyond its panel.
4. A screen reader can read and change a value on Windows, and in one browser.
5. An automated test finds a field by name, changes it, and sees the drawing change.
6. The browser download without the app's own code is under 2 MB compressed.

`examples/gallery` and its test cover 5 and what one desktop can show of 1 to 4. Item 6 holds. Still needed: a phone,
Windows, a screen reader and a person typing Japanese.

## 8. Fonts and text (adopted 2026-12-23)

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

**Smooth edges (adopted 2026-12-26).** Compared with Chromium at 100% scale, with the same font and size.

- *Contrast.* Light text looks thinner than dark text with the same coverage. `glyph.wgsl` and `raster.zig` strengthen
  the edges of a glyph by an amount that depends on how light its color is. Ink was up to 9% less than Chromium's in
  this comparison, and is now within 1%.
- *Corners.* A filling and its border are two shapes. When both smoothed their edge, a pixel on the corner was covered
  twice: 70% instead of 46%. Below a solid border, the filling now ends at the border's inner edge and is not smoothed;
  the border does that. A translucent border still lies over the whole filling.
- *Not done:* hinting. It would sharpen horizontal strokes at 100% scale, but changes the shapes of letters.

Rejected: FreeType and HarfBuzz in browsers too (C code reading untrusted files, and our own browser
builds of both).

State on 2026-12-23: working on desktop and in browsers, with bold, right-to-left order,
display scaling and a built-in Inter (Latin, Greek, Cyrillic). Not done yet:

- Pushing a font from the app over the wire, and a place to store user settings. Named faces and the order
  above work (`viewer/faces.zig`), and report which layer supplied each property.
- The built-in face has weights from 400 to 700 and no true italic: italic text is slanted.
- Flowing text around a shape.
- `Viewer` itself still uses the bitmap font; only embedded apps turn the engine on.

## 9. Sizes and constraints (adopted 2026-12-23; built in Zig)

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

## 10. Components (adopted 2026-12-23; core built)

**The library supplies primitives, and every standard control is built from the public API that apps use.** If
a control needs private access, a primitive is missing. Viewport should help people build applications, not
offer a fixed set of widgets.

**A component is a plain function** that adds elements and asks what happened to them:

```c
while (vp_next(ui) > 0) {
    if (vp_button(ui, "add", "Add")) app->count++;
}
```

- **One place per control.** Its elements, events and private state are together. There are no callbacks or
  component objects, so any language that can call C can define components, not just use them.
- **The loop runs again if a component used the event.** Every element then shows the new data. Only the last
  tree is laid out, and building is a small part of a frame. Rejected: showing the change one frame late, as
  Dear ImGui does; messages and an update function, which split each control in two.
- **Keys, not numbers.** A key is unique within the nearest keyed element, and rows use their own ID. An element
  keeps its ID, focus and state when others appear or lists change order. Rejected: numbering by position, which
  loses focus when something is inserted, and by source line, which other languages do not have.
- **State lasts as long as its component is built.** Lasting data belongs to the app.
- **Mistakes are collected.** Building continues with a spare element, and `next` reports the first problem. The
  last good frame stays.
- **Draw on surfaces after the loop, then finish the frame.** Finishing drops focus and presses for elements
  that are gone, so it must know the objects on surfaces.

**One base library.** The core and controls are Zig behind the C interface. Other languages call them instead of
writing their own. In Zig the same functions inline, and the fixed part of a look is a constant made by the
compiler.

**Speed.** Measured on one desktop with the built-in bitmap font, 851 elements, before and after:

| Step | Before | After |
|---|---|---|
| Build the tree | 102 µs | 27 µs |
| Layout | 447 µs | 117 µs |
| Colors, accessibility and draw list | 613 µs | 181 µs |

- Helper calls were not the main cost. Colors were worked out again for every element, and layout measured each
  child several times per level. That grew exponentially with nesting: 53 elements 12 deep took 4.2 ms, now
  about 0.02 ms. A separator in the innermost box still makes that case slow (0.7 ms), because its size depends
  on the space offered.
- A test compares 1,500 random layouts with and without the remembered sizes.
- Elements outside the window or a scroll area are not drawn. 1,000 rows in a scroll area took 619 µs to draw, now
  95 µs. They still take layout time and stay in the accessibility tree.

**Compared with others** (measurements in `specs/research/ui-framework-survey.org`). Dear ImGui is far faster, and
does much less: no accessibility, one-pass layout. When everything is redrawn we are in GPUI's range. GPUI is well ahead
when little changed, because it reuses unchanged views and we reuse nothing between frames.

The model does not prevent that reuse. Our frame is plain data, so the library can compare two frames itself. GPUI's
elements hold callbacks, so the app must say what changed. Both do layout on the CPU and use the GPU to fill pixels.

**Done about it (2026-12-23).** 100 rows, one desktop, through the C interface with real text: 0.48 ms, now 0.30 ms.
- *Accessibility data.* Items leave out null and false, and carry a hash of their content. The browser skips an item
  whose hash is unchanged. Together, writing, reading and checking 300 controls took about 0.42 ms, now 0.10 ms.
  Rejected: sending only changes. An app may make several frames before its host reads one, so either side would have
  to track what the other has. With hashes a missed frame does no harm.
- *C interface.* Simple elements, buttons and checkboxes are written in place instead of copied. Building took 112 µs,
  now 49 µs. Zig takes 27 µs for the same rows.
- *Lists.* `widgets.list` and `vp_list` build only the rows on screen, so a million rows cost the same as a hundred,
  about 0.12 ms. All rows have one height. The list needs two general primitives:
  - `ui.size(node)`: the size from the last layout. If the next layout gives another, the interface is built once
    more, so no frame is shown with a wrong size.
  - `ui.scrolled(node, ...)`: the innermost area under the pointer scrolls, and passes it on when at its end.
  When a focused row scrolls away, the list itself takes the focus, so that Tab and Page Down still work.

**Look and own data (adopted 2026-12-24).** An element is split three ways, and one takes 352 bytes instead of 960:
- *Look*: layout, colors, border and font, behind a pointer. The elements a line of code makes share one, made by the
  compiler (`ui.Template`). `ui.look(node)` gives an element its own copy to change.
- *Own*: text, value, name, action, states and scroll position, in the element.
- *Extra*: what few elements have, such as a table position or size rules, behind a pointer. It takes space only there.

This is the style slot of protocol.md §3 inside the viewer. A look is like a prototype with one level: it has no
parent, so finding a value never means searching a chain (design-decisions.md, *Styling: Flat, per-node*). Apps and
the wire format still see one set of properties, `NodeProps`; a compile-time check gives each property one place.

In C, elements with the same style fields share a look, found by a hash. Per 100 rows with real text (2026-12-24):
Zig builds in 22 µs (was 27), C in 52 (was 51), and a whole C frame takes 290 µs (was 300). So the gain is memory, a
clearer model, and looks that can later be sent once, not speed.

Rejected: presence bits with packed values, because components set properties after making an element, which would
move the others; and one struct per kind of element, because any kind can have most of the look.

**Not done:** keeping layout for unchanged subtrees between frames. Wait for a real screen that needs it. See "Keeping what
did not change" for what is kept.

**State.** Files: `zig/src/source/ui.zig` (core), `widgets.zig` (button, checkbox, field, tabs, number field, list,
select, menu, dialog, tooltip), `zig/src/viewer/place.zig` (placement), `zig/src/viewer/gpu/animator.zig`,
`include/viewport.h` (C). `examples/c` uses it, with a control of its own.

**Layers and time (adopted 2026-12-24).** The properties are in protocol.md §4.5 to §4.7. In components:

```zig
if (ui.clicked(button)) open = !open;
if (open) {
    const menu = ui.begin("menu", .box, .{ .layer = 20, .place = .{}, .enter = .{ .opacity = 0 }, .exit = .{ .opacity = 0 } });
    defer ui.end();
    // Anything.
    if (ui.dismissed(menu)) open = false;
}
```

- *Menus, selects, dialogs and tooltips are ordinary components* in `widgets.zig`, which an app can copy and change. A
  dialog's dark cover is another element, as large as the window, just below it.
- *Names for layers are the app's own.* In C and Zig an enum does that when compiling. Our controls take theirs from
  `Host.layers`; the defaults (10, 20, 30, 40, 50) leave room between them.
- *Escape goes to the highest layer that asks* whether it was dismissed. So a message on top of a dialog does not stop
  Escape from closing the dialog.
- *The host gives the time* with each event and sends a "frame" event when the last frame asked for one (`wake` in the
  state: zero for the next refresh, or a number of milliseconds). Nothing in the library has a timer, so an idle window
  does nothing, and tests choose the time.
- *Most animation frames do not run the app.* Colors, fading and poses change in the draw list of the same tree. Only
  `ui.animate` and `ui.wake` build again, for sizes and delays.
- *Motion shows the cause.* Menus, selects and tooltips grow from their element. A dialog grows from what the user pressed
  to open it (`ui.opener`); if that was in a menu, from the menu's button. All of them use a spring. Apps can do the
  same with `source`, `glide` and `.spring`, or set exact poses, or drive values frame by frame.
- *An element that leaves is a picture.* The viewer keeps what it drew last. The app has no closing state to manage.

Rejected: one `popup` property for order, position, input and backdrop together (built first, then split the same day),
because a dragged row, a badge or a message each need only some of them; numbers for the whole window, as with
`z-index`, because then a menu in a dialog and a dialog from a menu cannot both be right; layer names in messages,
because the viewer needs only the order; free absolute positioning, because a menu needs rules for the edge of the
window, not coordinates; separate trees placed by the app (`vp_ui_overlay`, still there for the older interface), because the owner, focus and
Escape were then the app's work; animation objects that the app starts and stops, because they can disagree with the
data; and drawing a fading group to a texture first. Each shape fades by itself, so overlapping shapes in a fading
element show through each other for a moment.

**Shapes (2026-12-24).** An element can have an outline of points and steps (protocol.md §4.8).

- *It replaces the box, and nothing else changes.* Colors, states, transitions, layout and hits work as for any element.
  Rounded boxes stay as they are: the shader draws those from a few numbers.
- *Drawing.* The library makes a coverage mask at the resolution of the screen and cuts it into tiles of 32 pixels. Only
  tiles on an edge are stored, in the glyph atlas; full ones are plain rectangles. So shapes and boxes stay in order in
  one draw call, on every GPU and in browsers. Tiles that were not drawn for a few frames make room for others.
- *Cost, measured on the desktop:* nine icons, a hatch and a chart of 200 points take 28 µs a frame when nothing
  changes. A chart that changes every frame takes 1.1 ms at normal density and 2.2 ms at double.
- *Helpers:* `Path` in Zig has lines, curves, arcs, circles, `smooth` and `svg`. C has `vp_shape_svg` and
  `vp_shape_smooth`. A button takes an app's own icon as `drawing`.

Rejected: one degree for a whole shape, because most outlines mix straight and curved parts; triangles on the GPU,
because smooth edges then need multisampling or a second pass; one mask per shape, because a large outline would fill
the atlas; and curves evaluated in the shader, which is worth another look if shapes that change get slow.

Limits: about 2,400 edge tiles at a time. A shape past that is left out, and the rest of the frame is drawn. Large
drawings belong in a surface that the app draws. Clipping children to an outline needs drawing to a texture first, which
could also bring group fades and other effects; it waits until one of them is needed. Text around a shape needs a width for each line in
the text engine.

**Forms (2026-12-24).** What earlier systems taught, and what we took from it:

| Seen before | Here |
|-------------|------|
| Form libraries that hold all data in one global store redraw everything on each key, and their authors moved away from that ([Final Form](https://erikras.com/blog/final-form-announcement) followed Redux Form) | The app keeps its own data. The form keeps only what data cannot hold: unfinished text, and which problems to show |
| A list of fields or a schema beside the screen, which drift apart | No list. A check is written next to its field, in the code that draws it |
| Errors while typing the first letters, or only after OK. People did better in a [small study](https://alistapart.com/article/inline-validation-in-web-forms/) when told after leaving the field, and [Baymard](https://baymard.com/blog/inline-form-validation) advises to clear an error at once | A problem shows after the user leaves the field or presses OK, and goes away the moment it is solved |
| OK is gray and nobody says why | OK always works. It opens the page with the first problem and puts the focus there |
| Typing is corrected or erased midway | Text stays as typed until it is a value. Number formats are a pair of functions, so apps add their own |
| Placeholders as labels, which vanish | Labels are always there. A hint has its own place |
| Dialogs that jump when the tab changes | The tallest page so far sets the height |

- *Hidden pages are checked by building them.* When the user wants to be done, all pages are built once without being
  shown, every control reports its flaws, and only then `ok` comes. So a page nobody opened is checked too, by the same
  code.
- *Three small additions to the core, for any component:* `ui.flaw` reports a problem, `ui.keep` lets state outlive a
  hidden page, and `ui.follow` scrolls an area to what gets the focus. `ui.discard` leaves out what was built.
- *Outside a form,* a number field returns to its last good value when the user leaves it, because nobody would ask for
  it to be solved.
- *`Form` does not know dialogs.* It fills its parent, and sets labels above the controls below 380 units.
- *`confirm` gives Cancel the focus,* so Enter alone never deletes anything.
- *Areas that scroll shrink first* when a column has too little room, so buttons and tabs keep their size. This changed
  in both layout engines.

Rejected: making forms from a description of the data, because real dialogs need a sample, a condition or an odd control
in the middle, and then the description grows until it is a language; and two-way binding, because the app could not
refuse or round a value.

**Tables (2026-12-24).** Nearly every large app ends up writing its own table. Why, and what we took from it:

| Why people rebuild it | Here |
|-----------------------|------|
| The table owns the data, so sorting, filtering, paging or a server do not fit | The app gives a count and builds the rows it is asked for. It sorts and filters, and the table says what the user asked for. [TanStack Table](https://tanstack.com/table/latest/docs/overview) splits logic from looks for the same reason |
| Cells hold only text, or go through a special editor object ([Qt's delegates](https://forum.qt.io/topic/24510/solved-model-view-setindexwidget-performance-issue)) | A cell is an element like any other. Any control works in it |
| A control in each cell is slow, as it is made for every row | Only the cells on screen exist, in both directions. 100,000 rows cost what 100 do |
| Editing changes data at each key, and the row jumps away while sorted | The new value comes once, with Enter or when the user leaves. Escape drops it |
| Scrolling loses what was half typed | The row that is being changed stays in view |
| Arrow keys, screen readers and controls in cells get in each other's way | The [W3C pattern](https://www.w3.org/WAI/ARIA/apg/patterns/grid): the table is one Tab stop, arrows move by cell, Enter goes in, Escape comes back |
| Columns jump while scrolling, as they fit to what shows | A column fits itself to its text once, and again after a double click on its edge |

- *Three kinds of columns:* a fixed width, a share of what is left, or as wide as their text. Users can change all.
- *What is selected belongs to the app,* by its own IDs, so it survives sorting. The table reports a range of rows.
- *The focus ring goes to the current cell,* though the table has the focus. This holds for any element that names an
  active part.
- *Additions to the core, for any component:* `ui.dragged`, `ui.pointerIn`, `ui.clicks`, `ui.modifiers`, `ui.measure`,
  `ui.focusEnd` and `ui.scrolledAcross`. Hosts now send sideways scrolling.

Rejected: size rules between cells for the columns, because the width would depend on which rows are built; and giving
each cell the focus, because it would be lost when the row scrolls away.

**Rows that open and close (2026-12-26).** `Options.outline` gives each row a level, and whether it has rows of its own and
is open. The first column then has an arrow and an indent.

- *The app still gives a flat list,* and leaves out what is closed. The table says what the user opened or closed
  (`did.branch`). So the rows can come from a tree, from groups, or from a server when opened. Rejected: giving the table
  the tree, because it would then own the data, and sorting and filtering inside it.
- *Left and Right* in the first column close and open. Left on a row that is closed or has none goes to the row it
  belongs to. Otherwise they move by cell, as the W3C's pattern for a
  [treegrid](https://www.w3.org/WAI/ARIA/apg/patterns/treegrid/) has it.
- *The current row stays the same one* when rows above it appear or go, and becomes the closed row if it was inside.
- *A click on the arrow selects nothing.* What selecting a group means is up to the app; in the gallery it selects its
  parts.
- *Not done:* choosing which column has the arrow, motion while rows open, and lines between levels.

Not done: columns that stay in place while the others scroll, moving columns, rows of different heights, and copying
cells. Text in a field is always on the left, also in a column of numbers, and moves by 8 units when a cell becomes one.

**Menus, shortcuts and scroll bars (2026-12-24).**

- *A menu for what is under the pointer* comes from the right button, a long press, or the menu key (Shift+F10). It is
  one event, `menu`, and `ui.menuAsked` gives it to the innermost element that asks, like scrolling. If no component
  wants it, a browser shows its own menu. In a table it first selects the row, unless that is selected already.
- *Shortcuts belong to the thing they do.* A button or a menu item has a `shortcut`, which shows beside it and works for
  as long as it is built, also in a closed menu. Users change them by command; see *Commands and keymaps*.
- *Menus in menus (2026-12-26).* An item can hold more `items`, and `apart` draws a line above it. A nested menu opens on a
  click, Enter or the right arrow, or when the pointer rests on its item for 0.2 seconds, so that it may cross others on
  its way in. The left arrow or Escape closes one. They open beside each
  other if one side has room for all levels. Otherwise, as on a phone, each takes the place of the one before, with a way
  back on top, and resting the pointer does nothing. Rejected: opening under the item, where the boxes overlap and hide
  the order they opened in.
  Items are counted from the top through all levels; `widgets.itemAt` finds one. Shortcuts of nested items work while
  everything is closed.
- *Scroll bars* can be dragged in every scroll area, without any code in components: a drag becomes an ordinary scroll
  of that area. Pressing beside the bar goes to what is there, because the bar lies over the content.
- *A finger scrolls* in desktop windows as it does in browsers. It does not keep moving after it is lifted.

**Pictures (2026-12-24).** The app supplies pixels under a number (`ui.picture`, `vp_picture`), and image elements show
that number. So a picture is copied once however often it is shown, and replacing it changes all of them.

- *Size.* A unit for each pixel if there is room. If one side is set, the other keeps the proportions. `fit` decides
  what happens in a box of other proportions. `border_radius` rounds it, and transitions fade and move it.
- *Drawing.* Each has a texture with smaller copies, so it is also smooth when shown small. A picture is one more kind of
  box in the same stream, so the order with other boxes is exact. Each splits the draw call, which is fine for
  hundreds. A page of thousands of tiny ones would want them to share a texture.
- *Decoding is the app's work*, because browsers, desktops and apps each have a decoder already, and this library would
  have to ship one more. Rejected for now, not for good.
- Not done: sending pixels over the wire (the slot number is sent), pictures inside an app-drawn surface, and the CPU
  painter, which shows the name.

Not done: ⌘ and ⌥ instead of "Cmd" and "Alt" on a Mac.

Not done on purpose: an element that turns into another one, such as a picture that grows into its page. It needs a way
to say that two elements are the same thing, and waits for a screen that needs it.

Limits: desktop windows do not know the user's reduced-motion setting, only browsers do. Sizes change at once unless the
app uses `ui.animate`.

**Commands and keymaps (adopted and built 2026-12-26, `source/keys.zig`).** Emacs is the model.
- *Commands have names,* such as `file.save`: the `action` of an element, or `ui.command(name, keys)` for what has none.
  Buttons, menus, keys and agents all use them. The component suggests keys next to the command, so there is no second
  list to keep in step. `host.commands` lists what a frame has, for a settings page or a search.
- *A keymap is data in layers:* the user's, then the app's, then what components suggest. A binding gives a command more
  keys, or takes keys away (`-`). Keys can be a sequence, such as `ctrl+x ctrl+s`. While one waits, no field or control
  gets the next key, and `host.begun` says what was pressed. Menus and hints show the keys that work now.
- *Translators* are functions that change a key before anything sees it, such as `keys.swap`. None is on by default.
- *"mod" is the main modifier, and the viewer says which that is.* Conventions of a system are for the viewer to
  interpret, not for the protocol or the app. It is an ordinary preference cell (`main-modifier`), which hosts on a Mac
  set to Command, and which `keymap.main` overrides. `ctrl` and `cmd` always mean themselves. Before, "mod" took both
  everywhere and showed "Ctrl".
- Editing in text fields follows the system and is not in the keymap.
- *Limits:* in a remote app, a viewer edits its own field, so the second key of a sequence can also be typed there. No
  contexts yet other than dialogs, menus and focus; no Emacs notation; Macs show "Cmd+S", not the symbols.

**Plain text (2026-12-26).** Text without a role is in the accessibility tree and in what agents and tests see, as `text`,
in reading order. The viewer infers it. It leaves out words that the element around it, or the item beside it, already
says, so a field's label is not read twice. The three views of one tree are this one, the text projection, and a grid of
characters.

### Looks apart from behavior (2026-12-26)

A standard control names its parts (`style.Part`: a slider has a track, what is done of it, and a handle), and `ui.style`
has a look for each. The control sets what it is and does: role, states, children, keys. So no style can break it for the
keyboard or a screen reader.

```zig
const mine = style: {
    var s = Style.make(.{ .corner = 0, .height = 28 }); // the standard one from other measures
    s.look(.button).padding = .{ .axis = .{ 0, 20 } };  // one part of it
    s.finish = finish;                                  // called for each part, for what no look can say
    break :style s;
};
ui.style = &mine; // for all that follows, until it is set again
```

- **Looks are found through a pointer while running**, and are still shared constants. An app can switch styles, use another
  in one part of the window, and set them from C (`vp_style`, `vp_look`). Measured on the gallery: no difference (68 µs
  against 69 for a page of 211 elements).
- **There are two places for freedom:** the look, which is data that every element points to, and the builder, which is
  only a library. An app that wants one style fixed at build time, or controls with other parts, brings its own builder.
  Several can exist, for speed or for comfort. Rejected: making the standard controls generic over a style.
- **An app's colors** (`Viewer.setColors`, `vp_theme_color`) replace the standard ones by day and by night. The user's own
  always win. Before, an app had to pretend to be the user.
- **Controls take a `size`.** Of the 15 looks that the gallery changed by hand, 13 only set a width, height or share.
- **`corners`** says what `border_radius` does to each corner: round, cut or square. Borders, shadows, pictures and the
  focus ring follow. It needs no size and no outline.
- **Shapes have shadows and focus rings** along their outline, by the distance to it.

The test was a neon style for the gallery (`examples/gallery/neon.zig`), first without a change to the library, which
gave the list above. It still takes longer than the standard one (106 µs against 68), because slanted tabs and the segments
of sliders are outlines that need the size of the element, and so another pass.

**Still missing,** until something needs it (gradients and patterns are effects now, below): letter spacing and capitals (the style changes the
text itself); scroll bars and separators in the app's look; outlines that follow the
element's size without another pass; an app's colors in a viewer elsewhere, which needs a message.

**Repeat this review after each batch of components**: which primitives were missing, which defaults were overridden
often, and what can be simpler.

### Effects (2026-12-26; level 1 built)

Gradients, metal, shimmer and light that follows the pointer are too many to give each a property. Instead an app gives the
viewer a function in WGSL, the shader language of WebGPU, that says what color a pixel has:

```zig
ui.effect(256, "fn effect(p: Pixel) -> vec4f { return mix(p.color, vec4f(1.0), exp(-distance(p.at, p.pointer) / 40.0)); }");
ui.look(node).effect = .{ .slot = 256, .on = .text, .values = &.{ 0.5, 2 } };
```

- **The input** (`Pixel`, in `zig/src/viewer/gpu/effect_input.wgsl`): the place in the element and its size, the plain color,
  the distance to the edge, the pointer, the time, how far a hover and a press have come, the size of a pixel, and eight
  numbers of the element. `vp_noise` and `vp_random` are there too. Lengths are in layout units.
- **On** the background, the border or the text (with icons). One effect for an element. The function replaces the color, and
  the element's outline, letters and opacity still apply. Layout, clicks and screen readers do not know about it.
- **The plain color shows** until the shader is ready, if it is refused, if the user turns effects off
  (`effects.allowed`), in viewers without them, and in the CPU painter. So choose one that works alone.
- **Checked before the driver sees it** (`gfx/src/effect.rs`, with naga, which wgpu uses anyway): only functions, constants
  and types; no loops, recursion, discard or derivatives; no names of the viewer's; at most 1 KiB for a value and 4000
  steps for a pixel, counted through calls and with all branches. It cannot read any picture, so it cannot see the page.
- **Time** counts from 0 to an hour and starts again. Only effects whose source has the word `time` ask for more frames, and
  only while they can be seen. It stands still at 0 for people who prefer less motion.
- **Hover and press** take 150 ms, or the element's transition. They follow its states, so something that is not
  interactive has none; it still has the pointer.
- **No cost without effects.** With them, each run of boxes or letters with the same input is a draw call with 112 bytes of
  input. In C: `vp_effect` and `VpNode.effect`.

The test is the gallery's Materials page: four metals on titles, a gold button and slider, an engraved coin, and bars that
light up. Four functions of 88 to 405 steps. Checking one takes 12 to 16 ms in a debug build, once. Drawing the page at
2200 by 1520 pixels took less than 0.05 ms longer with effects than without, on a desktop graphics card. Chromium on that
card kept 60 frames a second. With software rendering a page that always moves is slow (12 to 15 frames in Chromium).
*Not measured:* phones, and small graphics units.

**What else was considered.** A language of our own for formulas: rejected, because it tends to grow into scripts, and the
standard one can be checked. WebAssembly: runs on the processor, too slow for each pixel. Unchecked shaders: an endless loop
stops the whole screen on some systems. A list of properties as in CSS: never complete.

**Risks that remain.** Drivers have bugs that a correct shader can hit. Many large effects over each other can be slow,
though each is limited. The edge is exact only for boxes; for text and shapes it is that of the box around them.

**Next levels,** which this leaves room for:

1. Color a pixel (built).
2. Read a picture as well: the element itself, what is behind it, or a video. For blur, glass, tilting cards, reflections.
3. Many copies of something, placed by a function: particles.
4. Remember the last picture: ripples, trails.

Real 3D stays in areas that the app draws. **Local or streamed:** what must react within a frame and needs little data is an
effect; what needs large models, much computing or private data is drawn at the app's side and sent as video, which is one
more picture that an effect can read.

Not done: a message for remote apps, which should have a limit on size and number and the viewer's consent, and dropping
the frame rate where drawing is slow.

### Pointer motion and frames (2026-12-26)

The desktop window joins pointer motion and scrolling into one event for each frame, and builds the page at most once for a
frame. A mouse can report thousands of times a second. When each report was an event, a fast one kept the window from
drawing at all, and clicks waited behind it. Measured with a debug build, the gallery's table and 2000 reports a second for
three seconds: 2 drawings and a delay of up to 14 s before, 418 drawings and up to 16 ms after.

- Any other event first sends the motion that waits, so the order never changes. Scrolling adds up; of moves, the last counts.
- An app that needs each point in between asks for them (below).
- Browsers already join motion for each frame.

### What motion runs the app (2026-12-26)

Moving the pointer runs the app only if it asked about something that the motion changed. Asking is also how it listens,
so there is no second list that can get out of date:

| In the frame on screen, the app called | It runs |
|---|---|
| nothing about the pointer | never. Hover colors, effects and cursors are the viewer's |
| `ui.hovered(node)` | when the pointer enters or leaves it |
| `ui.pointerIn(node)` | for each frame in which the pointer moved over it, and when it leaves |
| `ui.dragged(node)` | for each frame while it is held |
| `ui.stroke(node, .{ .rate = 60 })` | the same, with every point in between, or at most so many a second |

- Otherwise the last frame is drawn again, as when only time has passed (`Host.replayed`). If the motion changed nothing
  that shows, nothing is drawn or sent to screen readers either (`Host.same`, `VpFrame.same`).
- The window collects the points in between only while the state says `trail`: the element held down asked for a stroke.
- **For apps:** motion no longer runs an app by accident. One that watched for a "move" event, or for its own data to
  change, must ask with one of these, or with `ui.wake`. In C: `vp_hovered`, `vp_pointer_in`, `vp_dragged`, `vp_stroke`.
- Remote apps still get the pointer once per frame. Sending them only what they asked for is not done.
- This is the subscription model of protocol.md §6.0 (cells with a rate and an attached policy), used inside one process:
  the question is the subscription.

Rejected: a separate list of events that an app listens for. It repeats what the code already says, and an entry left out
is a mistake that nothing reports.

### Keeping what did not change (2026-12-26)

An app describes its whole page each time it runs. These parts of the work after that are kept from before:

| Kept | While | Why it cannot get old |
|---|---|---|
| The whole frame | only time passed, or motion that nobody asked about | the app did not run |
| The letters of a text, shaped and in the atlas (`Atlas.Run`) | it is drawn at least every few scenes | a text in a style always gives the same letters |
| The description for screen readers, as text | the frame is drawn again | the same elements |
| The same, read by the window | its bytes are equal | they are compared |

One frame of motion over the gallery's table in a desktop window, in microseconds, without the wait for the screen:

| | Debug build before | after | Optimized, after |
|---|---|---|---|
| App, layout and draw list | 806 | 495 | 117 |
| Reading the description | 1266 | 20 | 2 |
| Draw call | 420 | 435 | 86 |

The app's own code is about a tenth of its line. So skipping the app's code for parts of a page, as React does, would save
the least and has the most to go wrong, and is not done. Next, if a real screen needs it: wrapping of text and layout, which
are now about half of the first line, and sending screen readers only the elements that changed.

Rejected: comparing each element with the one before to see what to draw again. What an element draws depends on much more
than itself (states, colors, clips, transitions), and a dependency left out shows old content.

### Numbers that follow a cell (owner, 2026-12-26; not built)

A bar could follow a slider, or a header fade with scrolling, without a round trip to the app. The viewer gets only the
simplest form: a number of an element, such as its offset or opacity, follows one input directly, from one range to another
and at most debounced. Curves, buckets, conditions and combinations of inputs belong to the app, or to its module near the
user (architecture.md §6.4), where our library can offer cells that depend on each other.

*Why:* every system that began with small mappings grew them into a formula language. That is scripting in the viewer by
another name, and there is already a place for real code.

*Rejected:* expressions over numbers in slots, and curves with buckets as data.

It gains the most for remote apps. An app in the same process already answers within the frame.

### Files, and closing the window (2026-12-26)

An app asks while it builds, under a name of its choice, and gets the answer under that name in a later event. The window
goes on in between.

```zig
if (ui.command("file.open", "mod+o")) ui.openFile("open", .{ .kinds = &.{.{ .name = "Part lists", .extensions = &.{"tsv"} }} });
if (ui.fileAnswer("open")) |answer| switch (answer) {
    .file => |f| ..., // f.name, f.data, and f.place to save it again
    .canceled => {},
    .failed => |why| ...,
};
if (changed) ui.unsaved();
if (ui.closeAsked()) ... // confirm, and then ui.close()
```

- **A place, not a path.** `saveFile` with the `place` of an earlier answer writes there without a question. It is a path on
  a desktop, a handle that only the page knows in browsers that let pages write files (Chromium), and empty elsewhere.
  Saving is then a download, or Android's own dialog. After a download nobody knows whether the user kept the file.
- **Contents, not only names,** because a browser has nothing else. A desktop app that reads files itself sets `unread`.
- **On a desktop a save is all or nothing:** a new file takes the place of the old one, with its permissions. Links stay.
- **Hosts** find `requests` in the state and answer with the event `file`; `VpFrame.data` has what to write. IDs only
  grow, so a host does each once. A host that knows none of this says so (`Host.files.able`), and every question fails.
- **`unsaved` keeps the window open.** The host sends `close` instead, and the app decides. A browser asks in its own
  words, and only if the user did something on the page.
- **Message boxes are drawn by the app** (`forms.confirm`). Rejected: the system's. Browsers have only OK and Cancel, and
  stop the page meanwhile; Linux has none of its own; and tests and agents could not reach them.
- Browsers open a file dialog only in answer to a click or key. Ask in that event, not after a wait or another answer.

Not done: choosing folders, several windows, and files for apps in another process. That needs messages of its own, and an
answer to what an app elsewhere may read here.

**Not done, in order:**
0. Dropping files, dragging items onto a drawing, and copying objects between
   windows. Then the look review above again.
1. A window for agents and shells, or a markup layer in the style of QML that produces the same calls. The owner has
   not chosen which comes first.
2. The open decisions in `remote.md`. Until then the remote parts are a prototype. Scrolling ahead of the app is
   built, and so is a proxy for several apps or several viewers. State in the proxy and predictions (design-decisions.md,
   *Latency compensation*) are not.
3. The older `controls.zig` builders. Zig apps no longer use them (2026-12-25), but `vp_ui_layout` in C still does,
   for trees that are given whole.

### What a terminal needed (2026-12-27)

General additions, all of them for any app:

- **Letters in color.** Fonts with pictures for emoji (the PNG kind, as in Noto Color Emoji) are drawn in any text. They go
  the way of the app's own pictures, in four sizes that the graphics layer scales, so the atlas for plain letters stays
  small. Emoji and U+FE0F choose such a font if one is loaded. COLR fonts are not read.
- **The other buttons.** `ui.otherButton` has the middle and right button going down and up. Whoever takes a right one gets no
  menu. Otherwise the host asks for the menu as before.
- **Text being composed.** An element with `keys` gets what an input method is putting together from `ui.composed` and draws
  it at its caret. It is typed once, at the end, as before.
- **What only the host can do:** `ui.openLink`, `notify`, `attention`, `windowTitle`, `fullscreen`, and `copySelected` and
  `pasteSelected` for the selection of Linux desktops. They travel like file requests. A browser opens only web and mail
  addresses. `ui.active` says whether the window is in use; browsers do not report it yet.
- **Keys that Shift changes.** "ctrl+shift+[" now means the key with "[" on it, although the system calls it "{".
- **PNG for C:** `vp_decode_png`.
- **For hosts:** the C interface is version 9. New events are `button`, `active` and, for `keys` elements, `preedit`. An empty
  `preedit` with nothing composed is no input: some desktops send one each time they hear where the caret is.

### Data that the app does not know (2026-12-27)

- `vp.data` reads JSON, CSV and Isoform snapshots into rows with typed fields, or a tree, and writes text, JSON and snapshots.
- `vp.present` shows them: a table to sort and filter, or a tree to open, made with the public table component. The app
  keeps its `State`, so a view that was out of sight comes back as it was.
- `vp.design` is a layout as data, with properties that follow fields. `vp.marks` sends all of it to a terminal
  (architecture.md §6.6).
- Icons are drawn on whole pixels. Between two they were blurred, with stray dots above them.
