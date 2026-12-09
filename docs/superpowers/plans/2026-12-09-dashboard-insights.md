# Dashboard Insights Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add insight cards and charts to the Overview, an expandable session list per account, dismissable warnings, an "available again" Telegram alert, and a `/notify-joe` Claude Code command that notifies the owner on Telegram and the dashboard.

**Architecture:** A trigger on `sessions` records 15-minute activity buckets (working flag, token and cost deltas, project); one admin-only RPC `overview_insights()` aggregates them in the database. Warning dismissals are stored per (device, kind) with a fingerprint so a recurrence shows again. A new 5-minute cron job resolves limit events and queues "available again" alerts. The panel draws cards and bars with plain DOM/CSS via `h()`.

**Tech Stack:** Supabase Postgres (plpgsql, pg_cron, pgTAP), plain ES modules + `node --test`.

**Spec:** `docs/superpowers/specs/2026-12-09-dashboard-insights-design.md` (builds on `2026-12-08-backup-account-monitor-design.md`)

## Global Constraints

- Migrations 20261208000001–08 are applied in production: never edit them. New SQL goes in new files `supabase/migrations/2026120900000N_*.sql`; changed functions use `create or replace`.
- Every new SECURITY DEFINER function: `set search_path = public`; admin-facing ones start with `if not is_admin() then raise exception 'forbidden' using errcode = '42501'; end if;`; `revoke execute ... from public, anon` (internal ones also from `authenticated`); grant to `authenticated` only for admin RPCs.
- RLS on every new table, select policy `using (is_admin())`, no write policies (writes only through definer functions/triggers).
- Time zone: `safe_tz((select summary_tz from settings where id = 1))`. "Week" = Monday 00:00 local in that zone. Buckets are `date_bin('15 minutes', ts, timestamptz '2000-01-01 00:00:00+00')`.
- "Working" for activity = session state `working` and `last_working_at > now() - 2 * idle_alert_hours` (same stale rule as run_maintenance).
- No prompts/replies stored; reporter unchanged; panel builds DOM only via `h()` (no innerHTML); no chart library.
- Alert copy exact: `✅ <label> is available again (5-hour limit reset)`, `✅ <label> is available again (weekly limit reset)`, `✅ <label> is available again (limit reset)` for unknown. Alert key `available:<limit_events.id>`.
- Every pgTAP file `\ir support/helpers.inc`; add new tables to the truncate list in `supabase/tests/support/helpers.inc`.
- Suites: `npm run test:db`, `npm run test:panel` must stay green (baseline db 187, panel 17). Commits end with `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`.

## Review Focus

1. A session whose token totals go down (new `/login` account, reporter restart) must never add negative tokens — test in Task 1.
2. Old limit events existing at deploy must not all fire "available again" at once — Task 3 migration marks existing events resolved; test it.
3. An account limited on both windows (5-hour resets first, weekly still 100% with future reset) must get no alert until the weekly resets — Task 3 test.
4. Dismissing a warning then the same problem recurring (new unidentified report, new version, device quiet again after reporting) must show it again — Task 2 tests.
5. Days/hours with no activity must still appear as zero (14 day bars always 14 entries; backups with 0 hours listed) — Task 1 test.

---

### Task 1: Activity buckets and `overview_insights()`

**Files:**
- Create: `supabase/migrations/20261209000001_activity_insights.sql`
- Modify: `supabase/tests/support/helpers.inc` (truncate `public.activity`)
- Test: `supabase/tests/09_activity_insights.test.sql`

