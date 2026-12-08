# Claude Team Account Monitor — Design

Date: 2026-12-08 · Status: **approved** (main-account tracking and the six additions added at
approval)

## Intent

The organization runs 12 Claude Team-plan seats: 7 **main** accounts and 5 **backups**. When a
main account runs out of its limit, someone logs a backup from the pool into Claude Code on a
Windows device. The admin needs one secure online panel, reachable from any device, that shows
for **every account**, main and backup:

- who is working on what: device, Windows user, project, and session title
- its weekly and 5-hour limit used (%), and when each resets
- whether its agent is working now, idle, limited or offline
- a log of where its tokens went (by device, project and session)

Where an account is in use is detected automatically: signing in on a device assigns it, and
logging out frees it. The panel is a dashboard and reports only. The admin's only actions are
setup: registering accounts (main or backup) and devices, and alert settings.

Success:
- At a glance the admin knows which main accounts are about to run dry, and which backup to hand
  out next.
- Problems reach the admin's phone without opening the panel.
- The admin can see where each account's usage went, without visiting devices or asking people.

## Goals

- Near-live status (about a minute or less) for all 12 accounts while Claude Code is open.
- Automatic detection of device, project, sign-in (assign) and logout (unassign). No manual
  override.
- Per-account assignment history and usage log.
- Telegram alerts, usage forecasts, next-backup suggestion, demand tracking, weekly summary, and
  housekeeping (see §4).
- Only official Claude Code mechanisms as data sources: the status line input and hooks.
- Secure: admin-only panel; devices can only send reports, never read.
- Free to run: Supabase free tier and GitHub Pages; Telegram bot (free).

## Non-goals

- Storing account passwords, or logging into accounts for the admin. Login details stay in a
  password manager.
- Storing prompts, replies, code or transcripts. This was confirmed by the admin: track only who
  is working on what, and status.
- Automatically switching accounts when one hits its limit.
- Exact billing. Dollar figures are Claude Code's local estimates; Team seat usage isn't billed
  per token.
- Manual assignment controls (admin decision).

## Anti-goals (failure even if it "works")

- Scraping claude.ai, or using account credentials or OAuth tokens.
- A reporter that slows down or breaks Claude Code, or hides a status line someone already uses.
- Any prompt, reply or code content leaving a device.
- Account emails or other private data in the public GitHub repository. GitHub Pages on a free
  account needs a public repo, so the repo holds **code only**. All data lives in Supabase.
- A panel or API that anyone other than the admin can read or change.
- Storing one account's data under another account.

## Facts this rests on (verified 2026-12-08)

- The status line input on a Team seat includes `rate_limits.five_hour` and
  `rate_limits.seven_day`, each with `used_percentage` and `resets_at` (epoch seconds). This was
  verified on one of the organization's seats (Claude Code 2.1.339). The docs name only
  Pro/Max/Ultra, and the field appears only after the session's first API response.
- The same input includes `session_id`, `session_name`, `version`, `model`,
  `workspace.project_dir`, `cost.total_cost_usd` and
  `context_window.total_input_tokens` / `total_output_tokens` (cumulative per session), plus
  `current_usage` (with cache tokens).
- Hooks: `UserPromptSubmit` (turn starts), `Stop` (turn ends), `StopFailure` (turn ends on an
  error; the matcher includes `rate_limit`), `SessionStart`, and `SessionEnd`. The `SessionEnd`
  matcher includes **`logout`**. Hooks get `session_id` and `cwd` on stdin.
- The status line can re-run on a timer (`refreshInterval`), which gives a heartbeat while a
  session is open and idle.
- The logged-in account is recorded in `~/.claude.json` as `oauthAccount.emailAddress` and
  `accountUuid`. This is an internal format that may change between versions.
- The Team admin dashboard and Anthropic's Admin/Analytics APIs do not give per-seat limit usage
  or live activity on the Team plan.

## Approaches considered

1. **Central database + reporter on each device + web panel (chosen).**
2. A shared cloud folder with a status file per device. Updates lag, files conflict, and
   assignment is awkward.
3. OpenTelemetry into Grafana. No limit percentages and no assignments.

Panel hosting: a claude.ai artifact reading Supabase through the Claude connector was considered.
It was rejected because it has more moving parts and the panel would need a claude.ai login. The
admin chose Supabase + GitHub Pages.

