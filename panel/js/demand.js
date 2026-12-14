import { db } from './db.js';
import { h } from './dom.js';
import { mountPage, check } from './page.js';
import { demandView } from './logic.js';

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

export function renderDemand(main) {
  let days = 30;
  // Counts are grouped on the server (demand_summary), so the 1000-row API cap cannot truncate them.
  const load = async () => {
    const tz = Intl.DateTimeFormat().resolvedOptions().timeZone || 'UTC';
    const r = await db.rpc('demand_summary', { p_tz: tz });
    check(r);
    return { rows: r.data || [] };
  };
  mountPage(main, load, (d) => {
    const body = h('div');
    const drawBody = () => {
      const now = Date.now();
      const v = demandView(d.rows, days);
      const weeks = new Map();
      for (let t = weekStart(now - days * DAY).getTime(); t <= now; t += 7 * DAY) weeks.set(isoDay(weekStart(t)), 0);
      for (const [k, n] of v.weeks) weeks.set(k, (weeks.get(k) || 0) + n);
      body.replaceChildren(
        h('p', { class: 'muted' }, `${v.total} limit event${v.total === 1 ? '' : 's'} in the last ${days} days.`),
        barRows('Per device', v.devices),
        barRows('Per account', v.accounts),
        h('section', null, h('h2', null, 'Per week'),
          h('table', { class: 'narrow' },
            h('thead', null, h('tr', null, h('th', { scope: 'col' }, 'Week starting (Mon)'), h('th', { scope: 'col' }, 'Limit events'))),
            h('tbody', null, [...weeks].sort().reverse().map(([k, n]) => h('tr', null,
              h('td', { 'data-label': 'Week starting' }, k), h('td', { 'data-label': 'Events' }, n)))))));
    };
    const toggle = h('div', { class: 'toggle', role: 'group', 'aria-label': 'Period' }, [30, 90].map((n) => {
      const b = h('button', { type: 'button', 'aria-pressed': String(n === days), onclick: () => {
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
