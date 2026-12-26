/**
 * Native pixel viewer — renders the Viewport render tree to an RGBA
 * framebuffer with no terminal, DOM, or GPU dependency. This is the
 * first TS viewer with a real layout engine (conforming reflow: flex
 * distribution, text wrapping, justify/align) and therefore the first
 * with true hit-testing: pointer coordinates resolve to nodes through
 * the computed geometry, instead of callers supplying target ids.
 *
 * Output paths:
 *   - screenshot() → PNG bytes (format: 'png')
 *   - framebuffer() → raw RGBA for embedding in a window/compositor
 *   - getLayout(nodeId) → computed rect (EmbeddableViewer surface)
 *
 * The framebuffer target is the embedding story for a real windowed
 * viewer (RenderTarget { type: 'framebuffer' }): a shell around this
 * class just blits `framebuffer().data` into its surface each frame.
 */

import type {
  ViewerBackend,
  ViewerMetrics,
  ScreenshotResult,
  ProtocolMessage,
  RenderTree,
  RenderNode,
  InputEvent,
  EnvInfo,
  ComputedLayout,
  TextRun,
} from '../../core/types.js';
import { MessageType } from '../../core/types.js';
import {
  createRenderTree,
  setTreeRoot,
  applyPatches,
  countNodes,
  treeDepth,
  toRowArray,
} from '../../core/tree.js';
import { textProjection } from '../../core/text-projection.js';
import { borderSides, borderLines, evenBorder } from '../../core/layout.js';
import { textOf, sliceRuns, isBold, shownValue } from '../../core/text-runs.js';
import { ViewerCore } from '../viewer-core.js';
import { TokenSlot } from '../../core/slots.js';
import { Framebuffer, toRGBA, type RGBA } from './raster.js';
import {
  LayoutEngine,
  wrapTextWithOffsets,
  hitTest,
  interactiveTargetAt,
  type LayoutResult,
} from './layout.js';
import { encodePng } from './png.js';
import { scaleFor, LINE_HEIGHT } from './font.js';

const MAX_DIM = 4096;

const FALLBACK_SURFACE: RGBA = { r: 255, g: 255, b: 255, a: 1 };
const FALLBACK_TEXT: RGBA = { r: 20, g: 20, b: 20, a: 1 };
const FALLBACK_MUTED: RGBA = { r: 130, g: 130, b: 130, a: 1 };
const FALLBACK_BORDER: RGBA = { r: 160, g: 160, b: 160, a: 1 };

export class NativeViewer implements ViewerBackend {
  readonly name = 'Native Pixel Viewer';

  private tree: RenderTree = createRenderTree();
  private messageHandlers: Array<(msg: ProtocolMessage) => void> = [];
  private metrics = createNativeMetrics();
  private env: EnvInfo | null = null;

  private engine = new LayoutEngine();
  private layoutResult: LayoutResult | null = null;
  private fb: Framebuffer | null = null;
  private dirty = true;

  /** Slot/cell/state machinery (themes, expression cells, input cells). */
  readonly core = new ViewerCore((msg) => {
    for (const handler of this.messageHandlers) handler(msg);
  });

  init(env: EnvInfo): void {
    this.env = env;
    this.tree = createRenderTree();
    this.metrics = createNativeMetrics();
    this.fb = null;
    this.layoutResult = null;
    this.dirty = true;
  }

