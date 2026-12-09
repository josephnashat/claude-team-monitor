process.env.TZ = 'UTC';
import test from 'node:test';
import assert from 'node:assert/strict';
import { liveState, limitView, forecast, ago, toCsv, groupTotals, esc, semverLt, demandView, slotRuns, insightCards, fmtTokens, warningKey, visibleWarnings, slotTime, dayLabel, fmtHours, deltaText, notificationItems, optionalResult, switchable, stuckGroups, optionGroups, switchStatusText, movedAway, rowBlockReason, promptBlockReason, limitText, promptStatusText, atLimitAccountIds, needsUpdate, cancellable, clockHM, HM_OPTIONS, latestReporterVersion, FALLBACK_REPORTER_VERSION } from '../js/logic.js';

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

test('slotRuns merges consecutive slots', () => {
  assert.deepEqual(slotRuns([3, 4, 5, 9]), [[3, 3], [9, 1]]);
  assert.deepEqual(slotRuns([]), []);
  assert.deepEqual(slotRuns(null), []);
  assert.deepEqual(slotRuns([0, 1, 95]), [[0, 2], [95, 1]]);
});

test('fmtTokens abbreviates', () => {
  assert.equal(fmtTokens(950), '950');
  assert.equal(fmtTokens(12_300), '12.3K');
  assert.equal(fmtTokens(41_000_000), '41M');
  assert.equal(fmtTokens(1_250_000), '1.3M');
  assert.equal(fmtTokens('2500'), '2.5K');
  assert.equal(fmtTokens(null), '0');
  assert.equal(fmtTokens(999_999), '1M');
  assert.equal(fmtTokens(999_950), '1M');
  assert.equal(fmtTokens(999_949), '999.9K');
  assert.equal(fmtTokens(999_950_000), '1B');
  assert.equal(fmtTokens(1_200_000_000), '1.2B');
  assert.equal(fmtTokens(999_999_999), '1B');
});

test('insightCards counts working, backups and deltas', () => {
  const rows = [
    { a: { kind: 'main', state: 'in_use', current_device_id: 'd1' }, state: 'working' },
    { a: { kind: 'backup', state: 'in_use', current_device_id: 'd1' }, state: 'working' },
    { a: { kind: 'main', state: 'in_use', current_device_id: 'd2' }, state: 'working' },
    { a: { kind: 'backup', state: 'free', current_device_id: null }, state: 'offline' },
    { a: { kind: 'backup', state: 'possibly_free', current_device_id: null }, state: 'idle' },
    { a: { kind: 'main', state: 'in_use', current_device_id: 'd3' }, state: 'idle' },
  ];
  const ins = { limits_week: 5, limits_last_week: 2, tokens_week: '41000000', cost_week: '12.5' };
  assert.deepEqual(insightCards(rows, ins), {
    workingAccounts: 3, workingDevices: 2, backupsFree: 1, backupsTotal: 3,
    limitsWeek: 5, limitsDelta: 3, tokensWeek: 41000000, costWeek: 12.5,
  });
});

test('insightCards tolerates missing insights', () => {
  assert.deepEqual(insightCards([], null), {
    workingAccounts: 0, workingDevices: 0, backupsFree: 0, backupsTotal: 0,
    limitsWeek: 0, limitsDelta: 0, tokensWeek: 0, costWeek: 0,
  });
  assert.equal(insightCards(null, undefined).workingAccounts, 0);
});

test('visibleWarnings hides dismissed warnings until the fingerprint changes', () => {
  const w = { deviceId: 'd1', kind: 'quiet', fingerprint: 'fp1', text: 'x' };
  const other = { deviceId: 'd2', kind: 'quiet', fingerprint: 'fp1', text: 'y' };
  const dis = [{ device_id: 'd1', kind: 'quiet', fingerprint: 'fp1', dismissed_at: 't' }];
  assert.deepEqual(visibleWarnings([w, other], dis), [other]);
  assert.deepEqual(visibleWarnings([{ ...w, fingerprint: 'fp2' }], dis).length, 1);
  assert.deepEqual(visibleWarnings([{ ...w, kind: 'outdated' }], dis).length, 1);
  assert.deepEqual(visibleWarnings([w], null), [w]);
  assert.deepEqual(visibleWarnings(null, dis), []);
  assert.equal(warningKey(w), warningKey({ ...w, text: 'changed' }));
  assert.notEqual(warningKey(w), warningKey({ ...w, fingerprint: 'fp2' }));
});

