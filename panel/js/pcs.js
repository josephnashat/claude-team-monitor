// PCs page: one card per PC with its reporter version, last report, last background check, signed-in
// accounts, open messages and problems from the last 7 days (pc_health()), plus Rename and the
// Telegram chat that gets this PC's /notify-<pc> messages. DOM only via h().
import { db } from './db.js';
import { h } from './dom.js';
import { mountPage, check, fmtDate } from './page.js';
import { ago, checkLate, commandName } from './logic.js';
import { cmdBox } from './fixpc.js';

// The team bot that sends the alerts and the /notify messages.
const BOT_NAME = '@JoeClaudemonitorbot';
const BOT_URL = 'https://t.me/JoeClaudemonitorbot';

const badge = (cls, text) => h('span', { class: `badge ${cls}` }, text);
const isQuiet = (p, now) => !p.last_seen_at || now - new Date(p.last_seen_at).getTime() > 7 * 86400000;
const isHealthy = (p, now) => !p.outdated && !checkLate(p, now) && !isQuiet(p, now);

// Which PC card has its Rename or Telegram panel open (survives a refresh of the page).
let open = { id: null };

function renameForm(p, reload) {
  const input = h('input', { value: p.name, 'aria-label': 'New name', maxlength: 40, autocomplete: 'off' });
  const note = h('small', { role: 'status' });
  const showCmd = () => {
    const c = commandName(input.value);
    note.className = 'muted';
    note.textContent = c ? `Its command becomes /notify-${c}` : 'The name needs at least one letter or digit.';
  };
  input.addEventListener('input', showCmd);
  showCmd();
  return h('form', { class: 'pc-panel', onsubmit: async (e) => {
    e.preventDefault();
    const btn = e.submitter;
    if (btn) btn.disabled = true;
    const { error } = await db.rpc('rename_device', { p_id: p.id, p_name: input.value });
    if (btn) btn.disabled = false;
    if (error) { note.className = 'error'; note.textContent = error.message; return; }
    open = { id: null };
    reload();
  } },
  h('label', null, h('span', null, 'New name'), input), note,
  h('small', null, 'Every PC gets the new /notify command within a minute. Claude Code shows it after a restart.'),
  h('div', { class: 'pc-actions' }, h('button', { type: 'submit' }, 'Save name'),
    h('button', { type: 'button', class: 'ghost', onclick: () => { open = { id: null }; reload(); } }, 'Cancel')));
}

function telegramPanel(p, linked, reload) {
  const status = h('small', { role: 'status' });
  const body = h('div', { class: 'pc-panel' });
  const draw = () => {
    const parts = [];
    if (open.code && open.until > Date.now()) {
      const mins = Math.max(1, Math.round((open.until - Date.now()) / 60000));
      parts.push(
        h('p', { style: 'margin:0' }, h('strong', null, 'Quickest: '), 'open this link on the phone that should get ', h('strong', null, p.name),
          '\'s messages, then press Start in Telegram. That is all.'),
        cmdBox(`${BOT_URL}?start=${open.code}`, 'One-tap link'),
        h('details', null, h('summary', null, 'Or link by hand'),
          h('ol', { class: 'link-steps', style: 'margin-top:.5rem' },
            h('li', null, 'Open Telegram on that phone and search for ', h('strong', null, BOT_NAME), ', or open ',
              h('a', { href: BOT_URL, target: '_blank', rel: 'noopener' }, BOT_URL.replace('https://', '')), '.'),
            h('li', null, 'Tap the bot (it shows as "Claudemonitorbot"), then tap Start.'),
            h('li', null, 'Send this message to the bot:')),
          cmdBox(`/link ${open.code}`, 'Link message')),
        h('small', null, `The code works once, for ${mins} more min. The bot answers "Linked to PC ${p.name}".`));
    }
    parts.push(h('div', { class: 'pc-actions' },
      h('button', { type: 'button', onclick: async (e) => {
        const b = e.currentTarget;
        b.disabled = true;
        const { data, error } = await db.rpc('create_link_code', { p_device: p.id });
        if (error) { status.className = 'error'; status.textContent = error.message; b.disabled = false; return; }
        open = { id: p.id, what: 'tg', code: data, until: Date.now() + 15 * 60000 };
        draw();
      } }, open.code ? 'New code' : linked ? 'Link another chat' : 'Make a link code'),
      linked ? h('button', { type: 'button', class: 'ghost', onclick: async () => {
        const { error } = await db.rpc('unlink_telegram', { p_device: p.id });
        if (error) { status.className = 'error'; status.textContent = error.message; return; }
        open = { id: null };
        reload();
      } }, 'Unlink') : null,
      h('button', { type: 'button', class: 'ghost', onclick: () => { open = { id: null }; reload(); } }, 'Close')),
    status);
    body.replaceChildren(
      h('p', { style: 'margin:0' }, linked
        ? `Linked. /notify-${commandName(p.name)} messages also go to that Telegram chat. A new link replaces it.`
        : `Not linked. Link a Telegram chat so /notify-${commandName(p.name)} messages reach ${p.name}'s phone too.`),
      ...parts);
  };
  draw();
  return body;
}

