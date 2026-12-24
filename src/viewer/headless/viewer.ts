/**
 * Headless viewer — maintains render tree state, produces text
 * projection, collects metrics. No actual rendering.
 *
 * This is the primary viewer for testing and CI. It consumes protocol
 * messages, updates an in-memory render tree, and exposes the full
 * ViewerBackend interface.
 */

import type {
  ViewerBackend,
  ViewerMetrics,
  ScreenshotResult,
  ProtocolMessage,
  RenderTree,
  InputEvent,
  EnvInfo,
} from '../../core/types.js';
import { MessageType } from '../../core/types.js';
import {
  createRenderTree,
  setTreeRoot,
  applyPatches,
  countNodes,
  treeDepth,
  walkTree,
  findNodes,
  toRowArray,
} from '../../core/tree.js';
import { textProjection } from '../../core/text-projection.js';
import { textOf, shownValue } from '../../core/text-runs.js';
import { ViewerCore } from '../viewer-core.js';

export class HeadlessViewer implements ViewerBackend {
  readonly name = 'Headless Viewer';

  private tree: RenderTree = createRenderTree();
  private messageHandlers: Array<(msg: ProtocolMessage) => void> = [];
  private metrics: InternalMetrics = createMetrics();
  private env: EnvInfo | null = null;

  /** Slot/cell/state machinery (themes, expression cells, input cells). */
  readonly core = new ViewerCore((msg) => {
    for (const handler of this.messageHandlers) handler(msg);
  });

  init(env: EnvInfo): void {
    this.env = env;
    this.tree = createRenderTree();
    this.metrics = createMetrics();
  }

  processMessage(msg: ProtocolMessage, seq?: bigint): void {
    const start = performance.now();
    const version = seq ?? 0n;
    this.metrics.messagesProcessed++;

    switch (msg.type) {
      case MessageType.DEFINE: {
        const prev = this.tree.slotVersions.get(msg.slot);
        if (prev !== undefined && version > 0n && prev > version) break;
        // Atomic validation (reserved ranges, expressions, DAG). On
        // failure the core emits ERROR and the slot keeps its old value.
        if (!this.core.handleDefine(msg)) break;
        this.tree.slots.set(msg.slot, msg.value);
        this.tree.slotVersions.set(msg.slot, version);
        this.metrics.slotCount = this.tree.slots.size;
        break;
      }

      case MessageType.SUBSCRIBE:
        this.core.handleSubscribe(msg);
        break;

      case MessageType.TREE:
        setTreeRoot(this.tree, msg.root, version);
        this.metrics.treeNodeCount = countNodes(this.tree.root);
        this.metrics.treeDepth = treeDepth(this.tree.root);
        break;

      case MessageType.PATCH: {
        const { applied, failed } = applyPatches(this.tree, msg.ops, version);
        this.metrics.patchesApplied += applied;
        this.metrics.patchesFailed += failed;
        this.metrics.treeNodeCount = countNodes(this.tree.root);
        this.metrics.treeDepth = treeDepth(this.tree.root);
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
    // Headless viewer produces an ANSI text representation
    const text = this.renderToAnsi();
    return {
      format: 'ansi',
      data: text,
      width: this.env?.displayWidth ?? 800,
      height: this.env?.displayHeight ?? 600,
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

  sendInput(event: InputEvent): void {
    // Cell writes are the only event primitive: the event maps onto
    // standard input-cell writes, and subscribed cells emit UPDATE.
    this.core.processInputEvent(event);
  }

  onMessage(handler: (msg: ProtocolMessage) => void): void {
    this.messageHandlers.push(handler);
  }

  destroy(): void {
    this.core.dispose();
    this.messageHandlers = [];
    this.tree = createRenderTree();
    this.metrics = createMetrics();
  }

  /** Track bytes for metrics (called by harness). */
  trackBytes(n: number): void {
    this.metrics.bytesReceived += n;
  }

  // ── Internal helpers ───────────────────────────────────────────

  /** Render the tree to a simple ANSI text representation. */
  private renderToAnsi(): string {
    if (!this.tree.root) return '(empty tree)';

    const lines: string[] = [];
    walkTree(this.tree.root, (node, depth) => {
      const indent = '  '.repeat(depth);
      const idStr = `#${node.id}`;

      switch (node.type) {
        case 'text':
          lines.push(`${indent}${textOf(node.props)}`);
          break;
        case 'box':
          lines.push(`${indent}[box${idStr} ${node.props.direction ?? 'col'}]`);
          break;
        case 'scroll':
          lines.push(`${indent}[scroll${idStr}]`);
          break;
        case 'input':
          lines.push(`${indent}[input${idStr}: ${shownValue(node.props) ?? node.props.placeholder ?? ''}]`);
          break;
        case 'separator':
          lines.push(`${indent}────────────────`);
          break;
        case 'canvas':
          lines.push(`${indent}[canvas${idStr}: ${node.props.name ?? ''}]`);
          break;
        case 'image':
          lines.push(`${indent}[image${idStr}: ${node.props.name ?? ''}]`);
          break;
      }
    });

    return lines.join('\n');
  }

  /** Rough memory estimate for the tree. */
  private estimateMemory(): number {
    let bytes = 0;
    // Rough per-node estimate: 200 bytes for props + overhead
    bytes += this.metrics.treeNodeCount * 200;
    // Slots
    bytes += this.metrics.slotCount * 100;
    // Data rows: rough estimate
    bytes += this.metrics.dataRowCount * 50;
    // Index map overhead
    bytes += this.tree.nodeIndex.size * 32;

    return bytes;
  }
}

interface InternalMetrics {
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

function createMetrics(): InternalMetrics {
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

/** Create a new headless viewer instance. */
export function createHeadlessViewer(): HeadlessViewer {
  return new HeadlessViewer();
}
