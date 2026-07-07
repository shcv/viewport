/**
 * E2ESession — an app connected to a viewer over a REAL transport.
 *
 * The test harness (src/harness/harness.ts) wires app → viewer with a
 * direct `processMessage()` call: nothing is serialized and input never
 * crosses a wire. This session is the opposite: it stands up a real
 * transport (a Unix socket by default), runs the source-side local-state
 * model (pending → flush → encode → send), and round-trips input back to
 * the app as encoded UPDATE frames on subscribed cells.
 *
 * It is the substrate for the vertical slice: it lets a single app
 * emission be consumed three ways off the SAME viewer state —
 *   getTextProjection()  → copy-paste / accessibility text
 *   screenshot()         → a human render
 *   click()/clickByText  → agent-driven interaction (round-trips to the app)
 *
 * Data path:
 *   app mutation → SourceState (pending) → flush() → backend.encodeFrame()
 *     → app socket → [kernel] → viewer socket → backend.decodeFrame()
 *     → viewer.processMessage()
 *
 *   viewer.sendInput() → cell writes → UPDATE message (subscribed cells)
 *     → backend.encodeFrame() → viewer socket → [kernel] → app socket
 *     → backend.decodeFrame() → SourceConnection.deliverUpdates()
 *     → app handler → (mutation → flush → …)
 *
 * The encoder is used only through the ProtocolBackend interface, so the
 * planned CBOR → custom-binary swap is a one-line change here.
 */

import { createDefaultRegistry } from '../transports/index.js';
import { coalesceEnv, type EnvSender } from '../viewer/env-coalesce.js';
import { createHeadlessViewer } from '../viewer/headless/index.js';
import { createTreePatchBackend } from '../protocol/variants/tree-patch/index.js';
import { SourceState } from '../source/state.js';
import { createSourceConnection, SourceConnection } from '../source/connection.js';
import { walkTree } from '../core/tree.js';
import { textOf } from '../core/text-runs.js';
import { MessageType, generateSessionId } from '../core/types.js';
import type {
  AppFactory,
  CellValue,
  ProtocolBackend,
  ViewerBackend,
  EnvInfo,
  RenderNode,
  RenderTree,
  ScreenshotResult,
} from '../core/types.js';
import type { ViewerCore, ThemeName } from '../viewer/viewer-core.js';
import type { TransportConnection } from '../core/transport-api.js';
import type { TransportRegistry } from '../core/transport-registry.js';

export interface E2EOptions {
  /** Transport URI the viewer listens on. Default: a unique Unix socket in /tmp. */
  listenUri?: string;
  width?: number;
  height?: number;
  /** Override the wire encoding (defaults to the tree-patch CBOR backend). */
  backend?: ProtocolBackend;
  /** Override the viewer (defaults to headless). */
  viewer?: ViewerBackend;
  /**
   * Coalesce ENV frames during resize bursts (leading + trailing
   * throttle window in ms). 0 disables — every resize() sends one ENV.
   */
  envCoalesceMs?: number;
}

/** Counters proving bytes actually crossed the transport. */
export interface E2ECounters {
  /** Frames the app serialized and sent (TREE/PATCH/DEFINE/SCHEMA/DATA/SUBSCRIBE). */
  appFramesSent: number;
  /** Frames the viewer received and decoded. */
  viewerFramesReceived: number;
  /** UPDATE frames (cell writes) the viewer serialized and sent to the app. */
  updateFramesSent: number;
  /** UPDATE frames the app received and decoded. */
  appUpdateFramesReceived: number;
}

export class E2ESession {
  readonly viewer: ViewerBackend;
  readonly backend: ProtocolBackend;
  readonly counters: E2ECounters = {
    appFramesSent: 0,
    viewerFramesReceived: 0,
    updateFramesSent: 0,
    appUpdateFramesReceived: 0,
  };

  private registry: TransportRegistry = createDefaultRegistry();
  private state = new SourceState();
  private conn!: SourceConnection;
  private appSocket!: TransportConnection;
  private viewerSocket!: TransportConnection;

  private readonly appSession = generateSessionId();
  private readonly viewerSession = generateSessionId();
  private appSeq = 0n;
  private viewerSeq = 0n;

  private readonly listenUri: string;
  private width: number;
  private height: number;
  private started = false;
  private envSender: EnvSender | null = null;

