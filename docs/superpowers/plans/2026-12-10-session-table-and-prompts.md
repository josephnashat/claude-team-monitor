# Session Table and Prompts Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Each account's expanded session list becomes a multi-select table with "Switch selected" and "Send prompt to selected"; a prompt reopens the chosen session with Joe's text and the final answer comes back to the dashboard (kept 7 days).

**Architecture:** Prompts reuse the switch machinery: a `switch_requests` row with `kind = 'prompt'` targets the session's own account; the PC's existing poll/batch warning/safe stop/launch path runs it with Joe's text instead of the fixed continue prompt; the reporter's Stop hook sends the turn's final text back through the outbox to a new device RPC.

**Tech Stack:** Supabase Postgres (plpgsql, pg_cron, pgTAP), PowerShell 5.1 + Pester 5, plain ES modules + `node --test`.

**Spec:** `docs/superpowers/specs/2026-12-10-session-table-and-prompts-design.md` (builds on `2026-12-09-account-switch-design.md`)

## Global Constraints

- Applied migrations (`20261208*`, `20261209*`, `20261210000001..02`) are never edited. New SQL: `supabase/migrations/20261210000003_prompts.sql`; changed functions use `create or replace`.
- SECURITY DEFINER + pinned search_path; admin RPCs start with the `is_admin()` 42501 check, revoke from public, anon, grant authenticated; device RPCs start with `device_from_token` → `bad_token`, revoke from public, grant anon, authenticated; RLS admin select only.
- Prompt text: trimmed, 1–2000 characters. Answer stored: first 8000 characters, plus `\n(cut)` when longer; empty → `(no text answer)`. Prompt and answer text are nulled after 7 days (cron `prompt-purge`, hourly). Telegram never carries prompt or answer text.
- Exact texts:
  - status-line notice: `⚠ Joe sent a prompt to this session: it will reopen in a new window`
  - toast body: `Joe sent a prompt to "<title>". It will reopen in a new window.` (title fallback `this session`)
  - Telegram: `💬 <device>: "<title>" answered`, `⚠️ <device>: prompt to "<title>" failed (<reason>)`, `⌛ <device>: prompt to "<title>" expired` (title fallback chain as in switch_alert). Keys `prompt:<id>:<status>`.
  - row reasons: `busy working`, `update the reporter on this PC`, `moved to <label>`, `switch in progress`, `account at limit: switch it instead`
- Statuses for prompts: pending, picked_up, started, answered, failed, expired, cancelled. New failure reason `not_signed_in` (prompts only).
- The prompt text reaches Claude Code only as the `--resume` prompt argument; it is never parsed by a shell: the runner writes it to `%LOCALAPPDATA%\ClaudeMonitor\prompts\<id>.txt` (UTF-8), and the launch script reads it with `[IO.File]::ReadAllText` into a variable that is passed to `claude`; embedded double quotes must survive Windows PowerShell 5.1 native-argument passing (escape `"` as `\"` and handle trailing backslashes) — test with quotes, `$`, backticks, newlines, `;`, `&`, `|`.
- Reporter version 1.2.0; prompts require ≥ 1.2.0, switch stays ≥ 1.1.0.
- Panel DOM only via `h()`. Commits end with `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`.
- Suites stay green: `npm run test:db` after `npx supabase db reset` (baseline 410), `npm run test:panel` (36), `npm run test:reporter` (178). Reporter tests never touch real `~\.claude*`, `%LOCALAPPDATA%\ClaudeMonitor`, Task Scheduler, or launch `claude`/windows.

## Review Focus

1. Prompt text with quotes, `$(...)`, backticks, `"; calc; "`, newlines must reach `claude` byte-identical and never execute — Task 2 test.
2. A prompt to a session whose account is at its limit must be refused (server and panel) before any window is replaced — Tasks 1 and 4 tests.
3. The `sessions_switch_done` trigger must not turn a prompt request into `done` — Task 1 test.
4. The Stop hook must send the answer only for the first Stop after the prompt window opened, then clear the marker — Task 3 test.
5. Prompt/answer text older than 7 days is nulled; rows stay — Task 1 test.

---

### Task 1: Database — prompt requests, answer RPC, purge

**Files:**
- Create: `supabase/migrations/20261210000003_prompts.sql`
- Test: `supabase/tests/15_prompts.test.sql`

