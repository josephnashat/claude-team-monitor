# Developer Messages Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Replace auto switch and prompts with two-way messages: Joe writes to a PC from the dashboard, a small window on that PC shows it, the developer replies or presses Done.

**Architecture:** One migration adds `messages`, admin and device RPCs, folds open messages into the existing `next_switch` poll answer and turns off `request_switch`/`request_prompt`. Reporter 1.3.0 stops running switch/prompt work; its every-minute poll writes open messages to local files and starts one hidden-console PowerShell running a Windows Forms window. The panel gets a Messages page, a Message dialog and "Ask developer to switch".

**Tech Stack:** Supabase Postgres (plpgsql, pgTAP, pg_cron), Windows PowerShell 5.1 + Windows Forms + Pester 5, vanilla ES modules + `node --test`.

**Spec:** `docs/superpowers/specs/2026-12-10-developer-messages-design.md`

## Global Constraints

- **No Claude usage, ever:** nothing in this feature starts `claude` with a prompt or touches a Claude Code window. (`claude auth status` inside the existing `Resolve-TargetFolder` is allowed only when the developer clicks Prepare switch.)
- **No extra network calls in the background:** messages arrive only inside the existing `next_switch` answer (one call a minute, unchanged). The window makes exactly one `message_seen` call when shown and one `message_reply` call per Send/Done click. Cancellation reaches the window through local files, not network.
- **Nothing running when idle:** with no open message, the poll does only a directory check; the window process exists only while a message is on screen.
- Message text and reply: 1–1000 characters after trimming spaces, tabs and line breaks.
- Kinds: `task`, `switch`, `note`. Window labels: "Task", "Switch account", "Note".
- At most 10 open messages per PC; next_switch returns at most 5 (oldest first).
- Unanswered messages expire after **3 days**; text and reply replaced by `(deleted after 7 days)` after **7 days**.
- Minimum reporter for messages: **1.3.0**; new reporter version constant `1.3.0`.
- Window fixed line, verbatim: `Never type a password or sign-in code here.`
- Later hides a message for **30 minutes**.
- Telegram: reply → `💬 <PC> replied: <reply>`; done without reply → `✅ <PC> marked done: <kind> message from <HH24:MI in settings.summary_tz>`. Joe's text never goes to Telegram.
- Message text and replies never written to reporter.log (log ids and results only); never put in the status line.
- Admin RPC errors: `raise exception '<text>' using errcode = '22023'`; non-admin `forbidden` 42501, as existing functions. SECURITY DEFINER with `set search_path = public`; revoke from public, anon; grant to authenticated (admin) or anon (device RPCs, same as `notify`).
- PowerShell 5.1 compatible (no `??`, no ternary); Windows 10 and 11.
- Simple English in all user-facing text.

## Review Focus

1. A message with quotes, `$`, backticks, emoji or Arabic text must show and reply exactly as typed (window reads UTF-8 file; reply posted as UTF-8 JSON) — tests in Task 2 and Task 3.
2. The poll running while the window is open must never open a second window or reopen a message pressed Later within 30 minutes — Task 2 tests.
3. Joe cancels while the window is open: the local file disappears and the reply call returns `closed` — Task 1 and Task 2 tests.
4. A PC on reporter 1.2.1 still polls after the migration: `next_switch` returns a valid answer, no switch/prompt work — Task 1 test.
5. Prepare switch while the old session is still running must refuse and copy nothing — Task 3 test.

---

### Task 1: Database — messages, device RPCs, old features turned off

**Files:**
- Create: `supabase/migrations/20261211000001_messages.sql`
- Test: `supabase/tests/18_messages.test.sql`

**Interfaces:**
- Produces (admin, authenticated):
  - `send_message(p_device uuid, p_kind text, p_text text, p_account uuid default null, p_session text default null) returns bigint`
  - `cancel_message(p_id bigint) returns void`
- Produces (device, anon): `message_seen(p_token text, p_id bigint) returns text`, `message_reply(p_token text, p_id bigint, p_reply text, p_done boolean) returns text`
- Produces: `next_switch` answer gains key `messages`: array of `{id, kind, text, created_at, session_id, email, label, title}` (email/label from `account_id`, null if none; title from the newest `sessions` row with that session_id: `coalesce(nullif(title,''), nullif(project,''), left(session_id,8))`, null if no session).
- Table `messages` columns: `id bigserial pk, device_id uuid not null references devices on delete cascade, account_id uuid references accounts on delete set null, session_id text, kind text not null check (kind in ('task','switch','note')), text text not null, created_by uuid default auth.uid(), created_at timestamptz not null default now(), seen_at, replied_at, reply text, done_at, cancelled_at, expired_at timestamptz`. Open = `cancelled_at, expired_at, done_at, replied_at` all null. RLS on, admin select policy.

