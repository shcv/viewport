// Semantic and input adapter for a Viewport canvas. The canvas is the
// painter. A real, stable browser control owns the keyboard, IME, clipboard,
// accessible value, and DOM selection for each editable field.
const encoder = new TextEncoder();
const decoder = new TextDecoder();
const bytes = (value, index) => encoder.encode(value.slice(0, index)).length;
const units = (buffer, index) => decoder.decode(buffer.subarray(0, index)).length;
const input = (el) => (el instanceof HTMLInputElement && el.type !== "range") || el instanceof HTMLTextAreaElement;
const idOf = (el) => Number(el?.dataset?.vpId) || 0;
const tag = (n) => n.role === "textbox" ? n.multiline ? "textarea" : "input"
  : n.role === "slider" ? "input" : ["button", "checkbox", "radio", "tab", "menuitem"].includes(n.role) ? "button" : "div";
const flags = (e) => Number(e.shiftKey) | (e.ctrlKey << 1) | (e.altKey << 2) | (e.metaKey << 3);
const device = (e) => e.pointerType === "touch" ? 1 : e.pointerType === "pen" ? 2 : 0;

function attr(el, key, value) {
  if (value == null) el.removeAttribute(key);
  else if (el.getAttribute(key) !== String(value)) el.setAttribute(key, value);
}

function selection(el) {
  const start = bytes(el.value, el.selectionStart);
  const end = bytes(el.value, el.selectionEnd);
  return el.selectionDirection === "backward" ? { a: end, b: start } : { a: start, b: end };
}

function updateSelection(el, range) {
  const buffer = encoder.encode(el.value);
  const anchor = units(buffer, range.anchor);
  const caret = units(buffer, range.caret);
  const [lo, hi] = anchor < caret ? [anchor, caret] : [caret, anchor];
  const dir = anchor > caret ? "backward" : "forward";
  if (el.selectionStart !== lo || el.selectionEnd !== hi || (lo !== hi && el.selectionDirection !== dir)) {
    el.setSelectionRange(lo, hi, dir);
  }
}

function makeControl(n, prefix) {
  const el = document.createElement(tag(n));
  el.dataset.vpId = n.id;
  el.id = prefix + n.id;
  el.style.cssText = "position:absolute; margin:0; padding:0; border:0; box-sizing:border-box; font:16px system-ui; color:transparent; background:transparent; cursor:inherit; overflow:hidden; resize:none;";
  if (n.role === "slider") el.type = "range";
  if (input(el)) {
    el.autocomplete = "off";
    el.autocapitalize = "off";
    el.spellcheck = false;
    el.enterKeyHint = n.multiline ? "enter" : "done";
    el.style.paddingInline = "9px";
  } else if (el.localName === "button") {
    el.type = "button";
  }
  return el;
}