**Interfaces:**
- `switch_requests` gains `kind text not null default 'switch' check (kind in ('switch','prompt'))`, `prompt text`, `answer text`, `answered_at timestamptz`; status check adds `answered`; mode check allows null for prompts; reason check adds `not_signed_in`.
- Admin RPC `request_prompt(p_sessions bigint[], p_text text) returns bigint[]`: sessions may be on different devices; per session: device capable for prompts (not revoked, `version_at_least(reporter_version,'1.2.0')`) else `device not prompt-capable`; not ended; not working-and-fresh (same rule as request_switch, null last_working_at = fresh); not superseded (same rule as request_switch) ; no open request for (device, session_id) else `switch already in progress`; account not blocked (`account_blocked`) else `account at limit`; text trimmed 1–2000 else `bad prompt`. All errors errcode 22023. Inserts kind 'prompt', to_account = from_account = session's account, mode null.
- `next_switch` (create or replace): each request also carries `"kind"` and, for prompts, `"prompt"`.
- `switch_result`: for prompts accepts picked_up → started | failed (reasons incl. `not_signed_in`); alerts use the prompt texts for failed.
- Device RPC `prompt_answer(p_token text, p_id bigint, p_answer text) returns text` → ok | bad_token | bad_payload | not_found | rate_limited (shared 60/h budget): own device, kind prompt, status started (or picked_up); stores capped answer, `answered_at`, status `answered`; queues `💬` alert.
- `switch_on_session_report` (create or replace): ignores kind 'prompt'.
- `expire_switches` (create or replace): prompt rows started/picked_up older than 2 h → expired with the ⌛ prompt text.
- `purge_prompt_text(p_now timestamptz default now())` + cron `prompt-purge` hourly: null prompt/answer where created_at < p_now − 7 days.

- [ ] **Step 1: Failing tests:** request_prompt happy path (two sessions on two devices → two rows kind prompt); refuses old reporter, working, ended, at-limit account (`account at limit`), empty/2001-char text, superseded row, open request; next_switch returns kind+prompt; prompt_answer stores, caps at 8000 + `(cut)`, empty → `(no text answer)`, other device → not_found, alert text exact; report() under the same account does NOT mark the prompt done; expiry after 2 h; purge nulls text after 7 days and keeps the row; switch_result `failed`/`not_signed_in` accepted for prompts and rejected for switch rows.
- [ ] **Step 2:** reset + run → fail. **Step 3:** implement. **Step 4:** all pass. **Step 5:** Commit `feat(db): prompt requests and answers`.

### Task 2: Reporter — run prompt requests

**Files:**
- Modify: `reporter/Switch.psm1`, `reporter/ClaudeMonitor.psm1` (version `1.2.0`; state keys `prompt_request_id`, `prompt_opened_at` kept by Test-ShouldSend)
- Test: `reporter/tests/SwitchRunner.Tests.ps1`, `reporter/tests/ClaudeMonitor.Tests.ps1`

**Interfaces:**
- `Invoke-SwitchPoll`/`New-SwitchPlan` handle `kind = 'prompt'`: validate session id, prompt (string, 1–2000 chars after trim); target folder = the folder holding the transcript (no sync, no copy, no trust change); `Get-LoginStatus` of that folder must be signed in else result `failed`/`not_signed_in` before any notice or stop.
- Warning uses the prompt notice/toast texts (one toast and one 30 s wait per batch shared with switch requests).
- Then Stop (still_running → `failed`/`launch_error`), write `prompts\<id>.txt`, save state `prompt_request_id`=<id>, `prompt_opened_at`=now for that session, launch, report `started`.
- `New-PromptResumeScript -SessionId -Folder -Cwd -PromptFile -> string`: sets CLAUDE_CONFIG_DIR, Set-Location -LiteralPath, reads the file into `$p`, escapes for native args, runs `claude --resume <sid> $p`, then deletes the file. Launch args as for switch (`-WorkingDirectory $env:USERPROFILE`, `-ExecutionPolicy Bypass`).

- [ ] **Step 1: Failing tests:** prompt request → order Stop, write file, launch; no Sync/Copy; not signed in → failed/not_signed_in, no stop, no launch; prompt over 2000 → bad_request; mixed batch (1 switch + 1 prompt) → one sleep; Review Focus 1: run the generated script's argument-building part with a fake `claude` (a tiny script that writes its args to a file) and assert the received prompt equals the original for `He said "hi" $(calc) ` + "`" + `n; & | 'x'` and a multi-line prompt; version 1.2.0 in payloads.
- [ ] **Step 2:** fail. **Step 3:** implement. **Step 4:** pass. **Step 5:** Commit `feat(reporter): run prompt requests`.

### Task 3: Reporter — send the answer from the Stop hook

**Files:**
- Modify: `reporter/hook.ps1`, `reporter/send.ps1`, `reporter/ClaudeMonitor.psm1`
- Test: `reporter/tests/PromptAnswer.Tests.ps1`

