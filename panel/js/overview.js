import { db } from './db.js';
import { h } from './dom.js';
import { liveState, limitView, forecast, ago, semverLt, visibleWarnings, optionalResult, rowBlockReason, promptBlockReason, atLimitAccountIds, needsUpdate, FALLBACK_REPORTER_VERSION } from './logic.js';
import { renderInsights } from './insights.js';
import { renderNotifications } from './notifications.js';
import { dismissControl } from './dismiss.js';
import { openSwitchPicker, switchStatusBadge, cancelSwitchButton, OPEN_STATUSES } from './switch.js';
import { openPromptDialog, promptStatusLine, promptAnswerBox } from './prompt.js';

const LIVE_WINDOW_MS = 10 * 60000;
const SAMPLE_WINDOW_MS = 6 * 3600000;
const ETA_ALERT_HOURS = 12;
const ACCOUNT_STATE = { free: 'free', in_use: 'in use', possibly_free: 'possibly free' };

const LOAD_TIMEOUT_MS = 10000;
// Optional parts settle sooner than the page timeout, so they can never time the page out.
const OPTIONAL_TIMEOUT_MS = 8000;
// Finished switch requests stay visible this long ("Running on aiagent7", "Failed: ...").
const SWITCH_RECENT_MS = 2 * 3600000;

