process.env.TZ = 'UTC';
import test from 'node:test';
import assert from 'node:assert/strict';
import { liveState, limitView, forecast, ago, toCsv, groupTotals, esc, semverLt, demandView } from '../js/logic.js';

const now = new Date('2026-12-08T12:00:00Z');
const minAgo = (m) => new Date(now.getTime() - m * 60000).toISOString();
const sess = (state, m, extra = {}) => ({ state, last_seen_at: minAgo(m), ...extra });

test('liveState: working beats limited beats idle', () => {
  assert.equal(liveState([sess('idle', 1), sess('working', 2)], now), 'working');
  assert.equal(liveState([sess('idle', 1), sess('limited', 2)], now), 'limited');
  assert.equal(liveState([sess('idle', 1)], now), 'idle');
});
test('liveState: 11-min-old session is offline, 9-min is live', () => {
  assert.equal(liveState([sess('working', 11)], now), 'offline');
  assert.equal(liveState([sess('working', 9)], now), 'working');
  assert.equal(liveState([], now), 'offline');
});
test('liveState: ended sessions ignored', () => {
  assert.equal(liveState([sess('ended', 1), sess('idle', 1)], now), 'idle');
  assert.equal(liveState([sess('ended', 1)], now), 'offline');
});

test('limitView: past reset', () => {
  const v = limitView(80, minAgo(5), minAgo(10), now);
  assert.deepEqual(v, { pct: null, label: 'reset since last report' });
});
test('limitView: future reset formats ddd HH:MM', () => {
  const v = limitView(42, '2026-12-09T15:30:00Z', minAgo(1), now);
  assert.equal(v.pct, 42);
  assert.equal(v.label, '42% · resets Wed 15:30');
});

const t = (h) => new Date(now.getTime() + h * 3600000).toISOString();
const S = (pairs) => pairs.map(([h, v]) => ({ at: t(h), five_hour_pct: v }));

test('forecast: eta ~7h when reset far away', () => {
  const r = forecast(S([[-2, 10], [-1, 20], [0, 30]]), 'five_hour_pct', t(10), now);
  assert.equal(r.kind, 'eta');
  assert.equal(r.hours, 7);
});
test('forecast: safe when reset comes first', () => {
  const r = forecast(S([[-2, 10], [-1, 20], [0, 30]]), 'five_hour_pct', t(2), now);
  assert.deepEqual(r, { kind: 'safe' });
});
test('forecast: only post-drop points used', () => {
  const r = forecast(S([[-5, 40], [-4, 50], [-3, 5], [-2, 15], [-1, 25], [0, 35]]), 'five_hour_pct', t(20), now);
  assert.equal(r.kind, 'eta');
  assert.equal(r.hours, 6.5);
});
test('forecast: unknown with 2 points, flat slope, and old samples ignored', () => {
  assert.equal(forecast(S([[-1, 10], [0, 20]]), 'five_hour_pct', t(10), now).kind, 'unknown');
  assert.equal(forecast(S([[-2, 10], [-1, 10], [0, 10]]), 'five_hour_pct', t(10), now).kind, 'unknown');
  assert.equal(forecast(S([[-9, 1], [-8, 2], [-7, 3], [0, 30]]), 'five_hour_pct', t(10), now).kind, 'unknown');
});

test('ago', () => {
  assert.equal(ago(minAgo(0.2), now), 'just now');
  assert.equal(ago(minAgo(5), now), '5 min ago');
  assert.equal(ago(minAgo(180), now), '3 h ago');
  assert.equal(ago(minAgo(60 * 48), now), '2 d ago');
  assert.equal(ago(now, now), 'just now');
});

test('toCsv quotes commas, quotes, newlines', () => {
  const csv = toCsv([{ a: 'x,y', b: 'say "hi"', c: null }, { a: 1, b: 'l1\nl2', c: 2 }], ['a', 'b', 'c']);
  assert.equal(csv, 'a,b,c\r\n"x,y","say ""hi""",\r\n1,"l1\nl2",2');
});

