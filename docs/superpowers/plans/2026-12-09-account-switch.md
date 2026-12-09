# Account Switch Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Joe can move a stopped Claude Code session (or all stopped sessions of one account on one PC) to another account from the dashboard: unattended when the PC already holds a valid login for it, otherwise by asking the developer to sign in; the same conversation resumes and continues.

**Architecture:** The database holds switch requests and each PC's known logins. A per-user Scheduled Task on each PC polls an anon RPC every minute, and for each request closes the stuck session's Claude Code process, copies its transcript into the target account's own config folder (`%USERPROFILE%\.claude-accounts\<label>`), opens a new window running `claude --resume <id> "Continue where you left off."`, and reports the result. Completion is detected when the session reports under the target account. Telegram messages go through the existing alert queue.

**Tech Stack:** Supabase Postgres (plpgsql, pg_cron, pgTAP), PowerShell 5.1 + Pester 5, plain ES modules + `node --test`.

**Spec:** `docs/superpowers/specs/2026-12-09-account-switch-design.md` (builds on `2026-12-08-backup-account-monitor-design.md` and `2026-12-09-dashboard-insights-design.md`)

## Global Constraints

- Applied migrations (`20261208*`, `20261209000001..04`) are never edited. New SQL: `supabase/migrations/2026121000000N_*.sql`; changed functions use `create or replace`.
- SECURITY DEFINER + `set search_path = public` (`public, extensions` where citext email matching is used). Admin RPCs start `if not is_admin() then raise exception 'forbidden' using errcode = '42501'; end if;`, revoke from public, anon, grant authenticated. Device RPCs: first line `dev := device_from_token(p_token); if dev.id is null then return 'bad_token'` (or jsonb `{"error":"bad_token"}`), revoke from public, grant anon, authenticated. Internal functions revoked from public, anon, authenticated.
- RLS on every new table, `for select to authenticated using (is_admin())`, no write policies.
- Credentials rule (spec Anti-goals): no table, RPC, payload, log line or Telegram text ever contains a password, sign-in code, token or `.credentials.json` content. The reporter never reads `.credentials.json`; login state comes only from `claude auth status --text` (fields `Email`, `Sign-in ends`, exit code).
- The PC never executes server-supplied text. From the server it uses only: request id (bigint), session id (must match `^[0-9a-fA-F-]{36}$`), target email (matched against local `claude auth status` output), target label (sanitised to `[A-Za-z0-9._-]`, max 40, for a folder name), mode (`auto`|`developer`). The cwd comes from the local transcript, never from the server.
- Fixed texts (exact):
  - continue prompt: `Continue where you left off.`
  - status-line notice: `⚠ Joe is moving this session to <label>: sign in when the new window opens`
  - toast title `Claude monitor`, body `Joe is moving "<title>" to <label>. Sign in when the new window opens.`
  - Telegram (title = coalesce(nullif(sessions.title,''), nullif(sessions.project,''), left(session_id, 8))):
    `🔁 <device>: switching "<title>" to <label>…` (started), `🔑 <device>: "<title>" is waiting for a sign-in to <label>` (needs_sign_in), `✅ <device>: "<title>" now running on <label>` (done), `⚠️ <device>: switch to <label> failed (<reason>)` (failed), `⚠️ <device>: "<title>" signed in to <other label> instead of <label>` (wrong_account), `⌛ <device>: switch to <label> expired` (expired). Alert key `switch:<id>:<status>`.
