# Claude Agent Monitor

## What it is

A small private dashboard for a Claude Team plan with many accounts. It shows which account is in use, on which computer and project, how much of each limit is used, and which backup account to use next.
A tiny reporter script on each Windows computer sends this information to your own free Supabase database. A web page on GitHub Pages shows it, protected by a password and a 2FA code.

## What you need

- A free Supabase account (https://supabase.com)
- A GitHub account (https://github.com)
- Telegram, to get alerts (optional but recommended)
- On your computer: Node.js (https://nodejs.org, the LTS version) and Git

Get the code first: fork or clone this repository on GitHub, then open a terminal in the project folder.

## 1. Supabase setup

1. In the Supabase dashboard click **New project**. Pick a name, a strong database password (save it) and a region. Wait until it is ready.
2. In a terminal in the project folder run these commands. `<project-ref>` is the code in your project's URL (`https://<project-ref>.supabase.co`) and is also under Project Settings, General.

   ```
   npx supabase login
   npx supabase link --project-ref <project-ref>
   npx supabase db push
   ```

   Type the database password when asked. `db push` creates all the tables.
3. Open **Authentication**, then **Sign In / Providers** (or **Settings**):
   - Turn **off** "Allow new users to sign up". Nobody else can create an account.
   - Under **Multi-Factor**, turn **on** TOTP (authenticator app).
4. Open **Authentication**, **Users**, **Add user**, **Create new user**. Enter `you@example.com` (your real email) and a password. Tick "Auto Confirm User".
5. Open the **SQL Editor** and run this, using the same email:

   ```sql
   insert into admins (user_id) select id from auth.users where email = 'you@example.com';
   ```

   It should say "Success. 1 row affected". If it says 0 rows, the email does not match the user.

## 2. Telegram alerts

1. In Telegram, open a chat with **@BotFather**, send `/newbot`, and follow the questions. It gives you a token that looks like `123456:ABC-DEF...`. Keep it secret.
2. Open your new bot in Telegram and press **Start**, then send it any message. (For a group, add the bot to the group and send a message there.)
3. In your browser open `https://api.telegram.org/bot<token>/getUpdates` (put your token in place of `<token>`). Find `"chat":{"id":` followed by a number. That number is your chat id (group ids start with `-`).
4. In the Supabase **SQL Editor** run (with your real token):

   ```sql
   select vault.create_secret('<token>', 'telegram_bot_token');
   ```

   The token is stored encrypted in Supabase and is never shown on the web page.
5. Later, in the panel's **Setup** page, enter the chat id and press **Save** first, then press **Send test**. The test uses the saved chat id, so an unsaved one is not used.

## 3. Panel on GitHub Pages

1. In Supabase open **Project Settings**, **API**. Copy the **Project URL** and the **anon / publishable key**.
2. Edit `panel/js/config.js` and replace the two placeholders with those values.

   The anon key is safe to publish. It is meant to be public. It can only reach data through the database's row-level security rules, and those allow only your admin user, and only after the 2FA code. Never put the `service_role` / secret key anywhere in this project.
3. Commit and push to the `main` branch of your GitHub repository. On a free GitHub plan, Pages only works for a **public** repository (that is fine: the page holds no data and no secrets; everything is behind the login).
4. On GitHub open **Settings**, **Pages**, and set **Source** to **GitHub Actions**. Then open the **Actions** tab; the "Deploy panel to GitHub Pages" run publishes the page (re-run it with "Run workflow" if needed). On a fresh fork or new repository, Actions can be switched off: if no run appears, open the **Actions** tab, press the button to enable workflows, then use "Run workflow". Your address is `https://<your-github-name>.github.io/<repository-name>/`.

## 4. First login

1. Open the panel address and sign in with the email and password from step 1.
2. The first time it shows a QR code. Scan it with an authenticator app (Microsoft Authenticator, Google Authenticator, Authy), then type the 6-digit code.
3. Next time you sign in, type the password and then the current 6-digit code.

## 5. Enter accounts and set the time zone

Open **Setup** in the panel.
1. Add each Claude account: its email, a short name, and whether it is a **main** or **backup** account. Emails must match the ones used to log in to Claude Code.
2. Set your **time zone** and the Telegram chat id, then save.

## 6. Add a computer

1. In the panel, **Setup**, create a device (for example "Office PC"). The page shows an install command **once**. Copy it.
2. On that Windows computer, download the `reporter` folder from your repository (GitHub: **Code**, **Download ZIP**, then unzip and open the `reporter` folder).
3. Open PowerShell in that `reporter` folder (in Explorer: click the address bar, type `powershell`, press Enter). Paste the command and press Enter. It looks like this:

   ```
   powershell -ExecutionPolicy Bypass -File install.ps1 -SupabaseUrl https://<project-ref>.supabase.co -AnonKey <anon-key> -DeviceToken cam_<token>
   ```

4. It copies itself to `%LOCALAPPDATA%\ClaudeMonitor`, adds a status line and hooks to Claude Code's `settings.json` (your existing settings are kept), and sends a test call that should print `Test call result: ok`.
5. Start Claude Code and send a prompt. The account should show as in use in the panel within a few seconds.

**Uninstall:** in PowerShell run `powershell -ExecutionPolicy Bypass -File "$env:LOCALAPPDATA\ClaudeMonitor\uninstall.ps1"`. It removes the hooks and restores your previous status line. If you installed into several Claude config folders (`-ConfigDir`), run it once per folder with the same `-ConfigDir`; the reporter folder is deleted after the last one. You can also revoke the device in the panel.

## 7. Overview insights and alerts

The **Overview** page shows 4 cards and 4 charts:
- Cards: **Working now**, **Backups free**, **Limits hit this week** (compared with last week), and **Usage this week** (tokens and a cost estimate; on the Team plan this cost is only Claude Code's estimate, not a bill).
- Charts: **Today: who worked when**, **Tokens per day** (14 days, main vs backup), **Top projects this week**, and **Backup usage this week**.
- A week starts on Monday, in the time zone you set on **Setup**.
- If an account has more than one open session, press **+N more sessions** to list them all.
- Press the **✕** on a warning to hide it. It stays hidden on every browser until the same problem happens again.

Telegram also sends "✅ <name> is available again (5-hour limit reset)" (or "weekly limit reset", or just "limit reset") once, when a limited account can be used again. It is not sent while the other limit is still full.

## 8. Notify Joe from Claude Code

Developers can send you a message from inside Claude Code:

- `/notify-joe <message>` sends it now.
- `/notify-joe when <condition>: <message>` makes Claude keep working and notify Joe once: when the condition is true, or when it becomes impossible or Claude stops first. Claude adds a one-line status (done or not, and the result in a few words; never code, paths, output or secrets). The message after the colon is optional, e.g. `/notify-joe when the tests pass`.

It arrives on Telegram as "📣 <PC> · <account> (<project>): <message>" (with "Condition met: ..." when there was a condition), and in a **Notifications** list on the Overview, where you can press **✕** to clear it.

Limits: the message can be 500 characters, the condition 200, and each PC can send 20 per hour. Each use costs that account a few hundred tokens.

**Updating an existing setup** (to get `/notify-joe` and the new database parts):

1. You (the owner) run `npx supabase db push` first, before updating any computer. The website updates by itself after you push to `main`.
2. On each computer, download the latest code ZIP, the same way as in step 6 (GitHub: **Code**, **Download ZIP**, then unzip).
3. Open PowerShell in its `reporter` folder and run `powershell -ExecutionPolicy Bypass -File install.ps1`. You do not need a new device or the install command: the saved values are reused (it prints `Update mode: reusing saved ...`). If that computer was installed with `-ConfigDir`, add `-ConfigDir "<folder>"`.
4. Check that it prints `Test call result: ok`.
5. Restart Claude Code.

Good to know:
- An account that is limited at the moment of the update will not get its first "available again" message; later limits work normally.
- The **Notifications** list on the Overview shows the last 7 days.
- The cost figure in **Usage this week** is an estimate, not a bill.

## 9. Messages to developers

Use this to write to the developer on a PC. It replaces the old "Auto switch" and "Send prompt". Nothing is closed or restarted on the PC any more.

- Open **Messages** in the panel. Each PC has a card with the conversation, a send box (choose **Task** or **Note**, up to 1000 characters) and a **Refresh** button.
- There is also a **Message** button on each session row (Overview and account pages) and on each device in Setup.
- The developer sees a small window "Message from Joe" on that PC with a reply box and the buttons **Send reply**, **Done** and **Later** (hides it for 30 minutes).
- Badges: Sent, Seen, Replied, Done, Cancelled, Expired. Press **Cancel** to take back a message that is still open.
- Replies show in the conversation and come to you on Telegram.
- `/notify-joe` messages from developers also appear on the Messages page.
- A message nobody answers expires after 3 days. The text is deleted after 7 days.
- Messages never start Claude, use no tokens, and add no extra network traffic (the PC already checks once a minute).

**Never send passwords or sign-in codes in a message. Send codes by phone.** The window also warns the developer not to type one.

**Update every PC to reporter 1.3.0.** Run the update command from step 8 in the downloaded `reporter` folder: `powershell -ExecutionPolicy Bypass -File install.ps1` (add `-ConfigDir "<folder>"` if that PC was installed with one), or publish 1.3.0 in **Setup**, **Reporter updates** (see section 10) and the PCs update themselves. PCs on an older version show "Update the reporter on this PC first".

### Ask developer to switch

When a session is stuck at its account's limit, tick it in the session table (Overview: press **N sessions ▾**; the account page has the same table), press **Ask developer to switch (n)**, pick the account and check the text. Tick sessions from one PC only. This sends a message. Nothing switches by itself.

The developer sees 4 steps and a **Prepare switch** button. It copies the conversation to that account's folder (`%USERPROFILE%\.claude-accounts\<label>`) and puts the command on the clipboard. The developer closes the old session, then pastes the command in a new window. Prepare switch refuses while the old session is still running. The first time on a PC, the developer signs in to that account once. The monitor never sees passwords or sign-in codes.

A session row that cannot be picked is greyed out with a reason, for example `update the reporter on this PC`.

**Remove an account login from a PC.** Uninstalling never deletes the folders in `%USERPROFILE%\.claude-accounts`. To remove one, run in PowerShell:

```
$env:CLAUDE_CONFIG_DIR="$env:USERPROFILE\.claude-accounts\<label>"; claude auth logout; Remove-Item Env:CLAUDE_CONFIG_DIR
```

The last part clears the setting again, so Claude Code in that PowerShell window uses your normal login afterwards. Then delete the folder `%USERPROFILE%\.claude-accounts\<label>`.

**Limits:**
- Logins end after a while; then that account needs a sign-in again on that PC.
- Moving work between seats to keep going past limits is a grey area under Anthropic's terms. Use it knowing that.

The panel's **Help** page explains the same things in short form.

## 10. Publish a reporter update

After 1.2.0, PCs can update themselves, but only when you approve a version. This is on purpose: to push code to every PC, an attacker would need both your GitHub and your dashboard login, so one stolen account is not enough.

1. On the PC that has the code (committed, with the new version number in `reporter\ClaudeMonitor.psm1`), run in PowerShell in the project folder: `tools/release-reporter.ps1 -Version x.y.z`. It checks the version matches and nothing is uncommitted, creates and pushes the tag `reporter-v<x.y.z>`, downloads that release and prints **Version** and **SHA-256**.
2. In the panel open **Setup**, **Reporter updates**, paste the Version and the SHA-256 and press **Publish**.
3. Within about a minute each PC downloads the release, checks the SHA-256, installs it and Telegram says ⬆️ updated, or ⚠️ failed with a reason. A failed version is tried again after an hour.

**One manual update first.** Every PC must be updated to 1.2.0 or newer by hand once (the update command in step 8). After that, updates arrive by themselves.

## Message a PC from Telegram, Usage and PCs pages

- **Telegram:** in the bot chat, tap a PC's command in the `/` menu (one per PC, for example `/walid`, plus `/all`) and type the message, or write it in one go (`/walid <text>`, `/all <text>`); you can also reply to any alert about a PC. `/msg <PC> <text>`, `/pcs` and `/help` still work. The menu updates itself when PCs are added, renamed or removed. A chat linked to a PC also gets Joe's messages to that PC (replying there answers Joe) and its own menu with every other PC; it sends like `/notify-<pc>` (20 an hour). `/notify-<pc>` from Claude Code (and these chat messages) go to the other PC's Telegram chat only; a PC with no linked chat gets the pop-up window instead. Replying in Telegram answers. Where Joe's messages go is a choice: PC + Telegram, PC only or Telegram only (Messages page per message; `/sendto` in the bot). The text becomes a message on that PC (same as the Messages page). Telegram calls the database function `telegram_update` directly (no extra server); it checks Telegram's secret header (vault secret `telegram_webhook_secret`) and your chat id. To connect the bot once, run as the database owner: `select telegram_set_webhook('https://<project-ref>.supabase.co/rest/v1/rpc/telegram_update?apikey=<anon-key>');` (also sets the `/` command menu).
- **Usage page:** hours, tokens and limit hits per account and per PC, and hours per day (7, 30 or 90 days).
- **PCs page:** version, last report, last check, signed-in accounts, open messages and recent problems per PC.
- **Weekly report:** now also lists hours per PC and a "Needs attention" line.
## 11. Troubleshooting

- **The panel does not load or says it cannot reach the database:** free Supabase projects pause after a week without use. Open the Supabase dashboard and press **Restore project**, wait a few minutes, and reload.
- **"Unidentified account" or a device shows no account:** the Claude account email is not in the list in Setup (or has a typo). Add it, or fix it. Make sure the user is logged in to Claude Code with that account.
- **Nothing appears for a computer:** read the reporter log at `%LOCALAPPDATA%\ClaudeMonitor\reporter.log`. Errors such as "send failed" usually mean a wrong URL or key, no internet, or a revoked device. Create a new device and re-run the install command.
- **The message window did not appear:** the PC may be off or locked (it shows when the PC is back and unlocked). Check that the reporter is 1.3.0 or newer (Setup shows each PC's version) and update it if not. If the scheduled task "ClaudeMonitor switch" is missing, run the update command (`install.ps1`) again to reinstall it.
- **Login code rejected:** check that your computer clock is correct.

## 12. For developers

- Install: `npm install`
- Local database (needs Docker): `npx supabase start`, then `npx supabase db reset` (applies migrations and `supabase/seed.sql`, which holds fake `example.com` data only).
- Tests (run `db reset` first for the database tests):
  - `npm run test:db` (SQL tests)
  - `npm run test:panel` (panel logic tests)
  - `npm run test:reporter` (PowerShell Pester tests, needs Pester 5.5+)
- To view the panel against the local stack create the git-ignored `panel/js/config.local.js` containing `window.__MONITOR_CONFIG__ = { SUPABASE_URL: 'http://127.0.0.1:54321', SUPABASE_ANON_KEY: '<local anon key>' };` and serve the `panel` folder (for example `npx serve panel`).
- Never commit real emails, tokens, `.env` files or `supabase/.temp`.
