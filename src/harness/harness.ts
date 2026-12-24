/**
 * Core test harness.
 *
 * Connects an app → protocol backend → viewer backend, with full
 * instrumentation of the message pipeline. This is the central
 * orchestrator that the runner, automation, and MCP server all use.
 *
 * Internally uses SourceState (pending/published) on the app side and
 * ViewerState (dirty tracking) on the viewer side. Default mode uses
 * flushImmediate to preserve synchronous behavior for testing.
 */

import type {
  AppFactory,
  AppInstance,
  ProtocolBackend,
  ViewerBackend,
  ProtocolMessage,
  InputEvent,
  EnvInfo,
  RenderTree,
  ViewerMetrics,
  ScreenshotResult,
} from '../core/types.js';
import { MessageType, PROTOCOL_VERSION } from '../core/types.js';
import { SourceState } from '../source/state.js';
import { SourceConnection } from '../source/connection.js';

export interface HarnessConfig {
  app: AppFactory;
  protocol: ProtocolBackend;
  viewer: ViewerBackend;
  env?: Partial<EnvInfo>;
}

export interface MessageRecord {
  timestamp: number;
  direction: 'app-to-viewer' | 'viewer-to-app';
  type: MessageType;
  rawBytes: number;
  encodeTimeMs: number;
  decodeTimeMs: number;
  processTimeMs: number;
  message: ProtocolMessage;
}

export class TestHarness {
  readonly app: AppFactory;
  readonly protocol: ProtocolBackend;
  readonly viewer: ViewerBackend;

  /** Source-side local state (pending + published). */
  readonly sourceState: SourceState = new SourceState();

  private appInstance: AppInstance | null = null;
  private connection: SourceConnection | null = null;
  private messageLog: MessageRecord[] = [];
  private _width: number;
  private _height: number;
  private startTime: number = 0;
  private seq: bigint = 0n;

  constructor(config: HarnessConfig) {
    this.app = config.app;
    this.protocol = config.protocol;
    this.viewer = config.viewer;
    this._width = config.env?.displayWidth ?? 800;
    this._height = config.env?.displayHeight ?? 600;
  }

  /** Initialize the harness: set up viewer, connect app. */
  start(): void {
    this.startTime = performance.now();

    // Initialize viewer
    const env = this.makeEnv();
    this.viewer.init(env);

    // Wire viewer's outbound messages to the app: UPDATE (cell writes
    // for subscribed cells) and ERROR (protocol failures). Input reaches
    // the app only through subscribed cells (input unification).
    this.viewer.onMessage((msg) => {
      switch (msg.type) {
        case MessageType.UPDATE:
          this.recordMessage('viewer-to-app', msg, 0, 0, 0, 0);
          this.connection?.deliverUpdates(msg.updates);
          break;
        case MessageType.ERROR:
          this.recordMessage('viewer-to-app', msg, 0, 0, 0, 0);
          this.connection?.deliverError(msg);
          break;
      }
    });

    // Create SourceState-backed connection
    this.connection = new SourceConnection(this.sourceState, {
      width: this._width,
      height: this._height,
      outputMode: { type: 'headless' },
    });

    // Set up immediate flush: every mutation on the SourceState
    // is flushed synchronously through the encode→decode→viewer pipeline.
    this.setupImmediateFlush();

    // ENV promptly on connect (guaranteed but advisory, never awaited).
    this.connection.deliverEnv(env);

    // Start the app
    this.appInstance = this.app.create(this.connection);
  }

  /** Tear down. */
  stop(): void {
    this.appInstance?.destroy?.();
    this.viewer.destroy();
    this.appInstance = null;
    this.connection = null;
  }

  /** Send an input event through the pipeline. */
  sendInput(event: InputEvent): void {
    // Enter through the viewer, as a real user would: the viewer maps the
    // event onto standard cell writes, and subscribed cells emit UPDATE
    // (routed to the app by the onMessage wiring above).
    this.viewer.sendInput(event);
  }

  /** Resize the viewport. Resize is just another ENV message. */
  resize(width: number, height: number): void {
    this._width = width;
    this._height = height;
    const env = this.makeEnv();
    this.viewer.processMessage({ type: MessageType.ENV, env });
    this.connection?.deliverEnv(env);
  }

  /** Get the current render tree. */
  getTree(): RenderTree {
    return this.viewer.getTree();
  }

  /** Get the text projection. */
  getTextProjection(): string {
    return this.viewer.getTextProjection();
  }

  /** Get a screenshot from the viewer. */
  async screenshot(): Promise<ScreenshotResult> {
    return this.viewer.screenshot();
  }

  /** Get viewer metrics. */
  getViewerMetrics(): ViewerMetrics {
    return this.viewer.getMetrics();
  }

  /** Get the full message log. */
  getMessageLog(): MessageRecord[] {
    return [...this.messageLog];
  }