  constructor(private readonly app: AppFactory, opts: E2EOptions = {}) {
    this.viewer = opts.viewer ?? createHeadlessViewer();
    this.backend = opts.backend ?? createTreePatchBackend();
    this.width = opts.width ?? 800;
    this.height = opts.height ?? 600;
    this.listenUri =
      opts.listenUri ??
      `unix:///tmp/vp-slice-${process.pid}-${Date.now().toString(36)}-${Math.floor(
        Math.random() * 1e6,
      ).toString(36)}.sock`;
    if (opts.envCoalesceMs && opts.envCoalesceMs > 0) {
      this.envSender = coalesceEnv((env) => this.sendEnvFrame(env), opts.envCoalesceMs);
    }
  }

  /** Stand up the transport, connect the app, and render the initial tree. */
  async start(): Promise<void> {
    if (this.started) throw new Error('E2ESession already started');

    this.viewer.init(this.makeEnv());

    // Viewer listens; capture the first accepted connection.
    const accepted = new Promise<TransportConnection>((resolve) => {
      this.registry.onConnection((c) => resolve(c));
    });
    const listenResult = await this.registry.listen(this.listenUri);

    // App connects over the real socket.
    this.appSocket = await this.registry.connect(listenResult.viewportUri);
    this.viewerSocket = await accepted;

    // Viewer inbound: decode app frames → processMessage (with wire seq for staleness).
    this.viewerSocket.onMessage((bytes) => {
      this.counters.viewerFramesReceived++;
      const { header, message } = this.backend.decodeFrame(bytes);
      this.viewer.processMessage(message, header.seq);
    });

    // Viewer outbound: UPDATE (cell writes) / ERROR → encode → app.
    this.viewer.onMessage((msg) => {
      if (msg.type === MessageType.UPDATE || msg.type === MessageType.ERROR) {
        const frame = this.backend.encodeFrame(msg, this.viewerSession, this.viewerSeq++);
        if (msg.type === MessageType.UPDATE) this.counters.updateFramesSent++;
        this.viewerSocket.send(frame);
      }
    });

    // App side: source connection + inbound message handling.
    this.conn = createSourceConnection(this.state, {
      width: this.width,
      height: this.height,
      outputMode: {
        type: 'viewer',
        transport: { scheme: 'unix', uri: this.listenUri, features: [], version: 2 },
      },
    });
    this.appSocket.onMessage((bytes) => {
      const { message } = this.backend.decodeFrame(bytes);
      switch (message.type) {
        case MessageType.UPDATE:
          this.counters.appUpdateFramesReceived++;
          this.conn.deliverUpdates(message.updates);
          break;
        case MessageType.ERROR:
          this.conn.deliverError(message);
          break;
        case MessageType.ENV:
          this.conn.deliverEnv(message.env);
          break;
        default:
          return;
      }
      // The handler may have mutated pending state; push it to the viewer.
      this.pump();
    });

    // Optimistic startup: the app renders immediately from its env hints;
    // the viewer sends ENV promptly on connect (guaranteed but advisory,
    // never awaited).
    this.sendEnv();
    this.app.create(this.conn);
    this.pump();
    await this.settle();
    this.started = true;
  }

  /**
   * Resize the viewer. ENV is a continuous advisory signal: resize is
   * just another ENV message to the app.
   */
  async resize(width: number, height: number): Promise<void> {
    this.width = width;
    this.height = height;
    // Update the viewer's own env without resetting its tree (init()
    // would wipe render state), then notify the app.
    this.viewer.processMessage({ type: MessageType.ENV, env: this.makeEnv() });
    this.sendEnv();
    await this.settle();
  }

  private makeEnv(): EnvInfo {
    return {
      viewportVersion: 2,
      sizeUnit: 'px',
      displayWidth: this.width,
      displayHeight: this.height,
      pixelDensity: 1,
      gpu: false,
      colorDepth: 24,
      remote: false,
      latencyMs: 0,
    };
  }

  /** Viewer → app ENV (on connect and on every change; coalesced when configured). */
  private sendEnv(): void {
    const env = this.makeEnv();
    if (this.envSender) {
      this.envSender(env);
    } else {
      this.sendEnvFrame(env);
    }
  }

  private sendEnvFrame(env: EnvInfo): void {
    const frame = this.backend.encodeFrame(
      { type: MessageType.ENV, env },
      this.viewerSession,
      this.viewerSeq++,
    );
    this.viewerSocket.send(frame);
  }

  /** Flush pending source state and send each message as an encoded frame. */
  private pump(): void {
    const messages = this.state.flush();
    for (const msg of messages) {
      const frame = this.backend.encodeFrame(msg, this.appSession, this.appSeq++);
      this.counters.appFramesSent++;
      this.appSocket.send(frame);
    }
  }

