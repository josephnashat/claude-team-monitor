import { h } from './dom.js';
import { stopPage } from './page.js';
import { UPDATE_COMMAND, commandBox } from './setup.js';

const REMOVE_LOGIN_COMMAND =
  '$env:CLAUDE_CONFIG_DIR="$env:USERPROFILE\\.claude-accounts\\<label>"; claude auth logout; Remove-Item Env:CLAUDE_CONFIG_DIR';

const card = (title, ...body) => h('section', { class: 'card setup' }, h('h2', null, title), ...body);
const code = (text) => h('code', null, text);

function installHelp() {
  return card('Install on a new PC',
    h('p', null, 'Go to Setup, then "Install the reporter". Create a device there, copy its install command (it is shown only once), and run it in PowerShell on that PC, inside the unzipped reporter folder.'),
    h('p', { class: 'muted' }, 'It should end with "Test call result: ok". Then restart Claude Code.'));
}

function updateHelp() {
  return card('Update a PC',
    h('p', null, 'Download the latest ZIP, unzip it, and open PowerShell in its reporter folder. Then run:'),
    commandBox('Update command', UPDATE_COMMAND),
    h('p', null, 'It reuses the saved settings, so you do not need a new device. If the PC was installed with -ConfigDir, add -ConfigDir "<folder>". Then restart Claude Code.'),
    h('p', { class: 'muted' }, 'Reporter 1.1.0 or newer is needed for switching, and 1.2.0 for sending prompts. PCs on an older reporter show the badge "Update the reporter" on the Overview and in Setup.'));
}

function switchHelp() {
  return card('Switch a stuck session',
    h('p', null, 'When a session stops because its account hit a limit, you can move it to another free account. Press ', h('strong', null, 'Switch'),
      ' on the session. If an account has several stuck sessions on one PC, press ', h('strong', null, 'Switch these N'), '.'),
    h('p', null, 'The list shows three groups: ', h('strong', null, 'Ready now'), ' (this PC is already signed in to that account), ',
      h('strong', null, 'Needs a sign-in on the PC once'), ', and ', h('strong', null, 'Not available'),
      ' (at a limit or in use somewhere else; you cannot pick these).'),
    h('h3', null, 'Auto switch'),
    h('p', null, 'Nobody has to do anything when the PC already has that account\'s login. If it does not, Auto switch automatically asks the developer to sign in, just like Send to developer.'),
    h('h3', null, 'Send to developer'),
    h('p', null, 'The developer sees a Windows pop-up and a notice in the Claude status line. 30 seconds later the stuck window closes and the same conversation reopens in a new window. If that account is not signed in on that PC yet, the new window shows Anthropic\'s normal sign-in page and the developer signs in once.'),
    h('h3', null, 'Telegram messages'),
    h('ul', null,
      h('li', null, '🔁 switching has started.'),
      h('li', null, '🔑 the session is waiting for a sign-in on that PC.'),
      h('li', null, '✅ done, the session now runs on the new account.'),
      h('li', null, '⚠️ the switch failed, or the developer signed in to a different account than the one chosen.'),
      h('li', null, '⌛ the switch expired because nothing happened in time (for example the PC was off).')),
    h('h3', null, 'Good to know'),
    h('ul', null,
      h('li', null, 'The stuck window\'s Claude Code is closed. If it ran in a Windows Terminal tab, the tab stays open with a plain prompt and can be closed.'),
      h('li', null, 'If Claude asks to approve something, the new window waits for a person.'),
      h('li', null, 'Logins end after a while. Then that account goes back to "Needs a sign-in" for that PC.'),
      h('li', null, 'Each account gets its own folder on the PC: ', code('%USERPROFILE%\\.claude-accounts\\<label>'), '.'),
      h('li', null, 'The monitor never sees passwords or sign-in codes. Signing in always happens on Anthropic\'s own page.'),
      h('li', null, 'Moving work between seats to keep going past limits is a grey area under Anthropic\'s terms. You accepted this risk.')));
}