- Request statuses: `pending`, `picked_up`, `started`, `needs_sign_in`, `done`, `failed`, `wrong_account`, `expired`, `cancelled`. Open = pending, picked_up, started, needs_sign_in. Failure reasons: `no_transcript`, `no_cwd`, `launch_error`, `bad_request`.
- Reporter version becomes `1.1.0`; the panel and `request_switch` treat devices with `reporter_version` < 1.1.0 as not switch-capable.
- Suites stay green: `npm run test:db` (after `npx supabase db reset`; baseline 286), `npm run test:panel` (29), `npm run test:reporter` (88). Reporter tests never touch the real `%USERPROFILE%\.claude*`, `%LOCALAPPDATA%\ClaudeMonitor`, Task Scheduler, or launch `claude`: use temp dirs, `CLAUDE_MONITOR_HOME`, a temp `USERPROFILE`, and injectable script blocks/mocks for `claude auth status`, process lookup, `Start-Process`, `Stop-Process`, and `Register-ScheduledTask`.
- Panel builds DOM only with `h()`. Commits end with `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`.

## Review Focus

1. Two requests racing for the same free account (two admins/tabs, or two sessions in one "Switch these N" call plus another call) must not both reserve it for different devices; one batch to one account on one device is fine — Task 1 test.
2. A PID reused by an unrelated process after Claude Code exited must never be killed: the recorded start time must match — Task 3 test.
3. The target folder name colliding with an existing folder that is signed in to a different email must not be reused — Task 4 test.
4. The PC offline: requests expire (pending/picked_up after 10 min, started/needs_sign_in after 2 h) and release the reservation — Task 2 test.
5. Server text with path or command characters (label `..\..\x`, session id `x; rm`) must be rejected or sanitised, never used raw — Task 5 test.

---

### Task 1: Switch tables and admin RPCs

**Files:**
- Create: `supabase/migrations/20261210000001_switch.sql`
- Modify: `supabase/tests/support/helpers.inc` (truncate `switch_requests`, `device_logins`)
- Test: `supabase/tests/13_switch_admin.test.sql`

**Interfaces:**
- Produces table `switch_requests(id bigserial pk, device_id uuid → devices on delete cascade, session_row bigint → sessions(id) on delete set null, session_id text not null, from_account uuid → accounts on delete set null, to_account uuid not null → accounts on delete cascade, mode text check in ('auto','developer'), status text not null default 'pending' check (the 9 statuses), reason text, created_at, created_by uuid, picked_up_at, updated_at timestamptz)`; partial unique index on `(device_id, session_id)` where status is open.
- Produces table `device_logins(device_id uuid → devices on delete cascade, account_id uuid → accounts on delete cascade, signed_in boolean not null, ends_at timestamptz, reported_at timestamptz not null, primary key (device_id, account_id))`.
- Produces `version_at_least(v text, min text) returns boolean` (immutable, numeric dot-part compare, null/garbage → false).
- Produces `account_blocked(p_account uuid, p_now timestamptz default now()) returns boolean` (account_status window ≥ 100 with future reset, or unresolved non-unknown limit_event with resets_at > p_now) — internal; reuse the rule from `notify_available_again()` without changing that function.
- Produces admin RPC `switch_options(p_sessions bigint[]) returns jsonb`:
  `{ "device": {"id","name","capable":bool}, "sessions": [{"id","session_id","title","account_label","state"}], "accounts": [{"id","label","kind","group":"ready"|"sign_in"|"unavailable","reason":text|null,"five_hour_pct","seven_day_pct","resets_at"}] }`. All sessions must be on one device (else exception `sessions on different devices`, errcode 22023). Accounts: every account except the sessions' current account(s), ordered backups first then mains, then label. `unavailable` reasons: `at limit until <iso>` (account_blocked), `in use on <device name>` (state in_use and current_device_id ≠ this device), `being switched to <device name>` (open request to it from another device). Otherwise `ready` if a `device_logins` row for this device has signed_in and (ends_at null or > now()), else `sign_in`.
- Produces admin RPC `request_switch(p_sessions bigint[], p_account uuid, p_mode text) returns bigint[]` (new request ids). Locks the target account row (`for update`) then re-checks availability; raises errcode 22023 with messages `account not available`, `device not switch-capable`, `session not switchable` (ended, or working with last_working_at within 2 × idle_alert_hours), `switch already in progress` (an open non-pending request for that device+session). Cancels an older `pending` request for the same device+session. Inserts one row per session, `created_by = auth.uid()`; queues no alert.
- Produces admin RPC `cancel_switch(p_id bigint) returns void` (pending → cancelled only).

