/**
 * Pointer phases + viewer-set state tests: pressed, focus-visible,
 * input modality, and press-release click synthesis.
 */

import { describe, it, expect } from 'vitest';
import { ViewerCore } from '../../src/viewer/viewer-core.js';
import { InputCell } from '../../src/core/slots.js';
import type { ProtocolMessage, RenderNode, UpdateMessage } from '../../src/core/types.js';
import { MessageType } from '../../src/core/types.js';

function makeCore() {
  const emitted: ProtocolMessage[] = [];
  const core = new ViewerCore((msg) => emitted.push(msg));
  return { core, emitted };
}

function node(id: number): RenderNode {
  return { id, type: 'box', props: {}, children: [], version: 0n };
}

function updatesFor(emitted: ProtocolMessage[], slot: number) {
  return emitted
    .filter((m): m is UpdateMessage => m.type === MessageType.UPDATE)
    .flatMap((m) => m.updates)
    .filter((u) => u.slot === slot);
}

describe('pointer phases', () => {
  it('pointer_down sets pressed; pointer_up clears it', () => {
    const { core } = makeCore();
    core.processInputEvent({ kind: 'pointer_down', target: 5, x: 10, y: 10 });
    expect(core.statesFor(node(5))).toContain('pressed');
    core.processInputEvent({ kind: 'pointer_up', target: 5, x: 10, y: 10 });
    expect(core.statesFor(node(5))).not.toContain('pressed');
  });

  it('press released on the same node synthesizes a CLICK cell write', () => {
    const { core, emitted } = makeCore();
    core.handleSubscribe({
      type: MessageType.SUBSCRIBE,
      subscriptions: [{ slot: InputCell.CLICK }],
    });
    core.processInputEvent({ kind: 'pointer_down', target: 5, x: 10, y: 10 });
    core.processInputEvent({ kind: 'pointer_up', target: 5, x: 10, y: 10 });
    expect(updatesFor(emitted, InputCell.CLICK)).toHaveLength(1);
  });

  it('press released elsewhere does NOT click', () => {
    const { core, emitted } = makeCore();
    core.handleSubscribe({
      type: MessageType.SUBSCRIBE,
      subscriptions: [{ slot: InputCell.CLICK }],
    });
    core.processInputEvent({ kind: 'pointer_down', target: 5, x: 10, y: 10 });
    core.processInputEvent({ kind: 'pointer_up', target: 9, x: 200, y: 200 });
    expect(updatesFor(emitted, InputCell.CLICK)).toHaveLength(0);
    expect(core.statesFor(node(5))).not.toContain('pressed');
  });
});

describe('focus-visible + input modality', () => {
  it('keyboard-modality focus gains focus-visible', () => {
    const { core } = makeCore();
    core.processInputEvent({ kind: 'key', key: 'Tab' });
    core.processInputEvent({ kind: 'focus', target: 5 });
    expect(core.statesFor(node(5))).toContain('focus');
    expect(core.statesFor(node(5))).toContain('focus-visible');
  });

  it('pointer-modality focus does not gain focus-visible', () => {
    const { core } = makeCore();
    core.processInputEvent({ kind: 'click', target: 5 });
    core.processInputEvent({ kind: 'focus', target: 5 });
    expect(core.statesFor(node(5))).toContain('focus');
    expect(core.statesFor(node(5))).not.toContain('focus-visible');
  });

  it('blur clears both focus and focus-visible', () => {
    const { core } = makeCore();
    core.processInputEvent({ kind: 'key', key: 'Tab' });
    core.processInputEvent({ kind: 'focus', target: 5 });
    core.processInputEvent({ kind: 'blur' });
    expect(core.statesFor(node(5))).toEqual([]);
  });

  it('modality changes write the INPUT_MODALITY cell for subscribers', () => {
    const { core, emitted } = makeCore();
    core.handleSubscribe({
      type: MessageType.SUBSCRIBE,
      subscriptions: [{ slot: InputCell.INPUT_MODALITY }],
    });
    core.processInputEvent({ kind: 'click', target: 5 }); // → pointer
    core.processInputEvent({ kind: 'key', key: 'a' }); // → keyboard
    core.processInputEvent({ kind: 'key', key: 'b' }); // no change
    const writes = updatesFor(emitted, InputCell.INPUT_MODALITY);
    expect(writes.map((u) => (u.value as { modality: string }).modality)).toEqual([
      'pointer',
      'keyboard',
    ]);
  });

  it('KEY cell carries the event phase', () => {
    const { core, emitted } = makeCore();
    core.handleSubscribe({
      type: MessageType.SUBSCRIBE,
      subscriptions: [{ slot: InputCell.KEY }],
    });
    core.processInputEvent({ kind: 'key', key: 'a', phase: 'release' });
    const writes = updatesFor(emitted, InputCell.KEY);
    expect((writes[0].value as { phase: string }).phase).toBe('release');
  });
});
