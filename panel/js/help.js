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
    h('p', { class: 'muted' }, 'Reporter 1.3.0 or newer is needed for messages. PCs on an older reporter show the badge "Update the reporter" on the Overview and in Setup.'));
}

function messagesHelp() {
  return card('Messages to developers',
    h('p', null, 'Open ', h('strong', null, 'Messages'), ' to write to the developer on a PC. They see your message in a small window on that PC. You can write a Task or a Note (up to 1000 characters). Replies show here.'),
    h('ul', null,
      h('li', null, 'Press ', h('strong', null, 'Cancel'), ' on a message to take it back while it is still open.'),
      h('li', null, h('strong', null, 'Message all PCs'), ' at the top sends the same message to every PC that can receive it. PCs on an old reporter are skipped and listed.'),
      h('li', null, 'Badges: Sent, Seen, Replied, Done, Cancelled, Expired. A message nobody answers expires after 3 days. Text is removed after 7 days.'),
      h('li', null, 'The PC needs reporter 1.3.0 or newer. Otherwise the page says "Update the reporter on this PC first".'),
      h('li', null, 'A red "Background check stopped" badge means the PC has not checked for messages for 30 minutes. From reporter 1.3.2 the PC restarts it by itself the next time Claude Code is used, and Telegram warns you if it stays stopped while the PC is in use.'),
      h('li', null, 'Messages never start Claude and use no Claude usage.'),
      h('li', null, h('strong', null, 'Never send passwords or sign-in codes in a message. Send codes by phone.'), ' The window also tells the developer never to type one.'),
      h('li', null, h('code', null, '/notify-joe'), ' messages from developers also show on the Messages page, under that PC.')),
    h('p', null, h('strong', null, 'What the developer sees: '), 'a window called "Message from Joe" with your text, quick replies (On it, Need help, Can''t now), a box to reply, and the buttons Send reply, Done and Later. Later hides it for 30 minutes. Replies come to you here and on Telegram.'));
}

function sessionTableHelp() {
  return card('The session table',
    h('p', null, 'On the Overview, each account row shows ', h('strong', null, 'N sessions ▾'), '. Press it to see that account\'s sessions with a tick box each. The account page has the same table.'),
    h('ul', null,
      h('li', null, h('strong', null, 'Message'), ' on a row writes to that session\'s PC about that session.'),
      h('li', null, h('strong', null, 'Ask developer to switch (n)'), ' asks the developer to move the ticked sessions to another account. Pick the account and check the text. Nothing switches automatically.'),
      h('li', null, 'A switch message shows the developer 4 steps and a ', h('strong', null, 'Prepare switch'), ' button. It copies the conversation to the new account\'s folder and puts the command on the clipboard. The developer closes the old session first, then runs the command in a new window. Prepare switch refuses while the old session is still running.'),
      h('li', null, 'A grey row cannot be picked, and says why (for example, update the reporter on this PC first).')));
}

function publishHelp() {
  return card('Publish a reporter update',
    h('p', null, 'PCs only install a version that has been published, and they check its SHA-256 fingerprint before installing. Publishing needs GitHub plus either this dashboard or the database login on the PC with the code.'),
    h('ol', null,
      h('li', null, 'On the PC with the code, Claude runs ', code('tools/release-reporter.ps1 -Version x.y.z'), '. It checks the version, tags and pushes it, then publishes the version and SHA-256 by itself.'),
      h('li', null, 'Setup, Reporter updates shows the latest published version and SHA-256. To publish by hand, open "Publish a version by hand" there.'),
      h('li', null, 'Within about a minute the PCs update. Telegram says ⬆️ updated or ⚠️ failed. Setup, PC commands has commands to check a PC that does not update.')),
    h('p', { class: 'muted' }, 'Every PC needs one manual update to 1.2.0 first (the update command above). After that, updates arrive by themselves.'));
}

function notifyHelp() {
  return card('Notify Joe from Claude Code',
    h('p', null, 'Developers can message you from inside Claude Code:'),
    h('ul', null,
      h('li', null, code('/notify-joe <message>'), ' sends it now.'),
      h('li', null, code('/notify-joe when <condition>: <message>'), ' sends it once the condition is verifiably true (or when Claude stops), with a short status from Claude: done or not, and the result. The message after the colon is optional.')),
    h('p', null, 'It uses a little of the account\'s usage, so it cannot run while that account is at its limit. The message can be 500 characters and the condition 200.'));
}

function warningsHelp() {
  return card('Warnings and how to clear them',
    h('p', null, 'The Overview shows warnings when something looks wrong. Press the ✕ on a warning to hide it. It comes back if the problem happens again.'));
}

function telegramHelp() {
  return card('Message a PC from Telegram',
    h('p', null, 'Write to the monitor bot in your Telegram chat. The text arrives on the PC as a message window, the same as from the Messages page. The bot answers "Sent to ..." or says why not.'),
    h('ul', null,
      h('li', null, 'Reply to any alert about a PC (for example "💬 Walid replied ..."): your reply goes to that PC.'),
      h('li', null, code('/msg Walid please switch to AI-2'), ' sends to one PC (the name as on the PCs page, any letter case).'),
      h('li', null, code('/all stand-up in 5 minutes'), ' sends to every PC that can receive messages.'),
      h('li', null, code('/pcs'), ' lists the PC names; ', code('/help'), ' shows these commands. Type ', code('/'), ' in the chat for the menu.'),
      h('li', null, 'Only your chat is accepted, and Telegram must send the secret the monitor gave it. Never send passwords or sign-in codes.')));
}

function reportsHelp() {
  return card('Usage, PCs and the weekly report',
    h('ul', null,
      h('li', null, h('strong', null, 'Usage'), ': hours, tokens and limit hits per account and per PC, and hours per day, for 7, 30 or 90 days. "Not used" lists accounts nobody used.'),
      h('li', null, h('strong', null, 'PCs'), ': each PC with its version, last report, last check, signed-in accounts, open messages and problems from the last 7 days, with a Message button.'),
      h('li', null, h('strong', null, 'Weekly report'), ' (Telegram, on the day and hour set in Setup): per account, the busiest PC, hours per PC and a "Needs attention" list (old reporter, stopped check, not seen for 7+ days).')));
}
function removeHelp() {
  return card('Remove an account login from a PC',
    h('p', null, 'Logins stay on the PC until you remove them. To remove one by hand, open PowerShell on that PC and run this (put the account label in place of <label>):'),
    commandBox('Remove login command', REMOVE_LOGIN_COMMAND),
    h('p', null, 'The last part clears the setting again, so Claude Code in that window uses the normal login afterwards. Then delete the folder ', code('%USERPROFILE%\\.claude-accounts\\<label>'), '.'));
}

export function renderHelp(main) {
  stopPage();
  main.replaceChildren(h('h1', null, 'Help'),
    installHelp(), updateHelp(), messagesHelp(), sessionTableHelp(), publishHelp(), notifyHelp(), telegramHelp(), reportsHelp(), warningsHelp(), removeHelp());
}