  processMessage(msg: ProtocolMessage, seq?: bigint): void {
    const start = performance.now();
    const version = seq ?? 0n;
    this.metrics.messagesProcessed++;

    switch (msg.type) {
      case MessageType.DEFINE: {
        const prev = this.tree.slotVersions.get(msg.slot);
        if (prev !== undefined && version > 0n && prev > version) break;
        if (!this.core.handleDefine(msg)) break;
        this.tree.slots.set(msg.slot, msg.value);
        this.tree.slotVersions.set(msg.slot, version);
        this.metrics.slotCount = this.tree.slots.size;
        this.dirty = true;
        break;
      }

      case MessageType.SUBSCRIBE:
        this.core.handleSubscribe(msg);
        break;

      case MessageType.TREE:
        setTreeRoot(this.tree, msg.root, version);
        this.metrics.treeNodeCount = countNodes(this.tree.root);
        this.metrics.treeDepth = treeDepth(this.tree.root);
        this.dirty = true;
        break;

      case MessageType.PATCH: {
        const { applied, failed } = applyPatches(this.tree, msg.ops, version);
        this.metrics.patchesApplied += applied;
        this.metrics.patchesFailed += failed;
        this.metrics.treeNodeCount = countNodes(this.tree.root);
        this.metrics.treeDepth = treeDepth(this.tree.root);
        this.dirty = true;
        break;
      }

      case MessageType.SCHEMA: {
        const prev = this.tree.schemaVersions.get(msg.slot);
        if (prev !== undefined && version > 0n && prev > version) break;
        this.tree.schemas.set(msg.slot, msg.columns);
        this.tree.schemaVersions.set(msg.slot, version);
        break;
      }

      case MessageType.DATA: {
        const schemaSlot = msg.schema ?? 0;
        const prev = this.tree.dataVersions.get(schemaSlot);
        if (prev !== undefined && version > 0n && prev > version) break;
        if (!this.tree.dataRows.has(schemaSlot)) {
          this.tree.dataRows.set(schemaSlot, []);
        }
        const rowArray = toRowArray(msg.row, schemaSlot, this.tree);
        if (rowArray) {
          this.tree.dataRows.get(schemaSlot)!.push(rowArray);
        }
        this.tree.dataVersions.set(schemaSlot, version);
        this.metrics.dataRowCount++;
        break;
      }

      case MessageType.ENV:
        this.env = msg.env;
        this.fb = null;
        this.dirty = true;
        break;
    }

    const elapsed = performance.now() - start;
    this.metrics.frameTimes.push(elapsed);
    if (this.metrics.frameTimes.length > 1000) {
      this.metrics.frameTimes = this.metrics.frameTimes.slice(-500);
    }
    this.metrics.lastFrameTimeMs = elapsed;
    this.metrics.peakFrameTimeMs = Math.max(this.metrics.peakFrameTimeMs, elapsed);
  }

  getTree(): RenderTree {
    return this.tree;
  }

  getTextProjection(): string {
    return textProjection(this.tree);
  }

  async screenshot(): Promise<ScreenshotResult> {
    const fb = this.render();
    return {
      format: 'png',
      data: encodePng(fb.width, fb.height, fb.data),
      width: fb.width,
      height: fb.height,
    };
  }

  getMetrics(): ViewerMetrics {
    const ft = this.metrics.frameTimes;
    const avg = ft.length > 0 ? ft.reduce((a, b) => a + b, 0) / ft.length : 0;
    return {
      messagesProcessed: this.metrics.messagesProcessed,
      bytesReceived: this.metrics.bytesReceived,
      lastFrameTimeMs: this.metrics.lastFrameTimeMs,
      peakFrameTimeMs: this.metrics.peakFrameTimeMs,
      avgFrameTimeMs: avg,
      memoryUsageBytes: this.estimateMemory(),
      treeNodeCount: this.metrics.treeNodeCount,
      treeDepth: this.metrics.treeDepth,
      slotCount: this.metrics.slotCount,
      dataRowCount: this.metrics.dataRowCount,
      frameTimesMs: [...ft],
    };
  }

  /**
   * Inject an input event. Events carrying coordinates but no target are
   * resolved through hit-testing — the capability the other TS viewers
   * lack. Click targets resolve to the nearest clickable ancestor;
   * hover/focus resolve to the deepest node / nearest focusable.
   */
  sendInput(event: InputEvent): void {
    const resolved = this.resolveTarget(event);
    this.core.processInputEvent(resolved);
    this.dirty = true; // viewer-set states (hover/pressed/focus) restyle locally
  }