- [ ] **Step 1: Write failing tests** in `13_switch_admin.test.sql`:
  - `options_groups`: device v1.1.0 with a device_logins row for backup A (signed_in, ends tomorrow), backup B no row, backup C at 100% with future reset, main D in use on another device → groups ready/sign_in/unavailable/unavailable with the reasons above; order backups first.
  - `options_expired_login_is_sign_in`: ends_at yesterday → `sign_in`.
  - `request_creates_rows`: two sessions of one account → two pending rows, same to_account, mode stored.
  - `request_reserves`: after a request to A from device 1, `switch_options` for a session on device 2 shows A `unavailable` with `being switched to <device 1>`; `request_switch` to A from device 2 raises `account not available`.
  - `request_rejects_old_reporter`: device reporter_version 1.0.0 → `device not switch-capable`.
  - `request_rejects_working_and_ended`.
  - `request_replaces_pending`: second request for the same session cancels the first.
  - `request_busy`: open picked_up request → `switch already in progress`.
  - `admin_only`: anon and non-aal2 calls raise 42501 for the three RPCs.
- [ ] **Step 2:** `npx supabase db reset` then `npm run test:db` → the new tests fail.
- [ ] **Step 3:** Implement the migration.
- [ ] **Step 4:** `npm run test:db` → all pass (286 + new).
- [ ] **Step 5:** Commit `feat(db): switch requests, device logins, admin switch RPCs`.

### Task 2: Device RPCs, completion, expiry, alerts

**Files:**
- Create: `supabase/migrations/20261210000002_switch_device.sql`
- Test: `supabase/tests/14_switch_device.test.sql`

**Interfaces:**
- Consumes Task 1 tables/functions.
- Produces anon RPC `next_switch(p_token text) returns jsonb`: `{"error":"bad_token"}` | `{"error":"rate_limited"}` | `{"requests":[{"id","session_id","mode","email","label","title"}],"logins_due":bool}`. Returns all `pending` requests for the device (oldest first, max 10) and marks them `picked_up` (`picked_up_at = now()`). `logins_due` = no device_logins row for the device reported in the last 60 minutes. Rate limit: 120 calls per device per rolling hour (own counter columns `devices.poll_window_start`, `devices.poll_count`).
- Produces anon RPC `switch_result(p_token text, p_id bigint, p_status text, p_reason text) returns text` → `ok` | `bad_token` | `bad_payload` | `not_found` | `rate_limited`. Only the device's own requests in `picked_up` (→ started|needs_sign_in|failed) or `needs_sign_in` (→ started). Reason must be one of the four failure reasons when failed, else null. Queues the Telegram alert for the new status.
- Produces anon RPC `report_logins(p_token text, p_logins jsonb) returns text` → `ok` | `bad_token` | `bad_payload` | `rate_limited`. Payload: array (≤ 50) of `{"email":string,"signed_in":bool,"ends_at":string|null}`; replaces all device_logins rows of the device; unknown emails ignored (citext match). switch_result + report_logins share 60 per hour (`devices.rpc_window_start`, `devices.rpc_count`).
- Produces trigger `sessions_switch_done` AFTER INSERT OR UPDATE OF account_id, last_seen_at ON sessions: for an open request with same device_id and session_id (status picked_up, started or needs_sign_in): NEW.account_id = to_account → `done`; NEW.account_id not in (from_account, to_account) → `wrong_account`. Queues the alert. Must never raise into `report()` (wrap body like `record_activity`).
- Produces `expire_switches(p_now timestamptz default now()) returns void` (internal) and cron `'switch-expiry'` every minute: pending or picked_up older than 10 min (by created_at / picked_up_at) → expired; started/needs_sign_in with updated_at older than 2 h → expired. Queues the expired alert.

