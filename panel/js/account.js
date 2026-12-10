import { db } from './db.js';
import { h } from './dom.js';
import { liveState, ago, toCsv, groupTotals, atLimitAccountIds, optionalResult, latestReporterVersion } from './logic.js';
import { mountPage, check, fmtDate, fmtDuration } from './page.js';
import { sessionContext, sessionTable } from './overview.js';

const SESSION_LIMIT = 500;
const HISTORY_LIMIT = 100;
const RANGES = [[7, 'Last 7 days'], [30, 'Last 30 days'], [90, 'Last 90 days'], [365, 'Last year']];
const ACCOUNT_STATE = { free: 'free', in_use: 'in use', possibly_free: 'possibly free' };
const CSV_COLUMNS = ['title', 'device', 'win_user', 'cwd', 'branch', 'local_ip', 'public_ip',
  'started_at', 'ended_at', 'duration_min', 'model', 'input_tokens', 'output_tokens', 'cost_usd'];
const NONE = '(none)';
const LIVE_WINDOW_MS = 10 * 60000;
const REQUEST_LIMIT = 500;
const OPTIONAL_TIMEOUT_MS = 8000;

export function renderAccount(main, routeName) {
  const id = decodeURIComponent(routeName.slice('account-'.length));
  const state = { days: 30, device: '', project: '' };

  const load = async () => {
    const since = new Date(Date.now() - state.days * 86400000).toISOString();
    const liveSince = new Date(Date.now() - LIVE_WINDOW_MS).toISOString();
    const [acct, sessions, history, events, devices, settings, live, accounts, status, release] = await Promise.all([
      db.from('accounts').select('*').eq('id', id).maybeSingle(),
      db.from('sessions').select('*').eq('account_id', id).gte('started_at', since)
        .order('started_at', { ascending: false }).limit(SESSION_LIMIT),
      db.from('assignment_log').select('*').eq('account_id', id)
        .order('at', { ascending: false }).limit(HISTORY_LIMIT),
      db.from('limit_events').select('*').eq('account_id', id).gte('at', since)
        .order('at', { ascending: false }),
      db.from('devices').select('id, name, reporter_version, revoked_at'),
      db.from('settings').select('idle_alert_hours').eq('id', 1).maybeSingle(),
      db.from('sessions').select('*').eq('account_id', id).neq('state', 'ended').gte('last_seen_at', liveSince)
        .order('last_seen_at', { ascending: false }),
      db.from('accounts').select('id, label'),
      db.from('account_status').select('*').eq('account_id', id),
      // Optional: a failed or slow load falls back to the built-in version for the outdated badge.
      optionalResult(db.from('reporter_release').select('version').eq('id', 1).maybeSingle(), OPTIONAL_TIMEOUT_MS),
    ]);
    check(acct, sessions, history, events, devices, settings, live, accounts, status);
    // Rows of the live sessions under any account, and their switch and prompt requests: a session
    // that moved to another account keeps its old row here, which cannot be switched again.
    const openIds = [...new Set(live.data.map((s) => s.session_id))];
    let peers = [];
    let requests = [];
    if (openIds.length) {
      const [rows, reqs] = await Promise.all([
        db.from('sessions').select('id, device_id, session_id, account_id, last_seen_at').in('session_id', openIds),
        db.from('switch_requests').select('*').in('session_id', openIds)
          .order('created_at', { ascending: false }).limit(REQUEST_LIMIT),
      ]);
      check(rows);
      peers = rows.data;
      // Optional: without requests only the newer-row rule applies and no prompt answers show.
      requests = reqs.error ? [] : reqs.data;
    }
    return { now: new Date(), acct: acct.data, sessions: sessions.data, history: history.data,
      idleHours: settings.data?.idle_alert_hours, live: live.data, peers, requests,
      labels: new Map(accounts.data.map((a) => [a.id, a.label])), status: status.data,
      events: events.data, devices: new Map(devices.data.map((d) => [d.id, d.name])),
      deviceRows: devices.data, latestReporter: latestReporterVersion(release) };
  };

  const reload = mountPage(main, load, (d) => draw(main, d, state, reload));
}

