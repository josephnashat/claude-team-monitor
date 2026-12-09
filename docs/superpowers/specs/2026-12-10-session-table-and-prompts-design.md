# Session table with multi-select, and prompts from the dashboard

Date: 2026-12-10. Status: draft for owner approval. Builds on `2026-12-09-account-switch-design.md`.

## Why

After using the switch feature (Overview row buttons "Switch" / "Switch these N"), Joe wants the actions inside each account's session list, with multi-select, and wants to send a prompt to a session from the dashboard and read Claude's answer there, for example "continue with the tests", then come back later to read what happened.

## Goals

1. **Session table inside each account (Overview and account page).** The account row stays as today but loses its Switch / Switch these N buttons; it shows the session count (`N sessions ▾`). Expanding shows a table of that account's live sessions: checkbox, title, state, PC, project, started, and the last prompt/answer (see 3). A header checkbox selects all selectable rows. Below the table: **Switch selected (n)** and **Send prompt to selected (n)**. Selection is per account (no cross-account selection). Rows that cannot be selected show a disabled checkbox and the reason (`busy working`, `update the reporter on this PC`, `moved to <label>`, `switch in progress`).
2. **Switch selected** opens the existing picker for the ticked sessions (all on one PC). If the ticked sessions span several PCs, the button says `Switch selected: pick sessions on one PC` and stays disabled (the picker and request work per device).
3. **Send prompt to selected.** A dialog with a text box (max 2000 characters) sends the same prompt to each ticked session. For each session the PC:
   - shows a Windows notification and a status-line notice `⚠ Joe sent a prompt to this session: it will reopen in a new window`, waits 30 s (one wait per batch, like switch);
   - closes only that session's Claude Code process (same safe PID + start-time check), opens a new window in the same folder under the same account running `claude --resume <session id> "<Joe's prompt>"`;
   - when that turn finishes (the session's Stop hook), sends Claude's final answer text for that turn back to the server.
   The session row then shows `Prompt sent 10:42 → answered 10:47` with an expandable box holding Joe's prompt and the answer (answer capped at 8000 characters, marked "(cut)" if longer).
4. **Stored text, kept short.** Only Joe's prompt and the final answer to it are stored (never other conversation content). Both are deleted automatically after 7 days. (Owner decision, changing the original "no prompts stored" rule for this feature only.)
5. **Picker tidy-ups** (from owner feedback on the first version):
   - Accounts that need a sign-in on this PC show only **Send to developer** (Auto switch hidden), with the existing explanation.
   - A limit whose reset time has passed shows `5h reset` / `week reset` instead of the last percentage.
6. Telegram: `💬 <device>: "<title>" answered` when an answer arrives, `⚠️ <device>: prompt to "<title>" failed (<reason>)` on failure, `⌛ <device>: prompt to "<title>" expired` on expiry.

## Non-goals

- Typing into an open window (not possible from outside; the window is replaced, as with switch).
- Streaming the answer while Claude works; only the final answer of that turn.
- Prompts to a session that is busy working, or to an ended session.
- Showing anything else from the conversation.

## Anti-goals

- Executing the prompt text anywhere except as Claude Code's own `--resume` prompt argument: it must never be interpreted by PowerShell or cmd (pass it so no shell expansion or injection is possible; e.g. write it to a file and read it as a literal string inside the launched script).
- Storing tool output, file contents, or earlier conversation turns.
- Keeping prompt/answer text longer than 7 days, or sending it to Telegram (Telegram gets only "answered" / failure, never the text).
- Weakening anything from the switch design: credentials rule, device token scope, never executing server text as commands.

## How it works (reuse of the switch machinery)

- A **prompt request** is a switch request whose target is the session's current account and which carries the prompt text, mode `prompt`. Same table (`switch_requests`) extended with `kind` (`switch`|`prompt`), `prompt text`, `answer text`, `answered_at`; or a sibling table — builder's call, but it must reuse `next_switch` polling, the batch warning, the safe process stop, and expiry.
- The runner treats `prompt` like an auto switch to the same folder (no folder sync, no transcript copy since the folder does not change) with the prompt instead of `Continue where you left off.`
- Completion: the reporter's `stop` hook for that session id, when a prompt request for it is open on this PC (kept in the local session state), reads the last assistant text of the turn from the transcript, truncates to 8000 chars, and calls a new device RPC `prompt_answer(p_token, p_id, p_answer)`. Status becomes `answered`.
- Expiry: picked_up but no answer in 2 hours → `expired`. Cleanup cron deletes prompt/answer text older than 7 days (rows may stay with text nulled).
- Rate limits: prompt answers count in the device's shared result budget.

## Calls made while writing (owner may correct)

1. A prompt is blocked when the session's own account is at a limit (5-hour or weekly at 100% with a future reset): disabled-row reason `account at limit: switch it instead`; the server refuses too. If the PC finds the folder not signed in at send time, the request fails with `not_signed_in` (no window is replaced).
2. "Answered" = the first Stop of that session after the prompt window opened. If that turn ends with no text (only tool use, or interrupted), the answer is stored as `(no text answer)`. Later turns in the new window are not captured.
3. The resumed window keeps the same session id (verified 2026-12-09: `claude --resume <id> "<prompt>"` kept `ba37c123-…`; the switch feature relies on the same fact).
4. The existing `sessions_switch_done` trigger must ignore prompt requests (same account), so they reach `answered`, not `done`.
5. The stop hook sends the answer through the existing outbox (background send), never blocking or printing.

## Constraints

Same as the switch design (stack, migrations as new files `20261210...`, SECURITY DEFINER rules, RLS admin select, anon RPCs behind `device_from_token`, PowerShell 5.1, `h()` only, tests in pgTAP / Pester / node). Reporter version becomes 1.2.0; prompts need ≥ 1.2.0 (switch stays ≥ 1.1.0).

## Left to the builder

Table vs. column layout for prompt data; exact dialog layout; how the stop hook finds the last assistant text in the JSONL (verify against a real transcript on this PC).

## Known limits (accepted)

- The developer's window is replaced when Joe sends a prompt (they get the 30 s notice).
- If the session needs a tool approval during that turn, it waits for a person, and the answer arrives only after that.
- Answers are the final text of the turn, not the whole work log.

## Addendum (owner-approved 2026-12-10): outdated badge and approved auto-update

### Outdated badge
Any device whose reporter_version is below the latest released version shows an `Update the reporter` badge next to its name on the Overview and in Setup.

### Auto-update, only for versions Joe publishes
- **Why:** updating 12 PCs by hand is too much; but automatic code updates are a takeover risk if the GitHub account is ever compromised. So a PC installs only a version Joe has published in the dashboard, with the SHA-256 fingerprint of its download; breaking it needs GitHub **and** the TOTP-protected dashboard.
- **Release:** a helper script `tools/release-reporter.ps1 -Version x.y.z` (run by Joe or Claude on Joe's PC) checks the version in `reporter/ClaudeMonitor.psm1` matches, creates and pushes git tag `reporter-v<version>`, downloads `https://github.com/josephnashat/claude-team-monitor/archive/refs/tags/reporter-v<version>.zip`, prints its SHA-256.
- **Publish:** Setup → "Reporter updates" card: shows the published version and each device's version; a form takes version + SHA-256 and calls admin RPC `publish_reporter_release(p_version, p_sha256)` (version `^\d+\.\d+\.\d+$`, sha256 64 hex). One row table `reporter_release`.
- **PC side:** `next_switch` also returns `"update":{"version","sha256"}` when the device's reporter_version is lower than the published one. The URL is never taken from the server: the PC builds it from its fixed repo constant and the validated version. The switch task (every minute) then: skips if an attempt for that version failed in the last hour; downloads to a temp folder; checks SHA-256 (mismatch → report `hash_mismatch`, nothing installed); extracts; checks the extracted `reporter/ClaudeMonitor.psm1` declares that version (else `version_mismatch`); runs the extracted `install.ps1 -Silent -SkipTestCall` in update mode once per installed normal folder (`-ConfigDir` each) ; reports the result with device RPC `update_result(p_token, p_version, p_status, p_reason)` (status ok|failed, reasons hash_mismatch|version_mismatch|download_failed|install_failed). Telegram: `⬆️ <device> updated the reporter to <version>` / `⚠️ <device>: reporter update to <version> failed (<reason>)`.
- Auto-update ships in reporter 1.2.0; every PC needs one manual update to 1.2.0, after that updates are automatic once published.
- Anti-goals: the PC never runs downloaded code whose hash does not match the published one; never takes a URL, path or command from the server; never updates to a lower or equal version.