- [ ] **Step 1: Write the failing tests** in `18_messages.test.sql` (follow `15_prompts.test.sql` setup helpers in `supabase/tests/support`). Assertions:
  - `send_message` as non-admin → throws 42501.
  - revoked device → `device revoked`; device with `reporter_version = '1.2.1'` → `update the reporter on this PC first`; version `1.3.0` → returns id.
  - text `'   '` → `message text must be 1 to 1000 characters`; 1001 chars → same; exactly 1000 → ok; stored text is trimmed.
  - kind `'x'` → `bad kind`; kind `switch` without account or session → `switch messages need an account and a session`; session not matching the uuid pattern → `bad session id`.
  - 11th open message on one device → `too many open messages on this PC`; after cancelling one, sending works.
  - `cancel_message` on a replied message → `message already closed`; unknown id → `message not found`.
  - `message_seen` bad token → `bad_token`; other device's id → `not_found`; ok sets `seen_at` once (second call keeps the first time).
  - `message_reply`: `('', false)` → `bad_reply`; 1001-char reply → `bad_reply`; reply `'yes "ok" $x'` → `ok`, stored exactly (trimmed), `replied_at` set, `seen_at` set if null, one `alerts`/queue row whose text is `💬 <device name> replied: yes "ok" $x`; `(null, true)` → `ok`, `done_at` set, queue text starts `✅ <device name> marked done: task message from `; reply to a cancelled message → `closed`.
  - `next_switch` returns `messages` with only open messages of that device, oldest first, at most 5, and `requests` = `[]`.
  - `request_switch(...)` and `request_prompt(...)` as admin → throw `feature turned off`.
  - migration effect: a `switch_requests` row inserted with status `pending` before calling a re-run of the cancel statement is `cancelled` (test the statement as a function `turn_off_switch_requests()` the migration calls once).
  - `maintain_messages(now() + interval '3 days 1 minute')` sets `expired_at` on an open message; `maintain_messages(now() + interval '7 days 1 minute')` replaces `text` and `reply` with `(deleted after 7 days)`.

- [ ] **Step 2: Run** `npx.cmd supabase db reset; npm run test:db` → new tests FAIL (function does not exist).

- [ ] **Step 3: Implement the migration.**
  - Table, index `(device_id, created_at)`, RLS, policy, grants as Global Constraints.
  - `send_message`: admin check; lock the device row (`for update`) before counting open messages; version check with existing `version_at_least(dev.reporter_version, '1.3.0')`.
  - `message_seen` / `message_reply`: `device_from_token`, then `device_rpc_limited(dev.id)` → `rate_limited`; `not_found` when the id is not this device's. `message_reply` locks the message row, returns `closed` when not open, stores reply/done, then `enqueue_alert('message:' || id, ...)` with the Telegram texts from Global Constraints (time via `to_char(created_at at time zone (select summary_tz from settings where id = 1), 'HH24:MI')`).
  - `next_switch`: `create or replace` copying the body from `20261210000004_reporter_release.sql`, adding the `messages` key (ordered `created_at, id`, `limit 5`). Keep everything else identical.
  - `request_switch(bigint[], uuid, text)` and `request_prompt(bigint[], text)`: `create or replace` with same signatures; body: admin check then `raise exception 'feature turned off' using errcode = '22023'`.
  - `turn_off_switch_requests()` (security definer, no grants to anyone): `update switch_requests set status = 'cancelled', updated_at = now() where status in ('pending','picked_up','started','needs_sign_in')`; the migration calls it once.
  - `maintain_messages(p_now timestamptz default now())` (no grants): expire after 3 days, purge after 7 days. Cron job `message-maintenance` every 15 minutes: `select maintain_messages()`.

- [ ] **Step 4: Run** `npx.cmd supabase db reset; npm run test:db` → all tests PASS (existing tests for `request_switch`/`request_prompt` in 13–16 that now fail because of the turn-off must be updated to expect `feature turned off`, and cases that need a switch/prompt request to exist may insert the `switch_requests` row directly; list every changed or removed case in the report).