function draw(main, d, state, reload) {
  if (!d.acct) {
    main.replaceChildren(h('p', null, h('a', { href: '#overview' }, 'Back to overview')),
      h('p', { class: 'error' }, 'Account not found.'));
    return;
  }
  const devName = (did, fallback) => d.devices.get(did) || fallback || '-';
  const rows = d.sessions.map((s) => ({
    ...s,
    device: devName(s.device_id, s.computer),
    project_key: s.project || NONE,
    duration_min: Math.round((new Date(s.ended_at ?? s.last_seen_at) - new Date(s.started_at)) / 60000),
  }));

  const a = d.acct;
  const live = liveState(d.sessions, d.now, d.idleHours);
  const header = h('div', null,
    h('p', null, h('a', { href: '#overview' }, '< Overview')),
    h('h1', null, a.label, h('span', { class: `badge ${live}` }, live)),
    h('p', { class: 'muted' },
      `${a.kind} account${a.owner ? ` · ${a.owner}` : ''} · ${ACCOUNT_STATE[a.state] || a.state} since ${ago(a.state_since, d.now)}`,
      a.current_device_id ? ` · on ${devName(a.current_device_id)}` : '',
      a.current_project ? ` · project ${a.current_project}` : ''));

  const history = h('section', null,
    h('h2', null, 'Assignment history', h('span', { class: 'count' }, d.history.length)),
    d.history.length === 0 ? h('p', { class: 'muted' }, 'None yet.') : h('table', null,
      h('thead', null, h('tr', null, ['Event', 'Reason', 'Device', 'Project', 'Time'].map((c) => h('th', { scope: 'col' }, c)))),
      h('tbody', null, d.history.map((e) => h('tr', null,
        h('td', { 'data-label': 'Event' }, e.event),
        h('td', { 'data-label': 'Reason' }, e.reason || '-'),
        h('td', { 'data-label': 'Device' }, devName(e.device_id)),
        h('td', { 'data-label': 'Project' }, e.project || '-'),
        h('td', { 'data-label': 'Time' }, fmtDate(e.at)))))));

  const events = h('section', null,
    h('h2', null, 'Limit events', h('span', { class: 'count' }, d.events.length)),
    d.events.length === 0 ? h('p', { class: 'muted' }, `None in the ${RANGE_LABEL(state.days)}.`) : h('table', null,
      h('thead', null, h('tr', null, ['Window', 'Hit at', 'Resets at', 'Device'].map((c) => h('th', { scope: 'col' }, c)))),
      h('tbody', null, d.events.map((e) => h('tr', null,
        h('td', { 'data-label': 'Window' }, e.win.replace('_', ' ')),
        h('td', { 'data-label': 'Hit at' }, fmtDate(e.at)),
        h('td', { 'data-label': 'Resets at' }, fmtDate(e.resets_at)),
        h('td', { 'data-label': 'Device' }, devName(e.device_id)))))));

  const results = h('div');
  const drawResults = () => {
    const f = rows.filter((r) => (!state.device || r.device === state.device)
      && (!state.project || r.project_key === state.project));
    results.replaceChildren(...resultsView(f, rows.length >= SESSION_LIMIT, state));
  };

  const devices = [...new Set(rows.map((r) => r.device))].sort();
  const projects = [...new Set(rows.map((r) => r.project_key))].sort();
  if (!devices.includes(state.device)) state.device = '';
  if (!projects.includes(state.project)) state.project = '';
  const opts = (values, current, allLabel) => [h('option', { value: '' }, allLabel),
    ...values.map((v) => h('option', { value: v, selected: v === current }, v))];
  const filters = h('div', { class: 'filters' },
    h('label', null, h('span', null, 'Date range'),
      h('select', { onchange: (e) => { state.days = Number(e.target.value); reload(); } },
        RANGES.map(([v, t]) => h('option', { value: v, selected: v === state.days }, t)))),
    h('label', null, h('span', null, 'Device'),
      h('select', { onchange: (e) => { state.device = e.target.value; drawResults(); } },
        opts(devices, state.device, 'All devices'))),
    h('label', null, h('span', null, 'Project'),
      h('select', { onchange: (e) => { state.project = e.target.value; drawResults(); } },
        opts(projects, state.project, 'All projects'))));

  const ctx = sessionContext({
    now: d.now, idle: d.idleHours, sessions: [...d.live, ...d.peers], requests: d.requests,
    labels: d.labels, devices: d.deviceRows, blocked: atLimitAccountIds(d.status, d.now), refresh: reload,
    latestReporter: d.latestReporter,
  });
  const liveRows = d.live.filter((s) => liveState([s], d.now, d.idleHours) !== 'offline');
  const liveSection = h('section', null,
    h('h2', null, 'Live sessions', h('span', { class: 'count' }, liveRows.length)),
    liveRows.length === 0 ? h('p', { class: 'muted' }, 'No live sessions.') : sessionTable(a.id, liveRows, ctx));

  main.replaceChildren(header, liveSection, filters, results, history, events);
  drawResults();
}