  // ── Consumption 1 & 2: read the viewer's rendered state ───────────

  getTextProjection(): string {
    return this.viewer.getTextProjection();
  }

  getTree(): RenderTree {
    return this.viewer.getTree();
  }

  screenshot(): Promise<ScreenshotResult> {
    return this.viewer.screenshot();
  }

  // ── Viewer-side user actions (local substitutions, never wire traffic) ──

  /**
   * The viewer's slot/cell core (themes, overrides, preferences), when
   * the viewer implementation exposes one.
   */
  get core(): ViewerCore | null {
    return (this.viewer as { core?: ViewerCore }).core ?? null;
  }

  /** Switch the viewer theme (a local re-resolve + re-render). */
  setTheme(name: ThemeName): void {
    this.core?.setTheme(name);
  }

  /** Per-slot user override, at the user's own risk; null clears. */
  setUserOverride(slot: number, value: CellValue | null): void {
    this.core?.setUserOverride(slot, value);
  }

  /** Change a viewer preference (subscribed apps are notified). */
  async setPreference(slot: number, value: unknown): Promise<void> {
    this.core?.setPreference(slot, value);
    await this.settle();
  }

  // ── Consumption 3: drive the viewer (round-trips to the app) ──────

  /** Inject a click at a node id, as a human or agent would. */
  async click(target: number): Promise<void> {
    this.viewer.sendInput({ kind: 'click', target, button: 0 });
    await this.settle();
  }

  /** Move pointer hover to a node (viewer-set state; local + cell write). */
  async hover(target: number | null): Promise<void> {
    this.viewer.sendInput({ kind: 'hover', target: target ?? undefined });
    await this.settle();
  }

  /** Focus a node (viewer-set state; local + cell write). */
  async focus(target: number): Promise<void> {
    this.viewer.sendInput({ kind: 'focus', target });
    await this.settle();
  }

  /** Commit text into an input node (maps to the text-commit cell). */
  async type(target: number, text: string): Promise<void> {
    this.viewer.sendInput({ kind: 'value_change', target, value: text });
    await this.settle();
  }

  /**
   * Locate a clickable element by its visible text and click it.
   * Returns the resolved clickable node id. This is the "agent finds a
   * commit by name and selects it" path.
   */
  async clickByText(substr: string): Promise<number> {
    const target = this.clickableTargetForText(substr);
    if (target == null) {
      throw new Error(`No clickable element containing text: ${JSON.stringify(substr)}`);
    }
    await this.click(target);
    return target;
  }

  /** Poll the viewer's text projection until `text` appears or timeout. */
  async waitForText(text: string, timeoutMs = 2000): Promise<void> {
    const deadline = Date.now() + timeoutMs;
    while (Date.now() < deadline) {
      if (this.viewer.getTextProjection().includes(text)) return;
      await delay(5);
    }
    throw new Error(
      `Timed out after ${timeoutMs}ms waiting for text: ${JSON.stringify(text)}\n` +
        `Current projection:\n${this.viewer.getTextProjection().slice(0, 800)}`,
    );
  }

  async close(): Promise<void> {
    this.envSender?.cancel();
    try {
      this.appSocket?.close();
      this.viewerSocket?.close();
    } catch {
      /* ignore */
    }
    await this.registry.closeAll();
    this.viewer.destroy();
  }

  // ── Internal ──────────────────────────────────────────────────────

  /** Find the nearest clickable ancestor of a node whose content matches. */
  private clickableTargetForText(substr: string): number | null {
    const tree = this.viewer.getTree();
    if (!tree.root) return null;

    const parents = new Map<number, RenderNode>();
    let match: number | null = null;

    walkTree(tree.root, (node: RenderNode) => {
      for (const child of node.children) parents.set(child.id, node);
      if (match != null) return;
      const content = textOf(node.props);
      if (content.includes(substr)) {
        let cur: RenderNode | undefined = node;
        while (cur) {
          if (cur.props.interactive === 'clickable') {
            match = cur.id;
            return;
          }
          cur = parents.get(cur.id);
        }
      }
    });

    return match;
  }

  /** Yield to the event loop so socket frames can be delivered/processed. */
  private settle(ms = 20): Promise<void> {
    return delay(ms);
  }
}

function delay(ms: number): Promise<void> {
  return new Promise((resolve) => setTimeout(resolve, ms));
}
