# Claude Team Account Monitor Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Track all 12 Claude Team seats, 7 main and 5 backup, across Windows devices: who is
working on what, limit usage, live state, and usage logs. The system includes Telegram alerts,
forecasts, a next-backup suggestion, demand tracking, a weekly summary and housekeeping.

**Architecture:** A PowerShell reporter, hooked into each device's Claude Code status line and
hooks, posts JSON to one Supabase database function, `report(token, payload)`. All rules live in
Postgres: assignment, limit events, alert queueing, and maintenance through pg_cron. Alerts go
to Telegram through pg_net, using a bot token from Vault. A static panel on GitHub Pages reads
the database through supabase-js, behind admin login with required TOTP. Row-level security
(RLS) enforces that.

**Tech Stack:** Supabase (Postgres 15+, pgcrypto, pg_cron, pg_net, Vault, Auth, Realtime),
pgTAP via `npx supabase test db` (Docker), Windows PowerShell 5.1 + Pester 5, plain ES-module
JavaScript + `@supabase/supabase-js@2` from jsdelivr, `node --test`, GitHub Pages via Actions.

**Spec:** `docs/superpowers/specs/2026-12-08-backup-account-monitor-design.md`

## Global Constraints

- Data sources: only the Claude Code status line stdin JSON and hook stdin JSON, plus the
  account read from `~/.claude.json` → `oauthAccount.emailAddress` / `accountUuid`.
- Never send or store prompt text, reply text, code or transcripts.
- The repo is public (GitHub Pages). It holds no emails, device tokens or bot tokens. The only
  key allowed in the repo is the Supabase **anon** key, in `panel/js/config.js`.
- The panel is reporting-only. Its only writes are setup: accounts, devices, settings, and the
  alert test.
- Every table is readable and writable only by an admin with `aal2` (TOTP verified). Devices
  can only call `report()`.
- The reporter runs on Windows PowerShell 5.1, user level, with no admin rights. It must never
  block Claude Code: hook and status line scripts return within ~1 s, and network sends are
  detached with a 5 s timeout.
- Devices need nothing but the reporter scripts. No Docker, Node, Python, service, scheduled
  task or background process. The reporter runs only when Claude Code triggers it (hooks and the
  status line) and exits within a second, so it uses no memory or CPU when Claude Code isn't
  running. It keeps working after a restart because it lives in Claude Code's settings. Docker
  and Node are dev-machine-only, for tests.
- Defaults (in `settings`):

  | Setting | Default |
  |---|---|
  | `weekly_alert_pct` | 80 |
  | `idle_alert_hours` | 3 |
  | `timeout_hours` | 24 |
  | `retention_days` | 90 |
  | `quiet_device_days` | 7 |
  | `min_reporter_version` | `'1.0.0'` |
  | `summary_dow` | 0 (Sunday) |
  | `summary_hour` | 20 |
  | `summary_tz` | `'UTC'` (setup page pre-fills from the browser) |

- Low-traffic mode (user asked for minimal bandwidth): offline = no session update for 10 minutes. Status line heartbeat is 300 s (`refreshInterval`).
  Throttle: at most 1 status send per session per 300 s unless a whole-number pct, state, model, title or project changed. Payloads are ~1 KB, and reporting uses no Claude tokens.
  Limit samples: at most 1 per account per 5 minutes. Per-device rate limit: 60 reports per
  minute.
- Reporter version constant: `1.0.0`.
- Spec deviation (forced by the data): the status line gives cumulative **input/output** tokens
  and cost per session, but not cumulative cache tokens. The log records input, output and cost
  only.

## Review Focus

1. **The account changes mid-session** (`/logout` then `/login` with another account in the
   same session). The new account's report must not update the old account's session row.
   Sessions are keyed by `(session_id, account_id)`. Test in Task 4.
2. **Claude Code updates and `~/.claude.json` lacks `oauthAccount`.** The reporter sends
   `account: null`. The server drops the report, sets the device warning, and queues one alert
   per device per day. Tests in Tasks 3 and 8.
3. **An existing user status line or hook config is present, or `settings.json` is
   missing or empty.** The installer must keep other hooks and chain the old status line.
   Uninstalling restores it exactly. Test in Task 10.
4. **A stale limit snapshot past `resets_at`.** The panel shows "reset since last report", not
   the old %. Forecasting ignores samples from before the last reset. Tests in Task 11.
5. **A paused or unreachable Supabase project, or an offline device.** The reporter swallows the
   error, logs it (capped at 1 MB), and Claude Code is unaffected. Test in Task 9.

---

## File Structure

```
.gitignore                      # node_modules, supabase/.temp, *.local.*, .env
package.json                    # scripts: test:db, test:panel, test:reporter
README.md                       # setup: Supabase, admin+MFA, Telegram, Pages, device install
.github/workflows/pages.yml     # deploy panel/ to GitHub Pages
supabase/config.toml            # from `npx supabase init`
supabase/migrations/
  20261208000001_schema.sql         # tables, settings row, is_admin(), RLS, realtime publication
  20261208000002_devices.sql        # create_device, revoke_device, device_from_token
  20261208000003_report.sql         # report() ingest, validation, rate limit, sessions/status/samples
  20261208000004_assignment.sql     # apply_assignment() called by report()
  20261208000005_limits_alerts.sql  # limit events, enqueue_alert, next_backup(), threshold/limit alerts
  20261208000006_alert_sender.sql   # send_pending_alerts() via pg_net+vault, send_test_alert(), cron
  20261208000007_maintenance.sql    # run_maintenance(), weekly summary, retention, db_usage(), cron
supabase/tests/helpers.sql      # login-as helpers, fixtures (included via \ir)
supabase/tests/0N_*.test.sql    # pgTAP, one per migration
reporter/ClaudeMonitor.psm1     # pure + IO helpers
reporter/statusline.ps1         # status line entry point
reporter/hook.ps1               # hook entry point (-Event <name>)
reporter/send.ps1               # detached sender (payload file -> POST -> delete)
reporter/install.ps1, reporter/uninstall.ps1
reporter/tests/*.Tests.ps1      # Pester 5
panel/index.html, panel/styles.css
panel/js/config.js              # SUPABASE_URL, SUPABASE_ANON_KEY (public)
panel/js/db.js                  # supabase client singleton
panel/js/logic.js               # pure functions (tested)
panel/js/auth.js                # login, TOTP enroll/verify, aal2 gate
panel/js/overview.js, account.js, demand.js, setup.js, app.js (hash router)
panel/tests/logic.test.js
```