test('slotTime: slot boundaries', () => {
  assert.equal(slotTime(0), '00:00');
  assert.equal(slotTime(37), '09:15');
  assert.equal(slotTime(96), '24:00');
  assert.equal(slotTime(200), '24:00');
});

test('dayLabel: no time-zone shift, bad input passes through', () => {
  assert.equal(dayLabel('2026-12-09'), '9 Dec');
  assert.equal(dayLabel('2026-01-01'), '1 Jan');
  assert.equal(dayLabel('junk'), 'junk');
});

test('fmtHours: numeric strings and one decimal', () => {
  assert.equal(fmtHours('3.50'), '3.5 h');
  assert.equal(fmtHours(2), '2 h');
  assert.equal(fmtHours(null), '0 h');
});

test('deltaText: up, down, same', () => {
  assert.equal(deltaText(2), '▲2 vs last week');
  assert.equal(deltaText(-3), '▼3 vs last week');
  assert.equal(deltaText(0), 'same as last week');
});

test('notificationItems: joins names, falls back for unknown ids and null fields', () => {
  const out = notificationItems(
    [{ id: 1, created_at: 'x', device_id: 'd1', account_id: 'a1', project: null, text: 'hi\nthere', condition: null },
     { id: 2, created_at: 'y', device_id: 'gone', account_id: 'nope', project: 'p', text: null, condition: 'tests pass' }],
    [{ id: 'd1', name: 'PC-1' }], [{ id: 'a1', label: 'Main A' }]);
  assert.deepEqual(out[0], { id: 1, createdAt: 'x', who: 'PC-1 · Main A', project: '', text: 'hi\nthere', condition: '' });
  assert.equal(out[1].who, 'unknown device · unknown account');
  assert.equal(out[1].text, '');
  assert.equal(out[1].condition, 'tests pass');
  assert.deepEqual(notificationItems(null, [], []), []);
});

test('optionalResult: a slow optional query times out on its own as { data: null, error }', async () => {
  const never = new Promise(() => {});
  const r = await optionalResult(never, 20);
  assert.equal(r.data, null);
  assert.match(r.error.message, /timed out/);
});

test('optionalResult: a rejected query becomes { data: null, error }, a result passes through', async () => {
  const r = await optionalResult(Promise.reject(new Error('boom')), 1000);
  assert.equal(r.data, null);
  assert.equal(r.error.message, 'boom');
  const ok = { data: [1], error: null };
  assert.deepEqual(await optionalResult(Promise.resolve(ok), 1000), ok);
  // Supabase query builders are thenables, not promises.
  assert.deepEqual(await optionalResult({ then: (res) => res(ok) }, 1000), ok);
});

const dev = (extra = {}) => ({ id: 1, name: 'PC', reporter_version: '1.1.0', revoked_at: null, ...extra });
const ssn = (extra = {}) => ({ id: 10, device_id: 1, account_id: 5, state: 'limited', last_working_at: null, ended_at: null, ...extra });
const hoursAgo = (h) => new Date(now.getTime() - h * 3600000).toISOString();

test('switchable: needs reporter >= 1.1.0, a live device, and a session that is not ended or working', () => {
  assert.equal(switchable(ssn(), dev(), now, 3), true);
  assert.equal(switchable(ssn(), dev({ reporter_version: '1.0.0' }), now, 3), false);
  assert.equal(switchable(ssn(), dev({ reporter_version: '1.2.0' }), now, 3), true);
  assert.equal(switchable(ssn(), dev({ reporter_version: null }), now, 3), false);
  assert.equal(switchable(ssn(), dev({ revoked_at: minAgo(5) }), now, 3), false);
  assert.equal(switchable(ssn(), undefined, now, 3), false);
  assert.equal(switchable(ssn({ state: 'ended' }), dev(), now, 3), false);
  assert.equal(switchable(ssn({ ended_at: minAgo(1) }), dev(), now, 3), false);
  assert.equal(switchable(ssn({ state: 'idle' }), dev(), now, 3), true);
});

test('switchable: working is blocked only while fresh (within 2 x idle hours)', () => {
  assert.equal(switchable(ssn({ state: 'working', last_working_at: minAgo(10) }), dev(), now, 3), false);
  assert.equal(switchable(ssn({ state: 'working', last_working_at: hoursAgo(1) }), dev(), now, 3), false);
  assert.equal(switchable(ssn({ state: 'working', last_working_at: hoursAgo(7) }), dev(), now, 3), true);
  assert.equal(switchable(ssn({ state: 'working', last_working_at: hoursAgo(5) }), dev(), now, 3), false);
  assert.equal(switchable(ssn({ state: 'working', last_working_at: hoursAgo(5) }), dev(), now, 2), true);
});