**Interfaces:**
- Produces table `activity(account_id uuid → accounts on delete cascade, bucket timestamptz, project text not null default '', working boolean not null default false, tokens bigint not null default 0, cost_usd numeric(12,4) not null default 0, primary key (account_id, bucket, project))`.
- Produces trigger `sessions_activity` AFTER INSERT OR UPDATE ON sessions FOR EACH ROW → `record_activity()`: bucket = date_bin of now(); project = coalesce(NEW.project,''); token delta = greatest(0, (NEW.input_tokens+NEW.output_tokens) − coalesce(OLD.input_tokens+OLD.output_tokens, 0)); cost delta likewise greatest(0, …); working per Global Constraints; upsert only when working or a delta > 0 (working = old OR new, tokens/cost added).
- Produces `prune_activity(p_now timestamptz default now()) returns void` (deletes buckets older than 90 days; internal).
- Produces `overview_insights() returns jsonb`, admin RPC, shape exactly:
  `{ "tz": text, "limits_week": int, "limits_last_week": int, "tokens_week": bigint, "cost_week": numeric,
     "today": [{"account_id","label","kind","slots":[int 0..95, ascending]}]  -- only accounts with ≥1 working slot today, ordered by label,
     "tokens_daily": [{"day":"YYYY-MM-DD","main":bigint,"backup":bigint}]  -- exactly 14 entries, oldest first, today last,
     "projects": [{"project":text,"hours":numeric,"tokens":bigint}]  -- this week, top 8 by hours desc then tokens desc, '' shown as '(no project)',
     "backups": [{"account_id","label","hours":numeric}]  -- every backup account, this week, ordered by label }`
  hours = working buckets ÷ 4 (distinct (account,bucket) for backups; per project for projects). limits_* count `limit_events.at` in this/last week.

- [ ] **Step 1: Write failing tests** in `09_activity_insights.test.sql` (use `tests.make_account`, insert sessions directly, `tests.as_user(admin, 'aal2')` for the RPC):
  - `activity_bucket_on_prompt`: inserting a session with state 'working', last_working_at now(), tokens 100 → one activity row, working true, tokens 100.
  - `token_delta_only`: update same session tokens to 250 → tokens 250 in that bucket (delta 150 added).
  - `no_negative_delta`: update tokens to 50 → bucket tokens unchanged (250).
  - `stale_working_not_counted`: session state 'working' with last_working_at = now() − 7 h (idle_alert_hours 3) and no token change → no new working bucket.
  - `insights_shape`: with seeded data, `jsonb_array_length(overview_insights()->'tokens_daily') = 14`, last day = today in tz, backups list includes a backup with `hours = 0`.
  - `insights_week_counts`: two limit_events this week and one last week → limits_week 2, limits_last_week 1.
  - `insights_projects_top8`: 9 projects → 8 returned, ordered by hours.
  - `insights_admin_only`: aal1 admin → throws 42501; anon → throws 42501 (permission denied).
  - `insights_bad_tz`: settings.summary_tz 'Mars/Base' → returns `tz = 'UTC'` without error.
  - `prune_activity_90d`: bucket 91 days old deleted, 89 days kept.
- [ ] **Step 2:** `npm run test:db` → new tests FAIL (function/table missing).
- [ ] **Step 3:** Implement the migration per Interfaces (RLS + admin select policy on `activity`; add `activity` to realtime publication is NOT needed).
- [ ] **Step 4:** `npm run test:db` → all pass (187 + new).
- [ ] **Step 5:** Commit `feat(db): activity buckets and overview_insights()`.

### Task 2: Dismissable warnings (database)

**Files:**
- Create: `supabase/migrations/20261209000002_warning_dismissals.sql`
- Modify: `supabase/tests/support/helpers.inc` (truncate `public.warning_dismissals`)
- Test: `supabase/tests/10_warning_dismissals.test.sql`

**Interfaces:**
- Produces column `devices.warn_no_limits_at timestamptz`, set by a BEFORE UPDATE trigger on devices when `warn_no_limits` goes false→true (now()).
- Produces table `warning_dismissals(device_id uuid → devices on delete cascade, kind text check (kind in ('unidentified','no_limits','outdated','quiet')), fingerprint text not null, dismissed_at timestamptz not null default now(), primary key (device_id, kind))`.
- Produces `dismiss_warning(p_device uuid, p_kind text, p_fingerprint text) returns void` (admin RPC, upsert).
- Fingerprints (the panel computes the same strings): unidentified → `warn_unidentified_at` as returned by PostgREST (ISO text); no_limits → `warn_no_limits_at`; outdated → `reporter_version`; quiet → `last_seen_at`. A warning is hidden only when a dismissal exists with an equal fingerprint.

- [ ] **Step 1: Failing tests:** `no_limits_at_set_on_flip` (false→true sets it; true→true keeps it); `dismiss_upserts` (second call replaces fingerprint); `dismiss_admin_only` (aal1 → 42501); `bad_kind_rejected` (kind 'other' → check violation); `dismissals_cascade` (delete device → dismissal gone).
- [ ] **Step 2:** run → FAIL. **Step 3:** implement. **Step 4:** run → pass.
- [ ] **Step 5:** Commit `feat(db): warning dismissals`.