- [ ] **Step 1: Write failing tests** in `14_switch_device.test.sql`:
  - `next_switch_picks_up` (returns email+label, status becomes picked_up, second call returns empty list), `next_switch_bad_token`, `next_switch_rate_limit` (121st call in an hour → rate_limited).
  - `next_switch_logins_due` true without logins, false right after `report_logins`.
  - `report_logins_replaces` (second report drops a row), `report_logins_ignores_unknown`, `report_logins_bad_payload` (not an array; 51 entries; signed_in not boolean).
  - `result_transitions`: picked_up→needs_sign_in→started ok; started→failed rejected (`not_found`); other device's request → `not_found`; failed with reason `rm -rf` → bad_payload.
  - `done_on_report`: `report()` for the session id under to_account → done, alert `switch:<id>:done` with the exact ✅ text.
  - `wrong_account_on_report`.
  - `report_still_ok_when_trigger_fails` (e.g. drop the alert function's grant or force an error path) → `report()` returns 'ok'.
  - `expiry`: pending 11 min old → expired; needs_sign_in updated 3 h ago → expired; reservation released (switch_options shows the account available again).
  - `cron_job_exists`: one `cron.job` named `switch-expiry`.
- [ ] **Step 2:** reset + run → fail. **Step 3:** implement. **Step 4:** all pass.
- [ ] **Step 5:** Commit `feat(db): device switch RPCs, completion trigger, expiry`.

### Task 3: Reporter — remember each session's Claude Code process

**Files:**
- Modify: `reporter/ClaudeMonitor.psm1`, `reporter/hook.ps1`
- Test: `reporter/tests/SessionProcess.Tests.ps1`

**Interfaces:**
- Produces `Find-ClaudeProcess [-StartPid <int>] [-GetProcess <scriptblock>] -> @{ pid=int; started=string(ISO 8601 UTC) } | $null`: walks parents from the hook's PowerShell (default `$PID`) up to 6 levels via `Win32_Process.ParentProcessId`, returns the first whose name is `claude.exe` or `node.exe`. `-GetProcess` (pid → object with Name, ParentProcessId, CreationDate) is injectable for tests.
- Produces `Save-SessionProcess -SessionId <string> -Process <hashtable>` / `Get-SessionProcess -SessionId -> hashtable|$null` storing `process_pid`, `process_started` in the existing `state\<sid>.json` (keep existing keys).
- Produces `Stop-SessionProcess -SessionId <string> [-GetProcess] [-Stop <scriptblock>] -> 'stopped'|'not_running'`: stops only if a live process has that PID **and** the same creation time; waits up to 10 s.
- hook.ps1: on `session_start` always, on `prompt` only when no process is saved yet, call Find + Save. Must keep hook time low (one CIM query chain) and never throw.

- [ ] **Step 1: Write failing tests:** parent chain powershell → cmd → claude.exe found; no claude in 6 levels → $null; Save keeps `account_email`; `Stop` with matching start → calls Stop once → 'stopped'; PID alive but start time differs → never calls Stop → 'not_running'; no such PID → 'not_running'.
- [ ] **Step 2:** `npm run test:reporter` → fail. **Step 3:** implement. **Step 4:** pass.
- [ ] **Step 5:** Commit `feat(reporter): remember each session's Claude Code process`.

### Task 4: Reporter — account folders, login check, transcript copy

**Files:**
- Create: `reporter/Switch.psm1` (imported by switch.ps1; keeps ClaudeMonitor.psm1 smaller)
- Test: `reporter/tests/Switch.Tests.ps1`

**Interfaces:**
- `Get-AccountsRoot -> string` = `%USERPROFILE%\.claude-accounts`.
- `ConvertTo-SafeLabel [string] -> string` (`[^A-Za-z0-9._-]` → `_`, trim dots, max 40, empty → `account`).
- `Get-LoginStatus -ConfigDir <string> [-Run <scriptblock>] -> @{ email=string|$null; signed_in=bool; ends_at=string|$null }`: runs `claude auth status --text` with `CLAUDE_CONFIG_DIR` set (child process env only), parses `Email:` and the ISO time in parentheses on `Sign-in ends:`; exit code ≠ 0 → signed_in false. `-Run` injectable (returns @{ExitCode; Output}).
- `Get-KnownFolders [-Config] -> string[]`: the reporter's installed config dirs (config_dirs entries, else default `~\.claude`) plus every directory directly under Get-AccountsRoot.
- `Get-LoginReport [-Run] -> array of @{email; signed_in; ends_at}` over Get-KnownFolders (skip folders with no email; dedupe by email, signed-in wins).
- `Resolve-TargetFolder -Email -Label [-Run] -> @{ folder; signed_in }`: a known folder whose login email equals Email (case-insensitive) and is signed in wins; else `Get-AccountsRoot\<SafeLabel>` if it does not exist or has no email or the same email; else `<SafeLabel>-2`, `-3`…; creates the folder.
- `Find-Transcript -SessionId [-Folders] -> @{ path; project_dir_name; cwd } | $null`: newest `<folder>\projects\*\<sid>.jsonl`; cwd = the `cwd` field of the last JSONL line that has one.
- `Sync-AccountFolder -Source <normal folder> -Target <folder> -Cwd <string>`: copies `settings.json`, `CLAUDE.md`, `commands`, `agents`, `skills` (overwrite; skip missing); never `.credentials.json`; in Target `.claude.json` sets `projects["<cwd with / separators>"].hasTrustDialogAccepted = true` only if Source `.claude.json` has it true for that cwd (case-insensitive key match); registers Target in the reporter config `config_dirs` with the Source entry's previous_statusline values (reuse install's config writer or Get-ConfigDirEntries shape).
- `Copy-Transcript -Transcript <hashtable> -Target <folder>`: copies the jsonl (and a sibling `<sid>` folder if present) to `<Target>\projects\<project_dir_name>\`, overwriting an older copy; no-op when the transcript already lives in Target.

- [ ] **Step 1: Write failing tests** (temp USERPROFILE and folders; fake `-Run`): status parse signed in / not logged in; SafeLabel on `..\..\x`, `aiagent7`, `ä b`; Resolve prefers a signed-in normal folder with the target email; name collision with another email → `-2` (Review Focus 3); Find-Transcript picks newest copy and reads cwd; Sync copies settings but not `.credentials.json`; trust copied only when Source trusted; config_dirs gains Target; Copy-Transcript places file under same project dir name.
- [ ] **Step 2:** fail. **Step 3:** implement. **Step 4:** pass.
- [ ] **Step 5:** Commit `feat(reporter): account folders, login check, transcript copy`.

### Task 5: Reporter — the switch runner

**Files:**
- Create: `reporter/switch.ps1` (Scheduled Task entry; never throws; logs results only, never texts), `reporter/switch-launch.vbs` (runs switch.ps1 hidden: `powershell -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "<home>\switch.ps1"`, window style 0)
- Modify: `reporter/Switch.psm1`, `reporter/statusline.ps1`
- Test: `reporter/tests/SwitchRunner.Tests.ps1`

**Interfaces:**
- `Invoke-SwitchPoll [-Call <scriptblock>] [-Now]`: calls `next_switch`; if `logins_due` sends `report_logins` with Get-LoginReport; runs `Invoke-Switch` for each request in order; sends one more login report after any switch.
- `Invoke-Switch -Request <obj> [-Call] [-Launch <scriptblock>] [-Notify <scriptblock>] [-Sleep <scriptblock>]`:
  1. Validate (session id regex, mode in auto/developer, email non-empty) else result `failed`/`bad_request`.
  2. Find-Transcript → else `failed`/`no_transcript`; cwd must exist → else `failed`/`no_cwd`.
  3. Resolve-TargetFolder; `needsSignIn = -not signed_in`.
  4. If mode is `developer` or needsSignIn: write the notice for that session (state key `switch_notice` = exact status-line text, `switch_notice_until` = now + 10 min), show the toast (WinRT `ToastNotificationManager`, any failure ignored), sleep 30 s.
  5. Sync-AccountFolder (Source = the folder holding the transcript, Target), Copy-Transcript, Stop-SessionProcess.
  6. Launch: `Start-Process powershell -WorkingDirectory <cwd> -ArgumentList '-NoExit','-NoProfile','-Command', <script>` where script sets `$env:CLAUDE_CONFIG_DIR='<folder>'` and runs `claude --resume <sid> 'Continue where you left off.'` (single quotes escaped by doubling) → on exception `failed`/`launch_error`.
  7. Report `needs_sign_in` if needsSignIn else `started`.
- statusline.ps1: when the session's state has `switch_notice` and `switch_notice_until` is in the future, print that text instead of the normal line (report logic unchanged).

- [ ] **Step 1: Write failing tests** (all side effects injected): auto + signed-in target → order Sync, Copy, Stop, Launch, result `started`, no toast/sleep; auto + not signed in → toast, sleep 30, result `needs_sign_in`; developer + signed in → toast and sleep, `started`; missing transcript → `failed`/`no_transcript`, no Stop; label `..\..\x` → folder stays under accounts root; session id `x; rm` → `failed`/`bad_request`, nothing launched (Review Focus 5); launch script contains the exact continue text and doubled single quotes for a cwd with `'`; statusline prints the notice while valid and the normal line after expiry; logins_due → report_logins called once.
- [ ] **Step 2:** fail. **Step 3:** implement. **Step 4:** pass.
- [ ] **Step 5:** Commit `feat(reporter): switch runner`.

