process.env.TZ = 'UTC';
import test from 'node:test';
import assert from 'node:assert/strict';
import { liveState, limitView, forecast, ago, toCsv, groupTotals, esc, semverLt, demandView, slotRuns, insightCards, fmtTokens, warningKey, visibleWarnings, slotTime, dayLabel, fmtHours, deltaText, notificationItems, optionalResult, needsUpdate, latestReporterVersion, FALLBACK_REPORTER_VERSION , parseRoute, limitTone, resetText, ringDash, pickedHistory, commandName, updateAction, canStart, ringTones } from '../js/logic.js';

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
    { a: { kind: 'backup', state: 'free', label: 'B1', current_device_id: null }, state: 'offline' },
    { a: { kind: 'backup', state: 'possibly_free', current_device_id: null }, state: 'idle' },
    { a: { kind: 'main', state: 'in_use', current_device_id: 'd3' }, state: 'idle' },
  ];
  const ins = { limits_week: 5, limits_last_week: 2, tokens_week: '41000000', cost_week: '12.5' };
  assert.deepEqual(insightCards(rows, ins), {
    workingAccounts: 3, workingDevices: 2, backupsFree: 1, backupsTotal: 3, readyNames: ['B1'], nextReady: null,
    limitsWeek: 5, limitsDelta: 3, tokensWeek: 41000000, costWeek: 12.5,
  });
});

