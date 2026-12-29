# Building an app with Viewport

For a person or an agent who starts an app now. It says what works, how to begin and what to look out for. Reasons and
decisions are in [`specs/`](../specs). State: 2026-12-28.

**Nothing here is stable yet.** Neither the Zig interface, the C interface (`VP_ABI_VERSION` in `include/viewport.h`) nor
the messages. Pin a commit, and expect work when you move to a newer one.

## 1. Which kind of app

| Kind | The app is | Good for | Start from |
|---|---|---|---|
| **Window** | a program with a window of its own | most apps | `examples/display`, `examples/gallery` (Zig), `examples/c` (C) |
| **Browser** | the same code as WebAssembly in a page | clients that nobody has to install | the same, with `--web` |
| **Module** | a locked-in file that runs in `vp`, and can do only what the user allows | small tools, viewers for files | `examples/journal`, `specs/modules.md` |
| **Command** | a program that prints a table or its own layout into `vp` | results of commands | `examples/report`, `terminal/README.md` |
| **Elsewhere** | a program that sends its interface to a viewer in another process | apps on a server | `specs/remote.md`, section 7 here |

Use Zig if you can choose: it has all controls. C has fewer. The TypeScript library is the reference for the messages and
is not meant for apps like these.

**`examples/display` is the best start for a client that shows live data.** It is a full-screen display with large text that
is fed while it runs: about 200 lines that all three hosts share (window, browser, picture file), and 120 for the window.

## 2. Build and run

Needs Zig 0.16 and Rust (tried with cargo 1.96). For browsers also the Rust target `wasm32-unknown-unknown` and
`wasm-bindgen` 0.2.130 exactly; the build script says how to install it.

```bash
examples/display/build.sh                # prints the path of the program. --release is much faster to run
printf 'First page\\n\\nSecond page\n' | target/debug/viewport-display
examples/display/build.sh --web          # a static site in target/display-web. Any web server can serve it
```

If the program does not start because of a missing loader (Zig from Guix or Nix), run it as
`/lib64/ld-linux-x86-64.so.2 target/debug/viewport-display`, or name the target as `terminal/build.sh` does.

**From your own repository** there is no package yet. Have a checkout of Viewport beside yours, or as a submodule, and do
what `examples/display/build.sh` does:

1. `cargo rustc --locked -p viewport-runtime --lib --crate-type cdylib --release` makes `libviewport_runtime`.
2. `zig build-exe` gets `-I…/include -lc -L… -lviewport_runtime`, `--dep viewport -Mroot=your/main.zig` and
   `-Mviewport=…/zig/src/main.zig`.
3. For browsers, `runtime/build-web.sh your/app.zig OUTPUT_DIRECTORY`. The file must export `vp_web_open`.

The program finds the library by the path given with `-rpath`, so change that for a program that you give to others.

| Where | State |
|---|---|
| Linux, Wayland, AMD graphics | tested, and where Viewport is made |
| Chromium (WebGL2, WebGPU), Firefox (WebGL2) | tested automatically |
| Windows, macOS | should work through winit and wgpu. **Never run** |
| Android | the browser build in an app, `host/android/build.sh`. Not tried on a real phone lately |
| iOS and iPadOS, Safari, ARM computers such as a Raspberry Pi | **never tried** |

## 3. How a page is built

The app keeps its data as it likes. For each event it builds the page from it, with plain function calls:

```zig
fn build(app: *App, ui: *Ui) void {
    _ = w.heading(ui, "Parts");
    if (w.button(ui, "add", .{ .label = "Add", .primary = true })) app.count += 1;
    const box = ui.begin("list", .box, .{ .direction = .column, .gap = 8, .flex = 1 });
    defer ui.end();
    ui.look(box).background = .token(Token.surface_raised);
}
```

- A control returns what the user did with it, in the same call. There are no callbacks.
- The function may run twice for one event, so that all of the page shows the change. So do not count, send or start
  anything in it, except in answer to a control.
- The second argument is the **key**: a text or a number, unique within its parent. State, focus and motion belong to it.
  With another key it is another element. Without one (`null`) it is matched by its place.
- Fixed properties go into `begin` or `add`, which cost nothing at run time. Set the ones that vary with
  `ui.look(node).…` (how it looks) and `node.props.…` (what it says).
- Texts must live until the frame is done. Format into `ui.arena`.
- Layout is like flexbox: `direction`, `gap`, `padding`, `flex`, `justify`, `align`, `width`, `min_width`.
- Colors: `.token(Token.accent)` follows the theme, `.{ .literal = "#ff8800" }` does not.

Where to look: `zig/src/source/ui.zig` (the core: every public function has a comment), `widgets.zig` (buttons, fields,
menus, dialogs, lists), `table.zig`, `forms.zig`, `zig/src/core/types.zig` (`NodeProps`: all properties).

Ready parts: `ui.shortcut("mod+s")` (keys have the names that browsers use: `ArrowRight`, `Space`, `Escape`), `ui.fullscreen()`, `ui.picture(slot, width, height, rgba)`, `ui.outline()` with
`ui.shape` for any form, `ui.effect` for a shader of your own, `ui.clock()`, `ui.openFile` and `ui.saveFile`.

