/**
 * ViewportPage — Playwright-style page automation for Viewport apps.
 *
 * Provides a high-level API for interacting with Viewport apps:
 * finding elements, clicking, typing, asserting, and inspecting state.
 *
 * With the native pixel viewer (the default), pages also support
 * pixel-level automation: PNG screenshots (`screenshot({ path })`),
 * golden-image assertions (`expectScreenshot`), computed layout
 * queries (`layout`), and coordinate-driven input (`clickAt`) resolved
 * through real hit-testing. Rendering is byte-deterministic (embedded
 * bitmap font, CPU rasterizer), so golden PNGs are stable across
 * machines and CI.
 */

import { readFileSync, writeFileSync, existsSync, mkdirSync } from 'node:fs';
import { dirname } from 'node:path';
import type {
  ComputedLayout,
  RenderTree,
  RenderNode,
  InputEvent,
  ViewerMetrics,
  ScreenshotResult,
  AppFactory,
  ProtocolBackend,
  ViewerBackend,
} from '../core/types.js';
import { TestHarness } from '../harness/harness.js';
import { Locator } from './locator.js';
import { createTreePatchBackend } from '../protocol/variants/tree-patch/index.js';
import { createNativeViewer, type NativeViewer } from '../viewer/native/index.js';

export interface PageOptions {
  /** Viewport width. */
  width?: number;
  /** Viewport height. */
  height?: number;
  /** Timeout for waitFor operations (ms). */
  defaultTimeout?: number;
}

export class ViewportPage {
  private harness: TestHarness;
  private _defaultTimeout: number;
  readonly viewer: ViewerBackend;

  constructor(
    app: AppFactory,
    protocol: ProtocolBackend,
    viewer: ViewerBackend,
    options?: PageOptions,
  ) {
    this.viewer = viewer;
    this.harness = new TestHarness({
      app,
      protocol,
      viewer,
      env: {
        displayWidth: options?.width ?? 800,
        displayHeight: options?.height ?? 600,
      },
    });
    this._defaultTimeout = options?.defaultTimeout ?? 5000;
    this.harness.start();
  }

  /** Tear down the page and all resources. */
  close(): void {
    this.harness.stop();
  }

  // ── Locators ─────────────────────────────────────────────────

  /** Find element(s) by text content. */
  getByText(text: string, options?: { exact?: boolean }): Locator {
    return new Locator(
      { type: 'text', text, exact: options?.exact ?? false },
      () => this.harness.getTree(),
    );
  }

  /** Find element by node ID. */
  getById(id: number): Locator {
    return new Locator(
      { type: 'id', id },
      () => this.harness.getTree(),
    );
  }

  /** Find elements by role. */
  getByRole(role: string): Locator {
    return new Locator(
      { type: 'role', role },
      () => this.harness.getTree(),
    );
  }

  /** Find elements by node type. */
  getByType(nodeType: string): Locator {
    return new Locator(
      { type: 'type', nodeType },
      () => this.harness.getTree(),
    );
  }

  /** Find elements matching a predicate. */
  filter(fn: (node: RenderNode) => boolean, description?: string): Locator {
    return new Locator(
      { type: 'predicate', fn, description: description ?? 'custom filter' },
      () => this.harness.getTree(),
    );
  }

  // ── Actions ──────────────────────────────────────────────────

  /** Click on an element. */
  async click(target: Locator | number): Promise<void> {
    const id = this.resolveTarget(target);
    this.harness.sendInput({ kind: 'click', target: id, button: 0 });
  }

  /** Type text into an input element. */
  async type(target: Locator | number, text: string): Promise<void> {
    const id = this.resolveTarget(target);
    // First focus
    this.harness.sendInput({ kind: 'focus', target: id });
    // Then send value change
    this.harness.sendInput({ kind: 'value_change', target: id, value: text });
  }

  /** Clear and type text into an input element. */
  async fill(target: Locator | number, text: string): Promise<void> {
    return this.type(target, text);
  }

  /** Press a keyboard key. */
  async press(key: string): Promise<void> {
    this.harness.sendInput({ kind: 'key', key });
  }

