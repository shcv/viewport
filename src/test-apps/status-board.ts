/**
 * status-board — a chrome-heavy service-status dashboard.
 *
 * This demo app pressure-tests the presentation-authority drafts exactly
 * where they are weakest:
 *
 *   - Every color goes through standard tokens (slots 0–11): the app
 *     never writes a literal color. Theme switches and per-slot user
 *     overrides re-skin it with zero wire traffic.
 *   - The status quartet (error/warning/success/info) drives per-service
 *     badges as a group.
 *   - Compound (state-keyed) slot values style the service rows:
 *     `current` (app-set) and `hover` (viewer-set) resolve viewer-side.
 *   - An app-derived palette (slots 300+) is built from expression cells
 *     over the standard tokens — the "app theme derived from the platform
 *     theme" composition case.
 *   - Persistent chrome (sidebar) vs content styling comes from app
 *     cells, probing the contested region-scoped-namespace question.
 *
 * Protocol features: DEFINE (cells, compounds), TREE, PATCH(set: states),
 * INPUT(click) via the legacy path.
 */

import { defineApp } from '../app-sdk/app.js';
import { cellInput } from '../app-sdk/input.js';
import {
  column,
  row,
  text,
  separator,
  clickable,
  heading,
} from '../app-sdk/components.js';
import { TokenSlot } from '../core/slots.js';
import type { AppFactory, CellValue } from '../core/types.js';

// ── Data model ─────────────────────────────────────────────────────

export type ServiceStatus = 'ok' | 'degraded' | 'down' | 'maintenance';

export interface Service {
  name: string;
  status: ServiceStatus;
  detail: string;
}

const STATUS_TOKEN: Record<ServiceStatus, number> = {
  ok: TokenSlot.SUCCESS,
  degraded: TokenSlot.WARNING,
  down: TokenSlot.ERROR,
  maintenance: TokenSlot.INFO,
};

const STATUS_GLYPH: Record<ServiceStatus, string> = {
  ok: '●',
  degraded: '▲',
  down: '✖',
  maintenance: '◌',
};

export const DEMO_SERVICES: Service[] = [
  { name: 'api-gateway', status: 'ok', detail: 'p99 42ms, 0 errors in the last hour' },
  { name: 'auth', status: 'ok', detail: 'token issuance nominal' },
  { name: 'search', status: 'degraded', detail: 'reindex running; latency +80ms' },
  { name: 'billing', status: 'down', detail: 'connection pool exhausted since 13:02' },
  { name: 'notifications', status: 'maintenance', detail: 'planned window until 15:00' },
];

// ── Stable IDs ─────────────────────────────────────────────────────

const ROOT = 1;
const TITLE = 2;
const RULE = 3;
const BODY = 4;
const SIDEBAR = 10;
const MAIN = 20;
const DETAIL_NAME = 21;
const DETAIL_TEXT = 22;
const ROW_BASE = 100; // clickable service row i
const ROW_TEXT_BASE = 200; // runs-based text inside service row i
const NAV_BASE = 60; // sidebar nav item i

// ── App slots (>= 256): derived palette over standard tokens ──────

const SLOT_ROW_BG = 300; // compound: current/hover/default row background
const SLOT_SIDEBAR_BG = 301; // chrome background derived from surface
const SLOT_ACCENT_SUBTLE = 302; // translucent accent for selection

const APP_SLOTS: Record<number, CellValue> = {
  [SLOT_ACCENT_SUBTLE]: ['set-alpha', ['ref', TokenSlot.ACCENT], 0.2],
  [SLOT_SIDEBAR_BG]: ['darken', ['ref', TokenSlot.SURFACE], 0.05],
  [SLOT_ROW_BG]: {
    states: {
      current: ['ref', SLOT_ACCENT_SUBTLE],
      hover: ['ref', TokenSlot.SURFACE_RAISED],
      default: ['ref', TokenSlot.SURFACE],
    },
  },
};

const NAV_ITEMS = ['Services', 'Incidents', 'History'];

// ── App ────────────────────────────────────────────────────────────

export function statusBoardApp(services: Service[] = DEMO_SERVICES): AppFactory {
  return defineApp({
    name: 'status-board',
    description: 'Service status dashboard exercising tokens, states, and derived cells',
    setup(conn) {
      let current = 0;

      for (const [slot, value] of Object.entries(APP_SLOTS)) {
        conn.defineSlot(Number(slot), { kind: 'cell', value });
      }

      // One text node, three runs: a status-colored glyph, the name in
      // text-primary, and the status label repeating the status color —
      // the "bold label + colored value" case from the text-model brief,
      // and one fewer row of node/layout bookkeeping than three separate
      // text nodes joined by row gap.
      const serviceRow = (s: Service, i: number) =>
        clickable(
          {
            id: ROW_BASE + i,
            padding: [0, 1],
            background: SLOT_ROW_BG,
            states: i === current ? ['current'] : [],
          },
          [
            text({
              id: ROW_TEXT_BASE + i,
              runs: [
                { text: `${STATUS_GLYPH[s.status]}  `, color: STATUS_TOKEN[s.status] },
                { text: `${s.name}  `, color: TokenSlot.TEXT_PRIMARY },
                { text: s.status, color: STATUS_TOKEN[s.status] },
              ],
            }),
          ],
        );

      const build = () =>
        column({ id: ROOT, padding: 1, gap: 1, background: TokenSlot.SURFACE }, [
          heading('Status Board', TITLE),
          separator(RULE),
          row({ id: BODY, gap: 2, flex: 1 }, [
            column(
              { id: SIDEBAR, gap: 1, minWidth: 16, background: SLOT_SIDEBAR_BG, padding: [0, 1] },
              NAV_ITEMS.map((item, i) =>
                clickable({ id: NAV_BASE + i, background: SLOT_ROW_BG }, [
                  text({
                    content: item,
                    color: i === 0 ? TokenSlot.TEXT_PRIMARY : TokenSlot.TEXT_SECONDARY,
                  }),
                ]),
              ),
            ),
            column({ id: MAIN, gap: 1, flex: 1 }, [
              ...services.map((s, i) => serviceRow(s, i)),
              separator(),
              text({
                id: DETAIL_NAME,
                content: services[current].name,
                weight: 'bold',
                color: TokenSlot.TEXT_PRIMARY,
              }),
              text({
                id: DETAIL_TEXT,
                content: services[current].detail,
                color: TokenSlot.TEXT_SECONDARY,
              }),
            ]),
          ]),
        ]);

      conn.setTree(build());

      cellInput(conn).onClick((click) => {
        if (
          typeof click.target === 'number' &&
          click.target >= ROW_BASE &&
          click.target < ROW_BASE + services.length
        ) {
          const previous = current;
          current = click.target - ROW_BASE;
          // App-set states travel as ordinary PATCH(set) ops; the viewer
          // resolves the compound row background locally.
          conn.patch([
            { target: ROW_BASE + previous, set: { states: [] } },
            { target: ROW_BASE + current, set: { states: ['current'] } },
            { target: DETAIL_NAME, set: { content: services[current].name } },
            { target: DETAIL_TEXT, set: { content: services[current].detail } },
          ]);
        }
      });
    },
  });
}

/** Default instance for the harness registry. */
export const statusBoard = statusBoardApp();
