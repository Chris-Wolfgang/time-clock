# Review flow map — time-clock

The thorough code review (`claude-sessions/standards/code-review.md`) uses this map. A **file pass** reads every file. A **flow pass** traces each flow below end to end, through every file it crosses, and checks the invariants listed against it. When a reviewer finds a flow that is missing, they add it here in the ledger PR.

time-clock is a single-page browser app (`index.html`, inline script, published with GitHub Pages) plus an optional Windows service mode (`time-clock.cmd` → `time-clock.ps1`, an `HttpListener` on `localhost:47653`). It has no build, no tests and no CI workflows, so there are no packaging or CI-gate flows.

## Areas

A file belongs to the first area whose pattern it matches.

| # | Area | Paths | Files | Lines (approx.) |
|---|---|---|---|---|
| 1 | app | everything: `index.html`, `time-clock.ps1`, `time-clock.cmd`, `README.md`, `docs/`, `LICENSE`, `.gitattributes` | 7 | 1.3k |

## Invariants

| Id | Name | Meaning |
|---|---|---|
| I1 | no-data-loss | A save never silently drops entries: a failed `localStorage` write is shown on the page (the diagnostic log is dropped first), unreadable saved data is copied to `timeClock.v2.unreadable` before entries are left out, and in service mode `data.json.bak` is only replaced by a readable `data.json`. |
| I2 | stale-write-refused | In service mode a page holding an older copy cannot overwrite newer data: `PUT /api/data` carries `X-TimeClock-Base` and a newer file answers 409; the page then adopts the file (`takeFile` / `adopt`) and tells the user if their change was lost. The base (`db.base`) moves only when a PUT is accepted and is stored with the data, together with an unsent-changes marker (`db.unpushed`). |
| I3 | time-math | Day and week totals are correct across midnight, DST changes and the chosen `weekStart`: start/end pairs (`pairUp`), interval `merge` / `intersect`, and locked time while clocked in is subtracted exactly once. All day boundaries use local time; exported times use ISO UTC. |
| I4 | input-validation | Restore, manual add/edit and service data accept only well-formed entries (`cleanEntries`, `readData`, end after start); a bad backup changes nothing. |
| I5 | local-only | Data never leaves the browser or the user's own `%LOCALAPPDATA%\TimeClock`; the service listens on localhost only and refuses the page and every `/api/` call without the per-user token (`?k=` / `X-TimeClock`, case-sensitive compare, an empty token is regenerated). |
| I6 | safe-rendering | User text (descriptions) reaches the DOM only through `textContent` / element creation, never `innerHTML`; CSV export quotes the description (the only field holding user text) and prefixes its leading `=`, `+`, `-`, `@`, tab or CR with `'` (formula injection); the timestamp and event columns are written unquoted, since an ISO time or event label holds no comma, quote or line break. |
| I7 | lock-import-once | A lock or unlock event is imported once: `pollEvents` takes only events newer than `lockSync` and not already seen, so rows the user edited or deleted stay that way. |
| I8 | docs-truth | `README.md` (storage keys, service files, behaviour) matches what the code does. |

## Flows

| Id | Flow | Path | Invariants |
|---|---|---|---|
| F1 | Punch | Clock / Meal / Break buttons → `punch` → `addItem` → `save` → `localStorage` (`timeClock.v2`) → `render` | I1 I3 I6 |
| F2 | Load and recover | page open → `load` → `readData` → `timeClock.v2.unreadable` copy on damage → note on page; `storage` event from another tab | I1 I4 |
| F3 | Totals and log view | `tick` (1 s) / `render` → `currentState` → `pairUp` → `totalsFor` (`merge`, `intersect`) → `renderWeek` / `weekFirst` → target and remaining hours | I3 I6 |
| F4 | Manual add, edit, delete | add form → `addItem` (start, optional end) / `timeCell` edits (date and time; start before end, saved on blur or Enter) / delete → `save` → `render` | I3 I4 I1 |
| F5 | Export, backup, restore, clear | Export CSV (BOM, ISO times, quoted description) / Backup JSON / Restore → `cleanEntries` → confirm → replace / Clear all data | I4 I1 I6 |
| F6 | Browser lock tracking | Enable lock tracking → `startIdle` → Idle Detection `change` → `recordScreen` → lock events → totals | I3 I7 |
| F7 | Diagnostics | `diag` (page lifecycle, timer gaps, idle events) → `timeClock.diag`, capped at 3,000 records → Diagnostics download | I1 I5 |
| F8 | Service host | `time-clock.cmd` → `time-clock.ps1` (token file, `HttpListener`, single-instance check) → `/` and `/index.html` (token in `?k=`) → `/api/data` GET/PUT (409 on stale base, atomic write, `data.json.bak`) → `/api/events` → `/api/quit`; `SessionSwitch` → `Write-LockEvent` / `Save-LockEvents` → `lock-events.csv` | I5 I1 I2 |
| F9 | Page in service mode | `connect` (file wins unless this browser has unsent changes and the file is unchanged since `db.base`; lost changes are listed) → `adopt` → `save` → `pushData` (debounced PUT) → 409 → `takeFile`; `pollEvents` (5 s) → `parseLockCsv` → `addItem` → `save(true)` | I2 I7 I1 I4 |
