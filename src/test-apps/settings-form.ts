/**
 * settings-form — a form app built entirely on the cell event model.
 *
 * This demo deliberately registers NO legacy onInput handler: every
 * interaction arrives as a cell UPDATE (the settled event model — cell
 * updates are the only event primitive):
 *
 *   - SUBSCRIBE to click / text-commit / focused-node input cells.
 *   - Preference elicitation: subscribing to the color-scheme preference
 *     cell IS the request; the viewer answers under user policy and keeps
 *     the app current on changes. The app acts on it (content change),
 *     proving preferences are app-elicited, never ambient.
 *   - The `invalid` app-set state drives the error token through the same
 *     compound-value mechanism as hover/focus — no ad hoc error prop.
 */

import { defineApp } from '../app-sdk/app.js';
import {
  column,
  text,
  input,
  separator,
  clickable,
  heading,
} from '../app-sdk/components.js';
import { InputCell, PreferenceCell, TokenSlot } from '../core/slots.js';
import type { AppFactory, CellValue } from '../core/types.js';

// ── Stable IDs ─────────────────────────────────────────────────────

const ROOT = 1;
const TITLE = 2;
const RULE = 3;
const SCHEME_NOTE = 4;
const NAME_LABEL = 10;
const NAME_INPUT = 11;
const EMAIL_LABEL = 12;
const EMAIL_INPUT = 13;
const EMAIL_HINT = 14;
const SAVE_BUTTON = 20;
const SAVE_LABEL = 21;
const RESULT = 22;
const FOCUS_NOTE = 23;

// ── App slots ──────────────────────────────────────────────────────

// Field-label color: error token when the field is invalid, otherwise
// secondary text — one compound cell, no per-field error props.
const SLOT_FIELD_LABEL = 310;
const SLOT_BUTTON_BG = 311;

const APP_SLOTS: Record<number, CellValue> = {
  [SLOT_FIELD_LABEL]: {
    states: {
      invalid: ['ref', TokenSlot.ERROR],
      focus: ['ref', TokenSlot.ACCENT],
      default: ['ref', TokenSlot.TEXT_SECONDARY],
    },
  },
  [SLOT_BUTTON_BG]: {
    states: {
      pressed: ['darken', ['ref', TokenSlot.ACCENT], 0.2],
      hover: ['lighten', ['ref', TokenSlot.ACCENT], 0.1],
      default: ['ref', TokenSlot.ACCENT],
    },
  },
};

const EMAIL_RE = /^[^@\s]+@[^@\s]+\.[^@\s]+$/;

// ── App ────────────────────────────────────────────────────────────

export const settingsFormApp: AppFactory = defineApp({
  name: 'settings-form',
  description: 'Cell-driven form: input cells, preference elicitation, invalid state',
  setup(conn) {
    const fields = { name: '', email: '' };
    let scheme = 'unknown';

    for (const [slot, value] of Object.entries(APP_SLOTS)) {
      conn.defineSlot(Number(slot), { kind: 'cell', value });
    }

    conn.setTree(
      column({ id: ROOT, padding: 1, gap: 1, background: TokenSlot.SURFACE }, [
        heading('Settings', TITLE),
        separator(RULE),
        text({ id: SCHEME_NOTE, content: 'Appearance: (asking viewer…)', color: TokenSlot.TEXT_SECONDARY }),
        text({ id: NAME_LABEL, content: 'Display name', color: SLOT_FIELD_LABEL }),
        input({ id: NAME_INPUT, placeholder: 'e.g. Sam' }),
        text({ id: EMAIL_LABEL, content: 'Email', color: SLOT_FIELD_LABEL }),
        input({ id: EMAIL_INPUT, placeholder: 'you@example.org' }),
        text({ id: EMAIL_HINT, content: '', color: TokenSlot.ERROR }),
        clickable({ id: SAVE_BUTTON, background: SLOT_BUTTON_BG, padding: [0, 1] }, [
          text({ id: SAVE_LABEL, content: 'Save', color: TokenSlot.TEXT_ON_ACCENT }),
        ]),
        text({ id: RESULT, content: '', color: TokenSlot.SUCCESS }),
        text({ id: FOCUS_NOTE, content: '', color: TokenSlot.TEXT_SECONDARY }),
      ]),
    );

    // Elicit the color scheme and subscribe to the input cells the form
    // actually uses — nothing else ever reaches this app.
    conn.subscribe?.([
      PreferenceCell.COLOR_SCHEME,
      InputCell.CLICK,
      InputCell.TEXT_COMMIT,
      InputCell.FOCUSED_NODE,
    ]);

    const save = () => {
      const emailOk = EMAIL_RE.test(fields.email);
      conn.patch([
        // `invalid` is an app-set state: the compound label cell maps it
        // to the error token viewer-side.
        { target: EMAIL_LABEL, set: { states: emailOk ? [] : ['invalid'] } },
        { target: EMAIL_HINT, set: { content: emailOk ? '' : 'Enter a valid email address' } },
        {
          target: RESULT,
          set: {
            content: emailOk ? `Saved ${fields.name || 'anonymous'} <${fields.email}>` : '',
          },
        },
      ]);
    };

    conn.onCellUpdate?.((update) => {
      switch (update.slot) {
        case PreferenceCell.COLOR_SCHEME: {
          scheme = (update.value as { value: string }).value;
          // Acting on the preference: a content/structure decision by the
          // app (theming itself already happened viewer-side).
          conn.patch([
            { target: SCHEME_NOTE, set: { content: `Appearance: ${scheme}` } },
          ]);
          break;
        }

        case InputCell.TEXT_COMMIT: {
          const { target, text: committed } = update.value as { target: number; text: string };
          if (target === NAME_INPUT) fields.name = committed;
          if (target === EMAIL_INPUT) fields.email = committed;
          conn.patch([{ target, set: { value: committed } }]);
          break;
        }

        case InputCell.CLICK: {
          const { target } = update.value as { target: number };
          if (target === SAVE_BUTTON) save();
          break;
        }

        case InputCell.FOCUSED_NODE: {
          const { target } = update.value as { target: number | null };
          const name =
            target === NAME_INPUT ? 'display name' : target === EMAIL_INPUT ? 'email' : null;
          conn.patch([
            { target: FOCUS_NOTE, set: { content: name ? `Editing ${name}` : '' } },
          ]);
          break;
        }
      }
    });
  },
});