### Task 3: "Available again" alerts

**Files:**
- Create: `supabase/migrations/20261209000003_available_again.sql`
- Test: `supabase/tests/11_available_again.test.sql`

**Interfaces:**
- Produces column `limit_events.resolved_at timestamptz`; the migration runs `update limit_events set resolved_at = now() where resolved_at is null` once.
- Produces `notify_available_again(p_now timestamptz default now()) returns void` (internal). For each account with unresolved events: an event is *clear* when (known window) `resets_at <= p_now`, or (unknown) `account_status.reported_at > event.at` and both pcts `< 100` (null counts as < 100), or (unknown) older than 7 days (resolve silently, no alert). The account is *blocked* while account_status shows a window `>= 100` with `resets_at > p_now`. When not blocked: mark all clear events resolved and enqueue one alert for the newest clear event (key `available:<id>`, copy per Global Constraints by its window). When blocked: do nothing.
- Produces cron job `'available-again'` `'*/5 * * * *'` running `select notify_available_again(); select prune_activity();`.

- [ ] **Step 1: Failing tests:** `five_hour_reset_alerts` (event five_hour resets_at past, status pcts 40/60 → one alert with exact 5-hour copy, event resolved); `weekly_copy`; `unknown_needs_fresh_status` (unknown event, status reported before event → no alert; after, pcts < 100 → alert "(limit reset)"); `other_window_blocks` (five_hour reset past, seven_day 100 resets tomorrow → no alert, unresolved); `sent_once` (run twice → one alert row); `old_unknown_silent` (unknown 8 days old → resolved, no alert); `migration_resolved_existing` (pre-existing rows have resolved_at — assert via a row inserted before the migration in seed is not applicable; instead assert `notify_available_again` ignores events with resolved_at set); `cron_job_exists` (`select count(*) from cron.job where jobname = 'available-again'` = 1).
- [ ] **Step 2:** FAIL. **Step 3:** implement. **Step 4:** pass.
- [ ] **Step 5:** Commit `feat(db): available-again alerts`.

### Task 4: Panel logic (pure functions)

**Files:**
- Modify: `panel/js/logic.js`
- Test: `panel/tests/logic.test.mjs`

**Interfaces (exports):**
- `slotRuns(slots: number[]) -> Array<[start:number, length:number]>` — merges consecutive slot numbers.
- `insightCards(rows, ins) -> {workingAccounts, workingDevices, backupsFree, backupsTotal, limitsWeek, limitsDelta, tokensWeek, costWeek}` — `rows` are the Overview's enriched rows (`{a, state, dev}`; working = `state === 'working'`; devices counted by distinct `a.current_device_id` of working rows; backupsFree = backups with `a.state === 'free'`); `ins` is the `overview_insights()` JSON; limitsDelta = limits_week − limits_last_week.
- `fmtTokens(n) -> string` — `950`→`"950"`, `12_300`→`"12.3K"`, `41_000_000`→`"41M"`, `1_250_000`→`"1.3M"`.
- `warningKey(w) -> string` and `visibleWarnings(list, dismissals) -> list` — `list` items `{deviceId, kind, fingerprint, text}`; hidden when a dismissal with same device_id, kind and fingerprint exists.

- [ ] **Step 1: Failing tests** for each export with the exact values above (slotRuns `[3,4,5,9]` → `[[3,3],[9,1]]`, `[]` → `[]`; visibleWarnings shows when fingerprint differs).
- [ ] **Step 2:** `npm run test:panel` → FAIL. **Step 3:** implement. **Step 4:** pass.
- [ ] **Step 5:** Commit `feat(panel): insight and warning logic`.

### Task 5: Overview UI — cards, charts, expandable sessions, dismiss buttons