function updateControl(el, n, parent, active, composing, prefix) {
  const box = n.bounds;
  const x = box.x - (parent?.bounds.x ?? 0);
  const y = box.y - (parent?.bounds.y ?? 0);
  const position = [x, y, box.width, box.height].join(",");
  if (el.dataset.position !== position) {
    el.dataset.position = position;
    Object.assign(el.style, { left: x + "px", top: y + "px", width: box.width + "px", height: box.height + "px" });
  }
  el.tabIndex = n.tab_index;
  // Plain text is an element without a role, which must not have a label.
  el.vpRole = n.role;
  attr(el, "role", n.role === "text" ? null : n.role);
  attr(el, "aria-label", ["status", "text"].includes(n.role) ? null : n.name);
  attr(el, "aria-description", n.description);
  attr(el, "aria-disabled", n.disabled || null);
  attr(el, "data-action", n.action);
  if ("disabled" in el) el.disabled = !!n.disabled;
  if (n.role === "dialog") attr(el, "aria-modal", el.id === active);
  if (n.collection || el.hasAttribute("data-collection")) {
    const c = n.collection ?? {};
    el.toggleAttribute("data-collection", !!n.collection);
    for (const [name, value] of Object.entries({
      rowcount: c.rows, colcount: c.columns, rowindex: c.row, colindex: c.column,
      level: c.level, posinset: c.position, setsize: c.position && (c.size || parent?.collection?.size),
      sort: c.sort, activedescendant: c.active && prefix + c.active, controls: c.controls && prefix + c.controls,
    })) attr(el, "aria-" + name, value || null);
    if (n.role === "grid") attr(el, "role", c.branch ? "treegrid" : "grid");
    if (n.role === "treeitem" || n.role === "row") attr(el, "aria-expanded", c.branch ? !!n.expanded : null);
  }
  if (n.range) {
    if (n.range.split) attr(el, "aria-orientation", n.range.split.stacked ? "horizontal" : "vertical");
    const { min, max, step, value } = n.range;
    el.min = min;
    el.max = max;
    el.step = step;
    el.value = value;
    attr(el, "aria-valuemin", min);
    attr(el, "aria-valuemax", max);
    attr(el, "aria-valuenow", value);
    attr(el, "aria-valuetext", n.value);
  } else if (input(el)) {
    el.readOnly = !!n.read_only;
    attr(el, "inputmode", n.input_mode);
    if (n.secret && el.type === "text") el.type = "password";
    if (!composing && el.value !== (n.value ?? "")) el.value = n.value ?? "";
    attr(el, "aria-invalid", n.invalid || null);
  } else {
    const value = n.value ?? n.name;
    if (!["listbox", "menu", "dialog", "group", "tablist", "grid", "rowgroup", "row", "tree", "list", "treeitem", "listitem", "columnheader", "rowheader", "gridcell"].includes(n.role) && el.textContent !== value) el.textContent = value;
  }
  if (n.role === "checkbox" || n.role === "radio") attr(el, "aria-checked", !!n.checked);
  if (["option", "tab", "row", "treeitem"].includes(n.role)) attr(el, "aria-selected", !!n.selected);
  if (n.role === "button") {
    attr(el, "aria-pressed", n.selected || n.toggle ? !!n.selected : null);
    attr(el, "aria-expanded", n.expanded || null);
  }
  if (n.role === "menuitem" && n.collection?.branch) {
    attr(el, "aria-haspopup", "menu");
    attr(el, "aria-expanded", !!n.expanded);
  }
  if (n.role === "heading") attr(el, "aria-level", n.level ?? 2);
  if (n.role === "combobox") {
    attr(el, "aria-expanded", !!n.expanded);
    attr(el, "aria-haspopup", "listbox");
    attr(el, "aria-controls", n.expanded ? active : null);
    attr(el, "aria-description", [n.value, n.description].filter(Boolean).join(". "));
  }
}

let serial = 0;
const hosts = new Set();
let activeHost;
export class ViewportHost {
  // `scroll` gets how far to go down and to the right.
  constructor(stage, { send, gesture, wheel, scroll, fail }) {
    this.stage = stage;
    this.send = send;
    this.gesture = gesture;
    this.wheel = wheel;
    this.scroll = scroll;
    this.fail = fail;
    this.prefix = "vp-" + (++serial) + "-";
    this.layer = document.createElement("div");
    this.layer.style.cssText = "position:absolute; inset:0; opacity:0; overflow:clip";
    // Or a tap darkens the whole view. `stage.style` belongs to the page.
    stage.classList.add("vp-stage");
    if (!document.getElementById("vp-style")) {
      const sheet = document.createElement("style");
      sheet.id = "vp-style";
      sheet.textContent = ".vp-stage { -webkit-tap-highlight-color: transparent }";
      document.head.append(sheet);
    }
    stage.append(this.layer);
    this.controls = new Map();
    this.pointers = new Map();
    this.released = [];
    this.listeners = new AbortController();
    hosts.add(this);
    activeHost ??= this;
    this.bind();
  }

  // Whether a finger has moved far enough to scroll. Sideways only over a
  // table, and not when it began on something to drag.
  swiped({ x, y }) {
    const dx = Math.abs(x - this.start.x);
    const dy = Math.abs(y - this.start.y);
    if (dy > 8 && dy > dx) return true;
    const { x: left, y: top } = this.start;
    const under = roles => this.ui.nodes.some(({ role, bounds: b }) => roles.includes(role) &&
      left >= b.x && top >= b.y && left < b.x + b.width && top < b.y + b.height);
    return dx > 8 && under(["grid"]) && !under(["slider", "separator", "textbox"]);
  }

  dispose() {
    hosts.delete(this);
    if (activeHost === this) activeHost = hosts.values().next().value;
    this.listeners.abort();
    clearTimeout(this.blink);
    this.layer.remove();
  }

