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
export const FALLBACK_REPORTER_VERSION = '1.2.0';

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

// Overview stat cards. `ins` (overview_insights JSON) may be null when the RPC failed.
export function insightCards(rows, ins) {
  const list = rows || [];
  const working = list.filter((r) => r.state === 'working');
  const backups = list.filter((r) => r.a?.kind === 'backup');
  const limitsWeek = Number(ins?.limits_week) || 0;
  return {
    workingAccounts: working.length,
    workingDevices: new Set(working.map((r) => r.a?.current_device_id).filter((d) => d != null)).size,
    backupsFree: backups.filter((r) => r.a.state === 'free').length,
    backupsTotal: backups.length,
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

// ---- Account switch ----

const SWITCH_MIN_VERSION = '1.1.0';

// A session can be moved when its device runs reporter >= 1.1.0 (and is not revoked), the
// session has not ended, and it is not working-and-fresh (same rule as the database).
export function switchable(session, device, now, idleAlertHours = 3) {
  if (!session || !device || device.revoked_at != null) return false;
  if (!device.reporter_version || semverLt(device.reporter_version, SWITCH_MIN_VERSION)) return false;
  if (session.state === 'ended' || session.ended_at != null) return false;
  const staleMs = 2 * (Number(idleAlertHours) || 3) * HOUR;
  const fresh = session.state === 'working'
    && (session.last_working_at == null || ms(now) - ms(session.last_working_at) <= staleMs);
  return !fresh;
}

// Sessions are unique per (session_id, account_id), so after a switch the old row stays (not
// ended) under the old account. That row cannot be switched again (request_switch refuses it):
// true when `sessions` holds a newer row for the same PC and session under another account, or
// the session's latest switch request is done to another account.
export function movedAway(session, sessions, latestRequest) {
  if (!session) return false;
  const seen = ms(session.last_seen_at);
  for (const o of sessions || []) {
    if (o === session || o.id === session.id) continue;
    if (o.device_id === session.device_id && o.session_id === session.session_id
        && o.account_id !== session.account_id && ms(o.last_seen_at) > seen) return true;
  }
  return latestRequest?.status === 'done' && latestRequest.to_account !== session.account_id;
}

// Per (device, account) with two or more switchable sessions: the "Switch these N" groups.
// `latestRequest(session)` gives the session's latest switch request, if known.
export function stuckGroups(sessions, devices, now, idleAlertHours = 3, latestRequest = () => undefined) {
  const byId = new Map((devices || []).map((d) => [d.id, d]));
  const groups = new Map();
  for (const s of sessions || []) {
    if (!switchable(s, byId.get(s.device_id), now, idleAlertHours)) continue;
    if (movedAway(s, sessions, latestRequest(s))) continue;
    const key = `${s.device_id}|${s.account_id}`;
    const g = groups.get(key) || { device_id: s.device_id, account_id: s.account_id, session_ids: [] };
    g.session_ids.push(s.id);
    groups.set(key, g);
  }
  return [...groups.values()].filter((g) => g.session_ids.length >= 2);
}

// switch_options() result -> accounts split by group, in server order.
export function optionGroups(options) {
  const out = { ready: [], sign_in: [], unavailable: [] };
  for (const a of options?.accounts || []) if (out[a.group]) out[a.group].push(a);
  return out;
}

// Status line for a switch request; `label` is the target account's label.
export function switchStatusText(req, label) {
  switch (req?.status) {
    case 'pending': return 'Waiting for the PC…';
    case 'picked_up': return 'PC is switching…';
    case 'started': return `Started on ${label}`;
    case 'needs_sign_in': return `Waiting for sign-in to ${label}`;
    case 'done': return `Running on ${label}`;
    case 'failed': return `Failed: ${req.reason || 'unknown'}`;
    case 'wrong_account': return 'Signed in to another account';
    case 'expired': return 'Expired';
    case 'cancelled': return 'Cancelled';
    default: return String(req?.status ?? '');
  }
}

// ---- Session table ----

const PROMPT_MIN_VERSION = '1.2.0';
const OPEN_STATUSES = new Set(['pending', 'picked_up', 'started', 'needs_sign_in']);
const updateReporter = 'update the reporter on this PC';

const accountLabel = (accountsById, id) => {
  const a = accountsById instanceof Map ? accountsById.get(id) : accountsById?.[id];
  return a?.label ?? 'another account';
};

// Why a row cannot be selected for a switch (or a prompt, with minVersion/limit), else null.
// An open prompt never blocks a switch (the switch replaces it); it blocks another prompt.
function blockReason(session, device, ctx, minVersion, forPrompt) {
  const { now, idleAlertHours = 3, sessions = [], requests = [], accountsById, blockedAccountIds } = ctx || {};
  const mine = requests.filter((r) => r.device_id === session.device_id && r.session_id === session.session_id);
  const latestSwitch = mine.filter((r) => r.kind !== 'prompt')
    .reduce((a, r) => (!a || ms(r.updated_at ?? 0) >= ms(a.updated_at ?? 0) ? r : a), null);
  if (movedAway(session, sessions, latestSwitch)) {
    const newer = sessions.find((o) => o !== session && o.id !== session.id
      && o.device_id === session.device_id && o.session_id === session.session_id
      && o.account_id !== session.account_id && ms(o.last_seen_at) > ms(session.last_seen_at));
    return `moved to ${accountLabel(accountsById, newer ? newer.account_id : latestSwitch.to_account)}`;
  }
  if (mine.some((r) => OPEN_STATUSES.has(r.status) && (forPrompt || r.kind !== 'prompt'))) return 'switch in progress';
  const staleMs = 2 * (Number(idleAlertHours) || 3) * HOUR;
  const busy = session.state === 'working'
    && (session.last_working_at == null || ms(now) - ms(session.last_working_at) <= staleMs);
  if (busy) return 'busy working';
  if (forPrompt && (blockedAccountIds instanceof Set ? blockedAccountIds.has(session.account_id)
    : (blockedAccountIds || []).includes(session.account_id))) return 'account at limit: switch it instead';
  if (!device?.reporter_version || semverLt(device.reporter_version, minVersion)) return updateReporter;
  return null;
}

export function rowBlockReason(session, device, ctx) {
  return blockReason(session, device, ctx, SWITCH_MIN_VERSION, false);
}

export function promptBlockReason(session, device, ctx) {
  return blockReason(session, device, ctx, PROMPT_MIN_VERSION, true);
}

// Cancel is offered for a switch while pending, for a prompt until it ends (cancel_switch matches).
export function cancellable(req) {
  if (!req) return false;
  return req.kind === 'prompt' ? ['pending', 'picked_up', 'started'].includes(req.status) : req.status === 'pending';
}

// HH:MM on a 24-hour clock; hourCycle h23 never renders midnight as 24:05 (hour12: false can).
export const HM_OPTIONS = Object.freeze({ hour: '2-digit', minute: '2-digit', hourCycle: 'h23' });
export function clockHM(ts) {
  return ts == null ? '' : new Date(ms(ts)).toLocaleTimeString('en-US', HM_OPTIONS);
}

export function limitText(pct, resetsAt, now, name) {
  if (pct == null) return `${name} -`;
  if (resetsAt != null && ms(resetsAt) < ms(now)) return `${name} reset`;
  return `${name} ${pct}%`;
}

export function promptStatusText(req) {
  switch (req?.status) {
    case 'pending': return 'Prompt waiting for the PC…';
    case 'picked_up': return 'PC is opening the session…';
    case 'started': return 'Waiting for the answer…';
    case 'answered': {
      const t = req.answered_at ?? req.updated_at;
      return `Answered ${clockHM(t)}`;
    }
    case 'failed': return `Prompt failed: ${req.reason || 'unknown'}`;
    case 'expired': return 'Prompt expired';
    case 'cancelled': return 'Cancelled';
    default: return String(req?.status ?? '');
  }
}

// Accounts with a 5-hour or weekly window at 100% and a future reset (as account_blocked() reads
// account_status; unresolved limit events are left to the server, which refuses those too).
export function atLimitAccountIds(statusRows, now) {
  const out = new Set();
  const hit = (pct, resetsAt) => pct != null && pct >= 100 && resetsAt != null && ms(resetsAt) > ms(now);
  for (const s of statusRows || []) {
    if (hit(s.five_hour_pct, s.five_hour_resets_at) || hit(s.seven_day_pct, s.seven_day_resets_at)) out.add(s.account_id);
  }
  return out;
}