// Prompts (and their answers) stay visible this long; their text is removed after 7 days anyway.
const PROMPT_RECENT_MS = 7 * 86400000;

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
  const samplesSince = new Date(now - SAMPLE_WINDOW_MS).toISOString();
  const switchSince = new Date(now - SWITCH_RECENT_MS).toISOString();
  const promptSince = new Date(now - PROMPT_RECENT_MS).toISOString();
  const required = withTimeout(Promise.all([
    db.from('accounts').select('*').order('label'),
    db.from('account_status').select('*'),
    db.from('sessions').select('*').neq('state', 'ended').gte('last_seen_at', since),
    db.from('devices').select('*').is('revoked_at', null).order('name'),
    db.from('limit_samples').select('account_id, at, five_hour_pct, seven_day_pct').gte('at', samplesSince),
    db.from('settings').select('*').eq('id', 1).maybeSingle(),
    db.rpc('next_backup'),
  ]), LOAD_TIMEOUT_MS);
  const optional = Promise.all([
    db.rpc('overview_insights'),
    db.from('warning_dismissals').select('*'),
    db.from('notifications').select('*').is('dismissed_at', null).gte('created_at', notesSince)
      .order('created_at', { ascending: false }).limit(20),
    db.from('switch_requests').select('*')
      .or(`status.in.(${OPEN_STATUSES.join(',')}),updated_at.gte."${switchSince}"`)
      .order('created_at', { ascending: false }).limit(200),
    db.from('switch_requests').select('*').eq('kind', 'prompt').gte('created_at', promptSince)
      .order('created_at', { ascending: false }).limit(200),
    db.from('reporter_release').select('version').eq('id', 1).maybeSingle(),
  ].map((q) => optionalResult(q, OPTIONAL_TIMEOUT_MS)));
  const [[accounts, status, sessions, devices, samples, settings, next], [insights, dismissals, notes, switches, prompts, release]] =
    await Promise.all([required, optional]);
  for (const r of [accounts, status, sessions, devices, samples, settings, next]) if (r.error) throw r.error;
  return {
    now: new Date(now),
    accounts: accounts.data, status: status.data, sessions: sessions.data,
    devices: devices.data, samples: samples.data, settings: settings.data,
    next: next.data?.[0] || null,
    // Insights, dismissals and notifications are optional: their failure or slowness must not hide the tables.
    insights: insights.error ? null : insights.data || null,
    dismissals: dismissals.error ? [] : dismissals.data || [],
    notifications: notes.error ? [] : notes.data || [],
    // Switch requests are optional too: without them selection still works (the server re-checks), only the badges are missing.
    switches: switches.error ? [] : switches.data || [],
    // Recent prompts with their answers (optional too: only the Last prompt column needs them).
    prompts: prompts.error ? [] : prompts.data || [],
    // Published reporter version (optional: a failed load falls back to the built-in one).
    latestReporter: (!release.error && release.data?.version) || FALLBACK_REPORTER_VERSION,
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

function bar(pct, resetsAt, reportedAt, now) {
  const v = limitView(pct, resetsAt, reportedAt, now);
  const fill = h('span');
  if (v.pct != null) fill.style.width = `${Math.max(0, Math.min(100, v.pct))}%`;
  const cls = v.pct == null ? 'bar none' : v.pct >= 90 ? 'bar hot' : v.pct >= 70 ? 'bar warm' : 'bar';
  return h('div', { class: 'limit' }, h('div', { class: cls }, fill), h('small', null, v.label));
}

function forecastText(f) {
  if (f.kind === 'eta') return f.hours <= 0 ? 'full now' : `full in ~${f.hours} h`;
  if (f.kind === 'safe') return 'safe until reset';
  return '-';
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

// Data the session tables need: block reasons, latest switch and prompt per session.
// `requests` are switch_requests rows of both kinds (duplicates by id are fine); `labels` maps
// account id -> label; `devices` are device rows (a revoked or unknown device counts as too old).
export function sessionContext({ now, idle, sessions, requests, labels, devices, blocked, refresh, latestReporter }) {
  const devicesBy = new Map(devices.filter((x) => x.revoked_at == null).map((x) => [x.id, x]));
  const unique = [...new Map(requests.map((r) => [r.id, r])).values()]
    .sort((p, q) => new Date(q.created_at) - new Date(p.created_at)); // newest first
  const latest = { switch: new Map(), prompt: new Map() };
  for (const r of unique) {
    const m = latest[r.kind === 'prompt' ? 'prompt' : 'switch'];
    const k = `${r.device_id}|${r.session_id}`;
    if (!m.has(k)) m.set(k, r);
  }
  const key = (s) => `${s.device_id}|${s.session_id}`;
  const recentSwitch = (r) => r && (OPEN_STATUSES.includes(r.status) || now - new Date(r.updated_at) < SWITCH_RECENT_MS);
  return {
    now, idle, devicesBy, labels, refresh, latestReporter,
    block: {
      now, idleAlertHours: idle, sessions, requests: unique, blockedAccountIds: blocked,
      accountsById: new Map([...labels].map(([id, label]) => [id, { label }])),
    },
    // Finished switches show for SWITCH_RECENT_MS, like before.
    latestSwitch: (s) => { const r = latest.switch.get(key(s)); return recentSwitch(r) ? r : null; },
    latestPrompt: (s) => latest.prompt.get(key(s)) || null,
  };
}

const SESSION_COLS = ['Select', 'Title', 'State', 'PC', 'Project', 'Started', 'Last prompt'];

// One account's live sessions as a multi-select table with "Switch selected" / "Send prompt to selected".
export function sessionTable(accountId, rows, ctx) {
  if (!selected.has(accountId)) selected.set(accountId, new Set());
  const sel = selected.get(accountId);
  const info = rows.map((s) => {
    const dev = ctx.devicesBy.get(s.device_id);
    return { s, reason: rowBlockReason(s, dev, ctx.block), promptReason: promptBlockReason(s, dev, ctx.block) };
  });
  const selectable = new Set(info.filter((i) => !i.reason).map((i) => i.s.id));
  for (const id of [...sel]) if (!selectable.has(id)) sel.delete(id);

  const boxes = new Map();
  const all = h('input', { type: 'checkbox', 'aria-label': 'Select all sessions', disabled: selectable.size === 0,
    onchange: () => {
      if (all.checked) selectable.forEach((id) => sel.add(id)); else sel.clear();
      for (const [id, b] of boxes) b.checked = sel.has(id);
      update();
    } });
  const switchBtn = h('button', { type: 'button', class: 'switch-btn', onclick: () => openSwitchPicker([...sel], ctx.refresh) });
  const promptBtn = h('button', { type: 'button', class: 'switch-btn', onclick: () => openPromptDialog([...sel], ctx.refresh) });

  function update() {
    const n = sel.size;
    all.checked = n > 0 && n === selectable.size;
    all.indeterminate = n > 0 && n < selectable.size;
    const chosen = info.filter((i) => sel.has(i.s.id));
    const onePc = new Set(chosen.map((i) => i.s.device_id)).size <= 1;
    switchBtn.textContent = onePc ? `Switch selected (${n})` : 'Switch selected: pick sessions on one PC';
    switchBtn.disabled = n === 0 || !onePc;
    const noPrompt = chosen.find((i) => i.promptReason);
    promptBtn.textContent = `Send prompt to selected (${n})`;
    promptBtn.disabled = n === 0 || !!noPrompt;
    if (noPrompt) promptBtn.title = `${noPrompt.s.title || 'A session'}: ${noPrompt.promptReason}`;
    else promptBtn.removeAttribute('title');
  }

  const line = (i) => {
    const { s } = i;
    const box = h('input', { type: 'checkbox', disabled: !!i.reason, checked: sel.has(s.id),
      'aria-label': `Select ${s.title || 'session'}`,
      onchange: () => { if (box.checked) sel.add(s.id); else sel.delete(s.id); update(); } });
    boxes.set(s.id, box);
    const note = i.reason || (i.promptReason ? `no prompt: ${i.promptReason}` : null);
    const st = liveState([s], ctx.now, ctx.idle);
    const sw = ctx.latestSwitch(s);
    const pr = ctx.latestPrompt(s);
    const dev = ctx.devicesBy.get(s.device_id);
    return h('tr', { class: i.reason ? 'blocked' : null },
      h('td', { 'data-label': SESSION_COLS[0], class: 'pick' }, h('label', null, box, note ? h('small', null, note) : null)),
      h('td', { 'data-label': SESSION_COLS[1], class: 'title' }, s.title || '-'),
      h('td', { 'data-label': SESSION_COLS[2] }, h('span', { class: `badge ${st}` }, st),
        sw ? h('span', { class: 'sw-inline' }, switchStatusBadge(sw, ctx.labels.get(sw.to_account)),
          sw.status === 'pending' ? cancelSwitchButton(sw, ctx.refresh) : null) : null),
      h('td', { 'data-label': SESSION_COLS[3] }, dev?.name || s.computer || '-', ' ', outdatedBadge(dev, ctx.latestReporter), s.win_user ? h('small', null, s.win_user) : null),
      h('td', { 'data-label': SESSION_COLS[4] }, s.project || '-'),
      h('td', { 'data-label': SESSION_COLS[5] }, s.started_at ? ago(s.started_at, ctx.now) : '-'),
      h('td', { 'data-label': SESSION_COLS[6], class: 'prompt' },
        pr ? [promptStatusLine(pr, ctx.refresh), promptAnswerBox(pr)] : '-'));
  };

  const table = h('table', { class: 'sublist' },
    h('thead', null, h('tr', null, h('th', { scope: 'col', class: 'pick' }, all),
      SESSION_COLS.slice(1).map((c) => h('th', { scope: 'col' }, c)))),
    h('tbody', null, info.map(line)));
  update();
  return h('div', { class: 'sess-table' }, table, h('div', { class: 'actions' }, switchBtn, promptBtn));
}

const COLS = ['Account', 'State', 'Device / user', 'Project', 'Session', 'Weekly', '5-hour', 'Forecast', 'Now', 'Last seen'];

function sessionsRow(r, id, ctx) {
  return h('tr', { class: 'subrow', id, hidden: !expanded.has(r.a.id) },
    h('td', { colspan: COLS.length }, sessionTable(r.a.id, r.live, ctx)));
}

function row(r, d, ctx) {
  const now = d.now;
  const { a, st, top: s } = r;
  const subId = `sessions-${a.id}`;
  let sub = null;
  let more = null;
  const n = r.live.length;
  if (n > 0) {
    sub = sessionsRow(r, subId, ctx);
    more = h('button', {
      type: 'button', class: 'link more', 'aria-controls': subId,
      'aria-expanded': expanded.has(a.id) ? 'true' : 'false',
      onclick: () => {
        const open = !expanded.has(a.id);
        if (open) expanded.add(a.id); else expanded.delete(a.id);
        more.setAttribute('aria-expanded', String(open));
        sub.hidden = !open;
      },
    }, `${n} session${n > 1 ? 's' : ''} `, h('span', { class: 'caret', 'aria-hidden': 'true' }, '▾'));
  }
  const device = [r.dev?.name || s?.computer, s?.win_user].filter(Boolean).join(' · ');
  const cells = [
    h('td', { 'data-label': COLS[0] },
      h('a', { href: `#account-${encodeURIComponent(a.id)}`, class: 'label' }, a.label),
      a.owner ? h('small', null, a.owner) : null),
    h('td', { 'data-label': COLS[1] }, h('span', { class: `badge ${r.state}` }, r.state)),
    h('td', { 'data-label': COLS[2] }, device || '-', ' ', outdatedBadge(r.dev, d.latestReporter)),
    h('td', { 'data-label': COLS[3] }, s?.project || a.current_project || '-'),
    h('td', { 'data-label': COLS[4], class: 'title' }, s?.title || '-',
      more ? h('small', null, more) : null),
    h('td', { 'data-label': COLS[5] }, bar(st.seven_day_pct, st.seven_day_resets_at, st.reported_at, now)),
    h('td', { 'data-label': COLS[6] }, bar(st.five_hour_pct, st.five_hour_resets_at, st.reported_at, now)),
    h('td', { 'data-label': COLS[7] }, forecastText(r.fc)),
    h('td', { 'data-label': COLS[8] }, ACCOUNT_STATE[a.state] || a.state,
      h('small', null, ago(a.state_since, now))),
    h('td', { 'data-label': COLS[9] }, r.lastSeen ? ago(r.lastSeen, now) : 'never'),
  ];
  return sub ? [h('tr', null, ...cells), sub] : h('tr', null, ...cells);
}

function table(title, rows, d, ctx) {
  return h('section', null,
    h('h2', null, title, h('span', { class: 'count' }, rows.length)),
    rows.length === 0 ? h('p', { class: 'muted' }, 'No accounts.') :
      h('table', null,
        h('thead', null, h('tr', null, COLS.map((c) => h('th', { scope: 'col' }, c)))),
        h('tbody', null, rows.flatMap((r) => row(r, d, ctx)))));
}

function nextBackupCard(d, rows) {
  const risky = rows.filter((r) => r.a.kind === 'main' && r.fc.kind === 'eta' && r.fc.hours < ETA_ALERT_HOURS);
  return h('section', { class: 'card' },
    h('h2', null, 'Next backup'),
    d.next
      ? h('p', { class: 'next' }, h('strong', null, d.next.label), h('span', { class: 'muted' }, ` ${d.next.reason}`))
      : h('p', { class: 'muted' }, 'No free backup account available.'),
    risky.length
      ? h('ul', { class: 'risk' }, risky.map((r) =>
        h('li', null, h('strong', null, r.a.label), ` on track to hit its weekly limit in ~${r.fc.hours} h`)))
      : h('p', { class: 'muted' }, `No main account forecast to hit its limit within ${ETA_ALERT_HOURS} h.`));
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
    now: d.now, idle: d.settings?.idle_alert_hours, sessions: d.sessions, requests: [...d.switches, ...d.prompts],
    labels: new Map(d.accounts.map((a) => [a.id, a.label])), devices: d.devices,
    blocked: atLimitAccountIds(d.status, d.now), refresh: onDismiss, latestReporter: d.latestReporter,
  });
  main.replaceChildren(...[
    h('h1', null, 'Overview', h('small', { class: 'muted stamp' }, `updated ${d.now.toLocaleTimeString('en-GB')}`)),
    warnings(d, onDismiss),
    renderNotifications(d.notifications, d.devices, d.accounts, d.now, onDismiss),
    renderInsights(d.insights, rows, d.now),
    nextBackupCard(d, rows),
    table('Main', rows.filter((r) => r.a.kind === 'main'), d, ctx),
    table('Backups', rows.filter((r) => r.a.kind === 'backup'), d, ctx),
  ].filter(Boolean));
}

export function renderOverview(main) {
  stopOverview();
  let alive = true;
  let timer = null;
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
  const debounced = () => { clearTimeout(timer); timer = setTimeout(refresh, 1000); };

  main.replaceChildren(h('p', { class: 'muted' }, 'Loading...'));
  const channel = db.channel('overview');
  for (const table of ['accounts', 'account_status', 'sessions', 'devices']) {
    channel.on('postgres_changes', { event: '*', schema: 'public', table }, debounced);
  }
  channel.subscribe();
  const poll = setInterval(refresh, 30000);
  refresh();

  cleanup = () => {
    alive = false;
    clearTimeout(timer);
    clearInterval(poll);
    db.removeChannel(channel);
  };
}