## Design

### 1. Supabase

Tables (names indicative):

- `accounts`: all 12. Fields: label, email, account_uuid, **kind (main / backup)**, owner or
  usual person (optional, for main accounts), current device, current project, assignment state
  (free / in use / possibly free), and since when. The admin enters this list once in the panel.
  It is never in the repo.
- `devices`: name, reporter token hash, reporter version, created, last seen, revoked, and
  warning flags ("unidentified account", "activity without limit data", "reporter outdated").
- `sessions`: one row per Claude Code session. Fields:
  - identity: session_id, account, device;
  - **why it's working:** the session title (`session_name`, generated by Claude Code from the
    task);
  - **where:** full working directory, project (folder name), git branch (read from
    `.git/HEAD` if present), computer name, Windows user, local IP (sent by the reporter), and
    public IP (read server-side from the request's forwarded-for header, not trusted from the
    client);
  - **what:** model and Claude Code version;
  - **when:** started, last activity, ended (and why, e.g. logout);
  - state: working / idle / limited / ended;
  - **usage:** cumulative input, output and cache tokens, plus estimated cost.
- `account_status`: the latest limit snapshot per account. Fields: five_hour_pct and
  resets_at, seven_day_pct and resets_at, reported-by device, reported at.
- `limit_samples`: compact time series of (account, time, five_hour_pct, seven_day_pct). At most
  one sample per account per 5 minutes. Used for forecasts.
- `limit_events`: an account hit a limit. Fields: account, kind (main/backup), device, which
  window (5-hour / weekly), time, and resets_at. This is the demand record.
- `assignment_log`: append-only. Fields: account, device, project, event (assigned / unassigned /
  project changed), reason (sign-in, logout, other account on device, timeout), time.
- `settings`: alert thresholds, the Telegram chat id, the timeout hours, and the retention days.
  The Telegram bot token is a Supabase secret, never in a table the panel reads.

**Security**
- The panel uses Supabase Auth with the single admin user (email + password, TOTP two-factor
  required). Sign-ups are disabled. Row-level security makes every table readable and writable
  only by that admin.
- Devices call **one database function** `report(...)` with the public key plus their own
  device token. The token is random, stored only as a hash, shown once when the device is
  created, and revocable. The function writes through fixed logic only. Devices can't read
  anything.
- Reports with an email that isn't a registered account are dropped. The device gets the
  "unidentified account" warning, and an alert is sent. The same happens when the email can't
  be read.
- Input is validated (value ranges, string lengths), with a per-device rate limit.

**Automatic assignment rules (inside `report`; same for main and backup)**
- The first report from an account on a device marks it in use on that device and project
  (reason: sign-in).
- `SessionEnd` with reason `logout` frees it (reason: logout).
- A different account reporting from the device an account was in use on frees the previous one
  there (reason: other account on device).
- No report for 24 hours (setting) marks it "possibly free" (reason: timeout). A scheduled job
  does this.
- A project change updates the current project and is logged.
- One account may be open on two devices at once. The panel shows both, and an alert is sent.

### 2. Reporter (Windows, PowerShell, installed once per device)

- Written in Windows PowerShell 5.1, which every device has. No other runtime is needed.
- It is installed at **user level, with no admin rights**. The installer:
  - asks for the device token;
  - stores it under the user profile, readable only by that user;
  - merges hooks and a status line into `%USERPROFILE%\.claude\settings.json`, keeping
    existing entries;
  - can also hook extra Claude config folders (`CLAUDE_CONFIG_DIR`).
  
  An uninstaller reverses it. The reporter sends its own version with each report.
- **Status line wrapper:** forwards limits, tokens, cost, model, version, session_id, session
  title and working directory. It adds git branch, computer name, Windows user and local IP;
  the computer name and IP are cached for the session. If a status line already existed, it
  runs that one and prints its output unchanged; otherwise it prints e.g.
  `backup-2 · week 34% · 5h 19%`. It uses `refreshInterval` (300 s) as a heartbeat, and sends at
  most once every 5 minutes per session, or sooner when a value changes (low-traffic mode: about 1 KB per send, and no Claude tokens are used).
- **Hooks:** `SessionStart` → idle (sign-in detection); `UserPromptSubmit` → working; `Stop` →
  idle; `StopFailure` with `rate_limit` → limited, and the server records a `limit_events` row;
  `SessionEnd` → ended, passing the reason.
