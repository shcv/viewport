# Test Applications

Test apps exercising different Viewport protocol capabilities — classic TUI
patterns plus the MVP demos for the cell/token/state vocabularies.

## Apps

| App | Exercises | Key Protocol Features |
|-----|-----------|----------------------|
| `counter` | Basic tree, patches, click handling | TREE, PATCH(set), CLICK/KEY cells |
| `file-browser` | Schema, data records, scroll, sorting | SCHEMA, DATA, TREE(scroll), CLICK/KEY cells |
| `dashboard` | Complex flexbox, real-time patching | TREE(nested), PATCH(multi), canvas alt-text, KEY cell |
| `table-view` | Input field, filtering, large updates | TEXT_COMMIT cell, TREE(large), sorting |
| `form-wizard` | Multi-step state, validation, focus | TEXT_COMMIT/CLICK cells, conditional rendering |
| `chat` | Scroll append, dynamic growth | PATCH(childrenInsert), scroll, TEXT_COMMIT/CLICK/KEY cells |
| `status-board` | Themed dashboard | Standard tokens, status quartet, compound states, derived cells, inline text runs |
| `settings-form` | Cell-driven form | SUBSCRIBE/UPDATE, preference elicitation, invalid state |
| `git-log` | Commit browser (slice) | ENV/resize structural adaptation, UPDATE round-trip, inline text runs (diff coloring) |

## Conventions

- Each app uses stable integer IDs (not auto-generated) defined in a top-level `ID` const
- Apps use the `defineApp()` factory from `../app-sdk/`
- Apps interact exclusively through `AppConnection` — they never touch protocol encoding
- **Input is cell-driven** (input unification, 2026-07-06): apps register handlers
  via the SDK router — `cellInput(conn).onClick(ids, fn).onKey(keys, fn)
  .onTextCommit(id, fn)…` — which subscribes the standard input cells lazily and
  routes UPDATE deliveries by target id / key name. There is no `onInput`; the
  INPUT message is retired. Raw cell access: `conn.subscribe()` + `conn.onCellUpdate()`
  (see settings-form for the hand-rolled version).
- Structured data uses `conn.defineSchema()` + `conn.emitData()`

## Adding New Test Apps

1. Create `src/test-apps/your-app.ts`
2. Define stable IDs for all nodes
3. Use `defineApp({ name, description, setup })` pattern
4. Register in `src/test-apps/index.ts` in `ALL_APPS`
5. Add interaction sequences in `src/harness/cli.ts` `getInteractions()`
