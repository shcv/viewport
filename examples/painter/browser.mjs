// Run examples/painter/build.sh --web first. Checks that an app's own 3D
// drawing appears under the interface, follows its controls and resizes.
import assert from "node:assert/strict";
import { resolve } from "node:path";
import { pathToFileURL } from "node:url";
import { launch } from "../../host/tests/browser.mjs";

const root = process.env.CARGO_TARGET_DIR
  ? pathToFileURL(resolve(process.env.CARGO_TARGET_DIR, "painter-web") + "/")
  : new URL("../../target/painter-web/", import.meta.url);
const { url, browser, backend, close } = await launch(
  root, /^(index\.html|app\.js|viewport\.js|files\.js|viewport_runtime\.js|viewport_runtime_bg\.wasm)$/,
);
try {
  const page = await browser.newPage({ viewport: { width: 500, height: 420 } });
  const errors = [];
  page.on("pageerror", e => errors.push(e.message));
  page.on("console", e => { if (e.type() === "error") errors.push(e.text()); });
  await page.goto(url + "/?backend=" + backend);
  await page.waitForFunction(() => typeof window.viewport?.snapshot === "function");
  const area = page.getByRole("img", { name: "3D view" });
  const slider = page.getByRole("slider", { name: "Angle" });
  const picture = async () => {
    await page.evaluate(() => new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r))));
    return area.screenshot();
  };
  // Count pixels of the cube's darkest color, whatever the screenshot scale.
  const blue = png => page.evaluate(async data => {
    const image = await createImageBitmap(await (await fetch("data:image/png;base64," + data)).blob());
    const canvas = new OffscreenCanvas(image.width, image.height);
    const context = canvas.getContext("2d");
    context.drawImage(image, 0, 0);
    const { data: px } = context.getImageData(0, 0, image.width, image.height);
    let n = 0;
    for (let i = 0; i < px.length; i += 4) n += Math.abs(px[i] - 48) < 6 && Math.abs(px[i + 1] - 84) < 6 && Math.abs(px[i + 2] - 201) < 6;
    return n / (px.length / 4);
  }, png.toString("base64"));
  const first = await blue(await picture());
  assert(first > 0.02, `cube missing (${first})`);
  await slider.focus();
  await page.keyboard.press("End");
  assert.equal(await slider.inputValue(), "90");
  const turned = await blue(await picture());
  assert(Math.abs(turned - first) > 0.01, `cube did not turn (${first}, ${turned})`);
  await page.setViewportSize({ width: 800, height: 600 });
  await page.keyboard.press("Home");
  assert(await blue(await picture()) > 0.02);
  // A password field is a real one to the browser, and cannot be copied.
  const code = page.getByLabel("Passcode");
  assert.equal(await code.getAttribute("type"), "password");
  await code.focus();
  await page.keyboard.type("12345678");
  assert.equal(await code.inputValue(), "123456");
  const copied = await code.evaluate(el => {
    el.select();
    const clipboardData = new DataTransfer();
    el.dispatchEvent(new ClipboardEvent("copy", { clipboardData, bubbles: true, cancelable: true }));
    return clipboardData.getData("text/plain");
  });
  assert.equal(copied, "");
  await page.keyboard.press("ArrowRight");
  await page.keyboard.press("Backspace");
  assert.equal(await code.inputValue().then(v => v.length), 5);
  assert.deepEqual(errors, []);
  console.log("PASS  C app with its own 3D view in the browser");
} finally { await close(); }