test('stuckGroups: one group per device and account with at least two switchable sessions', () => {
  const devices = [dev(), dev({ id: 2, name: 'Old', reporter_version: '1.0.0' })];
  const sessions = [
    ssn({ id: 1 }), ssn({ id: 2, state: 'idle' }), ssn({ id: 3, state: 'ended' }),
    ssn({ id: 4, account_id: 6 }),
    ssn({ id: 5, device_id: 2 }), ssn({ id: 6, device_id: 2 }),
    ssn({ id: 7, state: 'working', last_working_at: minAgo(1) }),
  ];
  assert.deepEqual(stuckGroups(sessions, devices, now, 3), [{ device_id: 1, account_id: 5, session_ids: [1, 2] }]);
  assert.deepEqual(stuckGroups([], devices, now, 3), []);
  assert.deepEqual(stuckGroups(null, null, now, 3), []);
});

test('optionGroups: splits by group and keeps server order', () => {
  const o = (id, group) => ({ id, group });
  const out = optionGroups({ accounts: [o(1, 'unavailable'), o(2, 'ready'), o(3, 'sign_in'), o(4, 'ready')] });
  assert.deepEqual(out.ready.map((a) => a.id), [2, 4]);
  assert.deepEqual(out.sign_in.map((a) => a.id), [3]);
  assert.deepEqual(out.unavailable.map((a) => a.id), [1]);
  assert.deepEqual(optionGroups(null), { ready: [], sign_in: [], unavailable: [] });
});

test('switchStatusText(req, label): one text per status', () => {
  const t = (status, extra = {}) => switchStatusText({ status, ...extra }, 'Acme');
  assert.equal(t('pending'), 'Waiting for the PC…');
  assert.equal(t('picked_up'), 'PC is switching…');
  assert.equal(t('started'), 'Started on Acme');
  assert.equal(t('needs_sign_in'), 'Waiting for sign-in to Acme');
  assert.equal(t('done'), 'Running on Acme');
  assert.equal(t('failed', { reason: 'no_cwd' }), 'Failed: no_cwd');
  assert.equal(t('failed'), 'Failed: unknown');
  assert.equal(t('failed', { reason: null }), 'Failed: unknown');
  assert.equal(t('wrong_account'), 'Signed in to another account');
  assert.equal(t('expired'), 'Expired');
  assert.equal(t('cancelled'), 'Cancelled');
  assert.equal(t('mystery'), 'mystery');
});

test('movedAway: a row whose session now runs under another account is not switchable', () => {
  const sid = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';
  const oldRow = ssn({ id: 1, session_id: sid, account_id: 5, last_seen_at: minAgo(60) });
  const newRow = ssn({ id: 2, session_id: sid, account_id: 6, last_seen_at: minAgo(1) });
  const otherPc = ssn({ id: 3, session_id: sid, account_id: 7, device_id: 2, last_seen_at: minAgo(0) });
  const sameAcct = ssn({ id: 4, session_id: sid, account_id: 5, last_seen_at: minAgo(0) });
  // A newer row for the same PC and session under another account.
  assert.equal(movedAway(oldRow, [oldRow, newRow]), true);
  assert.equal(movedAway(newRow, [oldRow, newRow]), false);
  assert.equal(movedAway(oldRow, [oldRow]), false);
  assert.equal(movedAway(oldRow, [oldRow, otherPc]), false);
  assert.equal(movedAway(oldRow, [oldRow, sameAcct]), false);
  assert.equal(movedAway(oldRow, null), false);
  // The latest request for the session is done to another account.
  const req = (extra) => ({ device_id: 1, session_id: sid, status: 'done', to_account: 6, ...extra });
  assert.equal(movedAway(oldRow, [oldRow], req()), true);
  assert.equal(movedAway(newRow, [newRow], req()), false);
  assert.equal(movedAway(oldRow, [oldRow], req({ status: 'started' })), false);
  assert.equal(movedAway(oldRow, [oldRow], req({ status: 'failed' })), false);
  assert.equal(movedAway(oldRow, [oldRow], undefined), false);
  assert.equal(movedAway(undefined, [oldRow]), false);
});

