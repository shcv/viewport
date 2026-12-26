// Run examples/c/build.sh --web first. Exercise the portable callback
// twice in the same document, with input, high-DPI resize and teardown.
import assert from "node:assert/strict";
import { resolve } from "node:path";
import { pathToFileURL } from "node:url";
import { launch } from "../../host/tests/browser.mjs";

const root = process.env.CARGO_TARGET_DIR
  ? pathToFileURL(resolve(process.env.CARGO_TARGET_DIR, "viewport-web") + "/")
  : new URL("../../target/viewport-web/", import.meta.url);
const { url, browser, backend, close } = await launch(
  root, /^(index\.html|app\.js|viewport\.js|files\.js|viewport_runtime\.js|viewport_runtime_bg\.wasm)$/,
);
try {
  const page = await browser.newPage({ viewport: { width: 900, height: 620 }, deviceScaleFactor: 1.5, hasTouch: true });
  const errors = [];
  page.on("pageerror", e => errors.push(e.message));
  page.on("console", e => { if (e.type() === "error") errors.push(e.text()); });
  await page.goto(url + "/?backend=" + backend);
  await page.waitForFunction(() => typeof window.viewport?.snapshot === "function");
  await page.evaluate(async backend => {
    const { mount } = await import("./app.js");
    const first = document.querySelector("main");
    first.style.cssText = "width:50vw; height:100vh; float:left";
    const next = document.createElement("main");
    next.style.cssText = first.style.cssText;
    document.body.append(next);
    window.second = await mount(next, { backend });
  }, backend);
  const state = () => page.evaluate(() => [window.viewport.snapshot(), window.second.snapshot()]);
  const stable = () => page.evaluate(() => new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r))));
  const [first, next] = [page.locator("main").first(), page.locator("main").last()];
  const slider = view => view.getByRole("slider", { name: "Number of bars" });
  const title = view => view.getByRole("textbox", { name: "Title" });
  const addBar = view => view.getByRole("button", { name: "Add bar" });
  await stable();
  assert.equal(await first.locator("canvas").evaluate(c => c.width), 675);
  assert((await state()).every(snapshot => !snapshot.issues.length));
  const chart = first.getByRole("group", { name: "Chart" });
  const bar = chart.getByRole("button", { name: "Bar 2" });
  assert.equal(await bar.getAttribute("aria-description"), "10");
  await bar.tap();
  assert.equal(await bar.getAttribute("aria-pressed"), "true");
  await page.keyboard.press("Enter");
  assert.equal(await bar.getAttribute("aria-pressed"), "false");
  // The picture beside the heading, down to its pixels.
  const { x, y, width, height } = await first.getByRole("img", { name: "Logo" }).boundingBox();
  assert.deepEqual([width, height].map(Math.round), [24, 24]);
  const shot = await page.screenshot({ clip: { x, y, width, height } });
  const inks = await page.evaluate(async bytes => {
    const image = await createImageBitmap(new Blob([new Uint8Array(bytes)]));
    const g = new OffscreenCanvas(image.width, image.height).getContext("2d");
    g.drawImage(image, 0, 0);
    const at = (x, y) => [...g.getImageData(x * image.width, y * image.height, 1, 1).data.slice(0, 3)];
    return [at(0.5, 0.15), at(0.87, 0.7)];
  }, [...shot]);
  assert(inks[0].every((v, i) => Math.abs(v - [24, 120, 110][i]) < 4) && inks[1].every(v => v > 250), JSON.stringify(inks));
  const before = await chart.screenshot();
  await addBar(first).tap();
  assert.equal(await slider(first).inputValue(), "4");
  await stable();
  assert(!(await chart.screenshot()).equals(before));
  await slider(next).focus();
  await page.keyboard.press("End");
  assert.equal(await slider(next).inputValue(), "12");
  assert(await addBar(next).isDisabled());
  assert.equal(await slider(first).inputValue(), "4");
  await title(first).fill("Monday");
  await title(next).fill("Tuesday");
  assert.equal(await title(first).inputValue(), "Monday");
  assert.equal(await title(next).inputValue(), "Tuesday");
  await page.keyboard.press("Control+z");
  assert.equal(await title(next).inputValue(), "Weekly totals");
  assert.equal(await title(first).inputValue(), "Monday");
  // The app's own control: a named toggle that Enter works too.
  const red = first.getByRole("button", { name: "Red" });
  const blue = await chart.screenshot();
  await red.focus();
  await page.keyboard.press("Enter");
  assert.equal(await red.getAttribute("aria-pressed"), "true");
  assert.equal(await next.getByRole("button", { name: "Red" }).getAttribute("aria-pressed"), "false");
  await stable();
  assert(!(await chart.screenshot()).equals(blue));
  // A list builds only the rows on screen. The wheel and Tab bring in others.
  const list = next.getByRole("list", { name: "Bars" });
  const last = list.getByRole("button", { name: "Bar 12" });
  assert.equal(await last.count(), 1);
  await next.evaluate(el => { el.style.height = "360px"; });
  await last.waitFor({ state: "detached" });
  assert.equal(await list.getByRole("listitem").first().getAttribute("aria-setsize"), "12");
  const area = await list.boundingBox();
  await page.mouse.move(area.x + 20, area.y + 40);
  await page.mouse.wheel(0, 2000);
  await last.click();
  assert.equal(await last.getAttribute("aria-pressed"), "true");
  await last.focus();
  for (let i = 0; i < 11; i++) await page.keyboard.press("Shift+Tab");
  assert.equal(await page.evaluate(() => document.activeElement.textContent), "Bar 1");
  assert.equal(await last.count(), 0);
  // Its scroll bar can be dragged, and a right click opens a menu there.
  const thumb = async (from, to) => {
    const r = await list.boundingBox();
    await page.mouse.move(r.x + r.width - 4, r.y + from);
    await page.mouse.down();
    await page.mouse.move(r.x + r.width - 4, r.y + to, { steps: 4 });
    await page.mouse.up();
  };
  await thumb(10, 400);
  await last.waitFor();
  assert.equal(await last.getAttribute("aria-pressed"), "true");
  await thumb((await list.boundingBox()).height - 10, -50);
  await last.waitFor({ state: "detached" });
  const third = list.getByRole("button", { name: "Bar 3" });
  await third.click({ button: "right" });
  const actions = next.getByRole("menu", { name: "Bar 3" });
  assert.equal(await actions.getByRole("menuitem").count(), 2);
  assert.equal(await actions.getByRole("menuitem").last().getAttribute("aria-description"), "Delete");
  assert.equal(await third.getAttribute("aria-pressed"), "false");
  await actions.getByRole("menuitem").first().click();
  assert.equal(await slider(next).inputValue(), "3");
  await third.focus();
  await page.keyboard.press("Shift+F10");
  await actions.waitFor();
  await page.keyboard.press("Escape");
  assert.equal(await page.evaluate(() => document.activeElement.textContent), "Bar 3");
  await page.keyboard.press("Delete");
  assert.equal(await slider(next).inputValue(), "1");
  await page.keyboard.press("Control+2");
  assert.equal(await slider(next).inputValue(), "12");
  // The browser keeps its own menu where the app has none.
  const own = target => target.evaluate(el => el.dispatchEvent(new MouseEvent("contextmenu", { bubbles: true, cancelable: true, clientX: 30, clientY: 30 })));
  assert(await own(title(first)));
  // A menu and a dialog, which fade. The host asks for frames until they rest.
  const more = first.getByRole("button", { name: "More" });
  const rest = () => page.waitForFunction(() => window.viewport.snapshot().wake == null);
  await more.click();
  const menu = first.getByRole("menu", { name: "More" });
  assert.equal(await menu.getByRole("menuitem").count(), 3);
  assert.equal(await page.evaluate(() => document.activeElement.textContent), "Fewest bars");
  await rest();
  const [button, sheet] = [await more.boundingBox(), await menu.boundingBox()];
  assert(sheet.y >= button.y + button.height && sheet.x + sheet.width <= 450);
  await page.keyboard.press("a");
  await page.keyboard.press("Enter");
  const about = first.getByRole("dialog", { name: "About this chart" });
  assert.equal(await about.getAttribute("aria-modal"), "true");
  assert(await first.getByRole("heading", { name: "Bar chart" }).evaluate(el => el.inert));
  assert.equal(await menu.count(), 0);
  assert.equal(await page.evaluate(() => document.activeElement.textContent), "Close");
  await rest();
  await page.keyboard.press("Escape");
  assert.equal(await about.count(), 0);
  assert.equal(await page.evaluate(() => document.activeElement.textContent), "More");
  assert((await state())[0].wake === 0);
  await rest();
  // A tooltip comes without an event, after a rest.
  await first.getByRole("button", { name: "Reset" }).hover();
  await first.getByRole("tooltip", { name: "Back to three bars" }).waitFor();
  await page.mouse.move(5, 5);
  assert.equal(await first.getByRole("tooltip").count(), 0);
  await rest();
  const check = first.getByRole("checkbox", { name: "Show chart" });
  await check.click();
  assert.equal(await check.getAttribute("aria-checked"), "false");
  assert.equal(await next.getByRole("checkbox").getAttribute("aria-checked"), "true");
  await page.evaluate(() => {
    window.second.dispose();
    window.second.dispose();
    document.querySelector("main").style.width = "100vw";
  });
  await stable();
  assert.equal(await next.locator("canvas").count(), 0);
  assert.equal(await first.locator("canvas").evaluate(c => c.width), 1350);
  await first.getByRole("button", { name: "Reset" }).click();
  assert.equal(await slider(first).inputValue(), "3");
  assert.deepEqual(errors, []);
  console.log("PASS  C browser, two independent instances, keyboard, touch, resize and disposal");
} finally { await close(); }