- [ ] **Step 5: Commit** `feat(db): developer messages; turn off auto switch and prompts`.

---

### Task 2: Reporter poll — message files and starting the window

**Files:**
- Create: `reporter/Messages.psm1`
- Modify: `reporter/Switch.psm1` (`Invoke-SwitchPoll`), `reporter/ClaudeMonitor.psm1` (`$script:ReporterVersion = '1.3.0'`)
- Test: `reporter/tests/Messages.Tests.ps1`, update `reporter/tests/SwitchRunner.Tests.ps1`

**Interfaces:**
- Consumes: `next_switch` `messages` key (Task 1); `Get-ReporterHome`, `Get-Prop`, `Write-ReporterLog`.
- Produces (Messages.psm1, exported):
  - `Get-MessageDir` → `<reporter home>\state\messages`
  - `Sync-Messages -Messages <object[]> -Now <datetime> [-Start <scriptblock param($Id)>] [-IsRunning <scriptblock>]` — never throws.
  - `Read-MessageFile -Id <long>` → hashtable `{id, kind, text, created_at, session_id, email, label, title}` or `$null`.
  - `Save-MessageLater -Id <long> -Now <datetime>`; `Remove-MessageFiles -Id <long>`.
  - `Test-MessageWindowRunning` → bool (reads `window.pid`: `pid` + `started` like `Save-SessionProcess`; true only if that process still exists with the same start time).
  - `Start-MessageWindow -Id <long>`: `Start-Process powershell -WindowStyle Hidden -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-STA','-File',('"' + <home>\message-window.ps1 + '"'),'-Id',$Id`.
- Files: `<id>.json` (UTF-8 without BOM, the message fields), `<id>.later` (UTC ISO time), `window.pid`.

- [ ] **Step 1: Write failing tests** (`Messages.Tests.ps1`, `$env:CLAUDE_MONITOR_HOME`-style temp home as other tests do):
  - `Sync-Messages` with one message writes `<id>.json`; `Read-MessageFile` returns the same text for `'He said "hi" $x `` 🙂 مرحبا'`.
  - a file whose id is not in the list is removed, and its `.later` too.
  - an invalid entry (id not a number, kind `'x'`, text not a string) writes nothing and does not throw.
  - Start is called once with the oldest id when nothing is running; not called when `IsRunning` returns true; not called for an id with a `.later` 10 minutes old; called when the `.later` is 31 minutes old.
  - with an empty list and no files, Start is never called and nothing is written.
  - SwitchRunner: `Invoke-SwitchPoll` with a `requests` entry never calls `Launch` or `Stop` and logs `switch: turned off`; with `messages` it calls Sync-Messages' Start (pass `-StartMessage` scriptblock param through `Invoke-SwitchPoll`); no extra `Call` beyond `next_switch` (and login/update calls as before).

- [ ] **Step 2: Run** `npm run test:reporter` → new tests FAIL.

- [ ] **Step 3: Implement.** `Invoke-SwitchPoll` gains `[scriptblock]$StartMessage = { param($Id) Start-MessageWindow -Id $Id }`; requests are no longer planned or run (delete the plan/warn/complete calls; log `switch: turned off` once per poll when any arrive); after logins, `Sync-Messages -Messages @(Get-Prop $r @('messages')) -Now $Now -Start $StartMessage`. Message text is never logged.

- [ ] **Step 4: Run** `npm run test:reporter` → PASS (update or remove existing SwitchRunner tests that expected switches/prompts to run; say which in the report).

- [ ] **Step 5: Commit** `feat(reporter): poll delivers messages to a local window; switch and prompts turned off`.

---

### Task 3: Reporter — the message window, reply and Prepare switch

**Files:**
- Create: `reporter/message-window.ps1`
- Modify: `reporter/Messages.psm1`, `reporter/Switch.psm1`, `reporter/ClaudeMonitor.psm1`, `reporter/install.ps1` (file list line 85 + `message-window.ps1`, `Messages.psm1`), `reporter/uninstall.ps1` (if it lists files)
- Test: `reporter/tests/Messages.Tests.ps1`, `reporter/tests/Install.Tests.ps1`

