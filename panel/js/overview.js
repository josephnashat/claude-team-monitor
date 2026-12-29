import { db } from './db.js';
import { h } from './dom.js';
import { liveState, forecast, expandSamples, ago, semverLt, visibleWarnings, optionalResult, messageBlockReason, needsUpdate, latestReporterVersion, limitTone, resetText, ringDash, canStart, ringTones } from './logic.js';
import { renderInsights } from './insights.js';
import { renderNotifications } from './notifications.js';
import { dismissControl } from './dismiss.js';
import { openMessageDialog, openSwitchAskDialog } from './messages.js';

const LIVE_WINDOW_MS = 10 * 60000;
const SAMPLE_WINDOW_MS = 6 * 3600000;
const ETA_ALERT_HOURS = 12;
const ACCOUNT_STATE = { free: 'free', in_use: 'in use', possibly_free: 'possibly free' };

const LOAD_TIMEOUT_MS = 10000;
// Optional parts settle sooner than the page timeout, so they can never time the page out.
const OPTIONAL_TIMEOUT_MS = 8000;

let cleanup = null;
// Account ids whose session table is open; survives refreshes.
const expanded = new Set();
// Ticked session row ids per account id; survives refreshes (pruned on every draw).
const selected = new Map();

function withTimeout(promise, ms) {
  let t;
  const timeout = new Promise((_, reject) => {
    t = setTimeout(() => reject(new Error(`request timed out after ${ms / 1000} s`)), ms);
  });
  return Promise.race([promise, timeout]).finally(() => clearTimeout(t));
}

export function stopOverview() {
  if (cleanup) cleanup();
  cleanup = null;
}

async function load() {
  const now = Date.now();
  const since = new Date(now - LIVE_WINDOW_MS).toISOString();
  const notesSince = new Date(now - 7 * 86400000).toISOString();
  const required = withTimeout(Promise.all([
    db.from('accounts').select('*').order('label'),
    db.from('account_status').select('*'),
    db.from('sessions').select('*').neq('state', 'ended').gte('last_seen_at', since),
    db.from('devices').select('*').is('revoked_at', null).order('name'),
    db.rpc('overview_samples', { p_hours: SAMPLE_WINDOW_MS / 3600000 }),
    db.from('settings').select('*').eq('id', 1).maybeSingle(),
    db.rpc('next_backup'),
  ]), LOAD_TIMEOUT_MS);
  const optional = Promise.all([
    db.rpc('overview_insights'),
    db.from('warning_dismissals').select('*'),
    db.from('notifications').select('*').is('dismissed_at', null).gte('created_at', notesSince)
      .order('created_at', { ascending: false }).limit(20),
    db.from('reporter_release').select('version').eq('id', 1).maybeSingle(),
  ].map((q) => optionalResult(q, OPTIONAL_TIMEOUT_MS)));
  const [[accounts, status, sessions, devices, samples, settings, next], [insights, dismissals, notes, release]] =
    await Promise.all([required, optional]);
  for (const r of [accounts, status, sessions, devices, samples, settings, next]) if (r.error) throw r.error;
  return {
    now: new Date(now),
    accounts: accounts.data, status: status.data, sessions: sessions.data,
    devices: devices.data, samples: expandSamples(samples.data), settings: settings.data,
    next: next.data?.[0] || null,
    // Insights, dismissals and notifications are optional: their failure or slowness must not hide the tables.
    insights: insights.error ? null : insights.data || null,
    dismissals: dismissals.error ? [] : dismissals.data || [],
    notifications: notes.error ? [] : notes.data || [],
    // Published reporter version (optional: a failed load falls back to the built-in one).
    latestReporter: latestReporterVersion(release),
  };
}

function byKey(rows, key) {
  const m = new Map();
  for (const r of rows) {
    if (!m.has(r[key])) m.set(r[key], []);
    m.get(r[key]).push(r);
  }
  return m;
}

