// PCs page: one card per PC with its reporter version, last report, last background check, signed-in
// accounts, open messages and problems from the last 7 days (pc_health()). DOM only via h().
import { db } from './db.js';
import { h } from './dom.js';
import { mountPage, check, fmtDate } from './page.js';
import { ago, checkLate } from './logic.js';

const badge = (cls, text) => h('span', { class: `badge ${cls}` }, text);

const isQuiet = (p, now) => !p.last_seen_at || now - new Date(p.last_seen_at).getTime() > 7 * 86400000;
const isHealthy = (p, now) => !p.outdated && !checkLate(p, now) && !isQuiet(p, now);

function card(p, latest, now) {
  const problems = [];
  if (p.outdated) problems.push(badge('bad', `Update to ${latest}`));
  if (checkLate(p, now)) problems.push(badge('bad', 'Background check stopped'));
  const quiet = isQuiet(p, now);
  if (quiet) problems.push(badge('off', 'Not seen for 7+ days'));
  const bad = problems.length > 0 && !quiet;
  const recent = (p.problems || []).map((x) => h('li', null, `${fmtDate(x.at)}: ${x.text}`));
  const open = Number(p.open_messages) || 0;
  return h('article', { class: `pc${bad ? ' bad' : ''}` },
    h('div', { class: 'pc-head' },
      h('span', { class: `dot${bad ? ' bad' : quiet ? ' off' : ''}`, 'aria-hidden': 'true' }),
      h('h2', null, p.name),
      h('small', { style: 'display:inline' }, p.last_seen_at ? `seen ${ago(p.last_seen_at, now)}` : 'never seen')),
    h('div', { class: 'chiprow' },
      problems.length ? problems : badge('ok', 'Healthy'),
      badge('off', `v${p.reporter_version || '?'}`),
      badge('off', `check ${p.last_poll_at ? ago(p.last_poll_at, now) : 'never'}`),
      open ? badge('warn', `${open} open message${open === 1 ? '' : 's'}`) : null),
    (p.signed_in || []).length ? h('small', null, `Signed in: ${p.signed_in.join(', ')}`) : null,
    recent.length ? h('ul', { class: 'pc-problems' }, recent) : null,
    h('div', { class: 'pc-actions' },
      h('button', { type: 'button', onclick: () => { location.hash = `#messages?pc=${p.id}`; } }, 'Message'),
      bad ? h('button', { type: 'button', class: 'ghost', onclick: () => { location.hash = '#setup/fix'; } }, 'Fix this PC') : null));
}

export function renderPcs(main) {
  const reload = mountPage(main, async () => {
    const r = await db.rpc('pc_health');
    check(r);
    return r.data;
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
        : h('div', { class: 'grid-cards' }, list.map((p) => card(p, d.latest, now))));
  });
}
