/**
 * AppConnection implementation backed by SourceState.
 *
 * This bridges the AppConnection interface (what apps code against)
 * to the SourceState (pending/published local state model). Apps
 * call setTree(), patch(), etc. and the mutations accumulate in the
 * SourceState's pending buffer until flushed.
 */

import type {
  AppConnection,
  CellUpdate,
  EnvInfo,
  VNode,
  PatchOp,
  SlotValue,
  OutputMode,
  Subscription,
} from '../core/types.js';
import type { DataField, DataSchema, Row } from '../core/data.js';
import { SourceState } from './state.js';

/**
 * Create an AppConnection backed by a SourceState.
 *
 * The connection delegates all mutations to the SourceState's pending
 * buffer. Flushing is controlled externally (by the harness, transport,
 * or a flush helper).
 */
export function createSourceConnection(
  state: SourceState,
  options?: {
    width?: number;
    height?: number;
    outputMode?: OutputMode;
  },
): SourceConnection {
  return new SourceConnection(state, options);
}

export class SourceConnection implements AppConnection {
  private resizeHandlers: Array<(width: number, height: number) => void> = [];
  private cellUpdateHandlers: Array<(update: CellUpdate) => void> = [];
  /**
   * Updates that arrived before any handler was registered. With a
   * synchronous transport (the harness) the viewer's answer to a
   * SUBSCRIBE lands while the app's setup() is still running — before
   * onCellUpdate(). Buffer and replay so the elicitation isn't lost.
   */
  private pendingUpdates: CellUpdate[] = [];
  private errorHandlers: Array<(error: { code: string; message: string; slot?: number }) => void> = [];
  private envHandlers: Array<(env: EnvInfo) => void> = [];
  private _env: EnvInfo | null = null;
  private _width: number;
  private _height: number;
  readonly outputMode: OutputMode;
  readonly state: SourceState;

  constructor(
    state: SourceState,
    options?: {
      width?: number;
      height?: number;
      outputMode?: OutputMode;
    },
  ) {
    this.state = state;
    this._width = options?.width ?? 800;
    this._height = options?.height ?? 600;
    this.outputMode = options?.outputMode ?? { type: 'headless' };
  }

  get width(): number { return this._width; }
  get height(): number { return this._height; }

  setTree(root: VNode): void {
    this.state.setTree(root);
  }

  patch(ops: PatchOp[]): void {
    this.state.patch(ops);
  }

  defineSlot(slot: number, value: SlotValue): void {
    this.state.defineSlot(slot, value);
  }

  defineSchema(slot: number, schema: DataSchema | readonly DataField[]): void {
    this.state.defineSchema(slot, schema);
  }

  emitData(slot: number, row: Row | Uint8Array): void {
    this.state.emitData(slot, row);
  }

  onResize(handler: (width: number, height: number) => void): void {
    this.resizeHandlers.push(handler);
  }

  subscribe(cells: Array<number | Subscription>): void {
    this.state.subscribe(
      cells.map((c) => (typeof c === 'number' ? { slot: c } : c)),
    );
  }

  onCellUpdate(handler: (update: CellUpdate) => void): void {
    this.cellUpdateHandlers.push(handler);
    if (this.pendingUpdates.length > 0) {
      const buffered = this.pendingUpdates;
      this.pendingUpdates = [];
      for (const update of buffered) handler(update);
    }
  }

  onError(handler: (error: { code: string; message: string; slot?: number }) => void): void {
    this.errorHandlers.push(handler);
  }

  onEnv(handler: (env: EnvInfo) => void): void {
    this.envHandlers.push(handler);
  }

  get env(): EnvInfo | null {
    return this._env;
  }

  /** Deliver UPDATE cell writes from the viewer to the app's handlers. */
  deliverUpdates(updates: CellUpdate[]): void {
    if (this.cellUpdateHandlers.length === 0) {
      this.pendingUpdates.push(...updates);
      return;
    }
    for (const update of updates) {
      for (const handler of this.cellUpdateHandlers) {
        handler(update);
      }
    }
  }

  /** Deliver an ERROR from the viewer to the app's handlers. */
  deliverError(error: { code: string; message: string; slot?: number }): void {
    for (const handler of this.errorHandlers) {
      handler(error);
    }
  }

  /**
   * Deliver an ENV message. ENV is the continuous advisory signal: it
   * updates the connection's dimensions and fires both env and resize
   * handlers (resize is just another ENV).
   */
  deliverEnv(env: EnvInfo): void {
    this._env = env;
    const resized = env.displayWidth !== this._width || env.displayHeight !== this._height;
    this._width = env.displayWidth;
    this._height = env.displayHeight;
    for (const handler of this.envHandlers) {
      handler(env);
    }
    if (resized) {
      for (const handler of this.resizeHandlers) {
        handler(env.displayWidth, env.displayHeight);
      }
    }
  }
}
