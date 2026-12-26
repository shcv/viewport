// A mount owns one canvas, input layer and C application. The compiled
// module is shared. Call dispose() before removing a stage.
import init, { BrowserApp } from "./viewport_runtime.js";
import { ViewportHost } from "./viewport.js";

let ready;

export async function mount(stage, { backend = "", fail = console.error } = {}) {
  await (ready ??= init());
  const canvas = document.createElement("canvas");
  canvas.setAttribute("aria-hidden", "true");
  canvas.style.cssText = "display:block; width:100%; height:100%";
  const dimensions = () => [stage.clientWidth, stage.clientHeight].map(v => Math.max(1, Math.round(v * devicePixelRatio)));
  [canvas.width, canvas.height] = dimensions();
  stage.append(canvas);
  let app;
  try {
    app = await BrowserApp.open(canvas, devicePixelRatio, backend);
  } catch (e) {
    canvas.remove();
    throw e;
  }
  let snapshot, pending = 0, timer = 0, closed = false;
  const calm = matchMedia("(prefers-reduced-motion: reduce)");
  const prefer = () => app.set_less_motion(calm.matches);
  prefer();
  calm.addEventListener("change", prefer);
  // What people expect "mod" to be in shortcuts. The user can change it.
  app.set_command_key(/^(Mac|iPhone|iPad)/.test(navigator.platform));
  let scale = devicePixelRatio;
  const host = new ViewportHost(stage, {
    send, fail,
    // The last of these is on top.
    gesture: p => snapshot?.ui.nodes.findLast(({ surface, raised, bounds: r }) => (surface || raised) &&
      p.x >= r.x && p.x < r.x + r.width && p.y >= r.y && p.y < r.y + r.height)?.surface ? "surface" : "panel",
    wheel: () => {},
    scroll: (y, x) => send("scroll", { x, y }),
  });

  function draw() {
    pending = 0;
    if (closed) return;
    try {
      if (!app.draw()) pending = requestAnimationFrame(draw);
      else if (snapshot.wake === 0) send("frame");
    } catch (e) { fail(e); }
  }
  function render() {
    snapshot = JSON.parse(app.state());
    host.render(snapshot.ui, snapshot.cursor);
    if (!pending) pending = requestAnimationFrame(draw);
    clearTimeout(timer);
    if (snapshot.wake > 0) timer = setTimeout(() => {
      try { send("frame"); } catch (e) { fail(e); }
    }, snapshot.wake);
  }
  function send(kind, { text = "", target = 0, x = 0, y = 0, modifiers = 0, a = 0, b = 0, dx = 0, dy = 0, zoom = 0 } = {}) {
    if (closed) return false;
    const handled = app.dispatch(kind, text, target, x, y, modifiers, a, b, dx, dy, zoom);
    render();
    return handled;
  }
  function resize() {
    if (closed) return;
    const [w, h] = dimensions();
    if (w === canvas.width && h === canvas.height && scale === devicePixelRatio) return;
    try {
      [canvas.width, canvas.height] = [w, h];
      scale = devicePixelRatio;
      app.resize(w, h, scale);
      render();
    } catch (e) { fail(e); }
  }
  const observer = new ResizeObserver(resize);
  observer.observe(stage);
  window.addEventListener("resize", resize);
  function dispose() {
    if (closed) return;
    closed = true;
    observer.disconnect();
    window.removeEventListener("resize", resize);
    cancelAnimationFrame(pending);
    clearTimeout(timer);
    calm.removeEventListener("change", prefer);
    host.dispose();
    app.free();
    canvas.remove();
  }
  try {
    render();
    return Object.freeze({
      backend: app.backend(),
      snapshot: () => structuredClone(snapshot),
      dispatch: send,
      dispose,
    });
  } catch (e) {
    dispose();
    throw e;
  }
}