  onMessage(handler: (msg: ProtocolMessage) => void): void {
    this.messageHandlers.push(handler);
  }

  destroy(): void {
    this.core.dispose();
    this.messageHandlers = [];
    this.tree = createRenderTree();
    this.metrics = createNativeMetrics();
    this.fb = null;
    this.layoutResult = null;
  }

  trackBytes(n: number): void {
    this.metrics.bytesReceived += n;
  }

  // ── EmbeddableViewer-facing surface ─────────────────────────────

  /** Computed border-box rect for a node (px), after layout. */
  getLayout(nodeId: number): ComputedLayout | null {
    this.ensureLayout();
    return this.layoutResult?.rects.get(nodeId) ?? null;
  }

  /** Node id at a pixel position, or null. */
  nodeAt(x: number, y: number): number | null {
    this.ensureLayout();
    if (!this.layoutResult) return null;
    return hitTest(this.layoutResult, x, y)?.id ?? null;
  }

  /** Clickable target id at a pixel position, or null. */
  clickTargetAt(x: number, y: number): number | null {
    this.ensureLayout();
    if (!this.layoutResult) return null;
    return interactiveTargetAt(this.layoutResult, x, y, 'clickable')?.id ?? null;
  }

  /** Render (if dirty) and return the RGBA framebuffer. */
  framebuffer(): Framebuffer {
    return this.render();
  }

  /** Switch the viewer theme (local re-resolve + repaint, no wire traffic). */
  setTheme(name: 'light' | 'dark'): void {
    this.core.setTheme(name);
    this.dirty = true;
  }

  /** Apply a per-slot user override (local substitution) and repaint. */
  setUserOverride(slot: number, value: Parameters<ViewerCore['setUserOverride']>[1]): void {
    this.core.setUserOverride(slot, value);
    this.dirty = true;
  }

  // ── Internals ───────────────────────────────────────────────────

  private viewportSize(): { w: number; h: number } {
    return {
      w: Math.min(this.env?.displayWidth ?? 800, MAX_DIM),
      h: Math.min(this.env?.displayHeight ?? 600, MAX_DIM),
    };
  }

  private ensureLayout(): void {
    if (!this.dirty && this.layoutResult) return;
    const { w, h } = this.viewportSize();
    if (this.tree.root) {
      this.layoutResult = this.engine.layout(this.tree.root, w, h);
    } else {
      this.layoutResult = null;
    }
  }

  private render(): Framebuffer {
    const { w, h } = this.viewportSize();
    if (!this.fb || this.fb.width !== w || this.fb.height !== h) {
      this.fb = new Framebuffer(w, h);
      this.dirty = true;
    }
    if (!this.dirty && this.layoutResult) return this.fb;

    this.ensureLayout();
    const surface = this.color(this.core.slots.resolve(TokenSlot.SURFACE)) ?? FALLBACK_SURFACE;
    this.fb.clear(surface);
    if (this.tree.root) {
      this.paintNode(this.tree.root, this.fb);
    }
    this.dirty = false;
    return this.fb;
  }

  private color(value: unknown): RGBA | null {
    return typeof value === 'string' ? toRGBA(value) : null;
  }