function enrich(d) {
  const sessionsBy = byKey(d.sessions, 'account_id');
  const statusBy = new Map(d.status.map((s) => [s.account_id, s]));
  const samplesBy = byKey(d.samples, 'account_id');
  const devicesBy = new Map(d.devices.map((x) => [x.id, x]));
  return d.accounts.map((a) => {
    const sess = sessionsBy.get(a.id) || [];
    const st = statusBy.get(a.id) || {};
    const idleHours = d.settings?.idle_alert_hours;
    const state = liveState(sess, d.now, idleHours);
    const working = (s) => liveState([s], d.now, idleHours) === 'working';
    const live = sess.filter((s) => liveState([s], d.now, idleHours) !== 'offline')
      .sort((p, q) => working(p) !== working(q)
        ? (working(p) ? -1 : 1)
        : new Date(q.last_seen_at) - new Date(p.last_seen_at));
    const lastSeen = sess.reduce((m, s) => Math.max(m, new Date(s.last_seen_at)), 0)
      || (st.reported_at ? new Date(st.reported_at).getTime() : 0);
    const dev = devicesBy.get(a.current_device_id);
    const fc = forecast(samplesBy.get(a.id), 'seven_day_pct', st.seven_day_resets_at, d.now);
    return { a, st, state, live, top: live[0], lastSeen, dev, fc };
  });
}

// "Update the reporter" badge for a known device whose reporter is older than the published one.
function outdatedBadge(dev, latest) {
  return dev && needsUpdate(dev.reporter_version, latest)
    ? h('span', { class: 'badge outdated', title: `Reporter ${dev.reporter_version || 'unknown'}, latest ${latest}` }, 'Update the reporter')
    : null;
}

// Data the session tables need. `devices` are device rows (a revoked or unknown device cannot get messages).
export function sessionContext({ now, idle, devices, refresh, latestReporter }) {
  const devicesBy = new Map(devices.filter((x) => x.revoked_at == null).map((x) => [x.id, x]));
  return { now, idle, devicesBy, refresh, latestReporter };
}

const SESSION_COLS = ['Select', 'Title', 'State', 'PC', 'Project', 'Started', 'Message'];

// One account's live sessions as a multi-select table with "Ask developer to switch (n)" and a Message button per row.
export function sessionTable(accountId, rows, ctx) {
  if (!selected.has(accountId)) selected.set(accountId, new Set());
  const sel = selected.get(accountId);
  const info = rows.map((s) => ({ s, dev: ctx.devicesBy.get(s.device_id), reason: messageBlockReason(ctx.devicesBy.get(s.device_id)) }));
  const selectable = new Set(info.filter((i) => !i.reason).map((i) => i.s.id));
  for (const id of [...sel]) if (!selectable.has(id)) sel.delete(id);

  const boxes = new Map();
  const all = h('input', { type: 'checkbox', 'aria-label': 'Select all sessions', disabled: selectable.size === 0,
    onchange: () => {
      if (all.checked) selectable.forEach((id) => sel.add(id)); else sel.clear();
      for (const [id, b] of boxes) b.checked = sel.has(id);
      update();
    } });
  const switchBtn = h('button', { type: 'button', class: 'switch-btn', onclick: () => openSwitchAskDialog([...sel], ctx.refresh) });

  function update() {
    const n = sel.size;
    all.checked = n > 0 && n === selectable.size;
    all.indeterminate = n > 0 && n < selectable.size;
    switchBtn.textContent = `Ask developer to switch (${n})`;
    switchBtn.disabled = n === 0;
  }

  const line = (i) => {
    const { s, dev } = i;
    const box = h('input', { type: 'checkbox', disabled: !!i.reason, checked: sel.has(s.id),
      'aria-label': `Select ${s.title || 'session'}`,
      onchange: () => { if (box.checked) sel.add(s.id); else sel.delete(s.id); update(); } });
    boxes.set(s.id, box);
    const st = liveState([s], ctx.now, ctx.idle);
    const msgBtn = h('button', { type: 'button', class: 'switch-btn', disabled: !!i.reason, title: i.reason,
      onclick: () => openMessageDialog({ deviceId: s.device_id, deviceName: dev?.name || s.computer || 'PC',
        sessionId: s.session_id, title: s.title || s.project || null }, ctx.refresh) }, 'Message');
    return h('tr', { class: i.reason ? 'blocked' : null },
      h('td', { 'data-label': SESSION_COLS[0], class: 'pick' }, h('label', null, box, i.reason ? h('small', null, i.reason) : null)),
      h('td', { 'data-label': SESSION_COLS[1], class: 'title' }, s.title || '-'),
      h('td', { 'data-label': SESSION_COLS[2] }, h('span', { class: `badge ${st}` }, st)),
      h('td', { 'data-label': SESSION_COLS[3] }, dev?.name || s.computer || '-', ' ', outdatedBadge(dev, ctx.latestReporter), s.win_user ? h('small', null, s.win_user) : null),
      h('td', { 'data-label': SESSION_COLS[4] }, s.project || '-'),
      h('td', { 'data-label': SESSION_COLS[5] }, s.started_at ? ago(s.started_at, ctx.now) : '-'),
      h('td', { 'data-label': SESSION_COLS[6] }, msgBtn));
  };

  const table = h('table', { class: 'sublist' },
    h('thead', null, h('tr', null, h('th', { scope: 'col', class: 'pick' }, all),
      SESSION_COLS.slice(1).map((c) => h('th', { scope: 'col' }, c)))),
    h('tbody', null, info.map(line)));
  update();
  return h('div', { class: 'sess-table' }, table, h('div', { class: 'actions' }, switchBtn));
}