test('stuckGroups: leaves out sessions that moved to another account', () => {
  const sid = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';
  const sessions = [
    ssn({ id: 1, session_id: sid, last_seen_at: minAgo(60) }),
    ssn({ id: 2, session_id: 'b', last_seen_at: minAgo(5) }),
    ssn({ id: 3, session_id: 'c', last_seen_at: minAgo(5) }),
    ssn({ id: 9, session_id: sid, account_id: 6, last_seen_at: minAgo(1) }),
  ];
  assert.deepEqual(stuckGroups(sessions, [dev()], now, 3), [{ device_id: 1, account_id: 5, session_ids: [2, 3] }]);
  const done = { device_id: 1, session_id: 'b', status: 'done', to_account: 6 };
  assert.deepEqual(stuckGroups(sessions, [dev()], now, 3, (s) => (s.session_id === 'b' ? done : undefined)), []);
});

// ---- Session table logic ----
const pdev = (v = '1.2.0', extra = {}) => ({ id: 'd1', reporter_version: v, revoked_at: null, ...extra });
const prow = (extra = {}) => ({ id: 's1', device_id: 'd1', session_id: 'abc', account_id: 'a1', state: 'idle', last_seen_at: minAgo(1), last_working_at: null, ended_at: null, ...extra });
const pctx = (extra = {}) => ({ now, idleAlertHours: 3, sessions: [], requests: [], accountsById: new Map([['a2', { label: 'Beta' }]]), blockedAccountIds: new Set(), ...extra });