function card(p, latest, now, linked, reload) {
  const problems = [];
  if (p.outdated) problems.push(badge('bad', `Update to ${latest}`));
  if (checkLate(p, now)) problems.push(badge('bad', 'Background check stopped'));
  const quiet = isQuiet(p, now);
  if (quiet) problems.push(badge('off', 'Not seen for 7+ days'));
  const bad = problems.length > 0 && !quiet;
  const recent = (p.problems || []).map((x) => h('li', null, `${fmtDate(x.at)}: ${x.text}`));
  const openMsgs = Number(p.open_messages) || 0;
  const mine = open.id === p.id;
  const toggle = (what) => () => { open = mine && open.what === what ? { id: null } : { id: p.id, what }; reload(); };
  return h('article', { class: `pc${bad ? ' bad' : ''}` },
    h('div', { class: 'pc-head' },
      h('span', { class: `dot${bad ? ' bad' : quiet ? ' off' : ''}`, 'aria-hidden': 'true' }),
      h('h2', null, p.name),
      h('small', { style: 'display:inline' }, p.last_seen_at ? `seen ${ago(p.last_seen_at, now)}` : 'never seen')),
    h('div', { class: 'chiprow' },
      problems.length ? problems : badge('ok', 'Healthy'),
      badge('off', `v${p.reporter_version || '?'}`),
      badge('off', `check ${p.last_poll_at ? ago(p.last_poll_at, now) : 'never'}`),
      linked ? badge('working', 'Telegram linked') : null,
      openMsgs ? badge('warn', `${openMsgs} open message${openMsgs === 1 ? '' : 's'}`) : null),
    h('small', null, `Command: /notify-${commandName(p.name)}`),
    (p.signed_in || []).length ? h('small', null, `Signed in: ${p.signed_in.join(', ')}`) : null,
    recent.length ? h('ul', { class: 'pc-problems' }, recent) : null,
    mine && open.what === 'rename' ? renameForm(p, reload) : null,
    mine && open.what === 'tg' ? telegramPanel(p, linked, reload) : null,
    h('div', { class: 'pc-actions' },
      h('button', { type: 'button', onclick: () => { location.hash = `#messages?pc=${p.id}`; } }, 'Message'),
      h('button', { type: 'button', class: 'ghost', 'aria-expanded': String(mine && open.what === 'tg'), onclick: toggle('tg') },
        linked ? 'Telegram' : 'Link Telegram'),
      h('button', { type: 'button', class: 'ghost', 'aria-expanded': String(mine && open.what === 'rename'), onclick: toggle('rename') }, 'Rename'),
      bad ? h('button', { type: 'button', class: 'ghost', onclick: () => { location.hash = '#setup/fix'; } }, 'Fix this PC') : null));
}

export function renderPcs(main) {
  open = { id: null };
  const reload = mountPage(main, async () => {
    const [r, t] = await Promise.all([db.rpc('pc_health'), db.from('devices').select('id, telegram_chat_id').is('revoked_at', null)]);
    check(r);
    return { ...r.data, linked: new Set((t.data || []).filter((x) => x.telegram_chat_id).map((x) => x.id)) };
  }, (d) => {
    const now = Date.now();
    const list = d.devices || [];
    const healthy = list.filter((p) => isHealthy(p, now)).length;
    main.replaceChildren(
      h('div', { class: 'page-head' },
        h('h1', null, 'PCs'),
        h('span', { class: 'muted grow' }, `${healthy} of ${list.length} healthy · latest reporter ${d.latest || '-'}`),
        h('button', { type: 'button', class: 'ghost', onclick: reload }, 'Refresh')),
      list.length === 0 ? h('p', { class: 'empty' }, 'No PCs yet. Add one in Setup.')
        : h('div', { class: 'grid-cards' }, list.map((p) => card(p, d.latest, now, d.linked.has(p.id), reload))));
  });
}