const SVG_NS = 'http://www.w3.org/2000/svg';
function svg(tag, attrs, ...kids) {
  const el = document.createElementNS(SVG_NS, tag);
  for (const [k, v] of Object.entries(attrs || {})) if (v != null) el.setAttribute(k, String(v));
  for (const kid of kids) if (kid != null) el.append(kid instanceof Node ? kid : document.createTextNode(String(kid)));
  return el;
}

// Two rings: outer = weekly limit, inner = current session (5-hour) limit. Centre: weekly %.
export function limitRings(weekly, session, label) {
  const tones = ringTones(weekly, session);
  const ring = (r, w, pct, tone, trackClass) => [
    svg('circle', { cx: 56, cy: 56, r, fill: 'none', class: trackClass, 'stroke-width': w }),
    svg('circle', { cx: 56, cy: 56, r, fill: 'none', class: `tone-${tone}`, 'stroke-width': w,
      'stroke-linecap': 'round', 'stroke-dasharray': ringDash(pct, r), transform: 'rotate(-90 56 56)' }),
  ];
  const pctText = (p) => (p == null ? '–' : `${Math.round(p)}%`);
  const aria = `${label}: weekly ${weekly == null ? 'unknown' : `${weekly}%`}, current session ${session == null ? 'unknown' : `${session}%`}${tones.blocked ? ', weekly limit full' : ''}`;
  // Middle: weekly % (big) over current session % (small).
  return svg('svg', { class: 'ring', viewBox: '0 0 112 112', role: 'img', 'aria-label': aria },
    ...ring(48, 12, weekly, tones.weekly, tones.blocked ? 'track blocked' : 'track'),
    ...ring(32, 8, session, tones.session, tones.blocked ? 'track blocked' : 'track'),
    svg('text', { x: 56, y: 57, 'text-anchor': 'middle' }, pctText(weekly)),
    svg('text', { x: 56, y: 72, 'text-anchor': 'middle', class: 'sub' }, `now ${pctText(session)}`));
}

// Percent shown on the card, or null once the window has reset since the last report.
export const livePct = (pct, resetsAt, now) => (pct == null || (resetsAt && new Date(resetsAt) < now) ? null : Number(pct));

// "resets Wed 15:38" and "in 2 days" as two pieces that each stay on one line.
function resetLine(resetsAt, pct, now) {
  if (!resetsAt && pct == null) return h('span', { class: 'reset' }, 'no data yet');
  const t = resetText(resetsAt, now);
  const i = t.indexOf(', in ');
  return i < 0 ? h('span', { class: 'reset' }, t)
    : h('span', { class: 'reset' }, h('span', null, `resets ${t.slice(0, i)}`), ' ', h('span', null, t.slice(i + 2)));
}

export function limitRows(st, now) {
  const row = (name, pct, resetsAt) => {
    const p = livePct(pct, resetsAt, now);
    return [h('dt', null, name), h('dd', null,
      h('strong', { class: `txt-${limitTone(p)}` }, p == null ? '–' : `${Math.round(p)}%`),
      resetLine(resetsAt, pct, now))];
  };
  return h('dl', { class: 'limits' },
    ...row('Weekly', st.seven_day_pct, st.seven_day_resets_at),
    ...row('Session', st.five_hour_pct, st.five_hour_resets_at));
}

function forecastLine(fc) {
  if (fc.kind === 'eta') {
    return fc.hours <= 0 ? h('p', { class: 'fc txt-bad' }, 'Weekly limit reached')
      : h('p', { class: `fc ${fc.hours < ETA_ALERT_HOURS ? 'txt-bad' : 'txt-warn'}` }, `Hits the weekly limit in ~${fc.hours} h`);
  }
  if (fc.kind === 'safe') return h('p', { class: 'fc txt-ok' }, 'Fine until the weekly reset');
  return null;
}

