// Run examples/gallery/build.sh --web first. Uses the app like a person with
// a mouse, a keyboard, touch or a screen reader would.
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { resolve } from "node:path";
import { pathToFileURL } from "node:url";
import { launch } from "../../host/tests/browser.mjs";

const root = process.env.CARGO_TARGET_DIR
  ? pathToFileURL(resolve(process.env.CARGO_TARGET_DIR, "gallery-web") + "/")
  : new URL("../../target/gallery-web/", import.meta.url);
const { url, browser, backend, useFirefox, close } = await launch(
  root, /^(index\.html|app\.js|viewport\.js|files\.js|viewport_runtime\.js|viewport_runtime_bg\.wasm)$/,
);
try {
  const page = await browser.newPage({
    viewport: { width: 1280, height: 800 }, hasTouch: true, reducedMotion: "reduce",
    permissions: useFirefox ? [] : ["clipboard-read", "clipboard-write"],
  });
  const errors = [];
  page.on("pageerror", e => errors.push(e.message));
  page.on("console", e => { if (e.type() === "error") errors.push(e.text()); });
  page.setDefaultTimeout(10000);
  try {
    await page.goto(url + "/?backend=" + backend);
    await page.waitForFunction(() => typeof window.viewport?.snapshot === "function");
    const state = () => page.evaluate(() => window.viewport.snapshot());
    const by = (role, name) => page.getByRole(role, { name, exact: true });
    const key = k => page.keyboard.press(k);
    const focused = () => page.evaluate(() => document.activeElement.getAttribute("aria-label") ?? document.activeElement.textContent);
    const rest = () => page.waitForFunction(() => window.viewport.snapshot().wake == null);
    const pixels = async clip => {
      await rest();
      await page.evaluate(() => new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r))));
      return page.screenshot({ clip });
    };
    const open = name => by("tab", name).click();
    const sound = async () => assert.deepEqual((await state()).issues, []);
    await sound();

    // Controls: they work, and disabled ones do not.
    await by("button", "Press me").click();
    await key("Control+Enter");
    await page.getByText("Pressed 2 times").waitFor({ state: "attached" });
    await by("tab", "Day").focus();
    await key("ArrowRight");
    assert.equal(await by("tab", "Week").getAttribute("aria-selected"), "true");
    await by("radio", "Medium").focus();
    await key("ArrowRight");
    assert.equal(await by("radio", "Large").getAttribute("aria-checked"), "true");
    await by("button", "Bold").click();
    assert.equal(await by("button", "Bold").getAttribute("aria-pressed"), "true");
    assert(await by("textbox", "Name, disabled").isDisabled());
    assert.equal(await by("textbox", "Name, invalid").getAttribute("aria-invalid"), "true");
    const kind = by("combobox", "Kind");
    await kind.focus();
    await key("Enter");
    assert.equal(await kind.getAttribute("aria-expanded"), "true");
    assert.equal(await page.getByRole("option").count(), 5);
    await key("ArrowDown");
    await key("Enter");
    await rest();
    if (!useFirefox) {
      const session = await page.context().newCDPSession(page);
      const { nodes } = await session.send("Accessibility.getFullAXTree");
      const seen = (role, name) => nodes.find(n => n.role?.value === role && n.name?.value === name);
      assert.equal(seen("combobox", "Kind")?.value?.value, "Panel");
      assert.equal(seen("slider", "Volume")?.value?.value, 40);
      await session.detach();
    }

    // A dialog holds the focus and gives it back. The text gets larger.
    const appearance = by("button", "Appearance");
    const dialog = by("dialog", "Appearance");
    const size = dialog.getByRole("slider", { name: "Text size" });
    await appearance.click();
    assert.equal(await dialog.getAttribute("aria-modal"), "true");
    assert.equal(await focused(), "Text size");
    const width = async () => (await state()).ui.nodes.find(n => n.name === "Viewport gallery").bounds.width;
    const [narrow, light] = [await width(), await pixels({ x: 0, y: 60, width: 200, height: 200 })];
    await key("End");
    assert.equal(await size.getAttribute("aria-valuetext"), "150%");
    assert(await width() > narrow * 1.4);
    await sound();
    await size.fill("100");
    await key("Shift+Tab"); // It goes round.
    assert.equal(await focused(), "Done");
    await by("checkbox", "Dark theme").click();
    await key("Escape");
    assert.equal(await dialog.count(), 0);
    assert.equal(await focused(), "Appearance", "closing returns the focus");
    assert(!(await pixels({ x: 0, y: 60, width: 200, height: 200 })).equals(light));
    await key("Control+,");
    await by("checkbox", "Dark theme").click();
    await by("button", "Done").click();

    // A menu in a menu in a menu, by keyboard and by resting the pointer.
    await by("button", "More").first().click();
    const go = by("menuitem", "Go to");
    assert.equal(await go.getAttribute("aria-haspopup"), "menu");
    for (const k of ["ArrowUp", "ArrowRight", "ArrowDown", "ArrowRight"]) await key(k);
    assert.equal(await focused(), "The first part");
    assert.equal(await go.getAttribute("aria-expanded"), "true");
    await key("ArrowLeft");
    assert.equal(await focused(), "Table");
    await key("Escape");
    assert.equal(await focused(), "Go to");
    await key("Escape");
    assert.equal(await by("menu", "More").count(), 0);
    await by("button", "More").first().click();
    await rest(); // It grows, and is only then where it says.
    const over = async item => { const b = await item.boundingBox(); await page.mouse.move(b.x + b.width / 2, b.y + b.height / 2, { steps: 4 }); };
    await over(go);
    await by("menuitem", "Form").waitFor();
    await rest();
    await over(by("menuitem", "Table"));
    await by("menuitem", "The last part").waitFor();
    await rest();
    await by("menuitem", "The last part").click();
    assert.equal(await by("tab", "Table").getAttribute("aria-selected"), "true");
    assert.equal(await page.getByRole("menu").count(), 0);
    await open("Controls");

    // Commands have suggested keys, some of them in a row, and the user's own.
    const tab = name => by("tab", name).getAttribute("aria-selected");
    await key("g");
    assert(await page.getByText("g …").count(), "it shows that it waits");
    await key("t");
    assert.equal(await tab("Table"), "true");
    await key("Shift+?");
    const shortcuts = by("dialog", "Shortcuts");
    assert(await shortcuts.getByText("page.Table").count(), "plain text is there to be read");
    const own = shortcuts.getByRole("textbox", { name: "Your own keys" });
    await own.fill("alt+1 alt+2 page.Controls\nnonsense");
    assert(await shortcuts.getByText("Line 2 is not").count());
    await own.fill("alt+1 alt+2 page.Controls\ng t -");
    assert(await shortcuts.getByText("Alt+1 Alt+2").count());
    await by("button", "Done").click();
    await key("Alt+1");
    await key("Alt+2");
    assert.equal(await tab("Controls"), "true");
    await key("g");
    await key("t");
    assert.equal(await tab("Controls"), "true", "the user took these keys away");
    await sound();

    // Text: undo, the clipboard, whole characters, and leaving the window.
    await open("Form");
    const name = by("textbox", "Name");
    await name.click();
    await page.keyboard.type("a\u0301🌱");
    await key("Backspace");
    assert.equal(await name.inputValue(), "a\u0301");
    await key("Backspace");
    assert.equal(await name.inputValue(), "");
    if (!useFirefox) {
      const session = await page.context().newCDPSession(page);
      await session.send("Input.imeSetComposition", { text: "にわ", selectionStart: 2, selectionEnd: 2 });
      assert((await state()).ui.composing);
      await session.send("Input.insertText", { text: "庭" });
      assert.equal(await name.inputValue(), "庭");
      assert(!(await state()).ui.composing);
      await key("Control+z");
      assert.equal(await name.inputValue(), "");
      await session.detach();
    }
    await name.fill("Long bolt");
    if (!useFirefox) {
      await key("Control+a");
      await key("Control+c");
      assert.equal(await page.evaluate(() => navigator.clipboard.readText()), "Long bolt");
      await key("Control+x");
      assert.equal(await name.inputValue(), "");
      await key("Control+v");
      await page.waitForFunction(() => document.activeElement.value === "Long bolt");
    }
    await key("End");
    await page.evaluate(() => window.dispatchEvent(new Event("blur")));
    await page.evaluate(() => window.dispatchEvent(new Event("focus")));
    await page.keyboard.type("!");
    assert.equal(await name.inputValue(), "Long bolt!");
    // Leave the field and return. Its history is still there.
    await by("combobox", "Kind").focus();
    await name.focus();
    await key("Control+z");
    assert.equal(await name.inputValue(), "Long bolt");

    // A form: it says what is wrong once, and goes to the first problem.
    await name.fill("");
    assert.notEqual(await name.getAttribute("aria-invalid"), "true");
    await by("tab", "Delivery").click();
    await by("button", "Add part").click();
    assert.equal(await by("tab", "Part").getAttribute("aria-selected"), "true");
    assert.equal(await focused(), "Name");
    assert.equal(await name.getAttribute("aria-invalid"), "true");
    await name.fill("Special gear");
    assert.notEqual(await name.getAttribute("aria-invalid"), "true");
    const length = by("textbox", "Length");
    await length.fill("8' 1 1/8\"");
    await key("Tab");
    assert.equal(await length.inputValue(), "8' 1 1/8\"");
    await name.focus();
    await key("Enter");

    // Parts by kind, opened and closed with the keyboard and the pointer.
    await by("checkbox", "Group by kind").click();
    const tree = page.getByRole("treegrid", { name: "Parts" });
    await tree.waitFor();
    await tree.focus();
    await key("Control+Home");
    const bolts = tree.getByRole("row", { name: "Bolt", exact: true });
    assert.deepEqual(await bolts.evaluate(el => [el.ariaLevel, el.ariaExpanded]), ["1", "true"]);
    await bolts.getByRole("button", { name: "Close" }).click();
    await bolts.getByRole("button", { name: "Open" }).waitFor({ state: "attached" });
    assert.equal(await bolts.getAttribute("aria-expanded"), "false");
    await bolts.click();
    await key("ArrowRight");
    await bolts.getByRole("button", { name: "Close" }).waitFor({ state: "attached" });
    await sound();
    await by("checkbox", "Group by kind").click();

    // The table has it, among thousands that are not built.
    const table = by("grid", "Parts");
    await table.waitFor();
    await page.getByText("Added Special gear").waitFor({ state: "attached" });
    await page.getByText("2001 of 2001 parts", { exact: false }).first().waitFor({ state: "attached" });
    assert(await page.getByRole("row").count() < 60);
    await by("textbox", "Find parts").fill("special");
    await page.getByText("1 of 2001 parts", { exact: false }).first().waitFor({ state: "attached" });
    await page.getByRole("gridcell", { name: "8' 1 1/8\"" }).waitFor({ state: "attached" });
    const cell = page.getByRole("gridcell", { name: "Special gear" });
    await cell.dblclick();
    await key("Control+a");
    await page.keyboard.type("Special wheel");
    await key("Enter");
    await page.getByRole("gridcell", { name: "Special wheel" }).waitFor({ state: "attached" });
    await page.getByRole("gridcell", { name: "Special wheel" }).click({ button: "right" });
    await by("menuitem", "Delete…").click();
    const sure = by("dialog", "Delete this part?");
    await sure.waitFor();
    assert.equal(await focused(), "Cancel");
    await sure.getByRole("button", { name: "Delete" }).click();
    await page.getByText("0 of 2000 parts", { exact: false }).first().waitFor({ state: "attached" });
    await sound();

    // Files. Without the browser's file dialogs saving is a download.
    await page.evaluate(() => { delete window.showOpenFilePicker; delete window.showSaveFilePicker; });
    const said = text => page.getByText(text, { exact: false }).first().waitFor({ state: "attached" });
    assert.equal((await state()).unsaved, true);
    const [download] = await Promise.all([page.waitForEvent("download"), key("Control+s")]);
    assert.equal(download.suggestedFilename(), "Parts.tsv");
    const written = (await readFile(await download.path(), "utf8")).split("\n");
    assert.equal(written.length, 2001);
    await said("Saved Parts.tsv");
    assert.equal((await state()).unsaved, false);
    const choose = async files => {
      await key("Control+o");
      await page.locator("input[type=file]").setInputFiles(files);
      assert.equal(await page.evaluate(() => window.picking), true);
    };
    // A busy headless browser sometimes loses its own dialog. So this checks
    // that the page asks for one while it may, and hands over the file itself.
    await page.evaluate(() => {
      const click = HTMLInputElement.prototype.click;
      HTMLInputElement.prototype.click = function () {
        if (this.type !== "file") return click.call(this);
        window.picking = navigator.userActivation.isActive;
      };
    });
    await choose({ name: "bad.tsv", mimeType: "text/plain", buffer: Buffer.from("no parts") });
    await said("bad.tsv is not a list of parts");
    await choose({ name: "my list.tsv", mimeType: "text/plain", buffer: Buffer.from("Håndtak 🌱\tGear\t3\t7.5\ttrue\nBolt\tBolt\t1\t2\tfalse\n") });
    await said("2 of 2 parts");
    await said("Opened my list.tsv");
    // With them, saving again goes to the same file. These stand in for the
    // browser's, which a test cannot use.
    await page.evaluate(() => {
      window.disk = [];
      const handle = name => ({
        name,
        getFile: async () => new File(["Spring\tSpring\t4\t5\tfalse\n"], name),
        createWritable: async () => ({ write: async d => disk.push([name, new TextDecoder().decode(d)]), close: async () => {}, abort: async () => {} }),
      });
      const allowed = () => { if (!navigator.userActivation.isActive) throw new DOMException("no click", "SecurityError"); };
      window.showSaveFilePicker = async o => { allowed(); window.asked = o; if (window.no) throw new DOMException("", "AbortError"); return handle("chosen.tsv"); };
      window.showOpenFilePicker = async () => { allowed(); return [handle("spring.tsv")]; };
    });
    await key("Control+s");
    await said("Saved chosen.tsv");
    assert.equal(await page.evaluate(() => asked.suggestedName), "my list.tsv");
    await page.getByRole("gridcell", { name: "Bolt" }).first().dblclick();
    await key("Control+a");
    await page.keyboard.type("Nut");
    await key("Enter");
    await said("chosen.tsv, changed");
    await key("Control+s");
    await page.waitForFunction(() => disk.length === 2 && !viewport.snapshot().unsaved);
    assert.deepEqual(await page.evaluate(() => disk[1]), ["chosen.tsv", "Håndtak 🌱\tGear\t3\t7.5\ttrue\nNut\tBolt\t1\t2\tfalse\n"]);
    // Canceled, nothing changes. Opening another file asks about changes first.
    await page.getByRole("checkbox", { name: "Checked" }).last().click();
    await page.evaluate(() => { window.no = true; });
    await key("Control+Shift+s");
    await rest();
    assert.equal((await state()).unsaved, true);
    await key("Control+o");
    await by("dialog", "Save your changes?").getByRole("button", { name: "Cancel" }).click();
    await said("2 of 2 parts");
    assert.equal(await page.evaluate(() => { const e = new Event("beforeunload", { cancelable: true }); dispatchEvent(e); return e.defaultPrevented; }), true);
    await by("button", "File").click();
    await by("menuitem", "Open…").click();
    await by("dialog", "Save your changes?").getByRole("button", { name: "Discard" }).click();
    await said("Opened spring.tsv");
    await said("1 of 1 parts");
    assert.equal((await state()).unsaved, false);
    await sound();

    // An area that the app draws. Its blocks have names and places.
    await open("Drawing");
    const area = page.getByRole("group", { name: "Blocks" });
    const block = n => area.getByRole("button", { name: n });
    const spot = n => block(n).getAttribute("aria-description");
    const middle = async n => {
      const r = await block(n).boundingBox();
      return [r.x + r.width / 2, r.y + r.height / 2];
    };
    const drag = async ([x, y], dx, dy) => {
      await page.mouse.move(x, y);
      await page.mouse.down();
      await page.mouse.move(x + dx, y + dy, { steps: 6 });
    };
    assert.equal(await spot("Mixer"), "280 from the left, 240 from the top");
    const [undo, redo, fit] = ["Undo", "Redo", "Fit"].map(n => by("button", n));
    assert(await undo.isDisabled());
    const old = await pixels(await area.boundingBox());
    // A drag is one step, and Escape gives it up.
    await drag(await middle("Mixer"), -80, 30);
    await page.mouse.up();
    const moved = await spot("Mixer");
    assert.notEqual(moved, "280 from the left, 240 from the top");
    assert(!(await pixels(await area.boundingBox())).equals(old));
    await undo.click();
    assert.equal(await spot("Mixer"), "280 from the left, 240 from the top");
    assert(await undo.isDisabled());
    await redo.click();
    assert.equal(await spot("Mixer"), moved);
    await key("Control+z");
    await drag(await middle("Mixer"), 60, 30);
    assert.notEqual(await spot("Mixer"), "280 from the left, 240 from the top");
    await key("Escape");
    await page.mouse.up();
    assert.equal(await spot("Mixer"), "280 from the left, 240 from the top");
    assert(await undo.isDisabled());
    // The keyboard, and assistive technology.
    await block("Input").evaluate(el => el.click());
    assert.equal(await block("Input").getAttribute("aria-pressed"), "true");
    await key("ArrowRight");
    assert.equal(await spot("Input"), "60 from the left, 160 from the top");
    assert.equal(await by("textbox", "Left").inputValue(), "60");
    await by("textbox", "Left").fill("100");
    await key("Enter");
    assert.equal(await spot("Input"), "100 from the left, 160 from the top");
    // Pan and zoom leave the blocks where they are on the page.
    const box = await block("Input").boundingBox();
    const corner = await area.boundingBox();
    const empty = [corner.x + 30, corner.y + 30];
    await drag(empty, 40, 25);
    await page.mouse.up();
    const panned = await block("Input").boundingBox();
    assert(Math.abs(panned.x - box.x - 40) < 1.5 && Math.abs(panned.y - box.y - 25) < 1.5);
    await fit.click();
    await page.mouse.move(...empty);
    await page.mouse.wheel(0, -240);
    await page.waitForFunction(w => window.viewport.snapshot().ui.nodes.find(n => n.name === "Input" && n.role === "button").bounds.width > w * 1.2, box.width);
    const zoomed = await block("Input").boundingBox();
    const factor = zoomed.width / box.width;
    assert(Math.abs(zoomed.x - (empty[0] + (box.x - empty[0]) * factor)) < 2, "it zooms about the pointer");
    await fit.click();
    if (!useFirefox) {
      // A second finger turns a drag into a pinch, and nothing has moved.
      const session = await page.context().newCDPSession(page);
      const touch = (type, ...touchPoints) => session.send("Input.dispatchTouchEvent", { type, touchPoints });
      const [x, y] = await middle("Input");
      const [a, b] = [{ x, y, id: 3 }, { x: x + 140, y, id: 4 }];
      await touch("touchStart", a);
      a.x -= 15;
      await touch("touchMove", a);
      await touch("touchStart", a, b);
      b.x += 60;
      await touch("touchMove", a, b);
      await touch("touchEnd");
      await session.detach();
      await page.waitForFunction(w => window.viewport.snapshot().ui.nodes.find(n => n.name === "Input" && n.role === "button").bounds.width > w * 1.2, box.width);
      assert.equal(await spot("Input"), "100 from the left, 160 from the top");
      await fit.click();
    }
    // The pen gets every point while it is down, and no block moves.
    const trail = () => page.evaluate(() => window.viewport.snapshot().trail);
    await by("checkbox", "Pen").click();
    const paper = { x: Math.round(corner.x + 20), y: Math.round(corner.y + 20), width: 80, height: 50 };
    const blank = await pixels(paper);
    await drag([paper.x + 10, paper.y + 10], 60, 30);
    assert.equal(await trail(), true);
    await page.mouse.up();
    assert.equal(await trail(), false);
    await page.waitForTimeout(100);
    assert(!blank.equals(await pixels(paper)), "the pen draws nothing");
    await by("button", "Clear").click();
    await by("checkbox", "Pen").click();
    assert.equal(await spot("Input"), "100 from the left, 160 from the top");
    // The divider, beside and then below the drawing.
    const split = by("separator", "Drawing and properties");
    assert.equal(await split.getAttribute("aria-orientation"), "vertical");
    const wide = async () => (await area.boundingBox()).width;
    const first = await wide();
    await split.focus();
    await key("Shift+ArrowLeft");
    assert(await wide() < first);
    const grip = await split.boundingBox();
    await drag([grip.x + grip.width / 2, grip.y + 100], -120, 0);
    await page.mouse.up();
    assert(await wide() < first - 100);

    // Effects follow the pointer, and stand still otherwise. One that is
    // refused would be an error in the console.
    await open("Materials");
    const coin = page.getByRole("img", { name: "A coin of Gold" });
    const at = await coin.boundingBox();
    const look = () => pixels({ x: at.x, y: at.y, width: at.width, height: at.height });
    await page.mouse.move(1270, 790);
    await page.waitForTimeout(300);
    const dim = await look();
    await page.waitForTimeout(200);
    assert(dim.equals(await look()), "motion that nobody asked for");
    await page.mouse.move(at.x + 60, at.y + 60);
    assert(!dim.equals(await look()));
    assert(dim.length > 30000, "the coin has only its plain color");
    await by("tab", "Copper").click();
    await page.getByRole("img", { name: "A coin of Copper" }).waitFor({ state: "attached" });
    await open("Drawing");
    await sound();

    // A phone, whose keyboard covers most of the page.
    await page.setViewportSize({ width: 390, height: 844 });
    await page.waitForFunction(() => window.viewport.snapshot().ui.nodes.find(n => n.role === "separator")?.bounds.height === 12);
    assert.equal(await split.getAttribute("aria-orientation"), "horizontal");
    await sound();
    await open("Form");
    const quantity = by("textbox", "Quantity");
    await quantity.tap();
    assert.equal(await quantity.getAttribute("inputmode"), "decimal");
    await page.setViewportSize({ width: 390, height: 320 });
    await page.waitForFunction(() => {
      const n = window.viewport.snapshot().ui.nodes.find(n => n.name === "Quantity" && n.role === "textbox");
      return n && n.bounds.y >= 80 && n.bounds.y + n.bounds.height <= 320;
    });
    assert.equal(await focused(), "Quantity");
    await sound();
    assert.deepEqual(errors, []);
    console.log("PASS  gallery: controls, dialog, text, form, table, drawing, effects, touch and narrow layout");
  } catch (e) {
    console.error(errors.join("\n"));
    if (process.env.FAILURE_PNG) await page.screenshot({ path: process.env.FAILURE_PNG });
    throw e;
  }
} finally {
  await close();
}
