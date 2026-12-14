# Dashboard redesign, /notify-&lt;PC&gt; with per-PC Telegram, one-paste install

Date: 2026-12-14. Approved by Joe in conversation ("accept the design", "ok go ahead").
Design canvas (visual reference): https://claude.ai/artifact/VxGaHypXEoBPTjcMonFQuG

## Why

The team grew to 8 PCs and the dashboard is now a real system, but every page looks plain and the
phone view is poor (tables collapse into long lists, the top menu wraps). Joe mostly checks it on his
phone. Developers also want to tell *each other* when something is done, not only Joe, and adding a
PC today needs a zip, an unzip and pasting a secret token (Hany's token ended up in chat).

## Goals

1. **New look for every page**, desktop and phone, as drawn on the canvas.
2. **Accounts first.** Each account card shows weekly % and its reset (clock time + time left),
   current session (5-hour) % and its reset, who uses it, and the forecast. Two rings: outer weekly,
   inner session. Colour: green < 60 %, amber ≥ 60 %, red ≥ 85 %; red border when the forecast is
   under 12 h.
3. **Messages page: one box.** Pick PCs with toggle buttons (All + one per PC; PCs that cannot
   receive are disabled with the reason), one text box, one Send. History below shows only the
   picked PCs, newest first, as a chat (yours right, theirs left) with Seen/Replied/Waiting badges
   and Cancel on open messages. The PCs page "Message" button opens it with that PC picked.
4. **Setup: guided.** Left menu of areas (Add a PC, PCs, Accounts, Fix a PC, Reporter updates,
   Telegram and alerts, Housekeeping). "Add a PC" is 3 steps: name it, paste one line, wait for the
   first report (turns green live).
5. **Fix a PC** replaces the PC commands list: pick a problem (background check stopped, not
   updating, no reports, reinstall, remove); each fix has numbered steps, each step a command box
   with Copy, a "Normal PowerShell" tag and a "You should see:" line, plus one tip.
6. **Rename a PC** from the dashboard. Joseph-Work becomes `joe`, Joseph-laptop becomes `joe2`.
7. **Per-PC Telegram chat**, linked with a one-time code: dashboard shows `/link 482913` (15 min,
   single use); the person sends it to the bot; the bot answers "Linked to PC Hany." Unlink and
   relink (replaces) from the PCs page. One chat may serve several PCs. joe and joe2 use Joe's
   current chat. Linking steps are shown next to the button and on the Help page.
8. **`/notify-<pc>` commands on every PC**, one per non-revoked PC (`/notify-hany`, `/notify-joe2`,
   ...; name lowercased, every run of other characters becomes `-`). The once-a-minute check keeps
   them in sync (add, rename, remove) in every Claude config folder the reporter is installed in.
   Same argument rules as today's /notify-joe (message, or `when <condition>: [message]` with the
   real status).
9. **What /notify-hany does:** shows the message on Hany's PC in the message window ("From
   Osama"), and sends it to Hany's linked Telegram chat. To your own PC: Telegram only. No chat
   linked: the pop-up still goes, the sender is told "no Telegram chat linked". Hany can reply from
   the pop-up; the reply arrives on the sender's PC as a pop-up and shows in the dashboard.
10. **One-paste install with a one-time install code.** Step 2 of Add a PC shows
    `irm https://josephnashat.github.io/claude-team-monitor/install.ps1 | iex; Install-ClaudeMonitor -Code K7Q-29F-XM4`.
    The code works once, for 30 minutes, and is never the device token. Without `-Code` the same
    line reinstalls with the settings already saved on the PC (used by Fix a PC).

## Non-goals and anti-goals

- No new slash commands other than `/notify-<pc>` (Joe ruled out /my-account, /handoff,
  /switch-account, /limit-check).
- Not a failure if it looks good but: the device token or account emails appear anywhere new; a
  linked non-owner chat can use admin bot commands (`/msg`, `/all`, `/pcs`); message text reaches
  logs; any new background work runs when idle or uses Claude.
- No framework or build step for the panel: stays plain ES modules + one stylesheet.

## Constraints (carried from the project)

