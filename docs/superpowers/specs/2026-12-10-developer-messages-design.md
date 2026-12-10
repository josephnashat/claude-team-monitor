# Developer messages (replaces auto switch and prompts) — design

Date: 2026-12-10. Owner: Joe. Status: draft for approval.

## Why

Auto switch and "Send prompt" work by closing a developer's Claude Code window and opening a new
one. On real PCs this broke in different ways on the first day:

- Joe's PC: the old window was not found, a second window resumed the same conversation, and the
  old one filled with garbled errors.
- Isaac's PC (Windows 10): the new window showed Claude Code first-run screens that need a person,
  so the prompt never ran and no answer came back.

Every PC differs (Windows version, how Claude Code was installed, editor or plain terminal), so
this will keep breaking. Joe wants something simple that cannot misfire: **write to a developer's
PC, the developer does the work, the developer replies.**

## Goals

1. Joe sends a message to one PC from the dashboard: a task to do, a request to switch an account,
   or a note.
2. On that PC a small window pops up on top and stays until the developer answers. The developer
   can type a reply and/or press Done.
3. Joe sees each message's state (Sent → Seen → Replied/Done) and the reply on the dashboard, and
   gets replies on Telegram.
4. `/notify-joe` stays the one command for developers to start a conversation; its messages show in
   the same per-PC conversation as replies.
5. Auto switch and Send prompt are turned off everywhere: dashboard, database and reporter.

## Non-goals

- No live chat or typing indicators; delivery is within about a minute (the existing poll).
- No developer logins or developer web page.
- No automatic actions on the PC: the reporter never opens, closes or types into Claude Code again.
- No `/reply-joe` or other new slash command.

## Anti-goals (a failure even if it works)

- **The monitor never carries Claude login details**: no passwords, sign-in codes (OTP) or tokens in
  messages, replies, logs or Telegram. Joe sends sign-in codes by phone. The message window shows a
  fixed line: "Never type a password or sign-in code here."
- A message window that steals typing while the developer works without them noticing, or windows
  piling up (one window per message, at most one window open at a time per PC).
- Message text left around: text and replies are deleted after 7 days, never written to
  reporter.log.

## Approaches considered

- **A. Message window on the PC (chosen by Joe).** The reporter's every-minute check opens a small
  window with the message, a reply box, Send reply and Done. Works with Claude Code closed, costs no
  Claude usage, reuses the installed scheduled task.
- B. Reply from inside Claude Code with a slash command; notice in the status line and a Windows
  notification. Less to build, but needs Claude Code open, uses Claude usage, easy to miss.
- C. A developer web page with their own login. Most flexible, biggest job, more accounts to manage.

## Design

### Database (one new migration)

Table `messages`:
- `id bigserial`, `device_id uuid` (not null, on delete cascade), `account_id uuid null` (the
  account the message is about, for switch messages), `session_id text null` (a session it is
  about), `kind text` in `task | switch | note`, `text text` (1–1000 chars after trim),
  `created_by uuid`, `created_at`, `seen_at`, `replied_at`, `reply text null` (≤1000), `done_at`,
  `cancelled_at`.
- RLS: admin select only, like every other table.

Functions:
- `send_message(p_device uuid, p_kind text, p_text text, p_account uuid default null,
  p_session text default null) returns bigint` — admin (`is_admin()`), device must exist and not be
  revoked, device reporter version ≥ 1.3.0 (else error "update the reporter on this PC first"),
  at most 10 open messages per device.
- `cancel_message(p_id)` — admin; only while not replied/done.
- Device RPCs (token, shared device rate limit as today):
  - `next_messages(p_token)` returns open messages for the device (not cancelled, not done, not
    replied), oldest first, at most 5. Can be folded into the existing `next_switch` answer as a
    `messages` key so the PC still makes one call a minute — builder's call.
  - `message_seen(p_token, p_id)` sets `seen_at` once.
  - `message_reply(p_token, p_id, p_reply text, p_done boolean)` stores the reply (if given) and/or
    done; replying closes the message. Sends a Telegram alert:
    `💬 <PC> replied: <reply>` (or `✅ <PC> marked done: <first 80 chars of Joe's message>`).
    Joe's own message text is not sent to Telegram.
- Cron: delete `text` and `reply` (set to a fixed "(deleted after 7 days)") for messages older than
  7 days, same pattern as `purge_prompt_text`.
- Turn off old features: `request_switch` and `request_prompt` raise `feature turned off`
  (errcode 22023); the migration cancels every open switch/prompt request. Tables and history stay
  (code kept, switched off, so it can return later).

### Reporter (version 1.3.0, published through Setup → Reporter updates)