  /** Get aggregate harness metrics. */
  getHarnessMetrics(): HarnessMetrics {
    const appToViewer = this.messageLog.filter((m) => m.direction === 'app-to-viewer');
    const totalBytes = appToViewer.reduce((sum, m) => sum + m.rawBytes, 0);
    const totalEncodeTime = appToViewer.reduce((sum, m) => sum + m.encodeTimeMs, 0);
    const totalDecodeTime = appToViewer.reduce((sum, m) => sum + m.decodeTimeMs, 0);
    const totalProcessTime = appToViewer.reduce((sum, m) => sum + m.processTimeMs, 0);

    const byType = new Map<MessageType, { count: number; bytes: number }>();
    for (const m of appToViewer) {
      const entry = byType.get(m.type) ?? { count: 0, bytes: 0 };
      entry.count++;
      entry.bytes += m.rawBytes;
      byType.set(m.type, entry);
    }

    return {
      totalMessages: this.messageLog.length,
      appToViewerMessages: appToViewer.length,
      totalWireBytes: totalBytes,
      totalEncodeTimeMs: totalEncodeTime,
      totalDecodeTimeMs: totalDecodeTime,
      totalProcessTimeMs: totalProcessTime,
      messagesByType: Object.fromEntries(byType),
      elapsedMs: performance.now() - this.startTime,
      viewerMetrics: this.viewer.getMetrics(),
      encodeTimesMs: appToViewer.map((m) => m.encodeTimeMs),
      decodeTimesMs: appToViewer.map((m) => m.decodeTimeMs),
    };
  }

  /** Clear the message log (useful between test phases). */
  clearLog(): void {
    this.messageLog = [];
  }

  get width(): number { return this._width; }
  get height(): number { return this._height; }

  // ── Internal ─────────────────────────────────────────────────

  private makeEnv(): EnvInfo {
    return {
      viewportVersion: PROTOCOL_VERSION,
      sizeUnit: 'px',
      displayWidth: this._width,
      displayHeight: this._height,
      pixelDensity: 2.0,
      gpu: false,
      colorDepth: 24,
      remote: false,
      latencyMs: 0,
    };
  }

  /**
   * Set up immediate-flush mode: intercept SourceState mutations
   * so each one is flushed synchronously through the pipeline.
   * This preserves the current synchronous test behavior.
   */
  private setupImmediateFlush(): void {
    const state = this.sourceState;

    const origSetTree = state.setTree.bind(state);
    const origPatch = state.patch.bind(state);
    const origDefineSlot = state.defineSlot.bind(state);
    const origDefineSchema = state.defineSchema.bind(state);
    const origEmitData = state.emitData.bind(state);
    const origSubscribe = state.subscribe.bind(state);
    const origUnsubscribe = state.unsubscribe.bind(state);

    const doFlush = () => {
      const messages = state.flush();
      for (const msg of messages) {
        this.pipeToViewer(msg);
      }
    };

    state.setTree = (...args) => { origSetTree(...args); doFlush(); };
    state.patch = (...args) => { origPatch(...args); doFlush(); };
    state.defineSlot = (...args) => { origDefineSlot(...args); doFlush(); };
    state.defineSchema = (...args) => { origDefineSchema(...args); doFlush(); };
    state.emitData = (...args) => { origEmitData(...args); doFlush(); };
    state.subscribe = (...args) => { origSubscribe(...args); doFlush(); };
    state.unsubscribe = (...args) => { origUnsubscribe(...args); doFlush(); };
  }

  /** Encode → measure → decode → process pipeline. */
  private pipeToViewer(msg: ProtocolMessage): void {
    // Increment sequence number for each state-mutating message
    this.seq++;

    // Encode
    const encodeStart = performance.now();
    const encoded = this.protocol.encode(msg);
    const encodeTime = performance.now() - encodeStart;

    // Measure wire bytes
    const wireBytes = encoded.length;

    // Decode
    const decodeStart = performance.now();
    const decoded = this.protocol.decode(encoded, msg.type);
    const decodeTime = performance.now() - decodeStart;

    // Process in viewer with seq for per-node/slot version tracking
    const processStart = performance.now();
    // Track bytes if the viewer supports it
    if ('trackBytes' in this.viewer && typeof (this.viewer as any).trackBytes === 'function') {
      (this.viewer as any).trackBytes(wireBytes);
    }
    this.viewer.processMessage(decoded, this.seq);
    const processTime = performance.now() - processStart;

    // Record
    this.recordMessage('app-to-viewer', msg, wireBytes, encodeTime, decodeTime, processTime);
  }

  private recordMessage(
    direction: 'app-to-viewer' | 'viewer-to-app',
    message: ProtocolMessage,
    rawBytes: number,
    encodeTimeMs: number,
    decodeTimeMs: number,
    processTimeMs: number,
  ): void {
    this.messageLog.push({
      timestamp: performance.now() - this.startTime,
      direction,
      type: message.type,
      rawBytes,
      encodeTimeMs,
      decodeTimeMs,
      processTimeMs,
      message,
    });
  }
}

export interface HarnessMetrics {
  totalMessages: number;
  appToViewerMessages: number;
  totalWireBytes: number;
  totalEncodeTimeMs: number;
  totalDecodeTimeMs: number;
  totalProcessTimeMs: number;
  messagesByType: Record<number, { count: number; bytes: number }>;
  elapsedMs: number;
  viewerMetrics: ViewerMetrics;
  encodeTimesMs: number[];
  decodeTimesMs: number[];
}