**Your own look.** `examples/gallery/neon.zig` gives all standard controls another style in 90 lines. For anything else, build
from boxes, text, pictures and shapes: the standard controls have no other means either.

## 4. Data that arrives while it runs

The window calls the app, and the app must return soon. So:

1. Another thread does what takes long: it reads the connection, and leaves what came behind a lock.
2. It calls `vp_window_wake()`, the only function that may be called from any thread.
3. The window calls the app with a `layout` event. The app takes what came, and builds.

`examples/display/main.zig` does exactly this. With nothing new and nothing moving, nothing is built or drawn: that
display used no measurable processor time.

**In a browser** there are no threads, and Viewport has no network functions. The page around the app gets the data in
JavaScript (`fetch`, `WebSocket`) and passes it on. `window.viewport` is what `mount` in `runtime/web/app.js` returns:

```js
socket.onmessage = e => window.viewport.dispatch("app:pages", { text: e.data });
```

The name is the app's own. The app has to handle it **before** `host.read`, which refuses names it does not know. See
`update` in `examples/display/display.zig`. A page from https can only connect to https and `wss:`.

## 5. Time and motion

- `node`s with a key can have a `transition` with `enter` and `exit` poses: they fade, move or grow without the app being
  called for each picture. Prefer this.
- `ui.animate(name, target, how)` gives a number that moves, and builds the page for each step.
- `ui.wake(ms)` builds again after a while, for example for a clock that shows seconds.
- Use `ui.time()`, not a clock of your own. Without a time everything is at once where it ends up, so tests are exact.

## 6. Text that fits

- `text_overflow = .shrink` makes lines smaller until they fit the **width**, down to `min_text_size`. It does not break lines
  and does not look at the height.
- For the largest size at which text fits a width **and** a height, see `fit` in `examples/display/display.zig`. `ui.measure`
  gives the width at the standard size of 14, and widths grow in proportion.
- Inter is built in. Add others with `vp_text_add_font(text, "Name", data, length)`, and name them in a face (`vp.faces`).
  The user's font settings go first, unless a face is `exact`. Scripts that Inter lacks need a font that has them: windows
  do not look for one by themselves. `Fonts` in `terminal/main.zig` finds system fonts on Linux.

## 7. An app in one place, its viewer in another

Two ways, and the first is usually better for a display:

- **Send your data, and build the page in the client.** The least traffic, the page stays when the connection drops, and
  the client knows what comes next. The messages are yours.
- **Send the page.** `vp.remote.Session` runs an app and turns its frames into messages: at first all of it, then only what
  changed. `vp.remote_viewer.Screen` shows it. Both only make and take bytes, so any connection will do.
  `zig/src/viewer/remote_demo.zig` shows both sides. `vp.proxy` gives one app several viewers.

What is ready for the second way is Unix sockets only (`vp.transport`), without encryption or passwords. There is no
finished viewer program for other computers, and a lost connection begins anew. Limits: `specs/remote.md`.

## 8. Pictures and video

- `ui.picture` copies pixels and makes smaller versions of them. That is right for photos and too slow for video at full size.
- **There is no video in the framework yet.** `media/` has the decoder: a locked-in program that takes compressed pictures
  and sound and gives back pixels and samples. It works by itself, in software, and nothing uses it so far. Only H.264 and AAC were
  tried. HEVC, AV1, VP9, Opus and others are on its list. The player, sound output, decoding by the graphics card and the way into the page are missing.
  The plan is in `specs/modules.md` §9.
- An app that needs video now can draw it itself beneath the interface with a `VpPainter` (Rust, wgpu). `examples/painter`
  shows how. In a browser, put a `<video>` element behind the canvas.
- Nothing captures the screen or sends video.

## 9. Test it

- **Pictures without a window:** `paint` in `examples/display/main.zig`. Look at the result: this finds most mistakes.
- **What is on the page:** `host.state` gives it as JSON with roles, names and places. In a browser it is
  `window.viewport.snapshot()`. `issues` in it lists mistakes in the layout.
- **In browsers:** `examples/display/browser.mjs` is short, and `examples/gallery/browser.mjs` uses everything like a person.
  `PLAYWRIGHT=…/playwright/index.mjs tools/check-browsers.sh` runs all of them.
- **On a desktop you do not want to disturb:** `kwin_wayland --virtual --exit-with-session PROGRAM`.

## 10. Common mistakes

- A misspelt key in `ui.shortcut`, such as `right`. It is no error: nothing ever happens.
- Calling anything but `vp_window_wake` from another thread.
- Slow work, or waiting for a connection, while building.
- Using the list index as a key when items can move. Motion and focus then go to the wrong one.
- `ui.picture` in every frame. Call it when the pixels change.
- Judging the speed of a debug build. Use `--release`.
- Drawing the frame after its memory was reset: copy `frame.*` and give it an arena, as `update` in the display does.