**Interfaces:**
- Produces (ClaudeMonitor.psm1): `Test-SessionRunning -SessionId <string> [-GetProcess <scriptblock>]` → bool (same PID + creation-time rule as `Stop-SessionProcess`; refactor its `$isSame` to share it).
- Produces (Messages.psm1):
  - `Send-MessageSeen -Id <long> [-Call <scriptblock>]` → server text or `'error'`.
  - `Send-MessageReply -Id <long> -Reply <string> -Done <bool> [-Call <scriptblock>]` → `'ok' | 'closed' | 'bad_reply' | 'error'`; on `ok` or `closed` removes the message files.
  - `Get-MessageKindLabel -Kind` → `Task | Switch account | Note`.
- Produces (Switch.psm1, exported): `Invoke-PrepareSwitch -SessionId <string> -Email <string> -Label <string> [-Run <scriptblock>] [-IsRunning <scriptblock>]` → `@{ ok = bool; command = string; reason = 'still_open'|'no_transcript'|'no_cwd'|'error' }`. Steps: refuse with `still_open` if `Test-SessionRunning`; `Find-Transcript`; `Resolve-TargetFolder`; `Sync-AccountFolder` when `Test-AccountFolder` target; `Copy-Transcript`; command = `New-ResumeScript -Cwd -Folder -SessionId -NoContinue` (new switch: leaves out the continue prompt so nothing is sent to Claude). Never throws.

- [ ] **Step 1: Write failing tests:**
  - `Send-MessageReply` posts `message_reply` with `p_id`, `p_reply` exactly `'yes "ok" $x 🙂'`, `p_done` false; `ok` removes `<id>.json`; `closed` removes it; `error` keeps it.
  - `Send-MessageReply -Reply '' -Done $true` sends `p_reply = $null`.
  - `Invoke-PrepareSwitch` with `IsRunning` true → `ok=$false, reason='still_open'`, `Copy-Transcript` never called (mock); happy path (fixtures like Switch.Tests.ps1) → `ok`, command contains `claude --resume <sid>` and does **not** contain `Continue where you left off`.
  - `New-ResumeScript -NoContinue` output ends with `claude --resume <sid>`.
  - Install test: installed home contains `message-window.ps1` and `Messages.psm1`.

- [ ] **Step 2: Run** `npm run test:reporter` → FAIL.

- [ ] **Step 3: Implement `message-window.ps1 -Id <long>`** (thin UI over the module functions; no logic that needs tests):
  - Write `window.pid`; remove it in `finally`. Exit at once if `Read-MessageFile` is `$null`.
  - Windows Forms, `TopMost`, `ShowInTaskbar`, title `Message from Joe`, about 460×420, do not call `Activate()`; a toast via the existing `Show-SwitchToast`-style code (`Message from Joe`, first 80 chars is **not** used — body `Open the window to read it.`).
  - Shows kind label and time, Joe's text in a read-only multi-line TextBox, a reply TextBox (MaxLength 1000), the fixed warning line, buttons **Send reply** (disabled while reply blank), **Done**, **Later**.
  - Switch messages also show: `1. In the old Claude Code window type /exit.` `2. Click Prepare switch.` `3. Open a new terminal, paste (Ctrl+V) and press Enter.` `4. If Claude asks you to sign in, use its normal sign-in screen.` and a **Prepare switch** button: runs `Invoke-PrepareSwitch`; on ok `Set-Clipboard` the command and shows `Ready: the command is copied.`; `still_open` → `Close the old session first (/exit), then click again.`; other → `Could not prepare the switch. Tell Joe.`
  - On show: `Send-MessageSeen` once. Send/Done: `Send-MessageReply` → `ok` closes; `closed` → `Joe closed this message.` then close after 5 s; else `Not sent - try again.` keeps it open.
  - Later: `Save-MessageLater`, close.
  - A 5-second Forms timer: when `<id>.json` no longer exists → `Joe cancelled this message.` and close after 5 s (local file check only, no network).
- [ ] **Step 4: Implement the module functions; run** `npm run test:reporter` → PASS. Then a manual smoke check on this PC: create a fake `state\messages\999.json` and run `powershell -STA -File message-window.ps1 -Id 999` once; confirm it shows and Later writes `999.later`; delete the files. Report what you saw.
- [ ] **Step 5: Commit** `feat(reporter): message window with reply, done, later and prepare switch`.

---

### Task 4: Panel — Messages page, Message dialog, Ask developer to switch