### Task 6: Install/uninstall — scheduled task, version 1.1.0

**Files:**
- Modify: `reporter/install.ps1`, `reporter/uninstall.ps1`, `reporter/ClaudeMonitor.psm1` (`$script:ReporterVersion = '1.1.0'`)
- Test: `reporter/tests/Install.Tests.ps1`

**Interfaces:**
- install.ps1 copies `switch.ps1`, `switch-launch.vbs`, `Switch.psm1`; registers per-user task `ClaudeMonitor switch` (trigger: at logon + repeat every 1 minute indefinitely; action `wscript.exe "<home>\switch-launch.vbs"`; principal current user, `LogonType Interactive`; settings: no battery stop, `MultipleInstances IgnoreNew`, execution time limit 10 min); re-install replaces it. Registration goes through an injectable function (`Register-SwitchTask`) so tests never touch Task Scheduler; `-SkipSwitchTask` switch for tests/CI.
- uninstall.ps1 removes the task and the reporter's `config_dirs` entries for folders under `.claude-accounts`; never deletes `.claude-accounts`.

- [ ] **Step 1: Write failing tests:** install copies the 3 new files; Register-SwitchTask called once with the vbs path; update mode re-registers; uninstall calls the unregister function and leaves `.claude-accounts` in place; reporter version in payloads is 1.1.0.
- [ ] **Step 2:** fail. **Step 3:** implement. **Step 4:** pass (all reporter suites).
- [ ] **Step 5:** Commit `feat(reporter): scheduled switch task, version 1.1.0`.