test('insightCards tolerates missing insights', () => {
  assert.deepEqual(insightCards([], null), {
    workingAccounts: 0, workingDevices: 0, backupsFree: 0, backupsTotal: 0, readyNames: [], nextReady: null,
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

import { messageState, messageStateText, messageOpen, messageBlockReason, MESSAGE_MAX, messageTextError, switchMessageText, threadItems } from '../js/logic.js';

const mdev = (v = '1.3.0', extra = {}) => ({ id: 'd1', reporter_version: v, revoked_at: null, ...extra });

test('messageState: cancelled, expired, done, replied, seen, sent in that order', () => {
  const t = '2026-12-08T10:00:00Z';
  assert.equal(messageState({}), 'sent');
  assert.equal(messageState({ seen_at: t }), 'seen');
  assert.equal(messageState({ seen_at: t, replied_at: t }), 'replied');
  assert.equal(messageState({ seen_at: t, replied_at: t, done_at: t }), 'done');
  assert.equal(messageState({ done_at: t, expired_at: t }), 'expired');
  assert.equal(messageState({ expired_at: t, cancelled_at: t, done_at: t }), 'cancelled');
});

test('messageOpen: open until cancelled, expired, done or replied', () => {
  const t = '2026-12-08T10:00:00Z';
  assert.equal(messageOpen({}), true);
  assert.equal(messageOpen({ seen_at: t }), true);
  for (const k of ['cancelled_at', 'expired_at', 'done_at', 'replied_at']) assert.equal(messageOpen({ [k]: t }), false, k);
});

test('messageStateText: one word per state', () => {
  const words = { cancelled: 'Cancelled', expired: 'Expired', done: 'Done', replied: 'Replied', seen: 'Seen', sent: 'Sent' };
  for (const [k, v] of Object.entries(words)) assert.equal(messageStateText(k), v);
});

test('messageBlockReason: revoked wins, reporter below 1.3.0 is blocked', () => {
  assert.equal(messageBlockReason(mdev('1.3.0')), null);
  assert.equal(messageBlockReason(mdev('1.10.0')), null);
  assert.equal(messageBlockReason(mdev('1.2.1')), 'Update the reporter on this PC first');
  assert.equal(messageBlockReason(mdev(null)), 'Update the reporter on this PC first');
  assert.equal(messageBlockReason(mdev('1.3.0', { revoked_at: minAgo(1) })), 'This PC is revoked');
  assert.equal(messageBlockReason(mdev('1.0.0', { revoked_at: minAgo(1) })), 'This PC is revoked');
});

test('messageTextError: 1 to 1000 characters after trimming', () => {
  assert.equal(MESSAGE_MAX, 1000);
  assert.equal(messageTextError('   '), 'Write a message');
  assert.equal(messageTextError('\n\t '), 'Write a message');
  assert.equal(messageTextError(''), 'Write a message');
  assert.equal(messageTextError('a'), null);
  assert.equal(messageTextError('a'.repeat(1000)), null);
  assert.equal(messageTextError('a'.repeat(1001)), 'Too long (max 1000 characters)');
  assert.equal(messageTextError(`  ${'a'.repeat(1000)}  `), null);
});

test('switchMessageText', () => {
  assert.equal(switchMessageText('Fix login', 'aiagent7'), 'Please move "Fix login" to aiagent7.');
});

test('threadItems: Joe messages, replies and notifications in time order', () => {
  const msgs = [
    { id: 1, text: 'one', created_at: '2026-12-08T10:00:00Z', replied_at: '2026-12-08T10:30:00Z', reply: 'ok' },
    { id: 2, text: 'two', created_at: '2026-12-08T11:00:00Z', replied_at: null, reply: null },
  ];
  const notes = [{ id: 9, text: 'hi', created_at: '2026-12-08T10:10:00Z' }];
  const out = threadItems(msgs, notes);
  assert.deepEqual(out.map((i) => [i.who, i.at]), [
    ['joe', '2026-12-08T10:00:00Z'], ['pc', '2026-12-08T10:10:00Z'],
    ['pc', '2026-12-08T10:30:00Z'], ['joe', '2026-12-08T11:00:00Z'],
  ]);
  assert.equal(out[2].item.reply, 'ok');
  assert.equal(out[1].item.id, 9);
  assert.deepEqual(threadItems(null, null), []);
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

import { broadcastTargets, checkLate, CHECK_LATE_MINUTES } from '../js/logic.js';

test('broadcastTargets: messages go only to PCs on 1.3.0+ that are not revoked', () => {
  const r = broadcastTargets([
    { name: 'a', reporter_version: '1.3.1', revoked_at: null },
    { name: 'b', reporter_version: '1.2.1', revoked_at: null },
    { name: 'c', reporter_version: null, revoked_at: null },
    { name: 'd', reporter_version: '1.3.0', revoked_at: '2026-12-01T00:00:00Z' },
  ]);
  assert.deepEqual(r.targets.map((d) => d.name), ['a']);
  assert.deepEqual(r.skipped, [
    { name: 'b', reason: 'Update the reporter on this PC first' },
    { name: 'c', reason: 'Update the reporter on this PC first' },
    { name: 'd', reason: 'This PC is revoked' },
  ]);
  assert.deepEqual(broadcastTargets([]), { targets: [], skipped: [] });
  assert.deepEqual(broadcastTargets(null), { targets: [], skipped: [] });
});

test('checkLate: late only after 30 minutes without a check; never-checked is not late', () => {
  const now = Date.parse('2026-12-13T12:00:00Z');
  assert.equal(CHECK_LATE_MINUTES, 30);
  assert.equal(checkLate({ last_poll_at: '2026-12-13T11:31:00Z' }, now), false);
  assert.equal(checkLate({ last_poll_at: '2026-12-13T11:29:00Z' }, now), true);
  assert.equal(checkLate({ last_poll_at: null }, now), false);
  assert.equal(checkLate(null, now), false);
});

import { usageDaily, unusedAccounts } from '../js/logic.js';

test('usageDaily: sums hours per day by kind, sorted by day', () => {
  assert.deepEqual(usageDaily([
    { day: '2026-12-12', label: 'B1', kind: 'backup', hours: 1.25 },
    { day: '2026-12-11', label: 'M1', kind: 'main', hours: 2 },
    { day: '2026-12-12', label: 'M1', kind: 'main', hours: 3.5 },
    { day: '2026-12-12', label: 'M2', kind: 'main', hours: '0.5' },
  ]), [
    { day: '2026-12-11', main: 2, backup: 0 },
    { day: '2026-12-12', main: 4, backup: 1.25 },
  ]);
  assert.deepEqual(usageDaily(null), []);
});

test('unusedAccounts: labels with no hours', () => {
  assert.deepEqual(unusedAccounts([{ label: 'A', hours: 0 }, { label: 'B', hours: 1.2 }, { label: 'C', hours: null }]), ['A', 'C']);
  assert.deepEqual(unusedAccounts(undefined), []);
});

test('parseRoute splits page, sub page and query', () => {
  assert.deepEqual((({ page, sub, name }) => ({ page, sub, name }))(parseRoute('#setup/fix')), { page: 'setup', sub: 'fix', name: 'setup/fix' });
  const r = parseRoute('#messages?pc=abc');
  assert.equal(r.page, 'messages');
  assert.equal(r.params.get('pc'), 'abc');
  assert.equal(parseRoute('').page, 'overview');
  assert.equal(parseRoute('#account-1234').name, 'account-1234');
});

test('limitTone: green under 60, amber from 60, red from 85, none when unknown', () => {
  assert.equal(limitTone(59), 'ok');
  assert.equal(limitTone(60), 'warn');
  assert.equal(limitTone(84.9), 'warn');
  assert.equal(limitTone(85), 'bad');
  assert.equal(limitTone(null), 'none');
  assert.equal(limitTone(undefined), 'none');
});

test('resetText: clock time plus time left; weekday only on another day', () => {
  const now = new Date('2026-12-14T14:32:00Z'); // a Monday
  assert.equal(resetText(null, now), 'no data yet');
  assert.equal(resetText('2026-12-14T14:00:00Z', now), 'reset since last report');
  assert.equal(resetText('2026-12-14T16:10:00Z', now), '16:10, in 1 h 38 min');
  assert.equal(resetText('2026-12-14T15:05:00Z', now), '15:05, in 33 min');
  assert.equal(resetText('2026-12-15T01:00:00Z', now), 'Tue 01:00, in 10 h 28 min');
  assert.equal(resetText('2026-12-16T18:40:00Z', now), 'Wed 18:40, in 2 days');
  assert.equal(resetText('2026-12-15T18:00:00Z', now), 'Tue 18:00, in 1 day');
});

test('ringDash: arc length then full circumference, clamped to 0..100', () => {
  const c = (2 * Math.PI * 48).toFixed(1);
  assert.equal(ringDash(50, 48), `${(Math.PI * 48).toFixed(1)} ${c}`);
  assert.equal(ringDash(140, 48), `${c} ${c}`);
  assert.equal(ringDash(-5, 48), `0.0 ${c}`);
  assert.equal(ringDash(null, 48), `0.0 ${c}`);
});

test('pickedHistory: only picked PCs, newest first, replies as their own items', () => {
  const messages = [
    { id: 1, device_id: 'a', created_at: '2026-12-14T10:00:00Z', replied_at: '2026-12-14T10:05:00Z' },
    { id: 2, device_id: 'b', created_at: '2026-12-14T11:00:00Z' },
  ];
  const notes = [{ id: 9, device_id: 'a', created_at: '2026-12-14T09:00:00Z' }];
  const out = pickedHistory(messages, notes, new Set(['a']));
  assert.deepEqual(out.map((x) => [x.who, x.item.id, x.deviceId]), [['pc', 1, 'a'], ['joe', 1, 'a'], ['pc', 9, 'a']]);
  assert.equal(pickedHistory(messages, notes, new Set()).length, 0);
  assert.equal(pickedHistory(messages, notes, new Set(['a', 'b']))[0].item.id, 2);
});

test('commandName matches the server: lowercase, other characters become -, trimmed', () => {
  assert.equal(commandName('Hany'), 'hany');
  assert.equal(commandName("Joe's laptop 2"), 'joe-s-laptop-2');
  assert.equal(commandName('  --Joe2!! '), 'joe2');
  assert.equal(commandName('!!!'), '');
});

test('updateAction: reload once for a new version, banner when busy or the reload did not help', () => {
  assert.equal(updateAction('__BUILD__', 'abc', null, false), 'none'); // local copy, never stamped
  assert.equal(updateAction('abc', 'abc', null, false), 'none');
  assert.equal(updateAction('abc', null, null, false), 'none');
  assert.equal(updateAction('abc', 'def', null, false), 'reload');
  assert.equal(updateAction('abc', 'def', null, true), 'banner'); // typing: never throw text away
  assert.equal(updateAction('abc', 'def', 'def', false), 'banner'); // already reloaded for def: no loop
});

test('expandSamples: compact {account: [[unix s, pct]]} becomes sample rows the forecast reads', async () => {
  const { expandSamples } = await import('../js/logic.js');
  const rows = expandSamples({ a1: [[1700000000, 10], [1700003600, 20]], a2: [[1700000000, 5]] });
  assert.deepEqual(rows, [
    { account_id: 'a1', at: new Date(1700000000000).toISOString(), seven_day_pct: 10 },
    { account_id: 'a1', at: new Date(1700003600000).toISOString(), seven_day_pct: 20 },
    { account_id: 'a2', at: new Date(1700000000000).toISOString(), seven_day_pct: 5 },
  ]);
  assert.deepEqual(expandSamples(null), []);
  assert.deepEqual(expandSamples({ a1: 'bad', a2: [[1, null], ['x', 3]] }), []);
});

const NOW = new Date('2026-12-29T12:00:00Z');
const inH = (h) => new Date(NOW.getTime() + h * 3600000).toISOString();

test('canStart: room on both limits means ready now', () => {
  assert.deepEqual(canStart({ five_hour_pct: 40, five_hour_resets_at: inH(2), seven_day_pct: 70, seven_day_resets_at: inH(50) }, NOW),
    { ready: true, until: null, limit: null });
});

test('canStart: a full session waits for the session reset', () => {
  assert.deepEqual(canStart({ five_hour_pct: 100, five_hour_resets_at: inH(3), seven_day_pct: 17, seven_day_resets_at: inH(100) }, NOW),
    { ready: false, until: inH(3), limit: 'session' });
  assert.equal(canStart({ five_hour_pct: 95, five_hour_resets_at: inH(1), seven_day_pct: 0, seven_day_resets_at: inH(9) }, NOW).ready, false);
  assert.equal(canStart({ five_hour_pct: 94, five_hour_resets_at: inH(1), seven_day_pct: 0, seven_day_resets_at: inH(9) }, NOW).ready, true);
});

test('canStart: a full week wins over the session (the later reset)', () => {
  assert.deepEqual(canStart({ five_hour_pct: 99, five_hour_resets_at: inH(1), seven_day_pct: 99, seven_day_resets_at: inH(5) }, NOW),
    { ready: false, until: inH(5), limit: 'weekly' });
});

test('canStart: a limit whose reset time has passed counts as reset', () => {
  assert.equal(canStart({ five_hour_pct: 100, five_hour_resets_at: inH(-1), seven_day_pct: 50, seven_day_resets_at: inH(9) }, NOW).ready, true);
  assert.equal(canStart({}, NOW).ready, true);
  assert.equal(canStart(null, NOW).ready, true);
});

test('insightCards lists free backups that can start, and the next one otherwise', () => {
  const free = (label, st) => ({ a: { kind: 'backup', state: 'free', label }, st, state: 'offline' });
  const rows = [
    free('AI-2', { five_hour_pct: 100, five_hour_resets_at: inH(3) }),
    free('AI-4', { five_hour_pct: 99, five_hour_resets_at: inH(1) }),
    { a: { kind: 'backup', state: 'in_use', label: 'AI-1' }, st: {}, state: 'working' },
  ];
  const c = insightCards(rows, {}, NOW);
  assert.deepEqual(c.readyNames, []);
  assert.deepEqual(c.nextReady, { label: 'AI-4', at: inH(1) });
  rows.push(free('AI-5', { seven_day_pct: 99, seven_day_resets_at: inH(-0.1) }));
  const c2 = insightCards(rows, {}, NOW);
  assert.deepEqual(c2.readyNames, ['AI-5']);
  assert.equal(c2.nextReady, null);
});

test('ringTones: a full week turns both rings red', () => {
  assert.deepEqual(ringTones(65, 3), { weekly: 'warn', session: 'ok', blocked: false });
  assert.deepEqual(ringTones(99, 3), { weekly: 'bad', session: 'bad', blocked: true });
  assert.deepEqual(ringTones(95, null), { weekly: 'bad', session: 'bad', blocked: true });
  assert.deepEqual(ringTones(null, 40), { weekly: 'none', session: 'ok', blocked: false });
});