const RANGE_LABEL = (days) => (RANGES.find((r) => r[0] === days) || [0, `last ${days} days`])[1].toLowerCase();

function resultsView(f, truncated, state) {
  const money = (n) => `$${Number(n).toFixed(2)}`;
  const totals = (title, key) => {
    const t = groupTotals(f, key).sort((x, y) => y.cost - x.cost);
    return h('section', null, h('h2', null, title),
      t.length === 0 ? h('p', { class: 'muted' }, 'No sessions.') : h('table', null,
        h('thead', null, h('tr', null, [title.replace('Totals by ', ''), 'Hours', 'Input', 'Output', 'Cost']
          .map((c) => h('th', { scope: 'col' }, c)))),
        h('tbody', null, t.map((g) => h('tr', null,
          h('td', { 'data-label': 'Name' }, g.key),
          h('td', { 'data-label': 'Hours' }, g.hours),
          h('td', { 'data-label': 'Input' }, g.input.toLocaleString('en-US')),
          h('td', { 'data-label': 'Output' }, g.output.toLocaleString('en-US')),
          h('td', { 'data-label': 'Cost' }, money(g.cost)))))));
  };

  const status = h('span', { class: 'muted', role: 'status' });
  const copy = h('button', { type: 'button', onclick: async () => {
    const csv = toCsv(f.map((r) => ({ ...r, ended_at: r.ended_at || '' })), CSV_COLUMNS);
    try {
      await navigator.clipboard.writeText(csv);
      status.textContent = `Copied ${f.length} row${f.length === 1 ? '' : 's'}.`;
    } catch {
      status.textContent = 'Copy was refused by the browser.';
    }
  } }, 'Copy CSV');

  const log = h('section', null,
    h('h2', null, 'Sessions', h('span', { class: 'count' }, f.length), copy, status),
    truncated ? h('div', { class: 'banner', role: 'status' },
      `Showing only the latest ${SESSION_LIMIT} sessions in the ${RANGE_LABEL(state.days)}. Narrow the date range to see older ones.`) : null,
    f.length === 0 ? h('p', { class: 'muted' }, 'No sessions match.') : h('div', { class: 'sessions' }, f.map(sessionItem)));

  return [log, totals('Totals by project', 'project_key'), totals('Totals by device', 'device')];
}

function sessionItem(s) {
  const dur = fmtDuration(s.started_at, s.ended_at ?? s.last_seen_at);
  const fields = [
    ['Device', s.device], ['User', s.win_user], ['Directory', s.cwd], ['Branch', s.branch],
    ['Local IP', s.local_ip], ['Public IP', s.public_ip], ['Started', fmtDate(s.started_at)],
    ['Ended', s.ended_at ? `${fmtDate(s.ended_at)}${s.end_reason ? ` (${s.end_reason})` : ''}` : `still ${s.state}`],
    ['Duration', dur], ['Model', s.model], ['Input tokens', Number(s.input_tokens).toLocaleString('en-US')],
    ['Output tokens', Number(s.output_tokens).toLocaleString('en-US')], ['Cost', `$${Number(s.cost_usd).toFixed(4)}`],
  ];
  return h('details', null,
    h('summary', null,
      h('strong', null, s.title || '(untitled)'),
      h('small', null, `${s.device} · ${fmtDate(s.started_at)} · ${dur} · $${Number(s.cost_usd).toFixed(2)}`)),
    h('dl', null, fields.flatMap(([k, v]) => [h('dt', null, k), h('dd', null, v || '-')])));
}