**Files:**
- Create: `panel/js/insights.js` (exports `renderInsights(ins, rows, now) -> HTMLElement`)
- Modify: `panel/js/overview.js` (load: add `db.rpc('overview_insights')` and `db.from('warning_dismissals').select('*')`; warnings become `{deviceId, kind, fingerprint, text}` filtered by `visibleWarnings`, each banner with a `✕` button (`aria-label="Dismiss"`) calling `db.rpc('dismiss_warning', {p_device, p_kind, p_fingerprint})` then refreshing; Session cell "+N more sessions" becomes `button.link` with `aria-expanded`, toggling a following `<tr class="subrow">` (colspan all columns) listing every live session: title, project, PC, Windows user, started (ago), state; expanded account ids kept in a module-level `Set` so they survive the 5-minute refresh; `enrich()` keeps the full `live` list on each row)
- Modify: `panel/styles.css`
- Test: `panel/tests/logic.test.mjs` (logic only; UI checked manually)

**Layout and look** (read the `dataviz` skill before writing chart code):
- Insights section between the warnings and "Next backup": a row of 4 cards (wrap on narrow screens) — "Working now" (`N of 12` + `on M PCs`), "Backups free" (`N of 5`), "Limits hit this week" (number + `▲n`/`▼n`/`same as last week`), "Usage this week" (`fmtTokens` + `≈ $X estimate`).
- Then a two-column grid (one column under 800px) of: "Today: who worked when" (one 96-slot strip per account using `slotRuns`, hour ticks 00/06/12/18/24, label left), "Tokens per day (14 days)" (stacked vertical bars main/backup with legend, day labels every 2nd day), "Top projects this week" (horizontal bars by hours, tokens as text), "Backup usage this week" (horizontal bars by hours).
- Colours from existing CSS vars: main `--accent`, backup `--warm`; text in `--muted`. Each bar/segment has a `title` with its exact number; each chart has an `aria-label` summary. Empty data → `p.muted` "No activity yet.".
- If `overview_insights` fails, the Overview still renders the tables and shows the insights area as a muted "Insights unavailable" line (do not fail the whole page).

- [ ] **Step 1:** Implement; keep `overview.js` changes minimal and put chart building in `insights.js`.
- [ ] **Step 2:** `npm run test:panel` pass; serve locally against the local stack (`npx supabase start`, `npx serve panel` with `config.local.js`) and check: cards show, strips render, expanding "+N more" lists sessions and stays expanded after refresh, ✕ hides a warning and it stays hidden after reload.
- [ ] **Step 3:** Commit `feat(panel): overview insights, session drill-down, dismissable warnings`.

### Task 6: `notify()` RPC (database)

**Files:**
- Create: `supabase/migrations/20261209000004_notify.sql`
- Modify: `supabase/tests/support/helpers.inc` (truncate `public.notifications`)
- Test: `supabase/tests/12_notify.test.sql`

**Interfaces:**
- Produces table `notifications(id bigserial pk, device_id uuid → devices on delete set null, account_id uuid → accounts on delete set null, project text, text text not null, condition text, created_at timestamptz not null default now(), dismissed_at timestamptz)`; RLS admin select only.
- Produces `notify(p_token text, p_payload jsonb) returns text` — SECURITY DEFINER, granted to anon. Payload `{ "account": {"email": text}|null, "project": text|null, "text": text, "condition": text|null }`. Returns `'ok'`, `'bad_token'` (unknown/revoked token, via `device_from_token`), `'bad_payload'` (text missing/blank or not a string), `'rate_limited'` (≥ 20 notifications from this device in the last hour). Text trimmed and cut to 500 chars, condition to 200, project to 200. Account resolved by email (citext); unknown email → account_id null (still accepted). Queues alert key `notify:<id>` with message exactly `📣 <device name> · <account label or 'unknown account'> (<project or 'no project'>): <text>` and, when condition present, `\nCondition met: <condition>`.
- Produces `dismiss_notification(p_id bigint) returns void` — admin RPC, sets dismissed_at.

- [ ] **Step 1: Failing tests:** `notify_ok_queues_alert` (exact message, with and without condition); `notify_bad_token`; `notify_revoked_token`; `notify_blank_text` → bad_payload; `notify_truncates` (600-char text stored as 500); `notify_rate_limit` (21st in an hour → rate_limited); `notify_unknown_account_ok`; `notifications_admin_read_only` (anon select → 0 rows; aal1 admin → 0 rows); `dismiss_notification_admin_only`.
- [ ] **Step 2:** FAIL. **Step 3:** implement. **Step 4:** pass.
- [ ] **Step 5:** Commit `feat(db): developer notifications`.

