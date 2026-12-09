# Account switch: move a stopped session to another account

Date: 2026-12-09. Status: draft for owner approval.

## Why

When a developer's session hits a usage limit, work stops until the limit resets. Joe (the owner/admin) wants to move that session to another free account from the dashboard, so the work carries on: right away and with nobody at the PC when that PC is already signed in to the target account, or with the developer doing one sign-in when it is not. It must be as simple as possible for Joe and for the developers, and it must keep working as more backup accounts are added.

## Goals

- From the dashboard, Joe clicks **Switch** on a session and picks a target account from a list grouped as:
  - **Ready now**: this PC already holds a valid login for that account; the switch runs unattended.
  - **Needs a sign-in on the PC once**: the PC has never signed in to it (or its login ended); a person must sign in when the window opens.
  - **Not available**: at a limit (with reset time) or in use on another PC; shown, not selectable.
  Each line shows the account label, free/in use, 5-hour % and weekly %.
- The switch acts on exactly the chosen session(s), by session id. For each one the PC: closes that session's stuck Claude Code window, copies its conversation to the target account, opens a new window in the same project folder running `claude --resume <that session id>`, sends one fixed "continue" message, and the work goes on. Same conversation, same session id. (Owner decision: replace the window in both modes; it is not possible to inject a login or input into a running session from outside.)
- Several sessions and several accounts on one PC are handled independently. Example: a PC runs 3 accounts with 2 sessions each and only one account is at its limit: Joe switches just that account's 2 sessions ("Switch these N" on the account's group, or Switch per session); the other 4 sessions and their windows are untouched.
- Two modes, chosen by Joe per switch (owner decision):
  - **Auto switch** (unattended): offered for every available account. Closes the stuck window, reopens the conversation under the target, sends continue. If the PC has no valid login for the target (never signed in, or the login ended), it automatically falls back to **Send to developer** (below) and the request becomes `needs_sign_in` (Telegram tells Joe). The PC decides this from its own `claude auth status` check at switch time, not from the possibly stale server list.
  - **Send to developer**: offered for any available account. The PC first shows a Windows notification and, in the stuck session's status line, `Joe is moving this session to <label>: sign in when the new window opens`; then (after 30 s) runs the same replace-window steps; the new window shows Anthropic's normal sign-in when the folder has no valid login. The developer signs in and the conversation continues.
- First sign-in folders are named after the target account: `%USERPROFILE%\.claude-accounts\<account label>` (made filesystem-safe). The folder is recognised by the email `claude auth status` reports, so renaming an account label later does not break it.
- Targets: any account, main or backup (owner decision). The picker lists backups first, then mains, and shows the kind.
- Logins build up naturally: the first time a PC uses an account a person signs in once; after that the PC "knows" it. Nobody signs in to all accounts up front.
- Joe sees the result on the dashboard and on Telegram (done, needs sign-in, failed, expired).

## Non-goals

- Sending arbitrary prompts from the dashboard, or showing session output on the dashboard (separate, later project with its own privacy decisions).
- Closing the old (stuck) window. It stays open; the developer closes it.
- Switching ordinary terminals or anything that is not a Claude Code session.
- Automatic switching without Joe clicking (a later step, if wanted).

## Anti-goals (would make this a failure even if it works)

- The monitor, the database, Telegram or the dashboard ever seeing, storing or carrying a password, sign-in code, OAuth token or `.credentials.json` content. Usage Policy: "Developers may not collect, store, or intermediate Claude.ai credentials or session tokens — sign-in to a Claude account must complete through Anthropic's own flow." Claude Code alone keeps each login, inside its own config folder; the reporter never reads `.credentials.json`.
- A device token being able to do more than: report, notify, read its own switch requests, report which accounts it is signed in to.
- The PC running anything other than the fixed switch action: no command text, prompt text or path from the server is ever executed or typed.
- Storing prompts or replies (unchanged rule from the base design).

## Verified by a test on 2026-12-09 (this PC)