**Interfaces:**
- `Get-LastAssistantText -TranscriptPath <string> -Since <datetime> -> string`: reads the JSONL; returns the concatenated `text` parts of the last assistant message written after `Since` (entries `type = 'assistant'`, `message.content[]` items with `type = 'text'`); '' when none. Verify the shape against a real transcript on this PC before coding (any `~\.claude\projects\*\*.jsonl`) and note the observed shape in the report; tests use a fixture built from that shape with no real content.
- hook.ps1 on `stop`: if the session state has `prompt_request_id`, compute the answer from `transcript_path` (hook input) since `prompt_opened_at`, queue an outbox item `{ "rpc": "prompt_answer", "id": <id>, "answer": <text> }`, then remove both state keys. Never throws, never prints.
- send.ps1: items with `rpc = 'prompt_answer'` call `prompt_answer(p_token, p_id, p_answer)`; everything else unchanged (report).
- Logs never contain the answer or prompt.

- [ ] **Step 1: Failing tests:** stop with marker → one outbox item with id and text, keys cleared; second stop → nothing; stop without marker → only the normal report; tool-use-only turn → empty answer; send.ps1 routes the item to prompt_answer (inject the call); log has no text.
- [ ] **Step 2:** fail. **Step 3:** implement. **Step 4:** pass. **Step 5:** Commit `feat(reporter): send prompt answers`.

### Task 4: Panel logic

**Files:**
- Modify: `panel/js/logic.js`
- Test: `panel/tests/logic.test.mjs`

**Interfaces:**
- `rowBlockReason(session, device, ctx) -> string|null` with ctx `{ now, idleAlertHours, sessions, requests, accountsById, blockedAccountIds }` returning the exact row reasons (order: moved, switch in progress, busy working, update the reporter on this PC (version < 1.1.0), null). `promptBlockReason(...)` adds `account at limit: switch it instead` and the 1.2.0 version rule.
- `limitText(pct, resetsAt, now, name) -> string`: `<name> -` when pct null; `<name> reset` when resetsAt is in the past; else `<name> <pct>%`.
- `promptStatusText(req) -> string`: pending `Prompt waiting for the PC…`, picked_up `PC is opening the session…`, started `Waiting for the answer…`, answered `Answered <HH:MM>`, failed `Prompt failed: <reason|unknown>`, expired `Prompt expired`, cancelled `Cancelled`.

- [ ] **Step 1:** failing tests for each function incl. every reason and status. **Step 2:** fail. **Step 3:** implement. **Step 4:** pass. **Step 5:** Commit `feat(panel): session table logic`.

### Task 5: Panel UI — session table, prompts, picker tidy-ups

**Files:**
- Create: `panel/js/prompt.js` (`openPromptDialog(sessionRowIds, onDone)`, `promptAnswerBox(req)`)
- Modify: `panel/js/overview.js` (account row: remove Switch / Switch these N, show `N sessions ▾`; subrow table with a checkbox column + header select-all, the row reason beside a disabled checkbox, last prompt status + expandable prompt/answer box, toolbar `Switch selected (n)` / `Send prompt to selected (n)`; Switch selected disabled with `Switch selected: pick sessions on one PC` when ticks span PCs), `panel/js/account.js` (same table and toolbar), `panel/js/switch.js` (Auto switch hidden for `sign_in` accounts; limit text via `limitText`), `panel/styles.css`
- Loads recent prompt rows (`switch_requests` kind prompt, last 7 days) as optional data.

- [ ] **Step 1:** `node --check` on changed modules, `npm run test:panel` green; serve `panel/` locally and confirm modules import without console errors. **Step 2:** Commit `feat(panel): session table with multi-select and prompts`.

### Task 6: Database — published reporter release

**Files:**
- Create: `supabase/migrations/20261210000004_reporter_release.sql`
- Test: `supabase/tests/16_reporter_release.test.sql`

**Interfaces:**
- Table `reporter_release(id int primary key check (id = 1), version text not null, sha256 text not null, published_at timestamptz not null, published_by uuid)`; RLS admin select.
- Admin RPC `publish_reporter_release(p_version text, p_sha256 text) returns void`: version `^[0-9]+\.[0-9]+\.[0-9]+$`, sha256 `^[0-9a-f]{64}$` (lower-case it first) else 22023 `bad version` / `bad sha256`; upsert row 1.
- `next_switch` (create or replace): adds `"update":{"version","sha256"}` when a release exists and `not version_at_least(device.reporter_version, release.version)`; otherwise no `update` key.
- Device RPC `update_result(p_token text, p_version text, p_status text, p_reason text) returns text` → ok | bad_token | bad_payload | rate_limited (shared 60/h): status ok|failed; reason null for ok, else one of hash_mismatch, version_mismatch, download_failed, install_failed; queues alert key `update:<device id>:<version>:<status>` (dedup) with the exact texts `⬆️ <device> updated the reporter to <version>` / `⚠️ <device>: reporter update to <version> failed (<reason>)`.