  /** Hover over an element. */
  async hover(target: Locator | number): Promise<void> {
    const id = this.resolveTarget(target);
    this.harness.sendInput({ kind: 'hover', target: id });
  }

  /** Focus an element. */
  async focus(target: Locator | number): Promise<void> {
    const id = this.resolveTarget(target);
    this.harness.sendInput({ kind: 'focus', target: id });
  }

  /** Scroll a scroll region. */
  async scroll(target: Locator | number, scrollTop: number): Promise<void> {
    const id = this.resolveTarget(target);
    this.harness.sendInput({ kind: 'scroll', target: id, scrollTop });
  }

  /** Resize the viewport. */
  async resize(width: number, height: number): Promise<void> {
    this.harness.resize(width, height);
  }

  // ── Pixel-level actions (hit-testing viewers, e.g. native) ────

  /**
   * Click at pixel coordinates. The viewer resolves the target through
   * hit-testing — exactly what a pointing device (or a screenshot-guided
   * agent) does. Requires a viewer with a layout engine.
   */
  async clickAt(x: number, y: number): Promise<void> {
    this.requireHitTesting('clickAt');
    this.harness.sendInput({ kind: 'click', x, y, button: 0 });
  }

  /** Hover at pixel coordinates (hit-tested). */
  async hoverAt(x: number, y: number): Promise<void> {
    this.requireHitTesting('hoverAt');
    this.harness.sendInput({ kind: 'hover', x, y });
  }

  /** Computed border-box rect for an element, in px. */
  layout(target: Locator | number): ComputedLayout {
    const id = this.resolveTarget(target);
    const viewer = this.viewer as Partial<NativeViewer>;
    if (typeof viewer.getLayout !== 'function') {
      throw new Error('layout() requires a viewer with a layout engine (native viewer)');
    }
    const rect = viewer.getLayout(id);
    if (!rect) throw new Error(`No computed layout for node #${id}`);
    return rect;
  }

  /** Switch the viewer theme, when the viewer supports theming. */
  setTheme(name: 'light' | 'dark'): void {
    const viewer = this.viewer as Partial<NativeViewer>;
    if (typeof viewer.setTheme === 'function') {
      viewer.setTheme(name);
    } else if ('core' in this.viewer) {
      (this.viewer as { core: { setTheme(n: string): void } }).core.setTheme(name);
    }
  }

  private requireHitTesting(method: string): void {
    const viewer = this.viewer as Partial<NativeViewer>;
    if (typeof viewer.clickTargetAt !== 'function') {
      throw new Error(`${method}() requires a hit-testing viewer (native viewer)`);
    }
  }

  // ── Assertions ───────────────────────────────────────────────

  /** Wait for text to appear in the tree. */
  async waitForText(text: string, timeout?: number): Promise<void> {
    // In synchronous mode, just check immediately
    const projection = this.harness.getTextProjection();
    if (!projection.includes(text)) {
      throw new Error(`Text "${text}" not found in current projection`);
    }
  }

  /** Wait for a locator to match at least one element. */
  async waitForLocator(locator: Locator, timeout?: number): Promise<void> {
    if (locator.count() === 0) {
      throw new Error(`Locator ${locator.describe()} did not match any elements`);
    }
  }

  /** Assert that text appears in the projection. */
  expectText(text: string): void {
    const projection = this.harness.getTextProjection();
    if (!projection.includes(text)) {
      throw new Error(
        `Expected text "${text}" not found.\nProjection:\n${projection.slice(0, 500)}`
      );
    }
  }

  /** Assert that text does NOT appear in the projection. */
  expectNoText(text: string): void {
    const projection = this.harness.getTextProjection();
    if (projection.includes(text)) {
      throw new Error(`Text "${text}" should not be present but was found in projection`);
    }
  }

  /** Assert a locator matches exactly N elements. */
  expectCount(locator: Locator, count: number): void {
    const actual = locator.count();
    if (actual !== count) {
      throw new Error(
        `Expected ${locator.describe()} to match ${count} element(s), but found ${actual}`
      );
    }
  }