- The every-minute poll (`switch.ps1`) stops running switch and prompt requests (any that arrive are
  reported failed with reason `turned_off`). It keeps login reports and auto-update.
- For each open message not yet shown on this PC, it starts a separate hidden PowerShell
  (`message-window.ps1 <id>`, through wscript like today) so the poll never waits on the developer.
  A small state file per message stops the same message opening twice; only one window is open at a
  time, the next opens after it closes.
- The window (Windows Forms, PowerShell 5.1, works on Windows 10 and 11):
  - Title "Message from Joe", topmost, shown without stealing the keyboard focus if possible, with a
    taskbar entry and a Windows notification so it is noticed.
  - Kind line (Task / Switch account / Note), the time, Joe's text (read-only, selectable, copyable).
  - Switch messages also show the steps and a **Copy** button for the exact command to run in a new
    terminal, built on the PC from the session and account folder (see Decision 1), e.g.
    `$env:CLAUDE_CONFIG_DIR="C:\Users\X\.claude-accounts\AI-3"; claude --resume <id>`. First-time
    sign-in uses Claude's own sign-in screen.
  - Reply box (≤1000 chars), the fixed warning "Never type a password or sign-in code here.",
    buttons **Send reply**, **Done**, and **Later** (hides it; it reopens on the next check after
    30 minutes).
  - Sends `message_seen` when shown and `message_reply` on Send/Done; if the network fails it
    keeps the window open with "Not sent — try again".
- Message and reply text never go to reporter.log (only id and result).
- Uninstall removes the new file; tests cover the poll's start-once logic, the reply call, and
  that switch/prompt requests are refused.

### Dashboard

- Remove the Auto switch button, "Send prompt to selected" and the prompt/answer columns.
- "Switch selected" becomes **Ask developer to switch**: pick the account, then one switch message
  per PC for the selected sessions (text pre-filled, editable).
- New **Messages** page (menu link): one card per PC with its conversation in time order — Joe's
  messages with their state (Sent / Seen / Replied / Done / Cancelled) and reply, plus that PC's
  `/notify-joe` messages. A send box per PC (kind + text). Cancel on open messages.
- A **Message** button next to each session row and each device opens the same send box.
- PCs below reporter 1.3.0 show "Update the reporter first" instead of the send box.
- Help page and README: remove auto switch and prompts, add messages.

## Decisions after the builder check (Claude's calls, Joe may change)

1. **Switch command is built on the PC, not the dashboard.** The message carries the session id and
   the account only. After the developer closes the old session (/exit) and clicks **Prepare
   switch** in the window, the PC copies the conversation to the account's folder (the reporter's
   existing folder rules: a folder already signed in to that account, else
   `%USERPROFILE%\.claude-accounts\<label>`) and puts the ready command on the clipboard. Prepare
   refuses while the old session is still running. The command never includes a prompt.
9. **Performance (Joe's rule):** no Claude usage; no extra background network calls (messages ride
   on the existing once-a-minute check; the window makes one "seen" call and one call per reply);
   nothing runs on the PC when no message is open. Cancellation reaches an open window through a
   local file, not the network.
2. **No secret filter.** The fixed warning in the window is the protection; a filter for "codes"
   would block real replies (numbers, versions). Telegram gets the reply text like `/notify-joe`
   today. A Done-only alert says `✅ <PC> marked done: <kind> message from <time>`, never Joe's text.
3. **Windows only appear for the signed-in user.** The scheduled task already runs as the
   logged-on user and has opened windows before. A locked PC shows the window after unlock; a PC
   with nobody logged in shows it at the next logon.
4. **Later is not an answer.** Later hides the window for 30 minutes. A message nobody answers is
   closed as **Expired** after 3 days (cron), so the 10-open cap never locks Joe out for long.
5. **`/notify-joe` storage is unchanged** (kept as today, its own rate limit). Messages need no extra
   rate limit: Joe's side is capped at 10 open per PC, a PC can answer each message once, and the
   shared device RPC limit still applies.
6. **Deploy order:** migration first (old 1.2.1 reporters keep getting valid `next_switch`
   answers, just with no switch/prompt work and an ignored `messages` key), then publish 1.3.0.
7. **Cancelled while open:** the poll removes the message's local file, the window notices within
   seconds and closes with "Joe
   cancelled this message"; a reply to a cancelled or expired message returns `closed` and the window
   says so.
8. **Old prompt data:** hidden from the dashboard; the existing 7-day purge removes its text.

## Left to the builder

- Exact table/column names beyond the above, whether messages ride on `next_switch`, layout
  details, Windows Forms specifics (focus handling), test file split.