### Task 7: `/notify-joe` command and `notify.ps1` (reporter)

**Files:**
- Create: `reporter/notify.ps1`, `reporter/commands/notify-joe.md`
- Modify: `reporter/install.ps1`, `reporter/uninstall.ps1`, `reporter/ClaudeMonitor.psm1` (only if a shared helper is needed)
- Test: `reporter/tests/Notify.Tests.ps1`, `reporter/tests/Install.Tests.ps1`

**Interfaces:**
- `notify.ps1 -Message <string> [-Condition <string>]`: reads config like the other scripts (`Read-ReporterConfig`, `Resolve-ClaudeConfigDir`, `Get-ClaudeAccount`); project = leaf of `$env:CLAUDE_PROJECT_DIR`, else leaf of the current directory; posts `{account:{email}, project, text, condition}` to `rest/v1/rpc/notify` (same headers/TLS as `Invoke-ReportCall`, timeout 10 s), **synchronously**; prints exactly one line: `Notification sent.` on 'ok', otherwise `Notification not sent: <result or error>`; exit code 0 on ok, 1 otherwise. Never writes the text to reporter.log (log only the result).
- `commands/notify-joe.md`: Claude Code custom command with frontmatter `description: Notify Joe (the monitor owner) on Telegram and the dashboard, now or when a condition becomes true` and `argument-hint: [when <condition>:] <message>`. Body instructs Claude: parse `$ARGUMENTS`; if it starts with `when ` and contains `:`, the part before the first `:` (without `when `) is the condition and the rest is the message — keep working on the current task and run the command only once the condition is verifiably true (tell the developer, without sending, if it cannot be checked or turns out false); otherwise send immediately. Command: `powershell -NoProfile -ExecutionPolicy Bypass -File "<reporter home>/notify.ps1" -Message '<message>' [-Condition '<condition>']` with single quotes doubled inside values — the installer writes the real reporter home path (forward slashes) into the file. Send the developer's message verbatim; never add code, prompts, file contents or secrets. Report the script's output line to the developer.
- `install.ps1`: copies `notify.ps1`, writes `<config dir>/commands/notify-joe.md` (create `commands` if missing; overwrite our own file). `uninstall.ps1`: deletes that file for the folder being uninstalled.

- [ ] **Step 1: Failing Pester tests:** notify.ps1 posts the right body (reuse the local HTTP listener pattern from Install.Tests), prints `Notification sent.` and exits 0 on 'ok'; prints `Notification not sent: rate_limited` and exits 1; a message with quotes, `$` and backticks arrives byte-exact; reporter.log does not contain the message text. Install test: command file exists in the temp config dir with the reporter home path substituted; uninstall removes it.
- [ ] **Step 2:** FAIL. **Step 3:** implement. **Step 4:** `npm run test:reporter` pass (baseline 68 + new).
- [ ] **Step 5:** Commit `feat(reporter): /notify-joe command`.

### Task 8: Notifications on the Overview (panel)

**Files:** Create `panel/js/notifications.js` (export `renderNotifications(list, now, onDismiss) -> HTMLElement|null`); modify `panel/js/overview.js`, `panel/styles.css`.

- Load `notifications` (dismissed_at is null, created in the last 7 days, newest first, limit 20); join device name and account label client-side from the already-loaded devices/accounts.
- Section "Notifications" above the insight cards, only when non-empty: each item shows `ago`, device · account, project, the text, "Condition: …" when present, and a ✕ (`aria-label="Dismiss notification"`) calling `dismiss_notification` then refreshing. Text rendered via `h()` only.
- [ ] **Step 1:** Implement. **Step 2:** check locally (call `notify` via curl with a local device token; item appears; ✕ hides it). **Step 3:** Commit `feat(panel): notifications on the overview`.

### Task 9: Docs

**Files:** Modify `README.md` — short sections "Overview insights and alerts" (cards/charts, ✕ hides a warning until it recurs, the "available again" Telegram message) and "Notify Joe from Claude Code" (`/notify-joe text`, `/notify-joe when <condition>: text`, reinstall the reporter on each PC to get the command, small token cost per use).

- [ ] **Step 1:** Edit. **Step 2:** Commit `docs: insights, available-again and /notify-joe`.

Deployment (db push to the live project, push to main) is done by the controller after the final review, with the owner's go-ahead.