  /** Assert a locator matches at least one element. */
  expectVisible(locator: Locator): void {
    if (!locator.isVisible()) {
      throw new Error(`Expected ${locator.describe()} to be visible, but not found`);
    }
  }

  /** Assert a locator matches no elements. */
  expectHidden(locator: Locator): void {
    if (locator.isVisible()) {
      throw new Error(`Expected ${locator.describe()} to be hidden, but found ${locator.count()} match(es)`);
    }
  }

  // ── Inspection ───────────────────────────────────────────────

  /** Get the full text projection. */
  textContent(): string {
    return this.harness.getTextProjection();
  }

  /**
   * Get a screenshot from the viewer. With `path`, also writes it to
   * disk (PNG bytes for pixel viewers; text for ansi/html/text formats).
   */
  async screenshot(options?: { path?: string }): Promise<ScreenshotResult> {
    const shot = await this.harness.screenshot();
    if (options?.path) {
      mkdirSync(dirname(options.path), { recursive: true });
      if (typeof shot.data === 'string') {
        writeFileSync(options.path, shot.data);
      } else {
        writeFileSync(options.path, shot.data);
      }
    }
    return shot;
  }

  /**
   * Golden-image assertion. Compares the current PNG screenshot against
   * the file at `goldenPath` byte-for-byte (rendering is deterministic).
   * A missing golden file is created and the assertion passes — commit
   * it to lock the appearance. Pass `update: true` to rewrite it.
   */
  async expectScreenshot(goldenPath: string, options?: { update?: boolean }): Promise<void> {
    const shot = await this.harness.screenshot();
    if (typeof shot.data === 'string') {
      throw new Error('expectScreenshot() requires a PNG-producing viewer (native viewer)');
    }
    if (options?.update || !existsSync(goldenPath)) {
      mkdirSync(dirname(goldenPath), { recursive: true });
      writeFileSync(goldenPath, shot.data);
      return;
    }
    const golden = readFileSync(goldenPath);
    if (golden.length !== shot.data.length || !golden.equals(Buffer.from(shot.data))) {
      const actualPath = goldenPath.replace(/(\.png)?$/, '.actual.png');
      writeFileSync(actualPath, shot.data);
      throw new Error(
        `Screenshot does not match golden image ${goldenPath}\n` +
          `Actual render written to ${actualPath}`,
      );
    }
  }

  /** Get the current render tree. */
  getTree(): RenderTree {
    return this.harness.getTree();
  }

  /** Get viewer performance metrics. */
  metrics(): ViewerMetrics {
    return this.harness.getViewerMetrics();
  }

  /** Get the full harness metrics. */
  harnessMetrics() {
    return this.harness.getHarnessMetrics();
  }

  /** Get the message log. */
  messageLog() {
    return this.harness.getMessageLog();
  }

  /** Clear the message log. */
  clearLog(): void {
    this.harness.clearLog();
  }

  // ── Internal ─────────────────────────────────────────────────

  private resolveTarget(target: Locator | number): number {
    if (typeof target === 'number') return target;
    const node = target.resolveOrThrow();
    return node.id;
  }
}

/** Create a page for testing a Viewport app (explicit protocol + viewer). */
export function createPage(
  app: AppFactory,
  protocol: ProtocolBackend,
  viewer: ViewerBackend,
  options?: PageOptions,
): ViewportPage;
/** Create a page with the defaults: tree-patch protocol + native pixel viewer. */
export function createPage(app: AppFactory, options?: PageOptions): ViewportPage;
export function createPage(
  app: AppFactory,
  protocolOrOptions?: ProtocolBackend | PageOptions,
  viewer?: ViewerBackend,
  options?: PageOptions,
): ViewportPage {
  if (protocolOrOptions && 'encode' in protocolOrOptions) {
    return new ViewportPage(app, protocolOrOptions, viewer!, options);
  }
  return new ViewportPage(
    app,
    createTreePatchBackend(),
    createNativeViewer(),
    protocolOrOptions,
  );
}
