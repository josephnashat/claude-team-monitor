// Usage page: hours, tokens and limit hits per account and per PC, and hours per day. One server
// call (usage_summary), grouped on the server. DOM only via h(); chart styles shared with insights.
import { db } from './db.js';
import { h } from './dom.js';
import { mountPage, check } from './page.js';
import { fmtHours, fmtTokens, dayLabel, usageDaily, unusedAccounts } from './logic.js';

const num = (v) => Number(v) || 0;

function section(title, body, note) {
  return h('section', { class: 'chart card', 'aria-label': title }, h('h2', null, title), body,
    note ? h('div', { class: 'chart-meta' }, h('small', null, note)) : null);
}

function hbars(items) {
  const max = Math.max(0, ...items.map((x) => x.hours));
  return h('div', { class: 'hbars' }, items.map((x) => {
    const fill = h('span', { class: `seg ${x.kind || 'main'}`, title: `${x.name}: ${x.text}` });
    fill.style.width = max ? `${(x.hours / max) * 100}%` : '0';
    return h('div', { class: 'hbar' },
      h('span', { class: 'name', title: x.name }, x.name),
      h('div', { class: 'track' }, fill),
      h('span', { class: 'n' }, x.text));
  }));
}

const hits = (n) => (num(n) ? ` · ${n} limit hit${num(n) === 1 ? '' : 's'}` : '');

function accountsChart(d) {
  const items = d.accounts.filter((a) => num(a.hours) > 0 || num(a.limit_hits) > 0).map((a) => ({
    name: a.label, kind: a.kind === 'backup' ? 'backup' : 'main', hours: num(a.hours),
    text: `${fmtHours(a.hours)} · ${fmtTokens(a.tokens)}${hits(a.limit_hits)}`,
  }));
  const unused = unusedAccounts(d.accounts);
  if (!items.length) return section('Per account', h('p', { class: 'muted' }, 'No activity in this period.'));
  return section('Per account', hbars(items),
    `hours open · tokens · limit hits${unused.length ? ` — not used: ${unused.join(', ')}` : ''}`);
}

function devicesChart(d) {
  const items = d.devices.filter((x) => num(x.hours) > 0).map((x) => ({
    name: x.name, hours: num(x.hours), text: `${fmtHours(x.hours)} · ${fmtTokens(x.tokens)}${hits(x.limit_hits)}`,
  }));
  if (!items.length) return section('Per PC (developer)', h('p', { class: 'muted' }, 'No activity in this period.'));
  return section('Per PC (developer)', hbars(items), 'hours open · tokens · limit hits');
}

function dailyChart(d) {
  const days = usageDaily(d.daily);
  const max = Math.max(0, ...days.map((x) => x.main + x.backup));
  if (!days.length || max === 0) return section('Hours per day', h('p', { class: 'muted' }, 'No activity in this period.'));
  const last = days.length - 1;
  const step = days.length > 16 ? 4 : 2;
  const cols = days.map((x, i) => {
    const segs = [];
    for (const kind of ['main', 'backup']) {
      if (!x[kind]) continue;
      const seg = h('span', { class: `seg ${kind}`, title: `${dayLabel(x.day)} · ${kind}: ${fmtHours(x[kind])}` });
      seg.style.height = `${(x[kind] / max) * 100}%`;
      segs.push(seg);
    }
    return h('div', { class: 'col' }, h('div', { class: 'stack' }, segs),
      h('small', { class: 'day' }, (last - i) % step === 0 ? dayLabel(x.day) : ''));
  });
  return h('section', { class: 'chart card', 'aria-label': `Hours per day: ${days.map((x) => `${dayLabel(x.day)} ${fmtHours(x.main + x.backup)}`).join(', ')}` },
    h('h2', null, 'Hours per day'), h('div', { class: 'cols' }, cols),
    h('div', { class: 'chart-meta' },
      h('div', { class: 'legend', 'aria-hidden': 'true' },
        h('span', null, h('i', { class: 'sw main' }), 'main'), h('span', null, h('i', { class: 'sw backup' }), 'backup')),
      h('small', null, `peak ${fmtHours(max)} / day · days in ${d.tz}`)));
}

export function renderUsage(main) {
  let days = 7;
  const tz = Intl.DateTimeFormat().resolvedOptions().timeZone || 'UTC';
  const reload = mountPage(main, async () => {
    const r = await db.rpc('usage_summary', { p_days: days, p_tz: tz });
    check(r);
    return r.data;
  }, (d) => {
    const toggle = h('div', { class: 'toggle', role: 'group', 'aria-label': 'Period' }, [7, 30, 90].map((n) =>
      h('button', { type: 'button', 'aria-pressed': String(n === days), onclick: () => { if (n !== days) { days = n; reload(); } } }, `${n} days`)));
    main.replaceChildren(
      h('h1', null, 'Usage', toggle),
      h('p', { class: 'muted' }, `The last ${days} days. Hours count the time a Claude Code session was open on that account or PC.`),
      h('div', { class: 'charts' }, dailyChart(d), accountsChart(d), devicesChart(d)));
  });
}
