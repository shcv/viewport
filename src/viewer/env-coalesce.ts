/**
 * ENV coalescing — the viewer-side rate policy for the continuous
 * advisory signal (design-decisions.md → "ENV size reporting": ENV is
 * coalesced during resize).
 *
 * Leading + trailing throttle: the first ENV in a burst is sent
 * immediately (apps adapt with no added latency); further changes
 * within the window collapse to the latest value, delivered once at
 * the window's end. A resize drag therefore costs two ENV frames —
 * one at the start, one settling at the end — instead of one per
 * motion event.
 */

import type { EnvInfo } from '../core/types.js';

export interface EnvSender {
  (env: EnvInfo): void;
  /** Deliver any pending trailing ENV now (e.g. before shutdown). */
  flush(): void;
  /** Drop any pending trailing ENV and cancel the timer. */
  cancel(): void;
}

export function coalesceEnv(send: (env: EnvInfo) => void, windowMs = 50): EnvSender {
  let timer: ReturnType<typeof setTimeout> | null = null;
  let pending: EnvInfo | null = null;

  const fire = () => {
    timer = null;
    if (pending !== null) {
      const env = pending;
      pending = null;
      send(env);
      // The trailing send opens a new cooldown window.
      timer = setTimeout(fire, windowMs);
    }
  };

  const sender = ((env: EnvInfo) => {
    if (timer === null) {
      send(env);
      timer = setTimeout(fire, windowMs);
    } else {
      pending = env;
    }
  }) as EnvSender;

  sender.flush = () => {
    if (timer !== null) {
      clearTimeout(timer);
      timer = null;
    }
    if (pending !== null) {
      const env = pending;
      pending = null;
      send(env);
    }
  };

  sender.cancel = () => {
    if (timer !== null) {
      clearTimeout(timer);
      timer = null;
    }
    pending = null;
  };

  return sender;
}
