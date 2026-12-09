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
    h('p', { class: 'muted' }, 'Reporter 1.1.0 or newer is needed for switching. This update turns it on.'));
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
    installHelp(), updateHelp(), switchHelp(), notifyHelp(), warningsHelp(), removeHelp());
}
