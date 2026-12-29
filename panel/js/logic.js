// Pure helpers for the admin panel. No DOM, no dependencies.
const MIN = 60000;
const HOUR = 3600000;
const OFFLINE_AFTER_MS = 10 * MIN;
const FORECAST_WINDOW_MS = 6 * HOUR;

const ms = (d) => (d instanceof Date ? d : new Date(d)).getTime();
const round1 = (n) => Math.round(n * 10) / 10;

// A 'working' session whose last prompt is older than 2 x idle_alert_hours is idle: pressing
// Esc ends a turn without the Stop hook, so the server never hears that it stopped.
export function liveState(sessions, now, idleAlertHours = 3) {
  const staleMs = 2 * (Number(idleAlertHours) || 3) * HOUR;
  const states = new Set();
  for (const s of sessions || []) {
    if (s.state === 'ended') continue;
    if (ms(now) - ms(s.last_seen_at) > OFFLINE_AFTER_MS) continue;
    const stale = s.state === 'working' && s.last_working_at != null && ms(now) - ms(s.last_working_at) > staleMs;
    states.add(stale ? 'idle' : s.state);
  }
  if (states.has('working')) return 'working';
  if (states.has('limited')) return 'limited';
  if (states.has('idle')) return 'idle';
  return 'offline';
}

function fmtWhen(ts) {
  return new Date(ms(ts)).toLocaleString('en-US', {
    weekday: 'short', hour: '2-digit', minute: '2-digit', hourCycle: 'h23',
  }).replace(',', '');
}

export function limitView(pct, resetsAt, reportedAt, now) {
  if (pct == null || (resetsAt != null && ms(resetsAt) < ms(now))) {
    return { pct: null, label: 'reset since last report' };
  }
  return { pct, label: `${pct}% · resets ${fmtWhen(resetsAt)}` };
}

// overview_samples() sends {account_id: [[unix seconds, seven_day_pct], ...]}; forecast() reads rows.
export function expandSamples(compact) {
  const rows = [];
  if (!compact || typeof compact !== 'object') return rows;
  for (const [account_id, pts] of Object.entries(compact)) {
    if (!Array.isArray(pts)) continue;
    for (const p of pts) {
      if (!Array.isArray(p) || typeof p[0] !== 'number' || typeof p[1] !== 'number') continue;
      rows.push({ account_id, at: new Date(p[0] * 1000).toISOString(), seven_day_pct: p[1] });
    }
  }
  return rows;
}

export function forecast(samples, field, resetsAt, now) {
  const unknown = { kind: 'unknown' };
  const nowMs = ms(now);
  let pts = (samples || [])
    .filter((s) => s[field] != null)
    .map((s) => ({ x: ms(s.at), y: s[field] }))
    .filter((p) => nowMs - p.x <= FORECAST_WINDOW_MS)
    .sort((a, b) => a.x - b.x);
  let start = 0;
  for (let i = 1; i < pts.length; i++) if (pts[i].y < pts[i - 1].y) start = i;
  pts = pts.slice(start);
  if (pts.length < 3) return unknown;

  const n = pts.length;
  const mx = pts.reduce((a, p) => a + p.x, 0) / n;
  const my = pts.reduce((a, p) => a + p.y, 0) / n;
  let sxy = 0, sxx = 0;
  for (const p of pts) { sxy += (p.x - mx) * (p.y - my); sxx += (p.x - mx) ** 2; }
  const slope = sxx === 0 ? 0 : sxy / sxx; // pct per ms
  if (!(slope > 0)) return unknown;

  const etaMs = mx + (100 - my) / slope; // time the fit hits 100
  if (resetsAt != null && etaMs > ms(resetsAt)) return { kind: 'safe' };
  return { kind: 'eta', hours: round1(Math.max(0, etaMs - nowMs) / HOUR) };
}

export function ago(ts, now) {
  const m = Math.floor((ms(now) - ms(ts)) / MIN);
  if (m < 1) return 'just now';
  if (m < 60) return `${m} min ago`;
  if (m < 1440) return `${Math.floor(m / 60)} h ago`;
  return `${Math.floor(m / 1440)} d ago`;
}

