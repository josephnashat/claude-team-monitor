# Dashboard redesign (Part 1) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Give every dashboard page the approved new look (desktop and phone), with account cards
showing both limits and both resets, a one-box Messages page, a guided Setup and a Fix a PC page.

**Architecture:** Plain ES modules + one stylesheet, as today. A new token-based `styles.css`
replaces the old one; pages keep their data loading and change only their markup where the layout
changes. New pure helpers go in `logic.js` with node tests. A local preview harness renders the
real pages with fake data (import map swaps `db.js`/`auth.js`) so every page can be screenshotted
in headless Edge at 1440 px and 390 px.

**Tech Stack:** Vanilla JS modules, CSS, Supabase JS client, `node --test`, headless Edge.

**Spec:** docs/superpowers/specs/2026-12-14-redesign-notify-install-design.md (goals 1–5);
canvas https://claude.ai/artifact/VxGaHypXEoBPTjcMonFQuG (Main, PhoneOverview, PhoneMessages,
PhonePCs, Setup, FixPC boards).

## Global Constraints

- Palette: ink #1A1838, ground #F3F2FF, violet #4B2FE0, mint #14C38E/#2BD9A4, amber #FFA21A, red #F2305F; text ≥ 4.5:1.
- Fonts: Bricolage Grotesque (headings), Atkinson Hyperlegible (text), JetBrains Mono (commands).
- Limit colours: green < 60 %, amber ≥ 60 %, red ≥ 85 %; card red border when forecast < 12 h.
- Phone ≤ 800 px: bottom tab bar Overview, Usage, PCs, Messages, More (More = Demand, Setup, Help, Sign out).
- Touch targets ≥ 44 px; visible focus; `prefers-reduced-motion` respected; dark mode keeps roles.
- DOM only via `h()` (never innerHTML); no account emails or tokens added anywhere new.
- No build step, no framework.

## Review Focus

