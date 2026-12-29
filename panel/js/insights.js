// Overview insights: stat cards and four small HTML charts. DOM only via h().
import { h } from './dom.js';
import { slotRuns, insightCards, fmtTokens, slotTime, dayLabel, fmtHours, deltaText, resetText } from './logic.js';

const num = (v) => Number(v) || 0;
const fmtInt = (v) => num(v).toLocaleString('en-US');
const empty = () => h('p', { class: 'muted' }, 'No activity yet.');

function card(title, value, sub) {
  return h('div', { class: 'stat' },
    h('div', { class: 'stat-title' }, title),
    h('div', { class: 'stat-value' }, value),
    h('small', null, sub));
}

function chart(title, ariaLabel, body, extra) {
  return h('section', { class: 'chart card', 'aria-label': ariaLabel },
    h('h2', null, title), extra || null, body);
}

const legend = () => h('div', { class: 'legend', 'aria-hidden': 'true' },
  h('span', null, h('i', { class: 'sw main' }), 'main'),
  h('span', null, h('i', { class: 'sw backup' }), 'backup'));

function todayChart(ins) {
  const list = (ins.today || [])
    .map((a) => ({ ...a, slots: (a.slots || []).map(Number).sort((x, y) => x - y) }))
    .filter((a) => a.slots.length);
  const title = 'Today: who worked when';
  if (!list.length) return chart(title, `${title}: no activity yet`, empty());
  const summary = list.map((a) => `${a.label} ${fmtHours(a.slots.length / 4)}`).join(', ');
  const rows = list.map((a) => {
    const kind = a.kind === 'backup' ? 'backup' : 'main';
    const segs = slotRuns(a.slots).map(([s, n]) => {
      const seg = h('span', { class: `seg ${kind}`, title: `${a.label}: ${slotTime(s)}–${slotTime(s + n)} (${fmtHours(n / 4)})` });
      seg.style.left = `${(s / 96) * 100}%`;
      seg.style.width = `${(n / 96) * 100}%`;
      return seg;
    });
    return h('div', { class: 'strip-row' },
      h('span', { class: 'name', title: a.label }, a.label),
      h('div', { class: 'strip' }, segs),
      h('span', { class: 'n' }, fmtHours(a.slots.length / 4)));
  });
  const ticks = h('div', { class: 'strip-row ticks', 'aria-hidden': 'true' },
    h('span'),
    h('div', { class: 'tick-line' }, ['00', '06', '12', '18', '24'].map((t, i) => {
      const el = h('span', null, t);
      el.style.left = `${i * 25}%`;
      return el;
    })),
    h('span'));
  return chart(title, `${title} (${ins.tz || 'UTC'}): ${summary}`,
    h('div', { class: 'strips' }, rows, ticks),
    h('div', { class: 'chart-meta' }, legend(), h('small', null, `times in ${ins.tz || 'UTC'}`)));
}

function tokensChart(ins) {
  const days = (ins.tokens_daily || []).map((d) => ({ day: d.day, main: num(d.main), backup: num(d.backup) }));
  const title = 'Tokens per day (14 days)';
  const max = Math.max(0, ...days.map((d) => d.main + d.backup));
  if (!days.length || max === 0) return chart(title, `${title}: no activity yet`, empty());
  const summary = days.map((d) => `${dayLabel(d.day)} ${fmtTokens(d.main + d.backup)}`).join(', ');
  const last = days.length - 1;
  const cols = days.map((d, i) => {
    const segs = [];
    for (const kind of ['main', 'backup']) {
      if (!d[kind]) continue;
      const seg = h('span', { class: `seg ${kind}`, title: `${dayLabel(d.day)} · ${kind}: ${fmtInt(d[kind])} tokens` });
      seg.style.height = `${(d[kind] / max) * 100}%`;
      segs.push(seg);
    }
    return h('div', { class: 'col' },
      h('div', { class: 'stack' }, segs),
      h('small', { class: 'day' }, (last - i) % 2 === 0 ? dayLabel(d.day) : ''));
  });
  return chart(title, `${title}, main and backup combined: ${summary}`,
    h('div', { class: 'cols' }, cols),
    h('div', { class: 'chart-meta' }, legend(), h('small', null, `peak ${fmtTokens(max)} / day`)));
}

function hbars(items, cls) {
  const max = Math.max(0, ...items.map((x) => x.hours));
  return h('div', { class: 'hbars' }, items.map((x) => {
    const fill = h('span', { class: `seg ${cls}`, title: `${x.name}: ${fmtHours(x.hours)}${x.tokens != null ? ` · ${fmtInt(x.tokens)} tokens` : ''}` });
    fill.style.width = max ? `${(x.hours / max) * 100}%` : '0';
    return h('div', { class: 'hbar' },
      h('span', { class: 'name', title: x.name }, x.name),
      h('div', { class: 'track' }, fill),
      h('span', { class: 'n' }, x.text));
  }));
}

function projectsChart(ins) {
  const title = 'Top projects this week';
  const items = (ins.projects || []).map((p) => ({
    name: p.project || '(no project)', hours: num(p.hours), tokens: num(p.tokens),
    text: `${fmtHours(p.hours)} · ${fmtTokens(p.tokens)}`,
  }));
  if (!items.length) return chart(title, `${title}: no activity yet`, empty());
  return chart(title, `${title}: ${items.map((x) => `${x.name} ${fmtHours(x.hours)}, ${fmtTokens(x.tokens)} tokens`).join('; ')}`,
    hbars(items, 'main'), h('div', { class: 'chart-meta' }, h('small', null, 'hours worked · tokens')));
}

function backupsChart(ins) {
  const title = 'Backup usage this week';
  const items = (ins.backups || []).map((b) => ({ name: b.label, hours: num(b.hours), text: fmtHours(b.hours) }));
  if (!items.some((x) => x.hours > 0)) return chart(title, `${title}: no activity yet`, empty());
  return chart(title, `${title}: ${items.map((x) => `${x.name} ${fmtHours(x.hours)}`).join(', ')}`,
    hbars(items, 'backup'), h('div', { class: 'chart-meta' }, h('small', null, 'hours worked')));
}

// `ins` is the overview_insights() JSON, or null when that call failed.
export function renderInsights(ins, rows, now) {
  if (!ins) return h('section', { class: 'insights' }, h('p', { class: 'muted' }, 'Insights unavailable'));
  const c = insightCards(rows, ins, now);
  const n = c.readyNames.length;
  const startNote = n ? `${n} can start now: ${c.readyNames.join(', ')}`
    : c.nextReady ? `none can start now; first: ${c.nextReady.label} at ${resetText(c.nextReady.at, now)}`
      : c.backupsFree ? 'none can start now' : 'ready to hand out';
  const total = (rows || []).length;
  return h('section', { class: 'insights' },
    h('div', { class: 'stats' },
      card('Working now', `${c.workingAccounts} of ${total}`, `on ${c.workingDevices} PC${c.workingDevices === 1 ? '' : 's'}`),
      card('Backups free', `${c.backupsFree} of ${c.backupsTotal}`, startNote),
      card('Limits hit this week', String(c.limitsWeek), deltaText(c.limitsDelta)),
      card('Usage this week', `${fmtTokens(c.tokensWeek)} tokens`, `≈ $${c.costWeek.toFixed(2)} estimate`)),
    h('div', { class: 'charts' },
      todayChart(ins), tokensChart(ins), projectsChart(ins), backupsChart(ins)));
}