Installed reporter layout on a device: `%LOCALAPPDATA%\ClaudeMonitor\` holds the scripts,
`config.json` (ACL restricted to the current user), `state\<session_id>.json`, `outbox\`, and
`reporter.log`.

---

### Task 1: Repo scaffold, schema, admin gate, RLS

**Files:**
- Create: `.gitignore`, `package.json`, `README.md` (skeleton headings), `supabase/` (via init)
- Create: `supabase/migrations/20261208000001_schema.sql`
- Create: `supabase/tests/helpers.sql`, `supabase/tests/01_schema.test.sql`

**Interfaces:**
- Produces:
  - Tables:
    - `accounts(id uuid pk, label text unique not null, email citext unique not null, account_uuid text, kind text check in ('main','backup'), owner text, state text check in ('free','in_use','possibly_free') default 'free', current_device_id uuid null, current_project text, state_since timestamptz)`
    - `devices(id uuid pk, name text unique, token_hash text unique, reporter_version text, created_at, last_seen_at, revoked_at, current_account_id uuid null, warn_unidentified_at timestamptz, warn_no_limits boolean default false, rl_window_start timestamptz, rl_count int)`
    - `sessions(id bigserial pk, session_id text, account_id uuid, device_id uuid, unique(session_id, account_id), title text, cwd text, project text, branch text, computer text, win_user text, local_ip text, public_ip text, model text, cc_version text, state text check in ('idle','working','limited','ended'), started_at, last_seen_at, last_working_at, ended_at, end_reason text, input_tokens bigint, output_tokens bigint, cost_usd numeric(12,4))`
    - `account_status(account_id uuid pk, five_hour_pct numeric, five_hour_resets_at timestamptz, seven_day_pct numeric, seven_day_resets_at timestamptz, device_id uuid, reported_at timestamptz)`
    - `limit_samples(account_id, at timestamptz, five_hour_pct, seven_day_pct, pk(account_id, at))`
    - `limit_events(id, account_id, device_id, win text check in ('five_hour','seven_day','unknown'), at, resets_at, unique(account_id, win, resets_at))`
    - `assignment_log(id, account_id, device_id, project, event text check in ('assigned','unassigned','project_changed'), reason text check in ('sign_in','logout','other_account','timeout'), at)`
    - `alerts(id, key text unique, message text, created_at, sent_at, request_id bigint)`
    - `admins(user_id uuid pk references auth.users)`
    - `settings(id int pk check id=1, …defaults from Global Constraints…, telegram_chat_id text, last_summary_at timestamptz)`
  - `is_admin() returns boolean`: true iff `auth.uid()` is in `admins` and `auth.jwt()->>'aal' = 'aal2'`.
  - RLS on every table: `for all to authenticated using (is_admin()) with check (is_admin())`. No anon policies.
  - Publication `supabase_realtime` includes accounts, devices, sessions and account_status.

- [ ] **Step 1: Scaffold.** Run `git init`, then `npx supabase init`. Write `.gitignore` and the
  `package.json` scripts:
  - `"test:db": "supabase test db"`
  - `"test:panel": "node --test panel/tests"`
  - `"test:reporter": "powershell -NoProfile -Command Invoke-Pester reporter/tests -CI"`

  Add `supabase` as a devDependency. Install Pester 5 with
  `powershell -Command "Install-Module Pester -MinimumVersion 5.5 -Scope CurrentUser -Force -SkipPublisherCheck"`.
  Prerequisite: Docker Desktop is running. Then run `npx supabase start`.
- [ ] **Step 2: Write `helpers.sql`:**
  - `tests.as_anon()`;
  - `tests.as_user(uid uuid, aal text)`, which sets role `authenticated` and `request.jwt.claims` with `sub` and `aal`;
  - `tests.make_admin() returns uuid`, which inserts into `auth.users` and `admins`;
  - `tests.make_account(label, email, kind) returns uuid`.
  
  Every test file starts with `begin; create extension if not exists pgtap; \ir helpers.sql`. If
  `\ir` is unsupported by the runner, inline the helpers.
- [ ] **Step 3: Write failing tests `01_schema.test.sql`:**
  - `anon_cannot_read_accounts`: as anon, `select count(*) from accounts` returns 0 rows or
    throws (use `throws_ok` or `is(…,0)`).
  - `admin_aal1_sees_nothing`: as an admin with aal1, the count is 0 even though the fixture
    holds 1.
  - `admin_aal2_reads_and_writes`: as an admin with aal2, insert an account and read it back
    (count 1).
  - `non_admin_aal2_sees_nothing`.
  - `settings_singleton_defaults`: `weekly_alert_pct = 80`, `timeout_hours = 24`,
    `retention_days = 90`.
- [ ] **Step 4:** Run `npm run test:db`. Expected: FAIL (the tables don't exist).
- [ ] **Step 5:** Implement the migration as described in Interfaces. Enable `citext` and
  `pgcrypto`. Insert the settings row with `id = 1`.
- [ ] **Step 6:** Run `npx supabase db reset && npm run test:db`. Expected: all pass.
- [ ] **Step 7:** Commit with message `feat(db): schema, admin MFA gate and RLS`.

### Task 2: Device registration and tokens

**Files:** Create `supabase/migrations/20261208000002_devices.sql` and
`supabase/tests/02_devices.test.sql`.

**Interfaces:**
- Consumes: `devices`, `is_admin()`.
- Produces:
  - `create_device(p_name text) returns text`. Admin only; raises `insufficient_privilege`
    otherwise. Returns the plain token `'cam_' || base64url(32 random bytes)`. Stores
    `encode(digest(token,'sha256'),'hex')`.
  - `revoke_device(p_id uuid) returns void`. Admin only; sets `revoked_at`.
  - `device_from_token(p_token text) returns devices`. Internal (`security definer`), with
    execute revoked from anon and authenticated. Returns null if the device is unknown or
    revoked.

- [ ] **Step 1: Write failing tests:**
  - `create_device_returns_token_once`: the token matches `^cam_[A-Za-z0-9_-]{43}$`, and the
    stored `token_hash` is not equal to the token.
  - `non_admin_cannot_create_device`: `throws_ok(..., '42501')`.
  - `revoked_token_not_resolved`: `device_from_token(tok)` is null after `revoke_device`.
  - `anon_cannot_call_device_from_token`: throws `42501`.
- [ ] **Step 2:** Run the tests. Expected: FAIL.
- [ ] **Step 3:** Implement the three functions as `security definer`, with
  `set search_path = public, extensions`.
- [ ] **Step 4:** Run `npx supabase db reset && npm run test:db`. Expected: PASS.
- [ ] **Step 5:** Commit with message `feat(db): device tokens`.

### Task 3: `report()` ingest

**Files:** Create `supabase/migrations/20261208000003_report.sql` and
`supabase/tests/03_report.test.sql`.

**Interfaces:**
- Consumes: `device_from_token`, all tables. Calls `apply_assignment(...)` (Task 4) and
  `process_limits(...)` (Task 5). In this task, create both as no-op stubs with their final
  signatures.
- Produces: `report(p_token text, p_payload jsonb) returns text`. Granted to anon. It returns
  one of `'ok'`, `'ignored_unknown_account'`, `'rate_limited'`, `'bad_token'`, `'bad_payload'`.
  It never raises for bad input; invalid input gets a status value instead.
- Payload contract (shared with Task 8):
  ```json
  {"v":"1.0.0","event":"status|session_start|prompt|stop|stop_failure|session_end",
   "reason":"<session end reason or failure type, optional>",
   "account":{"email":"…","uuid":"…"} | null,
   "session":{"id":"…","title":"…","cwd":"…","project":"…","branch":"…","model":"…","cc_version":"…"},
   "device":{"computer":"…","user":"…","local_ip":"…"},
   "usage":{"input_tokens":0,"output_tokens":0,"cost_usd":0.0},          // status only
   "limits":{"five_hour":{"pct":19,"resets_at":1796728800},
             "seven_day":{"pct":34,"resets_at":1796965200}}}            // status only, each optional
  ```
- Behavior, in order:
  1. Resolve the token; if it fails, return `bad_token`.
  2. Apply the rate limit (60 per rolling minute per device, `rl_window_start`/`rl_count`); if
     exceeded, return `rate_limited`.
  3. Validate the payload (known event, strings ≤ 500 chars, 0 ≤ pct ≤ 100, `session.id`
     required); if invalid, return `bad_payload`.
  4. Update the device's `last_seen_at` and `reporter_version`.
  5. Match the account by email, case-insensitive. If there's no match or `account` is null:
     set `warn_unidentified_at = now()`, call `enqueue_alert('unidentified:'||device_id||':'||current_date, …)`,
     and return `ignored_unknown_account`. `enqueue_alert` also exists as a stub here and is
     finalized in Task 5.
  6. Fill `account_uuid` if it's null.
  7. Upsert `sessions` on `(session_id, account_id)`. The public IP is the first entry of
     `current_setting('request.headers', true)::json->>'x-forwarded-for'`. State per event:
     - `session_start`, `stop` → idle;
     - `prompt` → working, and set `last_working_at = now()`;
     - `stop_failure` with `reason = 'rate_limit'` → limited;
     - `session_end` → ended, plus `ended_at` and `end_reason`;
     - `status` keeps the state unless it's null (then idle).
     
     Usage fields are overwritten (cumulative).
  8. If `limits` is present, upsert `account_status`, and insert a `limit_samples` row if the
     last one is ≥ 5 min old. If `event = 'status'` and limits are absent while the session has
     had ≥ 3 status reports, set the device's `warn_no_limits = true`. Any limits present set it
     back to false.
  9. Call `apply_assignment(account_id, device_id, session row, event, reason)`.
  10. Call `process_limits(account_id, device_id, payload)`.
  11. Return `ok`.

- [ ] **Step 1: Write failing tests:**
  - `bad_token`: returns `'bad_token'`.
  - `unknown_email_ignored`: returns `'ignored_unknown_account'`; there are no session rows;
    the device's `warn_unidentified_at` is not null; there's 1 alert with key `unidentified:%`.
  - `null_account_ignored`: same as above, and a second call on the same day still leaves 1
    alert.
  - `status_creates_session_and_status`: `sessions.title`, `project`, `cwd` and `input_tokens`
    are stored; `account_status.seven_day_pct = 34`; `seven_day_resets_at = to_timestamp(1796965200)`.
  - `prompt_sets_working_stop_sets_idle`.
  - `rate_limit_failure_sets_limited`.
  - `public_ip_from_header`: with `request.headers` set to `'{"x-forwarded-for":"203.0.113.7, 10.0.0.1"}'`,
    `public_ip = '203.0.113.7'`.
  - `sixty_first_report_in_minute_rate_limited`.
  - `pct_out_of_range_bad_payload` (pct 150).
  - `samples_throttled`: two status reports 1 min apart give 1 sample.
  - `no_limits_warning_after_three_status`.
- [ ] **Step 2:** Run the tests. Expected: FAIL.
- [ ] **Step 3:** Implement `report()` as `security definer`, granted to anon. Add the stubs.
- [ ] **Step 4:** Run the tests. Expected: PASS.
- [ ] **Step 5:** Commit with message `feat(db): report ingest`.

### Task 4: Automatic assignment

**Files:** Create `supabase/migrations/20261208000004_assignment.sql` (replaces the stub) and
`supabase/tests/04_assignment.test.sql`.

**Interfaces:**
- Produces: `apply_assignment(p_account uuid, p_device uuid, p_session sessions, p_event text, p_reason text) returns void`.
- Rules:
  1. If `devices.current_account_id` is another account B, and B's `current_device_id` is this
     device:
     - free B: `state = 'free'`, `current_device_id = null`;
     - log `unassigned`/`other_account`.
  2. Set the device's `current_account_id` to this account.
  3. If the event is `session_end` with reason `logout`:
     - free the account and log `unassigned`/`logout`;
     - set the device's `current_account_id = null`;
     - return.
  4. If the account isn't `in_use` on this device:
     - set `state = 'in_use'`, `current_device_id`, `current_project = session.project`, and
       `state_since = now()`;
     - log `assigned`/`sign_in`.
  5. Otherwise, if the project differs: update it and log `project_changed`.
  6. Two devices: another session of this account on a different device with
     `last_seen_at > now() - 10 min` and state ≠ ended triggers
     `enqueue_alert('two_devices:'||account||':'||current_date, …)`.

- [ ] **Step 1: Write failing tests:**
  - `first_report_assigns`: state `in_use`, device set, 1 log row with reason `sign_in`.
  - `repeat_report_no_duplicate_log`.
  - `logout_frees`: state `free`, a log row with reason `logout`, the device's
    `current_account_id` is null.
  - `other_account_frees_previous`: A on D1, then B on D1 → A is `free` with reason
    `other_account`, and B is `in_use`.
  - `account_switch_mid_session_keeps_rows_separate`: same `session_id`, accounts A then B →
    2 session rows, and A's `input_tokens` is unchanged.
  - `project_change_logged`.
  - `two_devices_alert_once`.
- [ ] **Step 2:** Run the tests. Expected: FAIL.
- [ ] **Step 3:** Implement the rules.
- [ ] **Step 4:** Run the tests. Expected: PASS.
- [ ] **Step 5:** Commit with message `feat(db): automatic assignment`.

### Task 5: Limit events, alert queue, next backup

**Files:** Create `supabase/migrations/20261208000005_limits_alerts.sql` and
`supabase/tests/05_limits_alerts.test.sql`.

**Interfaces:**
- Produces:
  - `enqueue_alert(p_key text, p_message text) returns void`: insert on conflict(key) do
    nothing.
  - `next_backup() returns table(account_id uuid, label text, reason text)`, granted to
    authenticated and admin-gated. Candidates are backups in state `free`/`possibly_free`,
    ordered by: weekly pct (null counts as 0) if ≤ 90; then `seven_day_resets_at` ascending.
    Backups above 90% sort after all others by soonest reset. The reason text is exactly
    `'lowest weekly use (N%)'` or `'weekly resets soonest (<local ISO time>)'`. Returns 0 rows
    if there are no candidates.
  - `process_limits(p_account uuid, p_device uuid, p_payload jsonb) returns void`:
    - for each window with pct ≥ 100, or on `stop_failure`/`rate_limit`, insert a
      `limit_events` row (on conflict do nothing). The window is the one at ≥ 100, or
      `'unknown'` if none is;
    - enqueue `limit:<acct>:<win>:<resets_epoch>` with the message
      `"⛔ <label> hit its <5-hour|weekly> limit on <device>. Resets <HH:MM ddd>."`, plus, for
      a main account, `" Suggested backup: <label> (<reason>)."` or `" No free backup."`;
    - if seven_day pct ≥ `weekly_alert_pct`, enqueue `weekly80:<acct>:<resets_epoch>` with
      the message `"⚠️ <label> is at N% of its weekly limit (resets <HH:MM ddd>)."`.
    
    Times are formatted in `settings.summary_tz`.

- [ ] **Step 1: Write failing tests:**
  - `limit_event_recorded_once` (two status reports at 100 → 1 row).
  - `rate_limit_failure_unknown_window`.
  - `main_limit_alert_names_backup`: the message contains `'Suggested backup: backup-1'`.
  - `no_free_backup_message`.
  - `weekly_threshold_alert_once_per_window`.
  - `next_backup_prefers_lowest_weekly`.
  - `next_backup_over_90_ranks_by_reset`.
  - `next_backup_excludes_in_use`.
- [ ] **Step 2:** Run the tests. Expected: FAIL.
- [ ] **Step 3:** Implement (replacing the stubs).
- [ ] **Step 4:** Run the tests. Expected: PASS.
- [ ] **Step 5:** Commit with message `feat(db): limit events, alerts queue, next backup`.

### Task 6: Telegram sender and cron

**Files:** Create `supabase/migrations/20261208000006_alert_sender.sql` and
`supabase/tests/06_alert_sender.test.sql`.

**Interfaces:**
- Produces:
  - `send_pending_alerts() returns int`:
    - reads the bot token from `vault.decrypted_secrets where name = 'telegram_bot_token'` and
      the chat id from settings;
    - if either is missing, returns 0 and sends nothing;
    - for up to 20 unsent alerts, oldest first, calls
      `net.http_post('https://api.telegram.org/bot'||token||'/sendMessage', jsonb_build_object('chat_id',chat,'text',message))`
      and stores `request_id` and `sent_at`;
    - returns the count.
  - `send_test_alert() returns void`: admin only; enqueues `test:<epoch>` with the text
    `"✅ Claude monitor test alert"`, then calls `send_pending_alerts()`.
  - Cron: `cron.schedule('send-alerts','* * * * *','select send_pending_alerts()')`.
  - Execute on these functions is revoked from anon.

- [ ] **Step 1: Write failing tests:**
  - `no_token_sends_nothing` (returns 0).
  - `sends_and_marks`: create a vault secret and set `telegram_chat_id`; 2 pending alerts →
    returns 2; `sent_at` is not null; `net.http_request_queue` has 2 rows whose url starts with
    `https://api.telegram.org/bot`.
  - `test_alert_admin_only`.
