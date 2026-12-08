import { db } from './db.js';
import { h } from './dom.js';
import { mountPage, check } from './page.js';

const DAY = 86400000;

function weekStart(ts) {
  const d = new Date(ts);
  d.setHours(0, 0, 0, 0);
  d.setDate(d.getDate() - ((d.getDay() + 6) % 7)); // Monday
  return d;
}

const isoDay = (d) => `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, '0')}-${String(d.getDate()).padStart(2, '0')}`;

function barRows(title, counts) {
  const sorted = [...counts].sort((a, b) => b[1] - a[1]);
  const max = Math.max(1, ...sorted.map((x) => x[1]));
  return h('section', null, h('h2', null, title),
    sorted.length === 0 ? h('p', { class: 'muted' }, 'No limit events.') :
      h('div', { class: 'bars' }, sorted.map(([name, n]) => {
        const fill = h('span');
        fill.style.width = `${(n / max) * 100}%`;
        return h('div', { class: 'barrow' }, h('span', { class: 'name' }, name),
          h('div', { class: 'bar' }, fill), h('span', { class: 'n' }, n));
      })));
}

function tally(events, keyOf) {
  const m = new Map();
  for (const e of events) m.set(keyOf(e), (m.get(keyOf(e)) || 0) + 1);
  return [...m];
}

export function renderDemand(main) {
  let days = 30;
  const load = async () => {
    const since = new Date(Date.now() - 90 * DAY).toISOString();
    const [events, accounts, devices] = await Promise.all([
      db.from('limit_events').select('account_id, device_id, at').gte('at', since),
      db.from('accounts').select('id, label'),
      db.from('devices').select('id, name'),
    ]);
    check(events, accounts, devices);
    return { events: events.data, accounts: new Map(accounts.data.map((a) => [a.id, a.label])),
      devices: new Map(devices.data.map((x) => [x.id, x.name])) };
  };
  mountPage(main, load, (d) => {
    const body = h('div');
    const drawBody = () => {
      const now = Date.now();
      const ev = d.events.filter((e) => now - new Date(e.at) <= days * DAY);
      const weeks = new Map();
      for (let t = weekStart(now - days * DAY).getTime(); t <= now; t += 7 * DAY) weeks.set(isoDay(weekStart(t)), 0);
      for (const e of ev) {
        const k = isoDay(weekStart(e.at));
        weeks.set(k, (weeks.get(k) || 0) + 1);
      }
      body.replaceChildren(
        h('p', { class: 'muted' }, `${ev.length} limit event${ev.length === 1 ? '' : 's'} in the last ${days} days.`),
        barRows('Per device', tally(ev, (e) => d.devices.get(e.device_id) || '(unknown device)')),
        barRows('Per account', tally(ev, (e) => d.accounts.get(e.account_id) || '(unknown account)')),
        h('section', null, h('h2', null, 'Per week'),
          h('table', { class: 'narrow' },
            h('thead', null, h('tr', null, h('th', { scope: 'col' }, 'Week starting (Mon)'), h('th', { scope: 'col' }, 'Limit events'))),
            h('tbody', null, [...weeks].sort().reverse().map(([k, n]) => h('tr', null,
              h('td', { 'data-label': 'Week starting' }, k), h('td', { 'data-label': 'Events' }, n)))))));
    };
    const toggle = h('div', { class: 'toggle', role: 'group', 'aria-label': 'Period' }, [30, 90].map((n) => {
      const b = h('button', { type: 'button', 'aria-pressed': n === days, onclick: () => {
        days = n;
        toggle.querySelectorAll('button').forEach((x) => x.setAttribute('aria-pressed', String(x === b)));
        drawBody();
      } }, `${n} days`);
      return b;
    }));
    main.replaceChildren(h('h1', null, 'Demand', toggle), body);
    drawBody();
  });
}