test('rowBlockReason: null when idle on a 1.1.0 device', () => {
  assert.equal(rowBlockReason(prow(), pdev('1.1.0'), pctx()), null);
});
test('rowBlockReason: update the reporter below 1.1.0', () => {
  assert.equal(rowBlockReason(prow(), pdev('1.0.9'), pctx()), 'update the reporter on this PC');
});
test('rowBlockReason: busy working (fresh) but stale working is fine', () => {
  assert.equal(rowBlockReason(prow({ state: 'working', last_working_at: minAgo(5) }), pdev(), pctx()), 'busy working');
  assert.equal(rowBlockReason(prow({ state: 'working', last_working_at: minAgo(7 * 60) }), pdev(), pctx()), null);
});
test('rowBlockReason: switch in progress from an open switch request', () => {
  for (const status of ['pending', 'picked_up', 'started', 'needs_sign_in']) {
    const requests = [{ device_id: 'd1', session_id: 'abc', kind: 'switch', status, updated_at: minAgo(1) }];
    assert.equal(rowBlockReason(prow(), pdev(), pctx({ requests })), 'switch in progress');
  }
  const closed = [{ device_id: 'd1', session_id: 'abc', kind: 'switch', status: 'failed', updated_at: minAgo(1) }];
  assert.equal(rowBlockReason(prow(), pdev(), pctx({ requests: closed })), null);
  const other = [{ device_id: 'd1', session_id: 'zzz', kind: 'switch', status: 'pending', updated_at: minAgo(1) }];
  assert.equal(rowBlockReason(prow(), pdev(), pctx({ requests: other })), null);
});
test('rowBlockReason: an open prompt never blocks a switch, but blocks another prompt', () => {
  for (const status of ['pending', 'picked_up', 'started']) {
    const requests = [{ device_id: 'd1', session_id: 'abc', kind: 'prompt', status, updated_at: minAgo(1) }];
    assert.equal(rowBlockReason(prow(), pdev(), pctx({ requests })), null);
    assert.equal(promptBlockReason(prow(), pdev(), pctx({ requests })), 'switch in progress');
  }
  const sw = [{ device_id: 'd1', session_id: 'abc', kind: 'switch', status: 'started', updated_at: minAgo(1) }];
  assert.equal(promptBlockReason(prow(), pdev(), pctx({ requests: sw })), 'switch in progress');
});
test('cancellable: switches while pending, prompts while pending, picked_up or started', () => {
  const c = (kind, status) => cancellable({ kind, status });
  assert.deepEqual(['pending', 'picked_up', 'started', 'needs_sign_in', 'done'].map((st) => c('switch', st)),
    [true, false, false, false, false]);
  assert.deepEqual(['pending', 'picked_up', 'started', 'answered', 'failed', 'expired', 'cancelled'].map((st) => c('prompt', st)),
    [true, true, true, false, false, false, false]);
  assert.equal(cancellable({ status: 'pending' }), true);
  assert.equal(cancellable(null), false);
});
test('clockHM: 24-hour HH:MM with hourCycle h23 (never 24:05)', () => {
  assert.deepEqual(HM_OPTIONS, { hour: '2-digit', minute: '2-digit', hourCycle: 'h23' });
  assert.equal(clockHM('2026-12-08T00:05:00Z'), '00:05');
  assert.equal(clockHM('2026-12-08T13:42:00Z'), '13:42');
  assert.equal(clockHM(null), '');
  assert.equal(promptStatusText({ status: 'answered', answered_at: '2026-12-08T00:05:00Z' }), 'Answered 00:05');
});
test('rowBlockReason: moved to <label> (newer row, or done request); beats the other reasons', () => {
  const newer = prow({ id: 's2', account_id: 'a2', last_seen_at: minAgo(0) });
  assert.equal(rowBlockReason(prow(), pdev('1.0.0'), pctx({ sessions: [prow(), newer] })), 'moved to Beta');
  const done = [{ device_id: 'd1', session_id: 'abc', kind: 'switch', status: 'done', to_account: 'a2', updated_at: minAgo(1) }];
  assert.equal(rowBlockReason(prow(), pdev(), pctx({ requests: done })), 'moved to Beta');
});
test('promptBlockReason: needs 1.2.0 and an account under its limit', () => {
  assert.equal(promptBlockReason(prow(), pdev('1.2.0'), pctx()), null);
  assert.equal(promptBlockReason(prow(), pdev('1.1.0'), pctx()), 'update the reporter on this PC');
  assert.equal(promptBlockReason(prow(), pdev('1.2.0'), pctx({ blockedAccountIds: new Set(['a1']) })), 'account at limit: switch it instead');
  assert.equal(promptBlockReason(prow(), pdev('1.2.0'), pctx({ blockedAccountIds: ['a1'] })), 'account at limit: switch it instead');
  assert.equal(rowBlockReason(prow(), pdev('1.2.0'), pctx({ blockedAccountIds: new Set(['a1']) })), null);
});
test('limitText', () => {
  assert.equal(limitText(null, null, now, '5h'), '5h -');
  assert.equal(limitText(40, minAgo(1), now, '5h'), '5h reset');
  assert.equal(limitText(40, new Date(now.getTime() + 60000).toISOString(), now, 'Wk'), 'Wk 40%');
  assert.equal(limitText(40, null, now, 'Wk'), 'Wk 40%');
});
test('promptStatusText: one text per status', () => {
  const t = (status, extra = {}) => promptStatusText({ status, ...extra });
  assert.equal(t('pending'), 'Prompt waiting for the PC…');
  assert.equal(t('picked_up'), 'PC is opening the session…');
  assert.equal(t('started'), 'Waiting for the answer…');
  assert.equal(t('answered', { answered_at: '2026-12-08T09:05:00Z' }), 'Answered 09:05');
  assert.equal(t('failed', { reason: 'not_signed_in' }), 'Prompt failed: not_signed_in');
  assert.equal(t('failed'), 'Prompt failed: unknown');
  assert.equal(t('expired'), 'Prompt expired');
  assert.equal(t('cancelled'), 'Cancelled');
});
test('atLimitAccountIds: a window at 100% with a future reset', () => {
  const soon = new Date(now.getTime() + 60000).toISOString();
  const rows = [
    { account_id: 'a1', five_hour_pct: 100, five_hour_resets_at: soon, seven_day_pct: 10, seven_day_resets_at: soon },
    { account_id: 'a2', five_hour_pct: 20, five_hour_resets_at: soon, seven_day_pct: 100, seven_day_resets_at: soon },
    { account_id: 'a3', five_hour_pct: 100, five_hour_resets_at: minAgo(1), seven_day_pct: 99, seven_day_resets_at: soon },
    { account_id: 'a4', five_hour_pct: 100, five_hour_resets_at: null, seven_day_pct: null, seven_day_resets_at: null },
  ];
  assert.deepEqual([...atLimitAccountIds(rows, now)].sort(), ['a1', 'a2']);
  assert.equal(atLimitAccountIds(null, now).size, 0);
});

test('needsUpdate compares the device version to the published one', () => {
  assert.equal(needsUpdate('1.1.0', '1.2.0'), true);
  assert.equal(needsUpdate('1.10.0', '1.9.0'), false);
  assert.equal(needsUpdate('1.2.0', '1.2.0'), false);
  assert.equal(needsUpdate(null, '1.2.0'), true);
  assert.equal(needsUpdate('', '1.2.0'), true);
  assert.equal(needsUpdate('1.2.0', null), false);
});

test('latestReporterVersion: the published release, else the built-in fallback', () => {
  assert.equal(latestReporterVersion({ data: { version: '1.3.0' }, error: null }), '1.3.0');
  assert.equal(latestReporterVersion({ data: null, error: null }), FALLBACK_REPORTER_VERSION);
  assert.equal(latestReporterVersion({ data: { version: '1.3.0' }, error: new Error('x') }), FALLBACK_REPORTER_VERSION);
  assert.equal(latestReporterVersion(undefined), FALLBACK_REPORTER_VERSION);
});