- [ ] **Step 2:** Run the tests. Expected: FAIL.
- [ ] **Step 3:** Implement, enabling `pg_net` and `pg_cron`.
- [ ] **Step 4:** Run the tests. Expected: PASS.
- [ ] **Step 5:** Commit with message `feat(db): telegram sender`.

### Task 7: Maintenance, weekly summary, housekeeping

**Files:** Create `supabase/migrations/20261208000007_maintenance.sql` and
`supabase/tests/07_maintenance.test.sql`.

**Interfaces:**
- Produces:
  - `run_maintenance(p_now timestamptz default now()) returns void`, scheduled every 5 min as
    `'maintenance'`. It does:
    - **Timeout:** `in_use` accounts whose latest session `last_seen_at` is older than
      `timeout_hours` → `possibly_free`, logged `unassigned`/`timeout`.
    - **Idle backups:** an `in_use` backup whose latest session has not been `working` for more
      than `idle_alert_hours` → enqueue `idle:<acct>:<state_since epoch>` with
      `"💤 <label> has been idle on <device> for Nh while assigned."`. The idle time is measured
      from `sessions.last_working_at` (set by Task 3), or from `started_at` if that's null.
    - **Outdated reporter:** `reporter_version` below `min_reporter_version` (semver compare)
      → `outdated:<device>:<version>`.
    - **Quiet devices:** `last_seen_at` older than `quiet_device_days` and not revoked →
      `quiet:<device>:<last_seen date>`.
    - **Retention:** delete sessions, limit_samples and limit_events older than
      `retention_days`, and sent alerts older than 30 days. `assignment_log` is kept.
    - **Weekly summary:** if the local time in `summary_tz` is on `summary_dow` at
      `summary_hour`, and `last_summary_at` is more than 6 days ago → enqueue
      `summary:<date>` with `weekly_summary(p_now - 7 days, p_now)` and set `last_summary_at`.
  - `weekly_summary(p_from timestamptz, p_to timestamptz) returns text`. Plain text, with:
    - a header `"📊 Weekly Claude usage <from date>–<to date>"`;
    - one line per account with activity: `"<label> (<main|backup>): Xh active · N tokens · top: <project> · limit hits: K"`
      (active hours = sum of session spans);
    - then `"Ran out most: <device> (K times)"` when there are any limit events.
  - `db_usage() returns table(bytes bigint, limit_bytes bigint)`: admin only;
    `pg_database_size(current_database())` and `524288000`.

