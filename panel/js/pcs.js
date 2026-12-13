// PCs page: one row per PC with its reporter version, last report, last background check, signed-in
// accounts, open messages and problems from the last 7 days (pc_health()). DOM only via h().
import { db } from './db.js';
import { h } from './dom.js';
import { mountPage, check, fmtDate } from './page.js';
import { ago, checkLate } from './logic.js';
import { openMessageDialog } from './messages.js';

const badge = (cls, text) => h('span', { class: `badge ${cls}` }, text);

function row(p, latest, now, reload) {
  const problems = [];
  if (p.outdated) problems.push(badge('outdated', `Update to ${latest}`));
  if (checkLate(p, now)) problems.push(badge('outdated', 'Background check stopped'));
  if (!p.last_seen_at || now - new Date(p.last_seen_at).getTime() > 7 * 86400000) problems.push(badge('msg-off', 'Not seen for 7+ days'));
  const recent = (p.problems || []).map((x) => h('li', null, h('small', { class: 'muted' }, `${fmtDate(x.at)} `), x.text));
  return h('tr', null,
    h('td', { 'data-label': 'PC' }, h('strong', null, p.name)),
    h('td', { 'data-label': 'Reporter' }, p.reporter_version || '-'),
    h('td', { 'data-label': 'Last report' }, p.last_seen_at ? ago(p.last_seen_at, now) : 'never'),
    h('td', { 'data-label': 'Last check' }, p.last_poll_at ? ago(p.last_poll_at, now) : 'never'),
    h('td', { 'data-label': 'Signed in' }, (p.signed_in || []).length ? p.signed_in.join(', ') : '-'),
    h('td', { 'data-label': 'Open messages' }, String(p.open_messages ?? 0)),
    h('td', { 'data-label': 'Status' },
      problems.length ? problems : badge('msg-done', 'OK'),
      recent.length ? h('ul', { class: 'pc-problems' }, recent) : null),
    h('td', null, h('button', { type: 'button', onclick: () => openMessageDialog({ deviceId: p.id, deviceName: p.name }, reload) }, 'Message')));
}

export function renderPcs(main) {
  const reload = mountPage(main, async () => {
    const r = await db.rpc('pc_health');
    check(r);
    return r.data;
  }, (d) => {
    const now = Date.now();
    const list = d.devices || [];
    main.replaceChildren(
      h('h1', null, 'PCs', h('button', { type: 'button', class: 'link', onclick: reload }, 'Refresh')),
      h('p', { class: 'muted' }, `Latest published reporter: ${d.latest || '-'}. "Last check" is the once-a-minute check for messages and updates; Setup, PC commands has commands to fix a PC.`),
      list.length === 0 ? h('p', { class: 'muted' }, 'No PCs.') : h('section', { class: 'card' }, h('table', null,
        h('thead', null, h('tr', null, ['PC', 'Reporter', 'Last report', 'Last check', 'Signed in', 'Open messages', 'Status', '']
          .map((c) => h('th', { scope: 'col' }, c)))),
        h('tbody', null, list.map((p) => row(p, d.latest, now, reload))))));
  });
}
