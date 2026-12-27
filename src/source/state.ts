/**
 * SourceState — local state store for the source (app) side.
 *
 * App mutations (setTree, patch, defineSlot, etc.) accumulate in a
 * pending buffer. Multiple rapid updates may overwrite each other in
 * the pending state before being sent — this is the coalescing behavior.
 *
 * On flush(), pending operations are bundled into protocol messages,
 * and the published state is updated to reflect what has been sent.
 *
 * The published state tracks what the viewer has been told. It mirrors
 * the viewer's received state (they converge as messages are delivered).
 *
 *   app mutations → pending (coalesced)
 *   flush()       → bundle messages → transport sends → update published
 *
 * Coalescing rules (correctness over compression):
 *   - Patches are an ordered list. A pure `set` op merges into the most
 *     recent op for the same target only when that op is itself a pure
 *     `set`; structural ops (insert/remove/move/replace/remove-node) are
 *     never merged and never reordered — including across targets.
 *   - setTree() clears patches issued *before* it (obsoleted by the full
 *     tree); patches issued *after* it in the same pending window are
 *     preserved and flushed after the TREE message.
 */

import type {
  ProtocolMessage,
  VNode,
  PatchOp,
  SlotValue,
  Subscription,
} from '../core/types.js';
import { dataSchema, encodeRow, type DataField, type DataSchema, type Row } from '../core/data.js';
import { MessageType } from '../core/types.js';

/** A snapshot of what has been published (sent to the viewer). */
export interface PublishedSnapshot {
  /** The last full tree sent, if any. */
  tree: VNode | null;
  /** Current slot values. */
  slots: Map<number, SlotValue>;
  /** Current schema definitions. */
  schemas: Map<number, DataSchema>;
  /** Sequence number of the last flush. */
  seq: bigint;
}

/** Pending operations accumulated since last flush. */
interface PendingOps {
  /** If set, a full tree replacement is pending. */
  tree: VNode | null;
  /** Ordered patch ops (see coalescing rules above). */
  patches: PatchOp[];
  /** Pending slot definitions, keyed by slot ID (last-write-wins). */
  slots: Map<number, SlotValue>;
  /** Pending schema definitions, keyed by slot ID (last-write-wins). */
  schemas: Map<number, DataSchema>;
  /** Pending data rows (not coalesced — order matters). */
  /** The records of each slot, in the order that slots first had one. */
  records: Map<number, Uint8Array[]>;
  /** Pending cell subscriptions (last-write-wins per slot). */
  subscriptions: Map<number, Subscription>;
  /** Pending unsubscribes. */
  unsubscribes: Set<number>;
  /** Whether there are any pending changes at all. */
  dirty: boolean;
}

function createPending(): PendingOps {
  return {
    tree: null,
    patches: [],
    slots: new Map(),
    schemas: new Map(),
    records: new Map(),
    subscriptions: new Map(),
    unsubscribes: new Set(),
    dirty: false,
  };
}

function isPureSet(op: PatchOp): boolean {
  return (
    op.set !== undefined &&
    !op.childrenInsert &&
    !op.childrenRemove &&
    !op.childrenMove &&
    !op.remove &&
    !op.replace
  );
}

/**
 * SourceState manages pending and published state for the app side.
 */
export class SourceState {
  private published: PublishedSnapshot = {
    tree: null,
    slots: new Map(),
    schemas: new Map(),
    seq: 0n,
  };
  private pending: PendingOps = createPending();

  /**
   * Set the full tree. Patches issued before this call are obsoleted by
   * the full tree and dropped; patches issued after it are kept.
   */
  setTree(root: VNode): void {
    this.pending.tree = root;
    this.pending.patches = [];
    this.pending.dirty = true;
  }

  /**
   * Apply patch operations. Pure `set` ops merge into the most recent
   * pending op for the same target when that op is also a pure `set`
   * (last-write-wins per property). Structural ops are appended in order
   * and never coalesced.
   */
  patch(ops: PatchOp[]): void {
    for (const op of ops) {
      // A pure set merges into the most recent op for the same target,
      // but only when that op is itself a pure set — merging past a
      // structural op would reorder effects on the node.
      let mergeable: PatchOp | undefined;
      if (isPureSet(op)) {
        for (let i = this.pending.patches.length - 1; i >= 0; i--) {
          if (this.pending.patches[i].target === op.target) {
            mergeable = this.pending.patches[i];
            break;
          }
        }
      }
      if (mergeable && isPureSet(mergeable)) {
        mergeable.set = { ...mergeable.set, ...op.set };
      } else {
        this.pending.patches.push({ ...op });
      }
    }
    this.pending.dirty = true;
  }