- [ ] **Step 1: Write failing tests** (use fixed `p_now` values):
  - `timeout_marks_possibly_free`.
  - `idle_backup_alert_once`.
  - `main_account_not_idle_alerted`.
  - `outdated_reporter_alert` (`'0.9.0' < '1.0.0'`, and `'1.10.0' > '1.9.0'`).
  - `quiet_device_alert`.
  - `retention_deletes_old_keeps_assignment_log`.
  - `summary_enqueued_once_at_configured_hour` (twice at the same hour → 1).
  - `weekly_summary_lines` (contains `'backup-1 (backup):'` and `'limit hits: 1'`).
  - `db_usage_admin_only`.
- [ ] **Step 2:** Run the tests. Expected: FAIL.
- [ ] **Step 3:** Implement and schedule with cron.
- [ ] **Step 4:** Run the tests. Expected: PASS.
- [ ] **Step 5:** Commit with message `feat(db): maintenance, summary, retention`.

### Task 8: Reporter core module

**Files:** Create `reporter/ClaudeMonitor.psm1` and `reporter/tests/ClaudeMonitor.Tests.ps1`.

**Interfaces:**
- Produces (all exported):
  - `Get-ClaudeAccount([string]$ConfigDir) -> @{email; uuid} | $null`. Reads
    `$ConfigDir\..\.claude.json` when the dir is the default `~/.claude`, else
    `$ConfigDir\.claude.json`. Returns `$null` on a missing file or missing `oauthAccount`.
  - `Get-GitBranch([string]$Cwd) -> string|$null`. Walks up to `.git`. Handles a `.git` file
    (worktree `gitdir:`) and a detached HEAD (short sha).
  - `Get-DeviceContext() -> @{computer; user; local_ip}`. `local_ip` is the first IPv4 of the
    up interface with a default gateway (`Get-NetIPConfiguration`), falling back to `$null`.
    The result is cached for 10 min in `state\device.json`.
  - `New-ReportPayload([string]$Event, [psobject]$Input, $Account, $Device, [string]$Reason) -> hashtable`.
    Matches the Task 3 contract. `project = Split-Path -Leaf cwd`. Maps:
    - `session_name`→title, `workspace.project_dir`/`cwd`→cwd, `model.id`→model, `version`→cc_version;
    - `context_window.total_input_tokens`/`total_output_tokens`→usage, `cost.total_cost_usd`→cost_usd;
    - `rate_limits.*.used_percentage`/`resets_at`→limits.
    
    It never includes any other stdin field.
  - `Test-ShouldSend([string]$SessionId, [hashtable]$Payload, [datetime]$Now) -> bool`. True if
    there's no state file, ≥ 300 s have passed since the last send, or a whole-number pct, state, model, title or project
    changed. Updates `state\<id>.json` when it returns true.
  - `Write-ReporterLog([string]$Message)`. Appends to `reporter.log`, truncating to the last
    512 KB when it exceeds 1 MB.
  - `Get-ReporterHome()`. Returns `$env:CLAUDE_MONITOR_HOME` or `%LOCALAPPDATA%\ClaudeMonitor`;
    the env override exists for tests.