### Task 7: Panel logic for switching

**Files:**
- Modify: `panel/js/logic.js`
- Test: `panel/tests/logic.test.mjs`

**Interfaces:**
- `switchable(session, device, now, idleAlertHours) -> boolean`: device reporter_version ≥ 1.1.0 (`semverLt`), session not ended, not working-and-fresh (same rule as the DB).
- `stuckGroups(sessions, devices, now, idleAlertHours) -> [{device_id, account_id, session_ids:[bigint]}]`: per (device, account) with ≥ 2 switchable sessions (for "Switch these N").
- `optionGroups(options) -> {ready:[], sign_in:[], unavailable:[]}` preserving server order.
- `switchStatusText(req) -> string`: `Waiting for the PC…` (pending), `PC is switching…` (picked_up), `Started on <label>` (started), `Waiting for sign-in to <label>` (needs_sign_in), `Running on <label>` (done), `Failed: <reason>` (failed), `Signed in to another account` (wrong_account), `Expired` (expired), `Cancelled` (cancelled).

- [ ] **Step 1:** failing tests for each function (version 1.0.0 → not switchable; working 1 h ago with idle 3 → not; limited → yes; groups only when ≥ 2; every status text). **Step 2:** fail. **Step 3:** implement. **Step 4:** pass. **Step 5:** Commit `feat(panel): switch logic`.