**Files:**
- Create: `panel/js/messages.js`
- Modify: `panel/js/logic.js`, `panel/js/overview.js`, `panel/js/account.js` (if it uses prompt parts), `panel/js/setup.js` (Message button per device), `panel/js/app.js` (route `messages`), `panel/index.html` (nav link `#messages` "Messages"), `panel/styles.css`
- Delete: `panel/js/prompt.js`; remove the auto/developer picker and status badges from `panel/js/switch.js` (delete the file if nothing else uses it)
- Test: `panel/tests/logic.test.mjs`

**Interfaces:**
- Consumes: `send_message`, `cancel_message` RPCs; tables `messages`, `notifications`, `devices`, `accounts`, `sessions` (admin select).
- Produces (logic.js): `messageState(m)` → `'cancelled'|'expired'|'done'|'replied'|'seen'|'sent'` (checked in that order); `messageStateText(state)` → `Cancelled|Expired|Done|Replied|Seen|Sent`; `messageBlockReason(device)` → `null | 'This PC is revoked' | 'Update the reporter on this PC first'` (version below `1.3.0` via `semverLt`); `MESSAGE_MAX = 1000`; `messageTextError(text)` → `null | 'Write a message' | 'Too long (max 1000 characters)'`; `switchMessageText(title, label)` → `` `Please move "${title}" to ${label}.` ``; `threadItems(messages, notifications)` → array of `{at, who: 'joe'|'pc', item}` sorted by time ascending (Joe's message at `created_at`; its reply as a separate `pc` item at `replied_at`; notifications as `pc` items).
- Produces (messages.js): `renderMessages(main)`, `openMessageDialog({ deviceId, deviceName, sessionId?, title? }, onDone)`, `openSwitchAskDialog(sessionRowIds, onDone)`.

- [ ] **Step 1: Failing tests** in `logic.test.mjs` for every logic.js function above, including: replied + done → `done`? No: order is cancelled, expired, done, replied, seen, sent — a message with both `done_at` and `replied_at` is `done`; `messageTextError('   ')` → `Write a message`; 1001 chars → too long; `threadItems` puts a reply after a later notification correctly by time; version `'1.2.1'` blocked, `'1.3.0'` and `'1.10.0'` allowed, revoked wins.
- [ ] **Step 2: Run** `npm run test:panel` → FAIL.
- [ ] **Step 3: Implement.**
  - Messages page: one card per non-revoked device (name, reporter version), thread from the last 30 days (`threadItems`), each Joe message with its state badge and a **Cancel** button while open; a send box (kind select Task/Note, textarea with live count, **Send**), or the block reason instead. Refreshes with the same `mountPage` refresh pattern as other pages.
  - Message dialog: same send box for one device, prefilled context line `About: <title>` when a session is given (passed as `p_session`).
  - Session table (overview.js `sessionTable`): remove "Send prompt to selected", the prompt status line/answer box and prompt columns; "Switch selected" becomes `Ask developer to switch (n)` → `openSwitchAskDialog`: pick an account (all accounts except the sessions' current one), editable text prefilled with `switchMessageText`, then one `send_message(kind 'switch', account, session)` per selected session (each to that session's device); show per-session errors. Add a small **Message** button per session row → `openMessageDialog`.
  - Setup devices list: **Message** button per non-revoked device.
  - Old switch requests no longer show anywhere.
- [ ] **Step 4: Run** `npm run test:panel` → PASS; open `panel/index.html` via the existing local preview approach if one exists (else skip) and note it.
- [ ] **Step 5: Commit** `feat(panel): messages page and dialogs; remove auto switch and prompts`.

---

### Task 5: Help and README

**Files:**
- Modify: `panel/js/help.js`, `README.md` (section 9 and Troubleshooting), `docs/superpowers/specs/2026-12-10-developer-messages-design.md` only if something built differs

- [ ] **Step 1:** help.js: replace auto switch / prompt help with: what a message is, what the developer sees, Ask developer to switch steps, "Never send passwords or sign-in codes through messages — send codes by phone", that `/notify-joe` messages appear on the Messages page, and that PCs need reporter 1.3.0 (Setup → Reporter updates).
- [ ] **Step 2:** README section 9 rewritten the same way; Troubleshooting: "message window did not appear" (PC off or locked, reporter below 1.3.0, scheduled task missing — reinstall).
- [ ] **Step 3: Run** `npm run test:panel` → PASS.
- [ ] **Step 4: Commit** `docs: developer messages help and README`.