- Every report reads the current account from the local Claude config, so account switches are
  detected on the next event.
- **Never blocks Claude Code:** the scripts return immediately, and network sends run detached
  with a short timeout. Failures go to a local log with a size cap.

### 3. Panel (static page on GitHub Pages)

The panel needs a sign-in (with two-factor). It updates live through Supabase Realtime, with
30-second polling as a fallback.

- **Overview**, with two groups, **Main** and **Backups**. Each account row shows:
  - label (and owner for main accounts) and state (Free / In use / Possibly free);
  - device, Windows user, project and session title;
  - weekly % bar and 5-hour % bar, each with its reset time and a forecast ("runs out in about
    6 h" / "won't run out before reset");
  - now: Working / Idle open / Limited until … / Offline, and last seen.
- **Next backup:** a card with the recommended backup (rules in §4), and the main accounts
  likely to need one soon.
- **Per-account page:**
  - assignment history, with the reason for each change;
  - usage log of sessions, showing session title, device, Windows user, working directory,
    branch, local and public IP, start and end, duration, model, tokens (input, output, cache)
    and estimated cost. Each row expands to its full details;
  - totals by project and by device;
  - limit events;
  - filters for date, device and project;
  - CSV copy/export.
- **Demand view:** limit events over time, by device and by account. It shows how often main
  accounts run dry and where.
- **Setup (admin only):**
  - accounts: add, edit, or mark main/backup; this is where the admin enters the account list;
  - devices: add (token shown once, with install instructions), revoke, last seen, warnings;
  - alerts: Telegram connection test and thresholds;
  - retention days and timeout hours.

Display rules:
- Offline means no update for 10 minutes.
- When several sessions run on the account, Working beats Idle.
- A limit snapshot past its `resets_at` shows "reset since last report".
- Stale data always shows its age.

### 4. The six additions

1. **Telegram alerts.** Sent from Supabase (a database trigger or scheduled job calling a small
   Edge Function that holds the bot token). Alerts:
   - an account passes the weekly threshold (default 80%);
   - an account hits a limit, saying which window and when it resets; for a main account the
     message also names the suggested backup;
   - a backup has been idle-open or silent for N hours while in use (default 3);
   - "unidentified account" on a device; an account open on two devices;
   - a device's reporter is outdated or quiet.

   The same event alerts at most once per window (no repeats).
2. **Forecast.** From `limit_samples` over the last few hours: the current burn rate per window
   gives the estimated time to 100%. It reads "won't run out" if that's after `resets_at`, and
   "not enough data" when it can't estimate.
3. **Next backup.** Among backups that are free (or possibly free), pick the one with the lowest
   weekly %. Ties, and backups above 90%, go to the one whose weekly reset is soonest. The reason
   is shown.
4. **Demand tracking.** `limit_events` for all accounts, with device and time, shown in the
   Demand view and in the weekly summary.
5. **Weekly summary.** A Telegram message every Sunday evening (local time; setting), with:
   - per account: active hours, tokens, top projects and devices, and limit hits;
   - per device: how often its main account ran dry.
6. **Housekeeping.**
   - A scheduled job deletes sessions, samples and events older than 90 days (setting).
     Assignment history is kept.
   - The panel flags devices with an outdated reporter or no reports for 7 days.
   - The panel shows database size against the free-tier limit.

## Constraints

- All devices run Windows. Claude Code on Windows has Git Bash, but the reporter uses PowerShell.
- Free tier: Supabase pauses a project after about 7 days with no activity. Reports and scheduled
  jobs keep it awake. The panel and README explain how to restore it if it pauses.
- Limits refresh only while a session runs on that account. A parked account shows its last
  values and their age.
- The account email comes from an undocumented local file. If a Claude Code update changes it,
  devices show "unidentified account" and alert. No data is misattributed.
- The panel repo is public (GitHub Pages free), so it holds no data, keys beyond the public anon
  key, or emails.

## Left to the builder

- Exact schema, SQL, function signatures, migrations, and scheduled-job mechanism (pg_cron
  and/or Edge Functions).
- The panel's visual design and libraries (plain JS + Supabase client preferred).
- Repo layout (`reporter/`, `supabase/`, `panel/`), plus a README with Supabase, Telegram and
  GitHub Pages setup.
- Forecast method details, within §4.2.