  render(ui, cursor) {
    this.ui = ui;
    this.syncing = true;
    try {
      const nodes = new Map(ui.nodes.map(n => [n.id, n]));
      for (const [id, el] of this.controls) {
        const n = nodes.get(id);
        if (!n || el.localName !== tag(n) || el.vpRole !== n.role) {
          el.remove();
          this.controls.delete(id);
        }
      }
      // Preorder, so parents already exist. Keep unchanged elements in
      // place. Reparenting a live textbox would terminate its composition.
      // An element is up to date if its data and its parent's are the same.
      // The browser itself may have changed the ones the user typed in.
      const last = new Map(), changed = new Set();
      const check = new Set([ui.focus, this.touched, this.composing]);
      const scoped = ui.scope !== this.scope;
      this.scope = ui.scope;
      this.touched = null;
      for (const n of ui.nodes) {
        const parent = this.controls.get(n.parent) ?? this.layer;
        const el = this.controls.get(n.id) ?? makeControl(n, this.prefix);
        const next = last.get(parent)?.nextElementSibling ?? (last.has(parent) ? null : parent.firstElementChild);
        if (next !== el) parent.insertBefore(el, next);
        last.set(parent, el);
        this.controls.set(n.id, el);
        if (el.vpHash === n.hash && !changed.has(n.parent) && !scoped && !check.has(n.id)) continue;
        if (el.vpHash !== n.hash) changed.add(n.id);
        el.vpHash = n.hash;
        el.inert = !!n.inert && !(n.role === "combobox" && n.expanded);
        updateControl(el, n, nodes.get(n.parent), this.prefix + ui.scope, this.composing === n.id, this.prefix);
      }
      const focus = this.controls.get(ui.focus);
      if (focus && document.activeElement !== focus) focus.focus({ preventScroll: true });
      if (!focus && this.layer.contains(document.activeElement)) document.activeElement.blur();
      if (input(focus) && ui.selection && !this.composing && !this.focusFromBrowser) updateSelection(focus, ui.selection);
      this.stage.style.cursor = this.drag === "orbit" ? "grabbing" : cursor ?? "default";
    } finally {
      this.syncing = false;
    }
  }

  restartBlink() {
    clearTimeout(this.blink);
    if (!this.ui?.caret || this.composing || this.inactive || document.hidden) return;
    let visible = true;
    const tick = () => {
      if (!this.ui?.caret || document.hidden || this.composing || this.inactive) return;
      visible = !visible;
      this.send("blink", { a: +visible });
      this.blink = setTimeout(tick, 530);
    };
    this.blink = setTimeout(tick, 530);
  }