function whoText(r, now) {
  const { a, top: s } = r;
  const pc = r.dev?.name || s?.computer;
  const project = s?.project || a.current_project;
  if (a.state === 'free') return `Free ${a.state_since ? `since ${ago(a.state_since, now)}` : ''}`.trim();
  if (a.state === 'possibly_free') return `Last used${pc ? ` by ${pc}` : ''} ${(r.lastSeen || a.state_since) ? ago(r.lastSeen || a.state_since, now) : '(time unknown)'}`;
  return [pc, project].filter(Boolean).join(', ') || 'Nobody yet';
}

// Free accounts only: can someone start work on it now, or when?
function startLine(r, now) {
  if (r.a.state !== 'free') return null;
  const c = canStart(r.st, now);
  if (c.ready) return h('div', { class: 'acc-start txt-ok' }, 'Can start now');
  const why = c.limit === 'weekly' ? 'weekly full' : 'session full';
  return h('div', { class: 'acc-start txt-bad' }, c.until ? `Can start at ${resetText(c.until, now)} (${why})` : `Can't start yet (${why})`);
}

function stateBadge(r, now) {
  const { a } = r;
  if (a.state === 'free' && !canStart(r.st, now).ready) return h('span', { class: 'badge limited' }, 'free, limit full');
  return h('span', { class: `badge ${a.state}` }, ACCOUNT_STATE[a.state] || a.state);
}

function accountCard(r, d, ctx) {
  const now = d.now;
  const { a, st } = r;
  const risk = r.fc.kind === 'eta' && r.fc.hours < ETA_ALERT_HOURS;
  const n = r.live.length;
  const subId = `sessions-${a.id}`;
  let foot = null;
  if (n > 0) {
    const sub = h('div', { id: subId, hidden: !expanded.has(a.id) }, sessionTable(a.id, r.live, ctx));
    const more = h('button', {
      type: 'button', class: 'link more', 'aria-controls': subId, 'aria-expanded': expanded.has(a.id) ? 'true' : 'false',
      onclick: () => {
        const open = !expanded.has(a.id);
        if (open) expanded.add(a.id); else expanded.delete(a.id);
        more.setAttribute('aria-expanded', String(open));
        sub.hidden = !open;
      },
    }, `${n} session${n > 1 ? 's' : ''} `, h('span', { class: 'caret', 'aria-hidden': 'true' }, '▾'));
    foot = [h('div', { class: 'acc-foot' },
      h('span', { class: 'grow muted' }, r.top?.title || ''), more), sub];
  }
  return h('article', { class: `acc${risk ? ' risk' : ''}` },
    h('div', { class: 'acc-top' },
      limitRings(livePct(st.seven_day_pct, st.seven_day_resets_at, now), livePct(st.five_hour_pct, st.five_hour_resets_at, now), a.label),
      h('div', { class: 'acc-body' },
        h('div', { class: 'acc-name' },
          h('a', { href: `#account-${encodeURIComponent(a.id)}` }, a.label),
          stateBadge(r, now),
          outdatedBadge(r.dev, d.latestReporter)),
        h('div', { class: 'acc-who' }, whoText(r, now)),
        startLine(r, now),
        limitRows(st, now),
        forecastLine(r.fc))),
    foot);
}

function accountGroup(title, rows, d, ctx) {
  return h('section', { class: 'acc-group', 'aria-label': title },
    h('h2', null, title, h('span', { class: 'count' }, rows.length)),
    rows.length === 0 ? h('p', { class: 'empty' }, 'No accounts.')
      : h('div', { class: 'grid-cards' }, rows.map((r) => accountCard(r, d, ctx))));
}

function nextBackupPill(d) {
  return d.next
    ? h('span', { class: 'pill-note', title: d.next.reason }, `Next free backup: ${d.next.label}`)
    : h('span', { class: 'pill-note', style: 'background: var(--warn-soft); color: var(--warn-text)' }, 'No free backup right now');
}