- [ ] **Step 1: Write failing Pester tests**, using `TestDrive:` and
  `$env:CLAUDE_MONITOR_HOME`:
  - Returns email and uuid from a fixture `.claude.json`.
  - Returns `$null` when there's no `oauthAccount`.
  - Branch `main` from `ref: refs/heads/main`; the short sha for a detached HEAD; branch read
    through a worktree `.git` file.
  - The payload from the captured fixture (stored as `reporter/tests/fixtures/statusline.json`,
    with values copied from the spec's verified sample, email omitted) has `limits.seven_day.pct = 34`,
    `session.title = 'Claude account status monitor'`, `usage.output_tokens = 547`, and no
    `transcript_path` key anywhere.
  - Should-send: the first call is true; a second call after 10 s with the same values is false;
    after 10 s with pct 35 it's true; after 301 s it's true.
  - The log is truncated past 1 MB.
- [ ] **Step 2:** Run `npm run test:reporter`. Expected: FAIL.
- [ ] **Step 3:** Implement (strict mode, PS 5.1 syntax only: no `??` and no ternary).
- [ ] **Step 4:** Run the tests. Expected: PASS.
- [ ] **Step 5:** Commit with message `feat(reporter): core module`.

### Task 9: Reporter entry points and detached sender

**Files:** Create `reporter/statusline.ps1`, `reporter/hook.ps1`, `reporter/send.ps1`, and
`reporter/tests/EntryPoints.Tests.ps1`.

**Interfaces:**
- Consumes: Task 8 functions, and `config.json` = `{supabase_url, anon_key, device_token, config_dir, previous_statusline}`.
- Produces:
  - `statusline.ps1`. Reads stdin. If `previous_statusline` is set, runs it with the same stdin
    (`cmd /c` with a temp file as input, 2 s timeout) and prints its stdout. Otherwise it prints
    `"<label-or-email-local-part> · week N% · 5h N%"` (it omits any missing part). If
    `Test-ShouldSend` passes, it queues a send. It always exits 0.
  - `hook.ps1 -Event <session_start|prompt|stop|stop_failure|session_end>`. Reads hook stdin
    (`session_id`, `cwd`, `reason`/`error` type, depending on the event). It builds the payload
    with no usage or limits and always queues a send. It exits 0 and prints nothing (so it
    never alters Claude Code behavior).
  - Queueing a send writes the payload to `outbox\<guid>.json`, then
    `Start-Process powershell -WindowStyle Hidden -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-File',send.ps1,<file>`.
  - `send.ps1 <file>`. POSTs to `<supabase_url>/rest/v1/rpc/report` with headers `apikey` and
    `Authorization: Bearer <anon_key>` and the body `{p_token, p_payload}`, with
    `-TimeoutSec 5`. On a non-`ok` result or any exception, it logs. It always deletes the file.
    It also deletes outbox files older than 1 h.

- [ ] **Step 1: Write failing tests:**
  - `statusline.ps1`, fed the fixture, prints a line matching `week 34% · 5h 19%` and creates
    1 outbox file.
  - With `previous_statusline` set to `cmd /c echo OLD`, it prints `OLD` and still queues.
  - `hook.ps1 -Event prompt` creates an outbox payload with `event = 'prompt'` and no `usage`.
  - `send.ps1` against an unreachable URL (`http://127.0.0.1:9`) completes in < 7 s, deletes
    the file, and logs the error. Mock `Start-Process` in the entry-point tests.
  - Both entry points finish in < 1500 ms (`Measure-Command`).
- [ ] **Step 2:** Run the tests. Expected: FAIL.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Run the tests. Expected: PASS.
- [ ] **Step 5:** Commit with message `feat(reporter): status line, hooks, sender`.

### Task 10: Installer and uninstaller

**Files:** Create `reporter/install.ps1`, `reporter/uninstall.ps1`, and
`reporter/tests/Install.Tests.ps1`.

**Interfaces:**
- `install.ps1 -SupabaseUrl <url> -AnonKey <key> -DeviceToken <cam_…> [-ConfigDir <path>] [-Silent]`.
  It prompts for any missing values unless `-Silent`. It:
  - copies the scripts to `Get-ReporterHome`;
  - writes `config.json` and restricts its ACL to the current user (`icacls /inheritance:r /grant:r "$env:USERNAME:F"`);
  - merges into `<ConfigDir>\settings.json`, defaulting to `%USERPROFILE%\.claude` and creating
    it if missing:
    - `statusLine = {type:'command', command:'powershell -NoProfile -ExecutionPolicy Bypass -File "<home>\statusline.ps1"', refreshInterval:300}`.
      Any previous `statusLine.command` is saved to `previous_statusline`. A re-install never
      saves its own command;
    - hooks for SessionStart, UserPromptSubmit, Stop, StopFailure and SessionEnd, each
      appended as one matcher group `{hooks:[{type:'command', command:'powershell -NoProfile -ExecutionPolicy Bypass -File "<home>\hook.ps1" -Event <name>', timeout:10}]}`.
      Existing groups are untouched, and a re-install doesn't duplicate.
  - finishes with a test call: `report()` with event `session_start` and the current account;
    it prints the result.
- `uninstall.ps1 [-ConfigDir]`. Removes only the reporter's hook entries, restores the previous
  status line (or removes `statusLine`), and deletes the reporter home.
- JSON handling: `ConvertFrom-Json`, then `ConvertTo-Json -Depth 20`. Preserve unknown keys.
  Write UTF-8 without BOM.

- [ ] **Step 1: Write failing tests** with a `TestDrive:` config dir and `-Silent`, mocking the
  test call:
  - A missing `settings.json` is created with 5 hook events and a `statusLine` with
    `refreshInterval = 300`.
  - An existing `{"model":"opus","hooks":{"Stop":[{"hooks":[{"type":"command","command":"echo hi"}]}]}}`
    keeps `model`, and `Stop` ends up with 2 groups including `echo hi`.
  - An existing status line `my.cmd` is saved to `previous_statusline`.
  - A re-install produces no duplicate groups and doesn't overwrite `previous_statusline`.
  - Uninstall restores the original file content, compared as parsed JSON.
  - `config.json` has no BOM, and its ACL has a single explicit user entry.
- [ ] **Step 2:** Run the tests. Expected: FAIL.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Run the tests. Expected: PASS.
- [ ] **Step 5:** Commit with message `feat(reporter): installer`.

### Task 11: Panel logic (pure functions)

**Files:** Create `panel/js/logic.js` and `panel/tests/logic.test.js`.

**Interfaces (ES module exports):**
- `liveState(sessions, now) -> 'working'|'idle'|'limited'|'offline'`. Ignores ended sessions
  and sessions with `last_seen_at` older than 10 min. Precedence: working > limited > idle; with
  no live sessions → offline.
- `limitView(pct, resetsAt, reportedAt, now) -> {pct|null, label}`. If `resetsAt < now`, it
  returns `{pct:null, label:'reset since last report'}`. Otherwise `label = 'N% · resets <ddd HH:MM>'`.
  The age text is shown separately via `ago(reportedAt, now)`.
- `forecast(samples, field, resetsAt, now) -> {kind:'eta'|'safe'|'unknown', hours?}`:
  - use only samples after the last reset (the last point where the value dropped) and within
    the last 6 h;
  - with fewer than 3 points or a non-positive slope → `unknown`;
  - otherwise do a linear fit and compute the ETA to 100; if the ETA is after `resetsAt` →
    `safe`.
- `ago(ts, now) -> 'just now'|'N min ago'|'N h ago'|'N d ago'`.
- `toCsv(rows, columns) -> string`. RFC 4180 quoting.
- `groupTotals(sessions, key) -> [{key, input, output, cost, hours}]`.
- `esc(s) -> string`. HTML-escapes `& < > " '`.

- [ ] **Step 1: Write failing tests:**
  - `liveState`: working beats idle; an 11-min-old session counts as offline; an ended session is
    ignored.
  - `limitView`: a past reset gives `'reset since last report'`.
  - `forecast`: samples 10, 20, 30 at hourly intervals, with the reset 10 h out → `eta` with
    hours ≈ 7; reset 2 h out → `safe`; with a drop 50 → 5 inside the window, only
    post-drop points are used; 2 points → `unknown`.
  - `toCsv` quotes a comma and a quote.
  - `esc('<b>')` gives `'&lt;b&gt;'`.
- [ ] **Step 2:** Run `npm run test:panel`. Expected: FAIL.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Run the tests. Expected: PASS.
- [ ] **Step 5:** Commit with message `feat(panel): logic`.

### Task 12: Panel shell, auth with TOTP, overview

**Files:** Create `panel/index.html`, `panel/styles.css`, `panel/js/config.js`,
`panel/js/db.js`, `panel/js/auth.js`, `panel/js/app.js`, and `panel/js/overview.js`.

**Interfaces:**
- `db.js`: `export const db = createClient(SUPABASE_URL, SUPABASE_ANON_KEY)`, imported from
  `https://cdn.jsdelivr.net/npm/@supabase/supabase-js@2.<pinned>/+esm`.
- `auth.js`: `ensureAdmin(root) -> Promise<void>`. Flow:
  1. email/password sign-in;
  2. if `mfa.listFactors()` has no verified TOTP factor, enroll it and show the QR code;
  3. challenge and verify;
  4. resolve once `getAuthenticatorAssuranceLevel().currentLevel === 'aal2'`.
  
  It also offers sign-out.
- `app.js`: a hash router with the routes `#overview` (default), `#account-<uuid>`, `#demand`
  and `#setup`. It renders into `<main>`.
- `overview.js`: `renderOverview(main)`. Loads accounts + account_status + live sessions (last
  10 min) + `next_backup()` + 6 h of limit_samples. It renders:
  - a **Next backup** card, showing the recommendation, its reason, and the main accounts whose
    forecast gives an ETA under 12 h;
  - **Main** and **Backups** tables with these columns: label/owner, state, device · Windows
    user, project, session title, weekly bar, 5-hour bar, forecast, now, last seen;
  - device warning banners (unidentified account, no limit data, outdated, quiet).
  
  It subscribes once to Realtime changes on accounts, account_status, sessions and devices,
  re-rendering debounced by 1 s, and polls every 30 s as a fallback. All values go through
  `esc()` or `textContent`.

- [ ] **Step 1:** Implement. The design follows the spec's dashboard voice: a working table
  first, bars as HTML `%`-width rows, light and dark themes, readable at 360 px (rows stack).
- [ ] **Step 2: Verify manually.** Run `npx supabase start`, then seed the local DB with
  `supabase/seed.sql`: 2 main and 2 backup fake accounts with `example.com` emails, plus
  sessions and status. Create an admin with `npx supabase` Studio or the auth admin API, then
  serve `panel/` with `npx serve panel`. Expected:
  - the login → TOTP enroll → overview flow works;
  - a report posted with `curl` to the local `rpc/report` updates the row within 2 s.
- [ ] **Step 3:** Commit with message `feat(panel): auth and overview`.

### Task 13: Account page, demand view, setup

**Files:** Create `panel/js/account.js`, `panel/js/demand.js`, and `panel/js/setup.js`.

**Interfaces:**
- `renderAccount(main, id)`. Shows the header with current state, then:
  - assignment history (event, reason, device, project, time);
  - the session log: title, device, user, cwd, branch, local/public IP, start, end, duration,
    model, input, output, cost. Rows expand with `<details>`;
  - totals by project and by device (`groupTotals`);
  - limit events;
  - filters (date range, device, project) and **Copy CSV** (`toCsv` →
    `navigator.clipboard.writeText` on click).
- `renderDemand(main)`. Limit events over the last 30/90 days, as a count per device and per
  account (HTML bar rows), plus a weekly count table.
- `renderSetup(main)`:
  - **Accounts:** add/edit label, email, kind, owner;
  - **Devices:** a name field and **Create**, which calls `create_device`. The token is shown
    once, with a copyable install command:
    `powershell -ExecutionPolicy Bypass -File install.ps1 -SupabaseUrl … -AnonKey … -DeviceToken …`.
    There's a revoke button with an in-page confirm (`window.confirm` is blocked in some hosts,
    so use an inline confirm);
  - **Alerts:** Telegram chat id, thresholds, `summary_tz` (pre-filled from
    `Intl.DateTimeFormat().resolvedOptions().timeZone`), and **Send test**, which calls
    `send_test_alert`;
  - **Housekeeping:** retention days, timeout hours, and the `db_usage()` meter.