1. A second config folder (`CLAUDE_CONFIG_DIR`) signed in to aiagent1 via `claude auth login` (Anthropic's flow, by a person).
2. A conversation made under the default folder (josephnashat) was copied (`projects/<encoded cwd>/<session_id>.jsonl`) into the second folder's `projects/` and resumed there with `claude --resume <id> "<prompt>"`. It remembered the earlier context, kept the same session id, and only the second folder's transcript grew. Claude Code printed: "Copied to aiagent1@fue.edu.eg (Fue-Team). The original stays with the account that started it."
3. In a new folder, interactive `claude` first stops at the "Do you trust this folder?" question. After setting `projects["<cwd with forward slashes>"].hasTrustDialogAccepted = true` in that folder's `.claude.json`, the window opened and answered with no questions.
4. `claude auth status --text` (with `CLAUDE_CONFIG_DIR`) prints `Login method`, `Organization`, `Email`, `Sign-in ends`, or "Not logged in"; exit 0 when signed in, 1 when not. It does not print tokens.

## How it works

### Account folders on each PC

- Each account a PC uses (other than through the developer's normal folder) gets its own Claude config folder: `%USERPROFILE%\.claude-accounts\<account label>` (label made filesystem-safe).
- The developer's normal folder (`%USERPROFILE%\.claude` or their installed `-ConfigDir`) is never signed out or changed by a switch.
- Before each switch the reporter refreshes the target folder from the developer's normal folder so it behaves like their usual Claude Code: copies `settings.json`, `CLAUDE.md`, and the `commands`, `agents`, `skills` folders (overwrite). It never copies `.credentials.json`. It registers the folder in the reporter's `config_dirs` so hooks and the status line report from it too (same mechanism as `install.ps1 -ConfigDir`).
- Folder trust: the reporter copies `hasTrustDialogAccepted = true` for the session's cwd into the target folder's `.claude.json` **only if** the developer's normal folder has already trusted that cwd. Otherwise the trust question appears and a person answers it.

### Which accounts a PC knows

- The PC runs `claude auth status --text` for each account folder (not more than once per hour per folder, plus right after a switch) and reports the list to the server: `[{email, signed_in, sign_in_ends}]`. Only emails and dates, never tokens.
- The server matches emails to `accounts` (case-insensitive). Unknown emails are ignored.

### The switch request

1. Joe clicks **Switch** on a session row (Overview account table subrow and the account page Sessions list). The picker shows the grouped list (see Goals). Data comes from one admin RPC.
2. Joe picks an account. Admin RPC `request_switch(p_session_row, p_account)` creates a `switch_requests` row: device, session_id, cwd, project, from_account, to_account, status `pending`, created_at, created_by. One open request per (device, session_id); a new one replaces the old.
3. The PC asks for work every minute: a Windows Scheduled Task (per user, runs only when that user is logged on, hidden, no console flash) calls anon RPC `next_switch(p_token)`, which returns at most one pending request for that device (id, session_id, cwd, to_account email + label) and marks it `picked_up`. It also carries the hourly login report.
4. The reporter on the PC:
   - checks the session's transcript exists in one of its known folders (`projects\*\<session_id>.jsonl`), and the cwd exists;
   - refreshes the target account folder (above), copies the transcript into it (same relative path), applies trust;
   - closes the stuck session's Claude Code process (see Window tracking) and waits up to 10 s for it to exit;
   - opens a new visible window in the session's cwd: `CLAUDE_CONFIG_DIR=<target folder>` then `claude --resume <session_id> "Continue where you left off."` (fixed text);
   - reports the result with anon RPC `switch_result(p_token, p_id, p_status, p_detail)`: `started` (window opened, login was valid), `needs_sign_in` (window opened, folder not signed in: Claude Code shows Anthropic's sign-in), or `failed` with a short fixed reason code (`no_transcript`, `no_cwd`, `launch_error`).
5. Done: when a report arrives for the same `session_id` under `to_account`, the request becomes `done` (server side, inside `report()` handling or a trigger on sessions).
6. Expiry: `pending` not picked up in 10 minutes → `expired` (PC off). `needs_sign_in` / `started` not `done` within 2 hours → `expired`. Joe can cancel `pending`.
7. Telegram (via the existing alert queue, one message per state change, keys `switch:<id>:<status>`):
   - `🔁 <device>: switching "<title or project>" to <label>…` on started
   - `🔑 <device>: "<title or project>" is waiting for a sign-in to <label>` on needs_sign_in
   - `✅ <device>: "<title or project>" now running on <label>` on done
   - `⚠️ <device>: switch to <label> failed (<reason>)` on failed
   - `⌛ <device>: switch to <label> expired` on expired

### Window tracking

- Every hook run records, in the reporter's local state for that session id, the process id and start time of the Claude Code process that ran the hook (walk up the parent chain from the hook's PowerShell to the first `claude`/`node` process). Local only, never sent.
- On a switch the reporter ends only that process, after checking the recorded start time still matches (so a reused PID is never killed). If no live process matches, it skips closing (the window was already closed) and continues.
- If the window was a Windows Terminal tab, the tab stays with a plain prompt; the new window opens separately. Accepted.

### Dashboard

- **Switch** button on session rows of a device that has the scheduler installed (reporter version ≥ the version that adds it); otherwise the button is disabled with "Update the reporter on this PC".
- On the Overview, a device's sessions are grouped by account; an account group with sessions at its limit shows **Switch these N**.
- Picker dialog with the grouped list and a Switch button; shows the request's live status afterwards.
- Device row in Setup shows the accounts that PC knows ("Signed in here: aiagent1, aiagent7 (ends 8 Jan)").

### Install / uninstall

- `install.ps1` (including update mode) creates the per-user Scheduled Task "ClaudeMonitor switch" (every 1 minute, only when the user is logged on). `uninstall.ps1` removes it and the reporter's entries for account folders. It never deletes `%USERPROFILE%\.claude-accounts` (those hold logins the user made; README says how to remove them by hand, with `claude auth logout` first).

## Decisions (owner, and calls made while writing)

Owner: replace the window in both modes; any account (main or backup) can be a target; only the chosen sessions are touched.

Calls made (correct me if wrong):
1. Reservation: `request_switch` reserves the target account for that device until the request is done, failed or expired; the picker shows a reserved account under Not available ("being switched to <device>"). Normal auto-assignment then applies as usual when the resumed session reports. The account the session leaves is handled by the existing rules (its session stops reporting; idle/timeout rules free it).
2. Free means `state` is `free` or `possibly_free`, and not reserved, and not at a limit (5-hour or weekly ≥ 100 with a future reset).
3. Known folders = the developer's normal folder(s) plus every `.claude-accounts\*` folder. If the target account is already signed in in a normal folder, that folder is used (no copy); otherwise its own account folder. One folder per account (named by account label, mapped by the email reported by `claude auth status`).
4. Wrong sign-in: if the resumed session reports under a different account than the target, the request becomes `wrong_account` (Telegram `⚠️ … signed in to <other> instead of <label>`); the folder is left as is and its real email is what the next login report shows.
5. Login report: sent by the same one-minute task through its own anon RPC, at most hourly per folder, plus right after any switch. Staleness up to an hour is accepted: a Ready now switch whose login has ended simply becomes `needs_sign_in`.
6. Which sessions: any session that is not ended and not currently working (so stopped, idle, or at a limit). The request records `sessions.id`, `session_id`, `from_account`. A new request for the same (device, session_id) cancels an older `pending` one; a `picked_up` one blocks a new one until it resolves or expires. Chained switches work because the reporter finds the transcript in whichever known folder holds the newest copy.
7. Rate limits: the poll has its own counter (at most 120 calls per device per hour); results and login reports 60 per hour; separate from `notify()`'s 20.
8. `picked_up` with no result within 10 minutes becomes `expired`.

## Constraints

- Same stack and rules as the base and insights designs: Supabase migrations as new files only (`2026120900001N_*.sql` or a new date prefix), SECURITY DEFINER with pinned search_path, admin check via `is_admin()`, RLS admin select, anon RPCs only behind `device_from_token`, PowerShell 5.1, panel built with `h()` only, pgTAP / Pester / node tests.
- Device-token RPCs are rate-limited like `notify()`.
- Nothing from the server is executed: the PC only acts on request ids, a session id it verifies locally, and an email it maps to a label/folder.

## Left to the builder

- Exact table/column names, RPC JSON shapes, migration split.
- How the scheduled task avoids a console flash (e.g. a `wscript` launcher or `conhost --headless`).
- How the reporter launches the visible window (PowerShell `Start-Process` with a working directory), and quoting.
- Filesystem-safe label mapping.

## Known limits (accepted)

- The old window stays open and still signed in; if the developer keeps typing in it, the two copies diverge.
- If the resumed session needs a tool approval, the new window waits for a person.
- Claude logins end after a while (`Sign-in ends`); then that account moves to "Needs a sign-in" for that PC.
- Moving work between seats to keep going past limits is a grey area under Anthropic's terms; the owner has been told and accepts the risk.