function sessionTableHelp() {
  return card('The session table',
    h('p', null, 'On the Overview, each account row shows ', h('strong', null, 'N sessions ▾'), '. Press it to see that account\'s sessions with a tick box each. The account page has the same table. The boxes work per account.'),
    h('p', null, 'A grey row cannot be picked, and says why: busy working, update the reporter on this PC, moved to another account, switch in progress, or account at limit (switch it instead).'),
    h('ul', null,
      h('li', null, h('strong', null, 'Switch selected (n)'), ' moves the ticked sessions to another account. Only one PC at a time.'),
      h('li', null, h('strong', null, 'Send prompt to selected (n)'), ' sends a message to the ticked sessions.'),
      h('li', null, 'In the account list, an account that needs a sign-in shows only Send to developer. A limit that already ended shows "5h reset" or "week reset".')));
}

function promptHelp() {
  return card('Send a prompt',
    h('p', null, 'Tick sessions, press ', h('strong', null, 'Send prompt to selected (n)'), ', type your message (up to 2000 characters) and press Send prompt.'),
    h('p', null, 'The developer sees a pop-up and has 30 seconds. Then that session\'s Claude Code window closes and reopens with your prompt. The first answer shows in the table: "Prompt sent ... → answered ..." (open it to read).'),
    h('ul', null,
      h('li', null, 'The prompt and the answer are kept for 7 days. Nothing else from the conversation is stored.'),
      h('li', null, 'Telegram only says 💬 answered, ⚠️ failed or ⌛ expired. It never shows the text.'),
      h('li', null, 'The PC needs reporter 1.2.0 and Claude Code installed with the standard installer (claude.exe). With an npm install, prompts cannot arrive (switching still works).'),
      h('li', null, 'An account at its limit cannot take a prompt. Switch the session instead.')));
}

function publishHelp() {
  return card('Publish a reporter update',
    h('p', null, 'PCs only install updates you approve. Pushing code to every PC needs both GitHub and this dashboard, so a stolen password for just one of them is not enough.'),
    h('ol', null,
      h('li', null, 'On the PC with the code, run ', code('tools/release-reporter.ps1 -Version x.y.z'), '. It checks the version, tags and pushes it, then prints Version and SHA-256.'),
      h('li', null, 'Go to Setup, then Reporter updates. Paste both and press Publish.'),
      h('li', null, 'Within about a minute the PCs update. Telegram says ⬆️ updated or ⚠️ failed.')),
    h('p', { class: 'muted' }, 'Every PC needs one manual update to 1.2.0 first (the update command above). After that, updates arrive by themselves.'));
}

function notifyHelp() {
  return card('Notify Joe from Claude Code',
    h('p', null, 'Developers can message you from inside Claude Code:'),
    h('ul', null,
      h('li', null, code('/notify-joe <message>'), ' sends it now.'),
      h('li', null, code('/notify-joe when <condition>: <message>'), ' sends it once the condition is verifiably true.')),
    h('p', null, 'It uses a little of the account\'s usage, so it cannot run while that account is at its limit. The message can be 500 characters and the condition 200.'));
}

function warningsHelp() {
  return card('Warnings and how to clear them',
    h('p', null, 'The Overview shows warnings when something looks wrong. Press the ✕ on a warning to hide it. It comes back if the problem happens again.'));
}

function removeHelp() {
  return card('Remove an account login from a PC',
    h('p', null, 'Switching never deletes logins. To remove one by hand, open PowerShell on that PC and run this (put the account label in place of <label>):'),
    commandBox('Remove login command', REMOVE_LOGIN_COMMAND),
    h('p', null, 'The last part clears the setting again, so Claude Code in that window uses the normal login afterwards. Then delete the folder ', code('%USERPROFILE%\\.claude-accounts\\<label>'), '.'));
}

export function renderHelp(main) {
  stopPage();
  main.replaceChildren(h('h1', null, 'Help'),
    installHelp(), updateHelp(), switchHelp(), sessionTableHelp(), promptHelp(), publishHelp(), notifyHelp(), warningsHelp(), removeHelp());
}
