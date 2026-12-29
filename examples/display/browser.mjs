// Run examples/display/build.sh --web first. The page sends the text, as it
// would after getting it from a server, and reads back what is on the screen.
import assert from "node:assert/strict";
import { resolve } from "node:path";
import { pathToFileURL } from "node:url";
import { launch } from "../../host/tests/browser.mjs";

const root = process.env.CARGO_TARGET_DIR
  ? pathToFileURL(resolve(process.env.CARGO_TARGET_DIR, "display-web") + "/")
  : new URL("../../target/display-web/", import.meta.url);
const { url, browser, backend, close } = await launch(
  root, /^(index\.html|app\.js|viewport\.js|files\.js|viewport_runtime\.js|viewport_runtime_bg\.wasm)$/,
);
try {
  const page = await browser.newPage({ viewport: { width: 1280, height: 720 }, reducedMotion: "reduce" });
  const errors = [];
  page.on("pageerror", e => errors.push(e.message));
  page.setDefaultTimeout(10000);
  await page.goto(url + "/?backend=" + backend);
  await page.waitForFunction(() => typeof window.viewport?.snapshot === "function");
  const send = text => page.evaluate(text => {
    window.viewport.dispatch("app:pages", { text });
    return JSON.stringify(window.viewport.snapshot().ui);
  }, text);
  let shown = await send("First page\n\nSecond page\n\nThird page\n\nFourth page");
  assert.match(shown, /First page/);
  assert.match(shown, /Third page/);
  assert.doesNotMatch(shown, /Fourth page/);
  shown = await send("@2");
  assert.doesNotMatch(shown, /First page/);
  assert.match(shown, /Fourth page/);
  await page.keyboard.press("ArrowRight");
  shown = await page.evaluate(() => JSON.stringify(window.viewport.snapshot().ui));
  assert.doesNotMatch(shown, /Second page/);
  assert.deepEqual(errors, []);
} finally { await close(); }