- Windows PowerShell 5.1 reporter; tests never open real windows or touch the real scheduled task.
- Device RPCs authenticate with `device_from_token`; admin RPCs check `is_admin()` (42501).
- Bot token and webhook secret stay in vault. The webhook only acts for known chats.
- Releases tag, push and publish version + SHA-256 automatically (`tools/release-reporter.ps1`).
- Rate limit stays 20 notifications per hour per sending PC.
- Old reporters (≤ 1.3.3) keep working: `notify` without a target still goes to Joe's chat.

## Approaches considered

- **Look:** (a) restyle the existing markup with a new stylesheet only; (b) new design system in
  CSS plus rewritten page markup where the layout changes (cards, rings, one-box messages, setup
  menu, bottom tab bar on phones). Picked (b): (a) cannot produce cards/rings or the phone tab bar.
- **Telegram linking:** link code sent to the bot (picked) vs. typing chat numbers in the dashboard
  (error-prone).
- **Command sync:** written by the once-a-minute check from a list `next_switch` returns (picked) vs.
  written only at install (stale after renames).
- **Install:** one-paste with one-time code (picked by Joe) vs. today's zip + pasted token.

## Design decisions (the how Joe saw on the canvas)

- Palette: ink #1A1838, ground #F3F2FF, violet #4B2FE0, mint #14C38E/#2BD9A4, amber #FFA21A,
  red #F2305F; text colours with ≥ 4.5:1 contrast. Fonts: Bricolage Grotesque (headings),
  Atkinson Hyperlegible (text), JetBrains Mono (commands). Dark mode keeps the same roles.
- Desktop: dark top bar with pill tabs. Phone (≤ 800 px): bottom tab bar Overview, Usage, PCs,
  Messages, More (More holds Demand, Setup, Help, Sign out). Cards, never wide tables, on phones;
  wide tables scroll inside a box on desktop.
- Touch targets ≥ 44 px, visible keyboard focus, reduced motion respected.

## Decisions made after the builder check (Claude's calls; Joe can overrule)

- **PC-to-PC messages use the existing `messages` table** with a new `from_device_id` (null = from
  Joe) and kind `notify`. They show on the dashboard Messages page ("Osama → Hany"), follow the
  7-day deletion, and do not count against Joe's open-message limit (the 20/h notify limit applies
  instead). The text is never logged. A reply to a `notify` message becomes a new `note` message to
  the sender PC (from the replying PC), shown as a pop-up there and on the dashboard; it does not go
  to Joe's Telegram unless the sender PC's chat is Joe's.
- **/notify-joe is simply the command for the PC named joe.** The static notify-joe.md template is
  replaced by the generated per-PC files. Old reporters keep `notify` without a target, which still
  goes to Joe's chat. "Your own PC" means the sending PC (Telegram only, no pop-up). Messages to a PC
  whose check is stopped are queued like today's messages.
- **Command names must be unique:** a rename or new PC whose command name (lowercase, other
  characters to `-`) equals another PC's is refused with a clear error.
- **Linked chats that are not Joe's** can only send `/link <code>` and `/help`; everything else is
  ignored silently. Telegram replies from them are not accepted (reply in the pop-up). A chat gets
  at most 5 wrong `/link` codes per hour, then is ignored for that hour. Codes are 6 digits, per PC,
  single use, 15 minutes; generating a new one cancels the PC's old one. Linking Joe's own chat to a
  PC gives no extra rights beyond what Joe's chat already has.
- **Install codes:** the device row is created in step 1 (name it); step 2 shows a one-time code
  (format `XXX-XXX-XXX`, unambiguous letters and digits, ~45 bits), valid 30 minutes, single use,
  regenerated or cancelled from the PC row. Redeeming it sets a fresh device token (the old one stops
  working) and returns the token plus the published version and SHA-256. At most 20 failed redeems
  per hour in total, then redeeming pauses for the hour.
- **Bootstrap script** `panel/install.ps1` (served by Pages) embeds the Supabase URL and anon key
  (both already public in the dashboard). It downloads the published release zip, checks its
  SHA-256 against the published one, unzips to a temp folder and runs the real `reporter/install.ps1`
  with the values. Without `-Code` it reads the saved `config.json` (missing: it stops and says to
  use a new code from the dashboard). The zip-based manual install keeps working.
- **The notify target list** comes from `next_switch` for valid (non-revoked) tokens only: PC id,
  name and command name. PC names are not secret inside the team.

## Builder's calls (left open)

File split inside `panel/js`, exact CSS class names, migration split, how the bootstrap script is
hosted on Pages, exact Telegram reply wording, test layout.
