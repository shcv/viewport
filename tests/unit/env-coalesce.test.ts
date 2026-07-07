/**
 * ENV coalescing tests: leading + trailing throttle over resize bursts.
 */

import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { coalesceEnv } from '../../src/viewer/env-coalesce.js';
import type { EnvInfo } from '../../src/core/types.js';

function env(width: number): EnvInfo {
  return {
    viewportVersion: 2,
    sizeUnit: 'px',
    displayWidth: width,
    displayHeight: 600,
    pixelDensity: 1,
    gpu: false,
    colorDepth: 24,
    remote: false,
    latencyMs: 0,
  };
}

describe('coalesceEnv', () => {
  beforeEach(() => vi.useFakeTimers());
  afterEach(() => vi.useRealTimers());

  it('sends the first ENV immediately', () => {
    const sent: number[] = [];
    const sender = coalesceEnv((e) => sent.push(e.displayWidth), 50);
    sender(env(100));
    expect(sent).toEqual([100]);
  });

  it('collapses a burst to leading + latest trailing', () => {
    const sent: number[] = [];
    const sender = coalesceEnv((e) => sent.push(e.displayWidth), 50);
    for (const w of [100, 110, 120, 130, 140]) sender(env(w));
    expect(sent).toEqual([100]);
    vi.advanceTimersByTime(50);
    expect(sent).toEqual([100, 140]);
  });

  it('a send after the window is immediate again', () => {
    const sent: number[] = [];
    const sender = coalesceEnv((e) => sent.push(e.displayWidth), 50);
    sender(env(100));
    vi.advanceTimersByTime(120);
    sender(env(200));
    expect(sent).toEqual([100, 200]);
  });

  it('flush delivers the pending trailing value early', () => {
    const sent: number[] = [];
    const sender = coalesceEnv((e) => sent.push(e.displayWidth), 50);
    sender(env(100));
    sender(env(150));
    sender.flush();
    expect(sent).toEqual([100, 150]);
  });

  it('cancel drops the pending trailing value', () => {
    const sent: number[] = [];
    const sender = coalesceEnv((e) => sent.push(e.displayWidth), 50);
    sender(env(100));
    sender(env(150));
    sender.cancel();
    vi.advanceTimersByTime(200);
    expect(sent).toEqual([100]);
  });
});