  private paintNode(node: RenderNode, fb: Framebuffer): void {
    const rect = node.computedLayout;
    if (!rect || rect.width <= 0 || rect.height <= 0) return;

    // Background: state-resolved through the slot table; real alpha
    // compositing (painter's order) — no terminal-style flattening.
    const radius = node.props.borderRadius ?? 0;
    fb.corners = node.props.corners?.some((kind) => kind !== 'round') ? node.props.corners : undefined;
    const background = this.color(this.core.resolveProp(node, 'background'));
    const borderColor =
      (node.props.border &&
        this.color(this.core.slots.resolveProp(node.props.border.color, this.core.statesFor(node)))) ||
      FALLBACK_BORDER;
    if (background) {
      const line = node.props.border ? evenBorder(borderSides(node.props.border)) : null;
      if (radius > 0 && line && borderColor.a >= 1) {
        fb.fillInsideBorder(rect.x, rect.y, rect.width, rect.height, radius, line, background);
      } else if (radius > 0) {
        fb.fillRoundedRect(rect.x, rect.y, rect.width, rect.height, radius, background);
      } else {
        fb.fillRect(rect.x, rect.y, rect.width, rect.height, background);
      }
    }

    if (node.props.border) {
      const bc = borderColor;
      const sides = borderSides(node.props.border);
      const bw = evenBorder(sides);
      if (bw === null) {
        for (const [x, y, w, h] of borderLines(sides, rect)) fb.fillRect(x, y, w, h, bc);
      } else if (bw === 0) {
        // No line
      } else if (radius > 0) {
        fb.strokeRoundedRect(rect.x, rect.y, rect.width, rect.height, radius, bw, bc);
      } else {
        fb.strokeRect(rect.x, rect.y, rect.width, rect.height, bw, bc);
      }
    }

    fb.corners = undefined;

    switch (node.type) {
      case 'text':
        this.paintText(node, fb, rect);
        break;
      case 'separator': {
        const c = this.color(this.core.slots.resolve(TokenSlot.BORDER)) ?? FALLBACK_BORDER;
        fb.fillRect(rect.x, rect.y + Math.floor(rect.height / 2), rect.width, 1, c);
        break;
      }
      case 'input':
        this.paintInput(node, fb, rect);
        break;
      case 'image':
      case 'canvas': {
        const alt = node.props.name ?? (node.type === 'canvas' ? '[canvas]' : '[image]');
        fb.strokeRect(rect.x, rect.y, rect.width, rect.height, 1, FALLBACK_BORDER);
        fb.pushClip(rect.x, rect.y, rect.width, rect.height);
        fb.drawText(rect.x + 3, rect.y + 3, alt, node.props.size, FALLBACK_MUTED);
        fb.popClip();
        break;
      }
    }

    if (node.type === 'scroll') {
      fb.pushClip(rect.x, rect.y, rect.width, rect.height);
      for (const child of node.children) this.paintNode(child, fb);
      fb.popClip();
    } else {
      for (const child of node.children) this.paintNode(child, fb);
    }
  }

  /** Style overrides for one run, falling back to the node's own text props. */
  private runPaint(
    node: RenderNode,
    run: Partial<TextRun>,
  ): { color: RGBA; bold: boolean; underline: boolean; strikethrough: boolean } {
    const colorValue = run.color !== undefined
      ? this.core.slots.resolveProp(run.color, this.core.statesFor(node))
      : this.core.resolveProp(node, 'color');
    return {
      color: this.color(colorValue) ?? FALLBACK_TEXT,
      bold: isBold(run.weight ?? node.props.weight),
      underline: (run.decoration ?? node.props.decoration) === 'underline',
      strikethrough: (run.decoration ?? node.props.decoration) === 'strikethrough',
    };
  }

  private paintText(node: RenderNode, fb: Framebuffer, rect: ComputedLayout): void {
    const content = textOf(node.props);
    if (!content) return;
    const size = node.props.size;
    const scale = scaleFor(size);
    const runs = node.props.runs;
    const lines = wrapTextWithOffsets(content, rect.width, size);

    fb.pushClip(rect.x, rect.y, rect.width, rect.height);
    let y = rect.y;
    for (const line of lines) {
      let x = rect.x;
      if (node.props.textAlign === 'center' || node.props.textAlign === 'right') {
        const lineW = line.text.length * 6 * scale;
        const slack = rect.width - lineW;
        x += node.props.textAlign === 'center' ? Math.max(0, slack / 2) : Math.max(0, slack);
      }
      x = Math.round(x);
      if (runs) {
        for (const seg of sliceRuns(runs, line.start, line.start + line.text.length)) {
          const { color, ...opts } = this.runPaint(node, seg.run);
          x += fb.drawText(x, y, seg.text, size, color, opts);
        }
      } else {
        const { color, ...opts } = this.runPaint(node, {});
        fb.drawText(x, y, line.text, size, color, opts);
      }
      y += LINE_HEIGHT * scale;
      if (y > rect.y + rect.height) break;
    }
    fb.popClip();
  }