export function toCsv(rows, columns) {
  const cell = (v) => {
    if (v == null) return '';
    let s = String(v);
    if (/^[=+\-@\t\r]/.test(s)) s = `'${s}`; // neutralise spreadsheet formulas
    return /[",\r\n]/.test(s) ? `"${s.replace(/"/g, '""')}"` : s;
  };
  return [columns, ...(rows || []).map((r) => columns.map((c) => r[c]))]
    .map((line) => line.map(cell).join(','))
    .join('\r\n');
}

export function groupTotals(sessions, key) {
  const groups = new Map();
  for (const s of sessions || []) {
    const k = s[key];
    const g = groups.get(k) || { key: k, input: 0, output: 0, cost: 0, hours: 0 };
    g.input += s.input_tokens || 0;
    g.output += s.output_tokens || 0;
    g.cost += Number(s.cost_usd) || 0;
    g.hours += (ms(s.ended_at ?? s.last_seen_at) - ms(s.started_at)) / HOUR;
    groups.set(k, g);
  }
  return [...groups.values()].map((g) => ({
    ...g, cost: Math.round(g.cost * 1e6) / 1e6, hours: round1(g.hours),
  }));
}

export function esc(s) {
  return String(s ?? '')
    .replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;').replace(/'/g, '&#39;');
}

// True when version a is older than b (numeric major.minor.patch comparison).
export function semverLt(a, b) {
  const parts = (v) => String(v ?? '').split('.').map((x) => parseInt(x, 10) || 0);
  const [x, y] = [parts(a), parts(b)];
  for (let i = 0; i < 3; i++) if ((x[i] || 0) !== (y[i] || 0)) return (x[i] || 0) < (y[i] || 0);
  return false;
}

// Latest reporter version assumed when no release is published yet.
export const FALLBACK_REPORTER_VERSION = '1.3.0';

// The published version from a reporter_release query result; a failed or empty load gives the fallback.
export function latestReporterVersion(release) {
  return (release && !release.error && release.data?.version) || FALLBACK_REPORTER_VERSION;
}

// True when a device's reporter is older than the published version; no version means too old.
export function needsUpdate(deviceVersion, latest) {
  if (!latest) return false;
  return !deviceVersion || semverLt(deviceVersion, latest);
}

// Demand view data for one period from demand_summary() rows ({ days, kind, key, n }).
export function demandView(rows, days) {
  const pick = (kind) => (rows || []).filter((r) => r.days === days && r.kind === kind)
    .map((r) => [r.key, Number(r.n)]);
  const byCount = (a, b) => b[1] - a[1] || String(a[0]).localeCompare(String(b[0]));
  const devices = pick('device').sort(byCount);
  return {
    total: devices.reduce((a, [, n]) => a + n, 0),
    devices,
    accounts: pick('account').sort(byCount),
    weeks: new Map(pick('week')),
  };
}

// Merge ascending slot numbers into [start, length] runs.
export function slotRuns(slots) {
  const runs = [];
  for (const s of slots || []) {
    const last = runs[runs.length - 1];
    if (last && last[0] + last[1] === s) last[1] += 1;
    else runs.push([s, 1]);
  }
  return runs;
}

// A limit at or above this counts as full: there is no room left to start real work.
export const FULL_PCT = 95;

// Ring colours. A full weekly limit blocks the account, so both rings turn red.
export function ringTones(weekly, session) {
  const blocked = weekly != null && Number(weekly) >= FULL_PCT;
  return { weekly: limitTone(weekly), session: blocked ? 'bad' : limitTone(session), blocked };
}

// Can this account start work now? A full limit whose reset time has not passed blocks it
// until that reset; when both are full, the later reset (normally the weekly one) decides.
export function canStart(st, now) {
  const t = new Date(now).getTime();
  let block = null;
  for (const [limit, pct, at] of [['session', st?.five_hour_pct, st?.five_hour_resets_at], ['weekly', st?.seven_day_pct, st?.seven_day_resets_at]]) {
    if (pct == null || Number(pct) < FULL_PCT) continue;
    if (at != null && new Date(at).getTime() <= t) continue;
    if (!block || (at != null && (block.until == null || new Date(at) > new Date(block.until)))) block = { until: at ?? null, limit };
  }
  return block ? { ready: false, ...block } : { ready: true, until: null, limit: null };
}

// Overview stat cards. `ins` (overview_insights JSON) may be null when the RPC failed.
export function insightCards(rows, ins, now = Date.now()) {
  const list = rows || [];
  const working = list.filter((r) => r.state === 'working');
  const backups = list.filter((r) => r.a?.kind === 'backup');
  const limitsWeek = Number(ins?.limits_week) || 0;
  const free = backups.filter((r) => r.a.state === 'free').map((r) => ({ label: r.a.label, s: canStart(r.st, now) }));
  const readyNames = free.filter((f) => f.s.ready).map((f) => f.label);
  const waiting = free.filter((f) => !f.s.ready && f.s.until).sort((x, y) => new Date(x.s.until) - new Date(y.s.until));
  return {
    workingAccounts: working.length,
    workingDevices: new Set(working.map((r) => r.a?.current_device_id).filter((d) => d != null)).size,
    backupsFree: backups.filter((r) => r.a.state === 'free').length,
    backupsTotal: backups.length,
    readyNames,
    nextReady: readyNames.length || !waiting.length ? null : { label: waiting[0].label, at: waiting[0].s.until },
    limitsWeek,
    limitsDelta: limitsWeek - (Number(ins?.limits_last_week) || 0),
    tokensWeek: Number(ins?.tokens_week) || 0,
    costWeek: Number(ins?.cost_week) || 0,
  };
}

export function fmtTokens(n) {
  const v = Number(n) || 0;
  const tiers = [[1e9, 'B'], [1e6, 'M'], [1e3, 'K']];
  for (let i = 0; i < tiers.length; i++) {
    const [size, suffix] = tiers[i];
    if (v < size) continue;
    const r = round1(v / size);
    // Rounding can reach the next tier (999_999 -> 1000K): promote it.
    if (r >= 1000 && i > 0) { const [s2, x2] = tiers[i - 1]; return `${round1(v / s2)}${x2}`.replace(/\.0(?=[KMB]$)/, ''); }
    return `${r}${suffix}`.replace(/\.0(?=[KMB]$)/, '');
  }
  return String(Math.round(v));
}

export const warningKey = (w) => `${w.deviceId}|${w.kind}|${w.fingerprint}`;

export function visibleWarnings(list, dismissals) {
  const hidden = new Set((dismissals || []).map((d) => `${d.device_id}|${d.kind}|${d.fingerprint}`));
  return (list || []).filter((w) => !hidden.has(warningKey(w)));
}

// 15-minute slot number (0..96) as "HH:MM"; 96 is "24:00".
export function slotTime(slot) {
  const m = Math.max(0, Math.min(96, Number(slot) || 0)) * 15;
  return `${String(Math.floor(m / 60)).padStart(2, '0')}:${String(m % 60).padStart(2, '0')}`;
}

const MONTHS = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
// 'YYYY-MM-DD' -> '9 Dec' (string parsing only: no time-zone shift).
export function dayLabel(day) {
  const [, m, d] = String(day ?? '').split('-').map((x) => parseInt(x, 10));
  return m >= 1 && m <= 12 && d ? `${d} ${MONTHS[m - 1]}` : String(day ?? '');
}

export function fmtHours(n) {
  return `${round1(Number(n) || 0)} h`;
}

// Change vs last week for the "Limits hit" card.
export function deltaText(delta) {
  const d = Number(delta) || 0;
  if (d > 0) return `▲${d} vs last week`;
  if (d < 0) return `▼${-d} vs last week`;
  return 'same as last week';
}

// Join notification rows to device and account names (unknown ids fall back to a placeholder).
export function notificationItems(list, devices, accounts) {
  const dev = new Map((devices || []).map((x) => [x.id, x.name]));
  const acc = new Map((accounts || []).map((x) => [x.id, x.label]));
  return (list || []).map((n) => ({
    id: n.id,
    createdAt: n.created_at,
    who: `${dev.get(n.device_id) || 'unknown device'} · ${acc.get(n.account_id) || 'unknown account'}`,
    project: n.project || '',
    text: n.text == null ? '' : String(n.text),
    condition: n.condition || '',
  }));
}

// An optional query (insights, dismissals, notifications): never rejects and settles within ms,
// as { data: null, error } on failure or timeout, so it cannot hold up or fail the whole page.
// Accepts Supabase query builders (thenables) as well as promises.
export function optionalResult(query, ms) {
  let t;
  const timeout = new Promise((resolve) => {
    t = setTimeout(() => resolve({ data: null, error: new Error(`request timed out after ${ms / 1000} s`) }), ms);
  });
  const settled = Promise.resolve(query).then((r) => r, (error) => ({ data: null, error }));
  return Promise.race([settled, timeout]).finally(() => clearTimeout(t));
}

// ---- Messages ----

export const MESSAGE_MAX = 1000;
const MESSAGE_MIN_VERSION = '1.3.0';

// One state per message; the first that applies wins.
export function messageState(m) {
  if (m.cancelled_at) return 'cancelled';
  if (m.expired_at) return 'expired';
  if (m.done_at) return 'done';
  if (m.replied_at) return 'replied';
  if (m.seen_at) return 'seen';
  return 'sent';
}

const STATE_TEXT = { cancelled: 'Cancelled', expired: 'Expired', done: 'Done', replied: 'Replied', seen: 'Seen', sent: 'Sent' };
export const messageStateText = (state) => STATE_TEXT[state] || String(state ?? '');

// A message is open (can still be cancelled) until it is cancelled, expired, done or replied (same as the server).
export const messageOpen = (m) => !m.cancelled_at && !m.expired_at && !m.done_at && !m.replied_at;

// Why a message cannot be sent to this device, else null.
export function messageBlockReason(device) {
  if (!device || device.revoked_at != null) return 'This PC is revoked';
  if (!device.reporter_version || semverLt(device.reporter_version, MESSAGE_MIN_VERSION)) {
    return 'Update the reporter on this PC first';
  }
  return null;
}

// "Message all PCs": the PCs that can receive a message, and the others with the reason.
export function broadcastTargets(devices) {
  const targets = [];
  const skipped = [];
  for (const d of devices || []) {
    const reason = messageBlockReason(d);
    if (reason) skipped.push({ name: d.name, reason });
    else targets.push(d);
  }
  return { targets, skipped };
}

// The PC's background check (updates and messages) is late after this many minutes.
export const CHECK_LATE_MINUTES = 30;
export function checkLate(device, now = Date.now()) {
  if (!device?.last_poll_at) return false;
  return now - new Date(device.last_poll_at).getTime() > CHECK_LATE_MINUTES * 60000;
}

export function messageTextError(text) {
  const t = String(text ?? '').trim();
  if (t === '') return 'Write a message';
  if (t.length > MESSAGE_MAX) return `Too long (max ${MESSAGE_MAX} characters)`;
  return null;
}

export const switchMessageText = (title, label) => `Please move "${title}" to ${label}.`;

// Thread of one PC, oldest first: Joe's messages, their replies and /notify-joe notes (both from the PC).
export function threadItems(messages, notifications) {
  const out = [];
  for (const m of messages || []) {
    out.push({ at: m.created_at, who: 'joe', item: m });
    if (m.replied_at) out.push({ at: m.replied_at, who: 'pc', item: m });
  }
  for (const n of notifications || []) out.push({ at: n.created_at, who: 'pc', item: n });
  return out.sort((p, q) => ms(p.at) - ms(q.at));
}

// Usage page: hours per local day, main and backup accounts stacked. `daily` rows are
// { day, label, kind, hours } from usage_summary(); missing days are not filled in here.
export function usageDaily(daily) {
  const byDay = new Map();
  for (const r of daily || []) {
    const d = byDay.get(r.day) || { day: r.day, main: 0, backup: 0 };
    d[r.kind === 'backup' ? 'backup' : 'main'] += Number(r.hours) || 0;
    byDay.set(r.day, d);
  }
  return [...byDay.values()].sort((a, b) => (a.day < b.day ? -1 : a.day > b.day ? 1 : 0))
    .map((d) => ({ day: d.day, main: Math.round(d.main * 100) / 100, backup: Math.round(d.backup * 100) / 100 }));
}

// Accounts nobody used in the period (for "Not used" on the Usage page).
export const unusedAccounts = (accounts) => (accounts || []).filter((a) => !(Number(a.hours) > 0)).map((a) => a.label);

// "#setup/fix" -> page "setup", sub "fix"; "#messages?pc=<id>" -> page "messages", query pc.
export function parseRoute(hash) {
  const raw = (hash || '').replace(/^#/, '') || 'overview';
  const [path, query = ''] = raw.split('?');
  const [page, ...rest] = path.split('/');
  return { name: path, page, sub: rest.join('/'), params: new URLSearchParams(query) };
}

// Colour step for a limit percentage: green under 60, amber from 60, red from 85.
export function limitTone(pct) {
  if (pct == null || Number.isNaN(Number(pct))) return 'none';
  return pct >= 85 ? 'bad' : pct >= 60 ? 'warn' : 'ok';
}

const pad2 = (n) => String(n).padStart(2, '0');
const WEEKDAYS = ['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat'];

// "16:10, in 1 h 38 min" today; "Wed 18:40, in 2 days" on another day (local time).
export function resetText(resetsAt, now) {
  if (resetsAt == null) return 'no data yet';
  const at = new Date(resetsAt);
  const nowD = new Date(now);
  const left = at - nowD;
  if (!(left > 0)) return 'reset since last report';
  const clock = `${pad2(at.getHours())}:${pad2(at.getMinutes())}`;
  const sameDay = at.toDateString() === nowD.toDateString();
  const when = sameDay ? clock : `${WEEKDAYS[at.getDay()]} ${clock}`;
  const mins = Math.round(left / 60000);
  let rel;
  if (mins < 60) rel = `${mins} min`;
  else if (mins < 24 * 60) rel = `${Math.floor(mins / 60)} h ${mins % 60} min`;
  else { const d = Math.floor(mins / (24 * 60)); rel = `${d} day${d === 1 ? '' : 's'}`; }
  return `${when}, in ${rel}`;
}

// SVG stroke-dasharray for a ring of radius r filled to pct (clamped 0..100).
export function ringDash(pct, r) {
  const c = 2 * Math.PI * r;
  const p = Math.max(0, Math.min(100, Number(pct) || 0));
  return `${(c * p / 100).toFixed(1)} ${c.toFixed(1)}`;
}

// Messages page history: messages, replies and PC notes for the picked device ids, newest first.
export function pickedHistory(messages, notifications, picked) {
  const mine = (x) => picked.has(x.device_id);
  return threadItems((messages || []).filter(mine), (notifications || []).filter(mine))
    .map((t) => ({ ...t, deviceId: t.item.device_id }))
    .reverse();
}

// The /notify-<name> command name for a PC, same rule as the server's command_name().
export const commandName = (name) => String(name ?? '').toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/^-+|-+$/g, '');

// After a dashboard update: 'reload' the page, show a Reload 'banner' (while typing, or when a reload
// for this version already happened and did not help), or 'none'. build is this page's version
// ('__BUILD__' when it was not deployed), remote the published one, tried the version already reloaded for.
export function updateAction(build, remote, tried, busy) {
  if (!build || build.startsWith('__') || !remote || remote === build) return 'none';
  if (busy || tried === remote) return 'banner';
  return 'reload';
}