- [ ] **Step 1:** Implement.
- [ ] **Step 2: Verify manually** against the local seed:
  - creating a device shows the token once, and after a refresh it's gone;
  - the CSV for a seeded account pastes into a spreadsheet correctly;
  - the filters narrow the log.
- [ ] **Step 3:** Commit with message `feat(panel): account, demand, setup`.

### Task 14: Deployment docs, Pages workflow, end-to-end check

**Files:** Create `.github/workflows/pages.yml` and `supabase/seed.sql` (local only, fake
data). Complete `README.md`.

- [ ] **Step 1:** Write `pages.yml`: on push to `main`, `actions/upload-pages-artifact` with
  `path: panel`, then `actions/deploy-pages`.
- [ ] **Step 2:** Write the README sections:
  1. Create the Supabase project, then run `npx supabase link` and `npx supabase db push`.
  2. Auth settings: disable sign-ups and enable TOTP. Create the admin user, then run
     `insert into admins …`.
  3. Telegram: create the bot with BotFather, run
     `select vault.create_secret('<token>','telegram_bot_token')`, and set the chat id in Setup.
  4. Set `panel/js/config.js` (URL + anon key), push, and enable Pages (Actions source).
  5. In Setup, enter the 12 accounts and create the devices.
  6. On each device: download the `reporter/` folder and run the install command.
  7. If Supabase paused the project: restore it from the dashboard.
- [ ] **Step 3: End-to-end on this machine** (with the user's go-ahead, since it changes their
  Claude Code settings). Install the reporter against the cloud project, then open a Claude
  Code session and send one prompt. Expected:
  - this account appears `in_use` with the project `Claude Agent Monitor`;
  - weekly % matches `/usage`;
  - Working, then Idle;
  - the Telegram test alert arrives.
  
  Then `/logout`, and the account shows `free` with reason `logout`.
- [ ] **Step 4:** Run `npm run test:db && npm run test:panel && npm run test:reporter`.
  Expected: all pass.
- [ ] **Step 5:** Commit with message `docs: setup and deployment`.

---

## Notes for the executor

- Creating the GitHub repo, pushing, creating the Supabase cloud project, and installing the
  reporter on this machine are outward-facing steps. Confirm each with the user before doing it.
- Never commit `supabase/.temp`, real emails, tokens or `.env` files. `seed.sql` uses
  `example.com` only.