function warnings(d, onDismiss) {
  const out = [];
  const add = (v, kind, fingerprint, text) => out.push({ deviceId: v.id, kind, fingerprint: fingerprint ?? '', text });
  const min = d.settings?.min_reporter_version;
  const quietDays = d.settings?.quiet_device_days ?? 7;
  for (const v of d.devices) {
    const name = v.name;
    if (v.warn_unidentified_at && d.now - new Date(v.warn_unidentified_at) < 86400000) {
      add(v, 'unidentified', v.warn_unidentified_at,
        `${name}: reported an unidentified Claude account (${ago(v.warn_unidentified_at, d.now)}). Check the reporter on that PC.`);
    }
    // warn_no_limits_at stays set after the flag clears: the flag decides, the time fingerprints.
    if (v.warn_no_limits) add(v, 'no_limits', v.warn_no_limits_at, `${name}: no limit data is arriving. Check the status line setup.`);
    if (min && v.reporter_version && semverLt(v.reporter_version, min)) {
      add(v, 'outdated', v.reporter_version, `${name}: reporter ${v.reporter_version} is outdated (minimum ${min}). Reinstall it.`);
    }
    if (v.last_seen_at && d.now - new Date(v.last_seen_at) > quietDays * 86400000) {
      add(v, 'quiet', v.last_seen_at, `${name}: quiet, last report ${ago(v.last_seen_at, d.now)}.`);
    }
  }
  const shown = visibleWarnings(out, d.dismissals);
  return shown.length
    ? h('section', { class: 'banners' }, shown.map((w) => banner(w, onDismiss)))
    : null;
}

function banner(w, onDismiss) {
  const { btn, err } = dismissControl('dismiss_warning',
    { p_device: w.deviceId, p_kind: w.kind, p_fingerprint: w.fingerprint }, onDismiss);
  return h('div', { class: 'banner', role: 'status' }, h('span', null, w.text, err), btn);
}

function draw(main, d, onDismiss) {
  const rows = enrich(d);
  const ctx = sessionContext({
    now: d.now, idle: d.settings?.idle_alert_hours, devices: d.devices,
    refresh: onDismiss, latestReporter: d.latestReporter,
  });
  main.replaceChildren(...[
    h('div', { class: 'page-head' },
      h('h1', null, 'Accounts'),
      h('span', { class: 'stamp muted grow' }, `Updated ${d.now.toLocaleTimeString('en-GB', { hour: '2-digit', minute: '2-digit' })}`),
      h('button', { type: 'button', class: 'refresh-btn', onclick: (e) => { e.currentTarget.disabled = true; e.currentTarget.textContent = 'Refreshing...'; onDismiss(); } }, 'Refresh'),
      nextBackupPill(d)),
    h('p', { class: 'lede' }, 'Outer ring: weekly limit. Inner ring: current session (5-hour) limit.'),
    warnings(d, onDismiss),
    accountGroup('Main', rows.filter((r) => r.a.kind === 'main'), d, ctx),
    accountGroup('Backups', rows.filter((r) => r.a.kind === 'backup'), d, ctx),
    renderNotifications(d.notifications, d.devices, d.accounts, d.now, onDismiss),
    renderInsights(d.insights, rows, d.now),
  ].filter(Boolean));
}

export function renderOverview(main) {
  stopOverview();
  let alive = true;
  let busy = false;
  let again = false;

  let loaded = false;
  let errBanner = null;

  function showError(e) {
    if (!loaded) {
      main.replaceChildren(h('div', { class: 'load-error' },
        h('p', { class: 'error', role: 'alert' }, `Could not load data: ${e.message}`),
        h('button', { type: 'button', onclick: () => { main.replaceChildren(h('p', { class: 'muted' }, 'Loading...')); refresh(); } }, 'Retry')));
      return;
    }
    if (!errBanner) errBanner = h('div', { class: 'banner', role: 'alert' });
    errBanner.textContent = `Refresh failed: ${e.message}`;
    if (!errBanner.isConnected) main.prepend(errBanner);
  }

  async function refresh() {
    if (busy) { again = true; return; }
    busy = true;
    try {
      const d = await load();
      if (alive) { draw(main, d, refresh); loaded = true; errBanner = null; }
    } catch (e) {
      if (alive) showError(e);
    } finally {
      busy = false;
      if (again && alive) { again = false; refresh(); }
    }
  }
  // No automatic refresh (it used most of the Supabase bandwidth): the page loads once when opened,
  // and again on Refresh or after an action on it.
  main.replaceChildren(h('p', { class: 'muted' }, 'Loading...'));
  refresh();

  cleanup = () => {
    alive = false;
  };
}