  private paintInput(node: RenderNode, fb: Framebuffer, rect: ComputedLayout): void {
    const border = this.color(this.core.slots.resolve(TokenSlot.BORDER)) ?? FALLBACK_BORDER;
    const raised = this.color(this.core.slots.resolve(TokenSlot.SURFACE_RAISED));
    if (raised) fb.fillRect(rect.x, rect.y, rect.width, rect.height, raised);
    fb.strokeRect(rect.x, rect.y, rect.width, rect.height, 1, border);

    const value = shownValue(node.props) ?? '';
    const display = value || node.props.placeholder || '';
    const color = value
      ? (this.color(this.core.resolveProp(node, 'color')) ??
         this.color(this.core.slots.resolve(TokenSlot.TEXT_PRIMARY)) ??
         FALLBACK_TEXT)
      : (this.color(this.core.slots.resolve(TokenSlot.TEXT_SECONDARY)) ?? FALLBACK_MUTED);

    fb.pushClip(rect.x + 1, rect.y + 1, rect.width - 2, rect.height - 2);
    fb.drawText(rect.x + 5, rect.y + 3, display, node.props.size, color);
    fb.popClip();
  }

  /** Fill in a missing event target from pointer coordinates. */
  private resolveTarget(event: InputEvent): InputEvent {
    if (event.target !== undefined || event.x === undefined || event.y === undefined) {
      return event;
    }
    this.ensureLayout();
    if (!this.layoutResult) return event;

    switch (event.kind) {
      case 'click':
      case 'pointer_down':
      case 'pointer_up': {
        const target = interactiveTargetAt(this.layoutResult, event.x, event.y, 'clickable');
        return target ? { ...event, target: target.id } : event;
      }
      case 'pointer_move': {
        const target = hitTest(this.layoutResult, event.x, event.y);
        return target ? { ...event, target: target.id } : event;
      }
      case 'focus': {
        const target = interactiveTargetAt(this.layoutResult, event.x, event.y, 'focusable');
        return target ? { ...event, target: target.id } : event;
      }
      case 'hover': {
        const target = hitTest(this.layoutResult, event.x, event.y);
        return target ? { ...event, target: target.id } : event;
      }
      default:
        return event;
    }
  }

  private estimateMemory(): number {
    let bytes = 0;
    bytes += this.metrics.treeNodeCount * 200;
    bytes += this.metrics.slotCount * 100;
    bytes += this.metrics.dataRowCount * 50;
    bytes += this.tree.nodeIndex.size * 32;
    if (this.fb) bytes += this.fb.data.length;
    return bytes;
  }
}

interface NativeInternalMetrics {
  messagesProcessed: number;
  bytesReceived: number;
  lastFrameTimeMs: number;
  peakFrameTimeMs: number;
  treeNodeCount: number;
  treeDepth: number;
  slotCount: number;
  dataRowCount: number;
  patchesApplied: number;
  patchesFailed: number;
  frameTimes: number[];
}

function createNativeMetrics(): NativeInternalMetrics {
  return {
    messagesProcessed: 0,
    bytesReceived: 0,
    lastFrameTimeMs: 0,
    peakFrameTimeMs: 0,
    treeNodeCount: 0,
    treeDepth: 0,
    slotCount: 0,
    dataRowCount: 0,
    patchesApplied: 0,
    patchesFailed: 0,
    frameTimes: [],
  };
}

/** Create a new native pixel viewer instance. */
export function createNativeViewer(): NativeViewer {
  return new NativeViewer();
}
