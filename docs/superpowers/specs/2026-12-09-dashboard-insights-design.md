# Dashboard Insights, Session Drill-down, Dismissable Warnings, "Available Again" Alerts — Design

Builds on the live Claude Team Account Monitor (spec: `2026-12-08-backup-account-monitor-design.md`). All rules of that spec still hold: no prompts or replies stored, device tokens only report, about 1 KB per report, no extra work on devices, admin + TOTP to read anything.

## Why

The owner opens the dashboard to see at a glance who is working, how much is being used, where the time goes, and whether the backup pool is the right size. Today the Overview is only tables. They also want to see all live sessions of an account without leaving the Overview, to clear warnings they have dealt with, and to hear on Telegram the moment a limited account can be used again.

## Goals

1. **Insight cards** at the top of the Overview:
   - Working now: N of 12 accounts, on M PCs.
   - Backups free: N of 5.
   - Limits hit this week (Monday-start, summary time zone) with the change from last week (▲/▼ n).
   - Usage this week: total tokens (input + output), plus Claude Code's own cost estimate, labelled "estimate".
2. **Charts** below the cards, above the existing tables:
   - **Today: who worked when.** One strip per account that worked today, 00:00–24:00 in the summary time zone, filled where the account was working (15-minute resolution).
   - **Tokens per day, last 14 days.** One bar per day, split main vs backup.
   - **Top projects this week.** Up to 8 projects: hours worked and tokens.
   - **Backup usage this week.** One bar per backup account: hours worked.
3. **"+N more sessions"** becomes a button. It expands inside the row to list every open session of that account: title, project, PC, Windows user, started (ago), state.
4. **Dismiss a warning.** Each Overview warning gets a ✕ button. A dismissal is saved in the database, so it is hidden on every browser. The warning shows again only if the same problem happens again after the dismissal.
5. **"Available again" Telegram alert.** When an account that hit a limit can be used again, send: `✅ <label> is available again (5-hour limit reset)` (or "weekly limit reset"). If the account is still blocked by its other window, do not send "available"; send nothing until both windows are clear.

## Non-goals

- No new data from devices. The reporter does not change.
- No chart library. No change to the Account, Demand or Setup pages beyond what is listed.
- No per-person (Windows user) analytics beyond what the session list shows.

## Anti-goals

- Charts that are wrong once there is a lot of data: anything that today would hit the hosted API's 1000-row cap must be counted in the database.
- An "available again" message for an account that is in fact still limited, or one message per 5-hour window for accounts that never hit a limit.
- A dismissed warning that silently hides a new occurrence.

## Approaches considered

1. **Draw charts in the page with plain HTML/SVG; count in the database (chosen).** Small, fast, no new outside dependency, matches the existing panel (plain ES modules, `h()` builder, no innerHTML).
2. Chart.js from a CDN. Nicer animations, but another third-party script on an admin page, a bigger download, and the counting problem remains.
3. Count in the browser from raw rows. Simplest, but breaks at the 1000-row cap. Rejected.

The owner handed the "how" to me ("you pick"); approach 1 is my call.

## Design

### Data the charts need (database)

Today there is no record of *when* during the day an account was working, and session token totals are cumulative, not per day. Add one small table, written by `report()` from data it already receives:

- `activity(account_id, bucket timestamptz, working boolean, tokens bigint)`, primary key `(account_id, bucket)`, where `bucket` is the report time rounded down to 15 minutes (UTC).
  - `working` becomes true when a report shows the session working (prompt event, or status while state is working).
  - `tokens` adds the increase in the session's input + output tokens since that session's previous report (never negative; a session's first report adds its full total).
- Kept 90 days; `run_maintenance` deletes older rows.
- Size: at most 96 rows per account per day, about 100k rows in 90 days for 12 accounts, well within the free tier.

One admin-only function, `overview_insights()` (time zone = the saved summary time zone), returns everything the cards and charts need in one call (JSON): the card numbers, the today strips, the 14-day token bars (main/backup), the top 8 projects of the week (hours = count of working 15-minute buckets of that project's sessions ÷ 4; tokens from activity), and backup hours. Security like the other functions: SECURITY DEFINER, pinned search_path, `is_admin()` check (admin + TOTP), revoked from anon/public. An invalid time zone falls back to UTC. "Week" means Monday 00:00 in the summary time zone.

Project per bucket: `activity` needs the project to rank projects, so it also stores `project text` and the primary key becomes `(account_id, bucket, project)` — a builder's choice is fine as long as the top-projects numbers are right when an account switches project mid-day.

### Session drill-down (panel only)

The Overview already loads the open sessions; the row shows the newest and "+N more". The "+N more sessions" text becomes a button (`aria-expanded`) that inserts a sub-row listing every open session of that account. Clicking again collapses it. The expanded state survives the 5-minute auto-refresh.

### Dismissable warnings

Add `dismissed_at timestamptz` per warning kind to `devices` (`warn_unidentified_dismissed_at`, `warn_no_limits_dismissed_at`), and one admin-only function `dismiss_warning(p_device uuid, p_kind text)` that sets it to now(). A warning is shown when its condition is true **and** (never dismissed **or** the condition started/recurred after the dismissal): for unidentified, `warn_unidentified_at > dismissed_at`; for no-limits, the flag being set again after the dismissal (record when it was last set). Any other Overview warning the code produces gets the same treatment.

### "Available again" alert (database)

In `run_maintenance` (every 5 minutes): for each account whose latest limit event is not yet marked resolved, and whose blocking windows have all reset — `resets_at <= now()` for known windows; for an `unknown` event, the newest status report after the event shows both windows below 100% — enqueue the Telegram alert and mark the event resolved (`limit_events.resolved_at`). If one window reset but the other is still at 100% with a future reset, wait. Alert key per event, so it is sent once. Message names which limit reset. Respects the existing Telegram settings; nothing sent when Telegram is not configured.

### Panel layout

Cards in one row (wrap on narrow screens), then charts in a two-column grid (one column on phones), then the existing tables unchanged. Colours follow the panel's existing styles; main vs backup use two clearly different colours with a legend; every chart has a text alternative (title + numbers on hover/focus and in an accessible label). Empty data shows a short "No activity yet" line, not an empty chart.

## Testing

- pgTAP: activity buckets and token deltas from report(); overview_insights numbers on seeded data, admin-only and TOTP-only, bad time zone falls back; dismiss_warning hides and a recurrence shows again; available-again alert for 5-hour, weekly, unknown, and "other window still full → no alert", sent once.
- node --test: pure functions that turn the insights JSON into chart rows, the strip positions, and the dismiss/recurrence visibility rule.
- Manual: the dashboard on the live project after deploy.

## Left to the builder

Exact colours and sizes, SVG vs CSS bars, file split inside `panel/js/` (a new `insights.js` is expected), function and column names not fixed above.

## Addendum (owner, 2026-12-09): `/notify-joe` developer notifications

**Why:** a developer working in Claude Code on any monitored PC can ping the owner ("Joe") — now, or later when something becomes true — on Telegram and on the dashboard.

**Behaviour (owner's choices: option B, only the owner receives):**
- The installer adds a Claude Code custom command `/notify-joe` to every Claude config folder it installs into (`<config dir>/commands/notify-joe.md`); uninstall removes it.
- `/notify-joe <text>` sends now. `/notify-joe when <condition>: <text>` makes Claude keep working and send only when the condition is true (tests pass, task done, build fails …). If the condition can never be checked or becomes impossible, Claude tells the developer instead of sending.
- Claude sends by running the reporter's `notify.ps1` with the text (and the condition, if any). The text is exactly what the developer wrote, never Claude's own summary of the work, never prompts/replies or secrets.
- Server: anon RPC `notify(p_token, p_payload)` (device token like `report()`): stores the notification (device, account, project, text ≤ 500 chars, condition ≤ 200 chars, time) and queues Telegram: `📣 <device name> · <account label> (<project>): <text>` plus a second line `Condition met: <condition>` when given. Rate limit: 20 per device per hour; extra ones are refused with a clear message. Revoked or bad tokens are refused.
- Dashboard: a "Notifications" section on the Overview, newest first, last 7 days (up to 20): time, device, account, project, text, condition; each with ✕ to hide it.
- Cost: each use goes through Claude, so it uses a few hundred tokens of that account; nothing else changes.
