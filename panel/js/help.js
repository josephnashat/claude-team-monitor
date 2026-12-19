import { h } from './dom.js';
import { stopPage } from './page.js';
import { UPDATE_COMMAND, commandBox } from './setup.js';

const REMOVE_LOGIN_COMMAND =
  '$env:CLAUDE_CONFIG_DIR="$env:USERPROFILE\\.claude-accounts\\<label>"; claude auth logout; Remove-Item Env:CLAUDE_CONFIG_DIR';

const card = (title, ...body) => h('section', { class: 'card setup' }, h('h2', null, title), ...body);
const code = (text) => h('code', null, text);

function installHelp() {
  return card('Install on a new PC',
    h('p', null, 'Go to Setup, then "Add a PC". Name the PC, then on that PC paste one line into a normal PowerShell window (Start menu, type powershell). The line holds a one-time install code that works for 30 minutes. Step 3 turns green by itself when the PC reports in.'),
    h('p', { class: 'muted' }, 'It should end with "Test call result: ok". Then restart Claude Code.'));
}

function updateHelp() {
  return card('Update a PC',
    h('p', null, 'Download the latest ZIP, unzip it, and open PowerShell in its reporter folder. Then run:'),
    commandBox('Update command', UPDATE_COMMAND),
    h('p', null, 'It reuses the saved settings, so you do not need a new device. If the PC was installed with -ConfigDir, add -ConfigDir "<folder>". Then restart Claude Code.'),
    h('p', { class: 'muted' }, 'Reporter 1.3.0 or newer is needed for messages. The PCs page shows each PC\'s version. A PC that does not update: Setup, then "Fix a PC".'));
}

function messagesHelp() {
  return card('Messages to developers',
    h('p', null, 'Open ', h('strong', null, 'Messages'), '. Tap the PCs to send to (one, several or All), write, and press Send. The developer sees it in a small window on their PC. You can write a Task or a Note (up to 1000 characters).'),
    h('ul', null,
      h('li', null, 'Press ', h('strong', null, 'Cancel'), ' on a message to take it back while it is still open.'),
      h('li', null, 'Under the box you see the conversation with the PCs you picked: your messages on the right, replies and notes on the left, newest first.'),
      h('li', null, 'Badges: Sent, Seen, Replied, Done, Cancelled, Expired. A message nobody answers expires after 3 days. Text is removed after 7 days.'),
      h('li', null, 'The PC needs reporter 1.3.0 or newer. Otherwise the page says "Update the reporter on this PC first".'),
      h('li', null, 'A red "Background check stopped" badge means the PC has not checked for messages for 30 minutes. From reporter 1.3.2 the PC restarts it by itself the next time Claude Code is used, and Telegram warns you if it stays stopped while the PC is in use.'),
      h('li', null, 'Messages never start Claude and use no Claude usage.'),
      h('li', null, h('strong', null, 'Never send passwords or sign-in codes in a message. Send codes by phone.'), ' The window also tells the developer never to type one.'),
      h('li', null, h('code', null, '/notify-joe'), ' messages from developers show there too, as notes.')),
    h('p', null, h('strong', null, 'What the developer sees: '), 'a window called "Message from Joe" with your text, quick replies (On it, Need help, Can’t now), a box to reply, and the buttons Send reply, Done and Later. Later hides it for 30 minutes. Replies come to you here and on Telegram.'));
}

function sessionTableHelp() {
  return card('The session table',
    h('p', null, 'On the Overview, each account card shows ', h('strong', null, 'N sessions ▾'), '. Press it to see that account\'s sessions with a tick box each. The account page has the same table.'),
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
      h('li', null, 'Within about a minute the PCs update. Telegram says ⬆️ updated or ⚠️ failed. Setup, Fix a PC has steps for a PC that does not update.')),
    h('p', { class: 'muted' }, 'Every PC needs one manual update to 1.2.0 first (the update command above). After that, updates arrive by themselves.'));
}