### Task 8: Panel UI — Switch buttons, picker, status, logins

**Files:**
- Create: `panel/js/switch.js` (`openSwitchPicker(sessionRowIds, onDone)`, `switchStatusBadge(req)`)
- Modify: `panel/js/overview.js` (load open/recent `switch_requests` as optional data; Switch button per session subrow when `switchable`; `Switch these N` on an account row group from `stuckGroups`; status badge next to a session with a recent request), `panel/js/account.js` (Switch button in the Sessions list), `panel/js/setup.js` (device row: `Signed in here: a, b (ends 8 Jan)` from `device_logins`), `panel/styles.css`

**Interfaces:**
- Consumes `switch_options`, `request_switch`, `cancel_switch`, tables `switch_requests`, `device_logins`, Task 7 functions.
- Picker: a `<dialog>` built with `h()`: sessions being moved, three groups (Ready now / Needs a sign-in on the PC once / Not available with reason, disabled), each line `label · kind · 5h x% · week y%`; after choosing a line, two buttons `Auto switch` and `Send to developer` (both enabled for ready and sign_in; Auto on a sign_in account shows the note `This PC is not signed in to <label> yet: the developer will be asked to sign in.`); errors from the RPC shown in the dialog; Cancel button for a pending request.

- [ ] **Step 1:** `node --check` each changed module and `npm run test:panel` green (no DOM harness, per earlier ruling); then serve `panel/` locally (`npx.cmd http-server panel -p 8080` or `python -m http.server`) and confirm the modules load without console errors on the login page.
- [ ] **Step 2:** Commit `feat(panel): switch picker and status`.

### Task 9: Docs and in-dashboard help

**Files:**
- Modify: `README.md` (new section "Switch a session to another account": what Auto and Send to developer do; the first sign-in per account per PC and the `.claude-accounts\<label>` folders; how to remove one (`$env:CLAUDE_CONFIG_DIR=...; claude auth logout`, then delete the folder); limits: old window/tab stays, approvals wait for a person, logins end; the Terms grey-area note; update all PCs to reporter 1.1.0 with the update command), `panel/js/setup.js` install box unchanged except mention that updating enables switching.

- Create: `panel/js/help.js` (`renderHelp(main)`, static content built with `h()`), route `#/help` and a `Help` nav link (follow how `app.js` routes Setup/Demand). Sections, in plain simple English: "Install on a new PC" (points to Setup > Install the reporter), "Update a PC" (the update command with Copy), "Switch a stuck session" (Auto switch vs Send to developer, first sign-in per account per PC, what the developer sees, what the Telegram messages mean), "Notify Joe from Claude Code" (`/notify-joe` usage with and without a condition), "Warnings and how to clear them", "Remove an account login from a PC".

- [ ] **Step 1:** Write the README section and the Help page; check every command against the code; `node --check` + `npm run test:panel`. **Step 2:** Commit `docs: account switch and dashboard help`.