- An account with no status yet (never reported) or a reset time in the past: card must say "no data yet" / "reset since last report", never NaN or a negative countdown.
- Messages page with zero PCs able to receive, or all PCs unpicked: Send disabled with the reason, history shows an empty-state line.
- Very long PC names, account labels and message text on a 390 px screen: wrap or ellipsis, never horizontal page scroll.
- Overview auto-refresh every 30 s must keep open session lists and ticked sessions (today's `expanded`/`selected` sets).
- Dark mode (`prefers-color-scheme: dark`) on every page: no dark text on dark ground.

---

### Task 1: Design system, shell and preview harness

**Files:**
- Rewrite: `panel/styles.css`
- Modify: `panel/index.html`, `panel/js/app.js`
- Create: `tools/preview/index.html`, `tools/preview/fake-db.js`, `tools/preview/fake-auth.js`, `tools/preview/shoot.ps1`

**Interfaces:**
- Produces CSS classes used by later tasks: `.card`, `.badge` + `.ok/.warn/.bad/.info/.off`, `button.primary`, `button.soft`, `.chip[aria-pressed]`, `.cmd` (dark command box with Copy), `.page-head`, `.grid-cards`, `.empty`.
- `index.html`: `<header id="top">` with brand + `#nav` pill tabs (desktop) and `<nav id="tabbar">` (phone) with a More `<details>` menu; both share `data-route`.
- `tools/preview/shoot.ps1 -Page <route> -Width <px> -Out <png>` screenshots `http://localhost:8765/tools/preview/index.html#<route>` with msedge headless.

- [ ] Step 1: Write fake-db.js: chainable query builder (`from().select().eq().is().neq().gte().order().limit().maybeSingle()`, thenable), `rpc(name,args)`, `channel().on().subscribe()`, `removeChannel`, `auth.getUser`, `auth.onAuthStateChange`, returning realistic sample data for accounts (labels Main A…Backup 3, no emails), account_status, sessions, devices (the 8 real PC names), messages, notifications, settings, pc_health, usage_summary, overview_insights, reporter_release.
- [ ] Step 2: tools/preview/index.html = copy of panel/index.html with `<base href="/panel/">` and an import map mapping `/panel/js/db.js` → `/tools/preview/fake-db.js` and `/panel/js/auth.js` → `/tools/preview/fake-auth.js`.
- [ ] Step 3: Rewrite styles.css with the tokens above; update index.html shell and app.js (aria-current on both navs, More menu closes on navigation).
- [ ] Step 4: Serve repo root (`npx http-server -p 8765` or python), shoot overview at 1440 and 390; check the shell renders and no console errors.
- [ ] Step 5: Commit.

### Task 2: Overview account cards

**Files:** Modify `panel/js/overview.js`, `panel/js/logic.js`, `panel/js/notifications.js`, `panel/js/insights.js`; Test `panel/tests/logic.test.mjs`

**Interfaces:**
- `limitTone(pct: number|null) -> 'ok'|'warn'|'bad'|'none'` (60/85 thresholds).
- `resetText(resetsAt, now) -> string`: `"Thu 09:00, in 2 days"`, `"16:10, in 1 h 38 min"` (same day: no weekday), `"reset since last report"` when past, `"no data yet"` when null.
- `ringDash(pct, r) -> string` stroke-dasharray `"<len> <circumference>"`, pct clamped 0–100.

- [ ] Step 1: Tests: `limitTone(59)==='ok'`, `limitTone(60)==='warn'`, `limitTone(85)==='bad'`, `limitTone(null)==='none'`; `resetText` for null, past, same day (+1 h 38 min) and 2 days ahead with a fixed `now`; `ringDash(50, 48)` starts with `"150.8 "`, `ringDash(140, 48)` equals full circumference.
- [ ] Step 2: Run `node --test panel/tests/logic.test.mjs` — FAIL (not defined).
- [ ] Step 3: Implement the helpers; replace the Main/Backups tables with `.grid-cards` of account cards (SVG rings: outer weekly r48, inner session r32; label link to account page; state badge; who/project; Weekly and Session rows with % and `resetText`; forecast line; red border if forecast < 12 h; "N sessions" toggle opening the existing `sessionTable`). Order: Main then Backups, each with a heading and count. Next backup becomes a pill in the page head. Restyle notifications as a dark "From the PCs" card and insights as stat tiles.
- [ ] Step 4: Tests pass; shoot overview 1440/390, compare with canvas Main/PhoneOverview.
- [ ] Step 5: Commit.

### Task 3: Messages — one box

**Files:** Modify `panel/js/messages.js`, `panel/js/logic.js`, `panel/js/pcs.js`, `panel/js/app.js`; Test `panel/tests/logic.test.mjs`

**Interfaces:**
- `pickedHistory(messages, notes, devices, picked: Set<string>) -> Array<{at, who:'you'|'pc', deviceId, deviceName, item}>` newest first, only picked device ids.
- Route `#messages` accepts `#messages?pc=<deviceId>` to preselect one PC.

- [ ] Step 1: Tests for `pickedHistory`: filters by picked ids, newest first, empty set → [].
- [ ] Step 2: Run — FAIL.
- [ ] Step 3: Implement: one card with "To" chips (All + one per PC; blocked PCs disabled with `messageBlockReason` as title and listed under the chips), textarea with live count (MESSAGE_MAX), Send button "Send to N PCs" (disabled at 0), result line (sent to all / partial with names). History below as chat bubbles (yours right with state badge + Cancel when open; PC notes/replies left), empty-state text. Default picked = all receivable PCs. PCs page Message button → `location.hash = '#messages?pc=<id>'`; router strips the query for route lookup.
- [ ] Step 4: Tests pass; shoot messages 1440/390.
- [ ] Step 5: Commit.

### Task 4: PCs cards, Setup menu, Add a PC, Fix a PC

**Files:** Modify `panel/js/pcs.js`, `panel/js/setup.js`, `panel/js/app.js`; Create `panel/js/fixpc.js`

**Interfaces:**
- Routes: `#setup` (= `#setup/add`), `#setup/pcs`, `#setup/accounts`, `#setup/fix`, `#setup/updates`, `#setup/alerts`, `#setup/housekeeping`.
- `FIXES` array in fixpc.js: `{ id, title, hint, safe, why, steps:[{title, where, cmd, see}], tip }` for: stopped, updating, reports, reinstall, remove (text as on the FixPC canvas board; reinstall uses today's zip command until Part 3).

- [ ] Step 1: PCs page: one card per PC (status dot + name + last report, chips for status/version, problems list, Message button), grid on desktop, stacked on phone.
- [ ] Step 2: Setup: left menu (stacks to a horizontal scroller on phone) + one area at a time. Add a PC = 3 steps: name → create_device → show today's install command in `.cmd` with Copy (token shown once) → step 3 polls `devices.last_seen_at` for that id every 5 s and turns green. Other areas reuse the existing sections restyled.
- [ ] Step 3: Fix a PC page from FIXES: problem buttons (aria-pressed) + steps with `.cmd` Copy and "You should see:".
- [ ] Step 4: Shoot setup/add, setup/fix, pcs at 1440/390; run all panel tests.
- [ ] Step 5: Commit.

### Task 5: Usage, Demand, Account, Help, sign-in restyle

**Files:** Modify `panel/js/usage.js`, `panel/js/demand.js`, `panel/js/account.js`, `panel/js/help.js`, `panel/js/auth.js` (markup classes only where needed)

- [ ] Step 1: Apply `.page-head`, `.card`, chart colours from tokens, tables inside `.table-wrap` (scroll) on desktop and card rows on phone; account page head shows the same two rings and resets as the overview card (reuse helpers).
- [ ] Step 2: Shoot every page at 1440/390 in light and dark (`--force-dark-mode`); fix contrast or overflow.
- [ ] Step 3: Run all panel tests; `node --check` every js file (check `$LASTEXITCODE`).
- [ ] Step 4: Commit, push, confirm the Pages deploy succeeded and the live page loads with 0 console errors.