  /** Define a slot (last-write-wins for same slot ID). */
  defineSlot(slot: number, value: SlotValue): void {
    this.pending.slots.set(slot, value);
    this.pending.dirty = true;
  }

  /** Say what the rows of a slot are like. It starts again without rows. */
  defineSchema(slot: number, schema: DataSchema | readonly DataField[]): void {
    this.pending.schemas.set(slot, 'artifact' in schema ? schema : dataSchema(schema));
    this.pending.records.delete(slot);
    this.pending.dirty = true;
  }

  /** Add a row. It is encoded now, by the schema of now. */
  emitData(slot: number, row: Row | Uint8Array): void {
    const schema = this.pending.schemas.get(slot) ?? this.published.schemas.get(slot);
    if (!schema) throw new Error(`no schema in slot ${slot}`);
    const record = row instanceof Uint8Array ? row : encodeRow(schema, row);
    const all = this.pending.records.get(slot);
    if (all) all.push(record);
    else this.pending.records.set(slot, [record]);
    this.pending.dirty = true;
  }

  /** Subscribe to viewer-owned cells. */
  subscribe(subs: Subscription[]): void {
    for (const sub of subs) {
      this.pending.subscriptions.set(sub.slot, sub);
      this.pending.unsubscribes.delete(sub.slot);
    }
    this.pending.dirty = true;
  }

  /** Unsubscribe from viewer-owned cells. */
  unsubscribe(slots: number[]): void {
    for (const slot of slots) {
      this.pending.unsubscribes.add(slot);
      this.pending.subscriptions.delete(slot);
    }
    this.pending.dirty = true;
  }

  /**
   * Flush: bundle all pending operations into protocol messages,
   * update published state, and return the messages for the transport
   * to send.
   *
   * Returns an empty array if nothing is pending.
   */
  flush(): ProtocolMessage[] {
    if (!this.pending.dirty) return [];

    const messages: ProtocolMessage[] = [];

    // Slot definitions first (viewer may need them before tree/patches)
    for (const [slot, value] of this.pending.slots) {
      messages.push({ type: MessageType.DEFINE, slot, value });
      this.published.slots.set(slot, value);
    }

    // Schema definitions
    for (const [slot, schema] of this.pending.schemas) {
      messages.push({ type: MessageType.SCHEMA, slot, schema: schema.artifact });
      this.published.schemas.set(slot, schema);
    }

    // Subscriptions (before tree: input on the first frame must not race
    // an unsent subscription)
    if (this.pending.subscriptions.size > 0 || this.pending.unsubscribes.size > 0) {
      messages.push({
        type: MessageType.SUBSCRIBE,
        subscriptions: Array.from(this.pending.subscriptions.values()),
        ...(this.pending.unsubscribes.size > 0
          ? { unsubscribe: Array.from(this.pending.unsubscribes) }
          : {}),
      });
    }

    // Full tree, then any patches issued after it in this window
    if (this.pending.tree !== null) {
      messages.push({ type: MessageType.TREE, root: this.pending.tree });
      this.published.tree = this.pending.tree;
    }
    if (this.pending.patches.length > 0) {
      messages.push({ type: MessageType.PATCH, ops: this.pending.patches });
    }

    // The rows of each slot go together
    for (const [schema, records] of this.pending.records) {
      messages.push({ type: MessageType.DATA, schema, records });
    }

    // Reset pending
    this.pending = createPending();
    this.published.seq++;

    return messages;
  }

  /** Check if there are pending changes to flush. */
  hasPending(): boolean {
    return this.pending.dirty;
  }

  /** Get the published state snapshot. */
  getPublished(): Readonly<PublishedSnapshot> {
    return this.published;
  }

  /** Get the current sequence number. */
  get seq(): bigint {
    return this.published.seq;
  }

  /** Reset all state. */
  reset(): void {
    this.published = {
      tree: null,
      slots: new Map(),
      schemas: new Map(),
      seq: 0n,
    };
    this.pending = createPending();
  }
}