- [ ] **Step 1: Failing tests:** publish validates and upserts; anon/aal1 refused; next_switch carries update only for older devices; update_result statuses/reasons, alert texts, other-device isolation, rate limit. **Step 2:** fail. **Step 3:** implement. **Step 4:** pass. **Step 5:** Commit `feat(db): published reporter release`.

### Task 7: Reporter — approved self-update and release script

**Files:**
- Create: `reporter/Update.psm1`, `tools/release-reporter.ps1`
- Modify: `reporter/Switch.psm1` (`Invoke-SwitchPoll` calls the updater after requests), `reporter/install.ps1` (copy Update.psm1)
- Test: `reporter/tests/Update.Tests.ps1`

**Interfaces:**
- `$script:RepoZipBase = 'https://github.com/josephnashat/claude-team-monitor/archive/refs/tags/reporter-v'` (constant; URL = base + version + '.zip').
- `Invoke-ReporterUpdate -Offer <obj> [-Download] [-Hash] [-Extract] [-RunInstall] [-Call] [-Now]`: validates version regex and sha256 regex; only if offer version > own `$script:ReporterVersion`; skips when `state\update.json` records a failed attempt for that version within 60 min; downloads to a temp dir; SHA-256 compare (case-insensitive) → else result failed/hash_mismatch; extracts; the extracted `*/reporter/ClaudeMonitor.psm1` must contain `$script:ReporterVersion = '<version>'` → else version_mismatch; runs the extracted `install.ps1 -Silent -SkipTestCall [-ConfigDir <d>]` once per installed normal folder (Get-NormalFolders) via `powershell -NoProfile -ExecutionPolicy Bypass -File`, waiting for exit; any non-zero exit → install_failed; reports via `update_result`; records attempts in state\update.json; cleans the temp dir. Logs carry version and result only.
- `tools/release-reporter.ps1 -Version x.y.z`: checks the version in reporter/ClaudeMonitor.psm1 equals -Version and the working tree is clean; `git tag reporter-v<v>`; `git push origin reporter-v<v>`; downloads the tag zip (retry for up to 60 s); prints `Version: <v>` and `SHA-256: <hex>` for the Publish form. Not run by tests (document a dry-run `-NoPush` that skips tag/push and hashes a given local zip for testing).

- [ ] **Step 1: Failing tests** (all side effects injected): no offer → nothing; lower/equal version → nothing; bad regex → nothing; hash mismatch → failed/hash_mismatch, install never run; version mismatch → failed/version_mismatch; two normal folders → install run twice with each -ConfigDir; install exit 1 → install_failed; failed attempt within the hour → skipped; success → ok reported, temp cleaned; URL built only from the constant + version. **Step 2:** fail. **Step 3:** implement. **Step 4:** pass. **Step 5:** Commit `feat(reporter): approved self-update`.

### Task 8: Panel — publish card and outdated badges

**Files:**
- Modify: `panel/js/setup.js` (card "Reporter updates": published version + when; table of devices with version and `Update the reporter` badge when older; form version + SHA-256 → `publish_reporter_release`, with the two-step instruction text "1. Run tools/release-reporter.ps1 -Version x.y.z on the PC with the code. 2. Paste the version and SHA-256 here."), `panel/js/overview.js` (badge next to the device name when older than the published version, falling back to `1.2.0` when none is published), `panel/js/logic.js` + test (`needsUpdate(deviceVersion, latest) -> boolean`)

- [ ] **Step 1:** failing node test for needsUpdate; implement; `node --check`; `npm run test:panel`; local import check. **Step 2:** Commit `feat(panel): reporter updates card and outdated badges`.

### Task 9: Docs and Help


**Files:**
- Modify: `README.md` (section 9 gains "Send a prompt"; update note: reporter 1.2.0 for prompts and auto-update; privacy note: prompt and answer kept 7 days, nothing else; new section "Publish a reporter update" with the release script and the Publish form, and why updates need Joe's approval), `panel/js/help.js` (same, plain English)

- [ ] **Step 1:** write; check names/texts against code; `node --check`, `npm run test:panel`. **Step 2:** Commit `docs: session table and prompts`.