function notifyHelp() {
  return card('Notify a PC from Claude Code',
    h('p', null, 'Every PC has one command per PC, named after it: ', code('/notify-joe'), ', ', code('/notify-hany'), ', ', code('/notify-joe2'), ' and so on. The PCs page shows each PC\'s command. A new PC or a rename reaches every PC within a minute; Claude Code shows it after a restart.'),
    h('ul', null,
      h('li', null, code('/notify-hany <message>'), ' sends it now.'),
      h('li', null, code('/notify-hany when <condition>: <message>'), ' sends it once the condition is verifiably true (or when Claude stops), with a short status from Claude: done or not, and the result. The message after the colon is optional.'),
      h('li', null, 'The message goes only to the Telegram chat linked to Hany\'s PC; nothing pops up on the PC. Hany answers by replying to it in Telegram; the reply pops up on the sender\'s PC and goes to the sender\'s Telegram.'),
      h('li', null, 'A PC with no linked chat gets the message window instead; the sender is told "sent as a pop-up". To your own PC it goes to your Telegram.'),
      h('li', null, 'PCs on reporter 1.3.3 or older only have ', code('/notify-joe'), ', which goes to your Telegram chat as before.')),
    h('p', null, 'It uses a little of the account\'s usage, so it cannot run while that account is at its limit. The message can be 500 characters and the condition 200. At most 20 per PC per hour.'));
}

function linkHelp() {
  return card('Link a Telegram chat to a PC',
    h('p', null, 'Each PC can have its own Telegram chat for its /notify messages. joe and joe2 already use your chat.'),
    h('ol', null,
      h('li', null, 'Open ', h('strong', null, 'PCs'), ', find the PC and press ', h('strong', null, 'Link Telegram'), ', then ', h('strong', null, 'Make a link code'), '.'),
      h('li', null, 'On the phone that should get the messages, open the one-tap link shown (t.me/JoeClaudemonitorbot?start=…) and press Start. The bot answers "Linked to PC Hany".'),
      h('li', null, 'Or by hand: in Telegram search for ', h('strong', null, '@JoeClaudemonitorbot'), ', tap Start, and send the line shown, for example ', code('/link 482913'), '.')),
    h('ul', null,
      h('li', null, 'A code works once, for 15 minutes. Making a new one cancels the old one.'),
      h('li', null, 'One chat can be linked to several PCs. Linking again replaces the chat; ', h('strong', null, 'Unlink'), ' removes it.'),
      h('li', null, 'A linked chat that is not yours can only use /link and /help. It cannot message PCs, and after 5 wrong codes in an hour the bot ignores it for that hour.')));
}

function telegramHelp() {
  return card('Message a PC from Telegram',
    h('p', null, 'Write to the monitor bot in your Telegram chat. The text arrives on the PC as a message window, the same as from the Messages page. The bot answers "Sent to ..." or says why not.'),
    h('ul', null,
      h('li', null, 'Reply to any alert about a PC (for example "💬 Walid replied ..."): your reply goes to that PC.'),
      h('li', null, 'Tap the ', code('/'), ' button in the chat: every PC has its own command (', code('/walid'), ', ', code('/joe2'), ' ...) and ', code('/all'), ' is every PC. Tap one, then type your message in the box that opens.'),
      h('li', null, code('/sendto'), ' chooses where your messages go: PC + Telegram (the PC window and the developer\'s Telegram), PC only, or Telegram only. The Messages page has the same choice for each message.'),
      h('li', null, 'Or write it in one go: ', code('/walid please switch to AI-2'), ' or ', code('/all stand-up in 5 minutes'), '. New and renamed PCs appear in the menu by themselves.'),
      h('li', null, code('/pcs'), ' lists the PC names; ', code('/link <code>'), ' links a PC to the chat; ', code('/help'), ' shows these commands. Type ', code('/'), ' in the chat for the menu.'),
      h('li', null, 'Developers: once their PC is linked (PCs page, Link Telegram), their chat also gets your messages to that PC and its own menu with every other PC. They answer you by replying to the message in Telegram, and message others the same way you do (at most 20 an hour, like ', code('/notify-<pc>'), ').'),
      h('li', null, 'Only your chat can message every PC with /all, and Telegram must send the secret the monitor gave it. Never send passwords or sign-in codes.')));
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

function cardsHelp() {
  return card('Reading the account cards',
    h('p', null, 'The Overview has one card per account. The ', h('strong', null, 'outer ring'), ' is the weekly limit and the ', h('strong', null, 'inner ring'), ' is the current session (5-hour) limit.'),
    h('ul', null,
      h('li', null, 'Green is under 60%, amber from 60%, red from 85%.'),
      h('li', null, 'Each line says when that limit resets: the day and time, and how long from now.'),
      h('li', null, 'A red border means the account will hit its weekly limit within 12 hours at the current pace.'),
      h('li', null, '"Reset since last report" means the reset time has passed; the next report from that PC shows the new numbers.')));
}

export function renderHelp(main) {
  stopPage();
  main.replaceChildren(h('h1', null, 'Help'),
    cardsHelp(), installHelp(), updateHelp(), messagesHelp(), sessionTableHelp(), publishHelp(), notifyHelp(), linkHelp(), telegramHelp(), reportsHelp(), warningsHelp(), removeHelp());
}