test('toCsv neutralises spreadsheet formulas', () => {
  const csv = toCsv([{ a: '=SUM(A1)', b: '+1', c: '-2', d: '@x', e: '\tt', f: 'ok=1' }], ['a', 'b', 'c', 'd', 'e', 'f']);
  assert.equal(csv, "a,b,c,d,e,f\r\n'=SUM(A1),'+1,'-2,'@x,'\tt,ok=1");
});

test('groupTotals sums tokens, cost, hours', () => {
  const rows = [
    { project: 'A', input_tokens: 10, output_tokens: 5, cost_usd: 1.5, started_at: '2026-12-08T08:00:00Z', ended_at: '2026-12-08T09:30:00Z', last_seen_at: '2026-12-08T09:00:00Z' },
    { project: 'A', input_tokens: 1, output_tokens: 2, cost_usd: 0.25, started_at: '2026-12-08T10:00:00Z', ended_at: null, last_seen_at: '2026-12-08T10:30:00Z' },
    { project: 'B', input_tokens: 3, output_tokens: 4, cost_usd: 2, started_at: '2026-12-08T10:00:00Z', ended_at: null, last_seen_at: '2026-12-08T10:06:00Z' },
  ];
  const g = groupTotals(rows, 'project');
  assert.deepEqual(g.find((x) => x.key === 'A'), { key: 'A', input: 11, output: 7, cost: 1.75, hours: 2 });
  assert.deepEqual(g.find((x) => x.key === 'B'), { key: 'B', input: 3, output: 4, cost: 2, hours: 0.1 });
});

test('esc', () => {
  assert.equal(esc('<b>'), '&lt;b&gt;');
  assert.equal(esc(`&"'`), '&amp;&quot;&#39;');
  assert.equal(esc(null), '');
});

test('semverLt compares numerically', () => {
  assert.equal(semverLt('0.9.0', '1.0.0'), true);
  assert.equal(semverLt('1.10.0', '1.9.0'), false);
  assert.equal(semverLt('1.0.0', '1.0.0'), false);
  assert.equal(semverLt('1.0', '1.0.1'), true);
  assert.equal(semverLt(null, '1.0.0'), true);
});

test('liveState: working with no Stop for 2 x idle_alert_hours counts as idle', () => {
  const hAgo = (hrs) => minAgo(hrs * 60);
  assert.equal(liveState([sess('working', 1, { last_working_at: hAgo(7) })], now, 3), 'idle');
  assert.equal(liveState([sess('working', 1, { last_working_at: hAgo(5) })], now, 3), 'working');
  assert.equal(liveState([sess('working', 1, { last_working_at: hAgo(7) })], now, 4), 'working');
  // default idle_alert_hours is 3
  assert.equal(liveState([sess('working', 1, { last_working_at: hAgo(7) })], now), 'idle');
  assert.equal(liveState([sess('working', 1, { last_working_at: null })], now), 'working');
});

test('demandView picks the period and sorts counts', () => {
  const rows = [
    { days: 30, kind: 'device', key: 'pc-1', n: 1200 },
    { days: 30, kind: 'device', key: 'pc-2', n: 3 },
    { days: 30, kind: 'account', key: 'Main 1', n: 1203 },
    { days: 30, kind: 'week', key: '2026-12-07', n: 1203 },
    { days: 90, kind: 'device', key: 'pc-1', n: 1300 },
    { days: 90, kind: 'device', key: 'pc-2', n: 3 },
    { days: 90, kind: 'account', key: 'Main 1', n: 1303 },
    { days: 90, kind: 'week', key: '2026-10-05', n: 100 },
    { days: 90, kind: 'week', key: '2026-12-07', n: 1203 },
  ];
  const v30 = demandView(rows, 30);
  assert.equal(v30.total, 1203);
  assert.deepEqual(v30.devices, [['pc-1', 1200], ['pc-2', 3]]);
  assert.deepEqual(v30.accounts, [['Main 1', 1203]]);
  assert.deepEqual([...v30.weeks], [['2026-12-07', 1203]]);
  const v90 = demandView(rows, 90);
  assert.equal(v90.total, 1303);
  assert.equal(v90.weeks.get('2026-10-05'), 100);
  assert.deepEqual(demandView(null, 30), { total: 0, devices: [], accounts: [], weeks: new Map() });
});