  bind() {
    const stage = this.stage;
    const on = (el, type, handler, options = {}) => el.addEventListener(type, e => {
      try { handler(e); } catch (e) { this.fail(e); }
    }, { ...options, signal: this.listeners.signal });
    const send = (kind, data = {}) => {
      const handled = this.send(kind, data);
      if (!["move", "release"].includes(kind)) this.restartBlink();
      return handled;
    };
    const point = e => {
      const r = stage.getBoundingClientRect();
      return { x: e.clientX - r.left, y: e.clientY - r.top, modifiers: flags(e), b: device(e) };
    };

    on(this.layer, "focusin", e => {
      activeHost = this;
      resume();
      if (this.syncing || idOf(e.target) === this.ui.focus) return;
      // HTMLElement.select() focuses the field before finishing its
      // selection. Let that operation finish, then copy the range back.
      this.focusFromBrowser = input(e.target);
      try { send("focus", { target: idOf(e.target) }); }
      finally { this.focusFromBrowser = false; }
      queueMicrotask(select);
    });
    on(this.layer, "focusout", e => {
      if (this.syncing || this.layer.contains(e.relatedTarget)) return;
      queueMicrotask(() => {
        if (this.ui.focus && !this.layer.contains(document.activeElement)) send("blur");
      });
    });
    on(this.layer, "click", e => {
      // Android WebView emits touch clicks with detail=0 even after we
      // handled pointerup. Match the actual pointer, keeping independent
      // screen reader and programmatic activations (also detail=0).
      const duplicate = this.released.some(prior =>
        Math.abs(e.timeStamp - prior.at) < 750 && (prior.id === e.pointerId ||
          (e.pointerId == null && prior.touch && e.sourceCapabilities?.firesTouchEvents)));

      if (!duplicate && e.detail === 0 && e.target.type !== "range" && idOf(e.target) && !input(e.target)) {
        // A cell may delegate activation to a selectable row.
        let n = this.ui.nodes.find(n => n.id === idOf(e.target));
        if (["gridcell", "rowheader"].includes(n?.role) && !n.activatable) {
          n = this.ui.nodes.find(row => row.id === n.parent) ?? n;
        }
        send("click", { target: n?.id ?? idOf(e.target) });
      }
      e.preventDefault();
    });
    on(window, "blur", () => {
      this.pointers.clear();
      this.pinching = false;
      this.drag = this.composing = null;
      // Focus may have moved into a frame. Otherwise the browser keeps the
      // element, and so do we, for when the window is active again.
      if (this.ui.focus && !this.layer.contains(document.activeElement)) send("blur");
      this.inactive = true;
      send("inactive");
    });
    const resume = () => {
      if (!this.inactive) return;
      this.inactive = false;
      if (this.ui.caret) send("blink", { a: 1 });
    };
    on(window, "focus", resume);
    on(document, "visibilitychange", () => this.restartBlink());
    for (const type of ["keydown", "keyup"]) on(window, type, e => {
      if (e.defaultPrevented || e.isComposing || this.composing || e.keyCode === 229) return;
      if (e.target === document.body ? activeHost !== this : !stage.contains(e.target)) return;
      const kind = type === "keyup" ? "release" : e.repeat ? "repeat" : "key";
      // As before other edits: the key is for what is selected now.
      if (type === "keydown") select();
      if (send(kind, { text: e.key, modifiers: flags(e) })) e.preventDefault();
    });

    // Keep the browser's composing buffer intact. Send only marked text
    // while the IME is open, then one committed edit for undo.
    on(this.layer, "compositionstart", e => {
      select();
      this.composing = idOf(e.target);
      clearTimeout(this.blink);
    });
    on(this.layer, "compositionupdate", e => {
      send("preedit", { text: e.data, target: this.composing, a: 0xffffffff });
    });
    on(this.layer, "compositionend", e => {
      this.composing = null;
      send(e.data ? "ime" : "preedit", { text: e.data ?? "", target: idOf(e.target) });
    });
    on(this.layer, "beforeinput", e => {
      if (!input(e.target) || e.isComposing || this.composing || !e.cancelable) return;
      const target = idOf(e.target);
      // Autofill, automation and assistive technology can change the DOM
      // selection in the same turn, before the late selectionchange arrives.
      select();
      const key = {
        deleteContentBackward: "Backspace", deleteContentForward: "Delete",
        deleteWordBackward: "Backspace", deleteWordForward: "Delete",
        insertLineBreak: "Enter", insertParagraph: "Enter", historyUndo: "z", historyRedo: "y",
      }[e.inputType];
      if (key) {
        const modifiers = /Word|history/.test(e.inputType) ? 2 : 0;
        if (send("key", { text: key, modifiers, target })) e.preventDefault();
      } else if (e.inputType === "insertText" && e.data != null) {
        if (send("text", { target, text: e.data })) e.preventDefault();
      }
    });
    on(this.layer, "input", e => {
      this.touched = idOf(e.target);
      if (e.target.type === "range") {
        send("adjust", { target: idOf(e.target), x: e.target.valueAsNumber });
        return;
      }
      if (!input(e.target) || e.isComposing || this.composing) return;
      const target = idOf(e.target);
      // Replacement by autocorrect, dictation, autofill, or assistive tech.
      const node = this.ui.nodes.find(n => n.id === target);
      if (node?.value !== e.target.value) send("replace", { target, text: e.target.value, ...selection(e.target) });
    });
    const select = () => {
      const el = document.activeElement;
      if (this.syncing || this.composing || !input(el) || !this.layer.contains(el)) return;
      const { a, b } = selection(el);
      if (this.ui.selection?.anchor !== a || this.ui.selection?.caret !== b) send("select", { target: idOf(el), a, b });
    };
    on(document, "selectionchange", select);
    on(this.layer, "select", select);
    for (const kind of ["copy", "cut", "paste"]) on(this.layer, kind, e => {
      const el = e.target;
      if (!input(el) || !e.clipboardData || this.composing) return;
      select();
      if (kind === "paste") {
        send("paste", { target: idOf(el), text: e.clipboardData.getData("text/plain") });
      } else {
        if (el.selectionStart === el.selectionEnd || el.type === "password") return;
        e.clipboardData.setData("text/plain", el.value.slice(el.selectionStart, el.selectionEnd));
        if (kind === "cut") send("cut", { target: idOf(el) });
      }
      e.preventDefault();
    });

    on(stage, "pointerdown", e => {
      if (e.button !== 0 || this.pinching ||
          (this.pointers.size && (e.pointerType !== "touch" || !["orbit", "surface"].includes(this.drag)))) return;
      const p = point(e);
      e.preventDefault();
      activeHost = this;
      stage.setPointerCapture(e.pointerId);
      this.pointers.set(e.pointerId, p);
      if (this.pointers.size === 2) {
        // Abort the provisional single-contact edit. Neither release is
        // a click, even if one finger stays on the surface.
        this.pinching = true;
        this.lastClick = null;
        send("cancel");
        return;
      }
      const prev = this.lastClick;
      const close = prev && e.timeStamp - prev.time < 400 && Math.hypot(p.x - prev.x, p.y - prev.y) < 6;
      this.lastClick = { ...p, time: e.timeStamp, a: close ? prev.a % 3 + 1 : 1 };
      const scope = this.ui.scope;
      send("down", this.lastClick);
      this.drag = scope ? "panel" : this.gesture(p);
      this.start = p;
      this.stage.style.cursor = this.drag === "orbit" ? "grabbing" : this.stage.style.cursor;
    });
    // A right click, a long press or the menu key.
    on(stage, "contextmenu", e => {
      const el = e.target.closest("[data-vp-id]");
      const keyboard = !e.clientX && !e.clientY;
      if (this.pointers.size) send("cancel"); // It began as a press.
      this.drag = null;
      if (send("menu", keyboard && el ? { target: idOf(el) } : point(e))) e.preventDefault();
    });
    on(stage, "pointermove", e => {
      const p = point(e);
      const prev = this.pointers.get(e.pointerId);
      if (!prev) {
        if (!this.pointers.size && e.pointerType !== "touch") send("move", p);
        return;
      }
      this.pointers.set(e.pointerId, p);
      if (this.pinching) {
        const two = [...this.pointers.values()].find(q => q !== p);
        if (!two) return;
        const span = q => Math.max(1, Math.hypot(q.x - two.x, q.y - two.y));
        const zoom = span(p) / span(prev);
        if (this.drag === "orbit") this.wheel({ ...p, ratio: zoom });
        else send("gesture", { x: (p.x + two.x) / 2, y: (p.y + two.y) / 2,
          dx: (p.x - prev.x) / 2, dy: (p.y - prev.y) / 2, zoom });
      } else if (this.drag === "orbit") {
        this.wheel({ ...p, dx: p.x - prev.x, dy: p.y - prev.y });
      } else if (this.drag === "scroll" || (
        e.pointerType === "touch" && this.drag === "panel" && this.swiped(p)
      )) {
        if (this.drag !== "scroll") send("cancel");
        this.drag = "scroll";
        this.scroll(prev.y - p.y, prev.x - p.x);
      } else send("move", { ...p, trail: () => {
        const last = e.getCoalescedEvents?.() ?? [];
        return new Float32Array((last.length ? last : [e]).flatMap(q => {
          const { x, y } = point(q);
          return [x, y, Math.max(0, performance.now() - q.timeStamp)];
        }));
      } });
    });
    for (const type of ["pointerup", "pointercancel", "lostpointercapture"]) on(stage, type, e => {
      if (!this.pointers.delete(e.pointerId)) return;
      if (type === "pointerup") {
        // Under load WebView can deliver several taps before their clicks.
        this.released.push({ id: e.pointerId, touch: e.pointerType === "touch", at: e.timeStamp });
        if (this.released.length > 12) this.released.shift();
      }
      if (this.pointers.size) return;
      const cancel = this.pinching || this.drag === "scroll" || type !== "pointerup";
      this.pinching = false;
      this.drag = null;
      send(cancel ? "cancel" : "up", point(e));
    });
    on(stage, "pointerleave", e => {
      if (!this.pointers.size && e.pointerType !== "touch") send("move", { x: -1, y: -1 });
    });
    on(stage, "wheel", e => {
      const p = point(e);
      const unit = e.deltaMode === 1 ? 18 : e.deltaMode === 2 ? stage.clientHeight : 1;
      const turn = e.shiftKey && !e.deltaX; // Some browsers leave this to the page.
      const delta = turn ? 0 : e.deltaY * unit;
      const across = (turn ? e.deltaY : e.deltaX) * unit;
      const gesture = this.ui.scope ? "panel" : this.gesture(p);
      const zoom = Math.exp(Math.max(-3, Math.min(3, -delta * 0.0015)));
      if (gesture === "orbit") this.wheel({ ...p, ratio: zoom });
      else if (gesture === "surface") {
        if (!send("gesture", { ...p, zoom })) return;
      } else if (gesture !== "panel" || this.scroll(delta, across) === false) return; // The page may scroll instead.
      e.preventDefault();
    }, { passive: false });
  }
}
