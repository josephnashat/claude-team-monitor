import { db } from './db.js';
import { h } from './dom.js';
import { SUPABASE_URL, SUPABASE_ANON_KEY } from './config.js';
import { withTimeout, onStop, stopPage, check, fmtDate } from './page.js';
import { openMessageDialog } from './messages.js';
import { ago, optionalResult, needsUpdate, checkLate, FALLBACK_REPORTER_VERSION } from './logic.js';
import { cmdBox, fixPcArea } from './fixpc.js';

// Run an async action, showing its outcome in a status element.
async function act(status, fn, okText, btn) {
  if (status.dataset.busy) return false; // ignore re-entry (double click / Enter)
  status.dataset.busy = '1';
  if (btn) btn.disabled = true;
  status.className = 'muted';
  status.textContent = 'Working...';
  try {
    await withTimeout(fn());
    status.textContent = okText;
    return true;
  } catch (e) {
    status.className = 'error';
    status.textContent = e.message;
    return false;
  } finally {
    delete status.dataset.busy;
    if (btn) btn.disabled = false;
  }
}

// A section that loads its own data so one failure (or redraw) does not disturb the others.
function section(title, load, draw) {
  const body = h('div');
  const el = h('section', { class: 'card setup' }, h('h2', null, title), body);
  let alive = true;
  onStop(() => { alive = false; });
  const refresh = async () => {
    try {
      const d = await withTimeout(load());
      if (alive) body.replaceChildren(...[].concat(draw(d, refresh)));
    } catch (e) {
      if (alive) {
        body.replaceChildren(h('p', { class: 'error', role: 'alert' }, `Could not load: ${e.message}`),
          h('button', { type: 'button', onclick: refresh }, 'Retry'));
      }
    }
  };
  body.append(h('p', { class: 'muted' }, 'Loading...'));
  refresh();
  return el;
}

const field = (label, input) => h('label', null, h('span', null, label), input);
const input = (name, value, attrs) => h('input', { name, value: value ?? '', ...attrs });

// Reads a numeric field, validating range; returns number or throws a readable error.
function num(form, name, label, min, max, integer = false) {
  const raw = form.elements[name].value.trim();
  const v = Number(raw);
  if (raw === '' || !Number.isFinite(v) || v < min || v > max || (integer && !Number.isInteger(v))) {
    throw new Error(`${label} must be ${integer ? 'a whole number' : 'a number'} from ${min} to ${max}.`);
  }
  return v;
}

function validZone(tz) {
  try { new Intl.DateTimeFormat('en', { timeZone: tz }); return true; } catch { return false; }
}

// ---- Accounts ----
function accountForm(a, refresh) {
  const status = h('small', { role: 'status' });
  const kind = h('select', { name: 'kind' },
    ['main', 'backup'].map((k) => h('option', { value: k, selected: a?.kind === k }, k)));
  const form = h('form', { class: 'row-form', onsubmit: async (e) => {
    e.preventDefault();
    const f = e.target;
    const rec = { label: f.label.value.trim(), email: f.email.value.trim(), kind: f.kind.value, owner: f.owner.value.trim() || null };
    if (!rec.label || !rec.email) { status.className = 'error'; status.textContent = 'Label and email are required.'; return; }
    const ok = await act(status, async () => {
      const r = a ? await db.from('accounts').update(rec).eq('id', a.id) : await db.from('accounts').insert(rec);
      check(r);
    }, a ? 'Saved.' : 'Added.', e.submitter);
    if (ok && !a) refresh();
  } },
  field('Label', input('label', a?.label, { required: true })),
  field('Email', input('email', a?.email, { type: 'email', required: true })),
  field('Kind', kind),
  field('Owner', input('owner', a?.owner)),
  h('button', { type: 'submit' }, a ? 'Save' : 'Add account'),
  status);
  return form;
}

function accountsSection() {
  return section('Accounts',
    async () => { const r = await db.from('accounts').select('*').order('label'); check(r); return r.data; },
    (accounts, refresh) => [
      ...accounts.map((a) => accountForm(a, refresh)),
      h('h3', null, 'Add account'),
      accountForm(null, refresh),
    ]);
}

// ---- Devices ----
// ---- Install the reporter (static: links and steps, no data) ----
const REPO_URL = 'https://github.com/josephnashat/claude-team-monitor';
const ZIP_URL = `${REPO_URL}/archive/refs/heads/main.zip`;
export const UPDATE_COMMAND = 'powershell -ExecutionPolicy Bypass -File install.ps1';

export function commandBox(label, text) {
  return cmdBox(text, label);
}

function installSection() {
  const link = (href, text) => h('a', { href, target: '_blank', rel: 'noopener' }, text);
  return h('section', { class: 'card setup' },
    h('h2', null, 'Install the reporter'),
    h('p', null, 'Code: ', link(REPO_URL, REPO_URL), ' \u00b7 ', link(ZIP_URL, 'Download ZIP')),
    h('h3', null, 'New computer'),
    h('ol', null,
      h('li', null, 'Below, under Devices, create a device and copy its install command (shown once).'),
      h('li', null, 'On that computer, download the ZIP above and unzip it.'),
      h('li', null, 'Open the unzipped folder, then its reporter folder. Click the address bar, type powershell, press Enter.'),
      h('li', null, 'Paste the install command and press Enter. It should end with "Test call result: ok".'),
      h('li', null, 'Restart Claude Code.')),
    h('h3', null, 'Update a computer that already has it'),
    h('ol', null,
      h('li', null, 'Download the ZIP above, unzip it, and open PowerShell in its reporter folder (as above).'),
      h('li', null, 'Run this command. It reuses the saved settings, so no device token is needed:'),
      ),
    commandBox('Update command', UPDATE_COMMAND),
    h('p', { class: 'muted' }, 'If that computer was installed with -ConfigDir, add -ConfigDir "<folder>". Then restart Claude Code. Reporter 1.3.0 or newer is needed for messages.'));
}

let issued = null; // plain token; held in memory only while this page is open

// The one line for Add a PC step 2 (and, without a code, for reinstalling with the saved settings).
export const BOOTSTRAP_URL = 'https://josephnashat.github.io/claude-team-monitor/install.ps1';
const oneLine = (c) => `irm ${BOOTSTRAP_URL} | iex; Install-ClaudeMonitor -Code ${c}`;

function installCommand(token) {
  return `powershell -ExecutionPolicy Bypass -File install.ps1 -SupabaseUrl ${SUPABASE_URL} -AnonKey ${SUPABASE_ANON_KEY} -DeviceToken ${token}`;
}

function tokenCard(box, name, token) {
  const done = h('button', { type: 'button', class: 'link', onclick: () => { issued = null; box.replaceChildren(); } }, 'Done, hide it');
  box.replaceChildren(h('div', { class: 'token-card' },
    h('strong', null, `Device "${name}" created.`),
    h('p', { class: 'error' }, 'This command holds the device token and is shown once. Copy it now.'),
    cmdBox(installCommand(token), 'Install command'), h('div', { class: 'actions' }, done)));
}

function devicesSection() {
  const tokenBox = h('div');
  const status = h('small', { role: 'status' });
  onStop(() => { issued = null; });
  const el = section('Devices',
    async () => {
      const [r, logins, accounts] = await Promise.all([
        db.from('devices').select('*').order('name'),
        optionalResult(db.from('device_logins').select('device_id, account_id, signed_in, ends_at'), 8000),
        optionalResult(db.from('accounts').select('id, label'), 8000),
      ]);
      check(r);
      // Logins are extra detail: if they fail or are slow, the device list still shows.
      const ok = !logins.error && !accounts.error;
      const labels = new Map(ok ? accounts.data.map((a) => [a.id, a.label]) : []);
      const loginsBy = new Map();
      for (const l of ok ? logins.data : []) {
        if (!loginsBy.has(l.device_id)) loginsBy.set(l.device_id, []);
        loginsBy.get(l.device_id).push({ ...l, label: labels.get(l.account_id) || '?' });
      }
      return r.data.map((v) => ({ ...v, logins: ok ? loginsBy.get(v.id) || [] : null }));
    },
    (devices, refresh) => {
      const now = new Date();
      const create = h('form', { class: 'row-form', onsubmit: async (e) => {
        e.preventDefault();
        const name = e.target.name.value.trim();
        if (!name) { status.className = 'error'; status.textContent = 'Name is required.'; return; }
        let token = null;
        const ok = await act(status, async () => {
          const r = await db.rpc('create_device', { p_name: name });
          check(r);
          token = r.data;
        }, 'Created.', e.submitter);
        if (ok) {
          issued = token;
          tokenCard(tokenBox, name, token);
          e.target.reset();
          refresh();
        }
      } }, field('New device name', input('name', '', { required: true })), h('button', { type: 'submit' }, 'Create'), status);
      const list = devices.length === 0 ? h('p', { class: 'muted' }, 'No devices.') : h('table', null,
        h('thead', null, h('tr', null, ['Device', 'Reporter', 'Last seen', 'Last check', ''].map((c) => h('th', { scope: 'col' }, c)))),
        h('tbody', null, devices.map((v) => deviceRow(v, now, refresh))));
      return [create, tokenBox, list];
    });
  if (issued) tokenCard(tokenBox, 'new device', issued);
  return el;
}

const shortDay = (ts) => new Date(ts).toLocaleDateString('en-GB', { day: 'numeric', month: 'short' });

// "Signed in here: aiagent1, aiagent7 (ends 8 Jan)" from device_logins; null when nothing is known.
function signedInText(v, now) {
  if (!v.logins) return null;
  const live = v.logins.filter((l) => l.signed_in && (!l.ends_at || new Date(l.ends_at) > now))
    .sort((a, b) => a.label.localeCompare(b.label));
  if (live.length === 0) return v.logins_reported_at ? 'Signed in here: none yet' : null;
  return `Signed in here: ${live.map((l) => (l.ends_at ? `${l.label} (ends ${shortDay(l.ends_at)})` : l.label)).join(', ')}`;
}

function deviceRow(v, now, refresh) {
  const cell = h('td', { 'data-label': 'Action' });
  const status = h('small', { role: 'status' });
  const askConfirm = () => {
    cell.replaceChildren(h('span', null, `Revoke ${v.name}? It stops reporting immediately. `),
      h('button', { type: 'button', onclick: async (e) => {
        const ok = await act(status, async () => check(await db.rpc('revoke_device', { p_id: v.id })), 'Revoked.', e.currentTarget);
        if (ok) refresh();
      } }, 'Confirm revoke'),
      ' ', h('button', { type: 'button', class: 'link', onclick: showButton }, 'Cancel'), status);
  };
  const showButton = () => cell.replaceChildren(
    h('button', { type: 'button', onclick: () => openMessageDialog({ deviceId: v.id, deviceName: v.name }) }, 'Message'), ' ',
    h('button', { type: 'button', onclick: askConfirm }, 'Revoke'), status);
  const signedIn = v.revoked_at ? null : signedInText(v, now);
  const askDelete = () => {
    cell.replaceChildren(h('span', null, `Delete ${v.name}? Its past sessions stay, shown as "unknown device". `),
      h('button', { type: 'button', onclick: async (e) => {
        const ok = await act(status, async () => check(await db.rpc('delete_device', { p_id: v.id })), 'Deleted.', e.currentTarget);
        if (ok) refresh();
      } }, 'Confirm delete'),
      ' ', h('button', { type: 'button', class: 'link', onclick: showRevoked }, 'Cancel'), status);
  };
  const showRevoked = () => cell.replaceChildren(h('span', { class: 'muted' }, `revoked ${ago(v.revoked_at, now)} `),
    h('button', { type: 'button', onclick: askDelete }, 'Delete'), status);
  if (v.revoked_at) showRevoked();
  else showButton();
  return h('tr', null,
    h('td', { 'data-label': 'Device' }, h('strong', null, v.name), signedIn ? h('small', null, signedIn) : null),
    h('td', { 'data-label': 'Reporter' }, v.reporter_version || '-'),
    h('td', { 'data-label': 'Last seen' }, v.last_seen_at ? fmtDate(v.last_seen_at) : 'never'),
    h('td', { 'data-label': 'Last check' }, v.last_poll_at ? fmtDate(v.last_poll_at) : 'never',
      checkLate(v) && !v.revoked_at ? h('span', { class: 'badge outdated' }, 'Stopped') : null),
    cell);
}

// ---- Reporter updates ----
// Published release (null when none yet) plus the devices, to show who is outdated.
async function loadRelease() {
  const [rel, dev] = await Promise.all([
    db.from('reporter_release').select('version, sha256, published_at').eq('id', 1).maybeSingle(),
    db.from('devices').select('id, name, reporter_version').is('revoked_at', null).order('name'),
  ]);
  check(rel);
  check(dev);
  return { release: rel.data || null, devices: dev.data };
}

function releaseSection() {
  const status = h('small', { role: 'status' });
  return section('Reporter updates', loadRelease, ({ release, devices }, refresh) => {
    const latest = release?.version || FALLBACK_REPORTER_VERSION;
    const form = h('form', { class: 'row-form', onsubmit: async (e) => {
      e.preventDefault();
      const f = e.target;
      const version = f.version.value.trim();
      const sha256 = f.sha256.value.trim().toLowerCase();
      if (!/^\d+\.\d+\.\d+$/.test(version)) { status.className = 'error'; status.textContent = 'Version must look like 1.2.3.'; return; }
      if (!/^[0-9a-f]{64}$/.test(sha256)) { status.className = 'error'; status.textContent = 'SHA-256 must be 64 hex characters.'; return; }
      const ok = await act(status, async () => check(await db.rpc('publish_reporter_release', { p_version: version, p_sha256: sha256 })), 'Published.', e.submitter);
      if (ok) refresh();
    } },
    field('Version', input('version', '', { required: true, placeholder: 'e.g. 1.2.0' })),
    field('SHA-256', input('sha256', '', { required: true, autocomplete: 'off', spellcheck: false })),
    h('button', { type: 'submit' }, 'Publish'), status);
    const list = devices.length === 0 ? h('p', { class: 'muted' }, 'No devices.') : h('table', null,
      h('thead', null, h('tr', null, ['Device', 'Reporter', ''].map((c) => h('th', { scope: 'col' }, c)))),
      h('tbody', null, devices.map((v) => h('tr', null,
        h('td', { 'data-label': 'Device' }, h('strong', null, v.name)),
        h('td', { 'data-label': 'Reporter' }, v.reporter_version || '-'),
        h('td', { 'data-label': 'Status' }, needsUpdate(v.reporter_version, latest)
          ? h('span', { class: 'badge outdated' }, 'Update the reporter') : 'up to date')))));
    return [
      release
        ? h('div', null,
          h('p', null, h('strong', null, `Latest published version: ${release.version}`), ` (published ${fmtDate(release.published_at)})`),
          commandBox('Published SHA-256', release.sha256))
        : h('p', { class: 'muted' }, `Nothing published yet (devices are compared with ${FALLBACK_REPORTER_VERSION}).`),
      h('p', { class: 'muted' }, 'New versions are published automatically when Claude releases them (tools/release-reporter.ps1). PCs update themselves within a minute or two of their next check.'),
      list,
      h('details', null, h('summary', null, 'Publish a version by hand'), form),
    ];
  });
}

// ---- PC commands (static: what to paste into PowerShell on a developer's PC) ----
// ---- Settings (Alerts, Housekeeping) ----
async function loadSettings() {
  const r = await db.from('settings').select('*').eq('id', 1).maybeSingle();
  check(r);
  return r.data || {};
}

async function saveSettings(patch) {
  const r = await db.from('settings').update(patch).eq('id', 1);
  check(r);
}

function settingsForm(fields, build, buttons = []) {
  const status = h('small', { role: 'status' });
  const form = h('form', { class: 'row-form', onsubmit: async (e) => {
    e.preventDefault();
    let patch;
    try { patch = build(e.target); } catch (err) { status.className = 'error'; status.textContent = err.message; return; }
    await act(status, () => saveSettings(patch), 'Saved.', e.submitter);
  } }, ...fields, h('button', { type: 'submit' }, 'Save'), ...buttons.map((b) => b(status)), status);
  return form;
}

function alertsSection() {
  return section('Alerts', loadSettings, (s) => {
    const browserTz = Intl.DateTimeFormat().resolvedOptions().timeZone;
    // 'UTC' is the unconfigured database default; suggest the browser zone instead.
    const tz = s.summary_tz && s.summary_tz !== 'UTC' ? s.summary_tz : (browserTz || s.summary_tz || '');
    const test = (status) => h('button', { type: 'button', onclick: (e) =>
      act(status, async () => check(await db.rpc('send_test_alert')), 'Test alert queued. Check Telegram in a few seconds.', e.currentTarget) },
    'Send test');
    return settingsForm([
      field('Telegram chat id (optional)', input('telegram_chat_id', s.telegram_chat_id)),
      field('Weekly alert at % used', input('weekly_alert_pct', s.weekly_alert_pct, { type: 'number', min: 1, max: 100, step: 'any' })),
      field('Idle alert after (hours)', input('idle_alert_hours', s.idle_alert_hours, { type: 'number', min: 1, step: 'any' })),
      field('Device quiet after (days)', input('quiet_device_days', s.quiet_device_days, { type: 'number', min: 1, step: 1 })),
      field('Summary day (0 = Sunday)', input('summary_dow', s.summary_dow, { type: 'number', min: 0, max: 6, step: 1 })),
      field('Summary hour (0-23)', input('summary_hour', s.summary_hour, { type: 'number', min: 0, max: 23, step: 1 })),
      field('Summary time zone', input('summary_tz', tz, { required: true, placeholder: 'e.g. Europe/Berlin' })),
    ], (f) => {
      const zone = f.summary_tz.value.trim();
      if (!zone || !validZone(zone)) throw new Error('Time zone must be a valid IANA zone such as Europe/Berlin.');
      return {
        telegram_chat_id: f.telegram_chat_id.value.trim() || null,
        weekly_alert_pct: num(f, 'weekly_alert_pct', 'Weekly alert %', 1, 100),
        idle_alert_hours: num(f, 'idle_alert_hours', 'Idle alert hours', 1, 24 * 365),
        quiet_device_days: num(f, 'quiet_device_days', 'Quiet days', 1, 3650, true),
        summary_dow: num(f, 'summary_dow', 'Summary day', 0, 6, true),
        summary_hour: num(f, 'summary_hour', 'Summary hour', 0, 23, true),
        summary_tz: zone,
      };
    }, [test]);
  });
}

function housekeepingSection() {
  return section('Housekeeping', async () => {
    const [s, u] = await Promise.all([loadSettings(), db.rpc('db_usage')]);
    check(u);
    return { s, usage: Array.isArray(u.data) ? u.data[0] : u.data };
  }, ({ s, usage }) => {
    const mb = (n) => `${(Number(n) / 1048576).toFixed(1)} MB`;
    const pct = usage ? Math.min(100, (Number(usage.bytes) / Number(usage.limit_bytes)) * 100) : 0;
    const fill = h('span');
    fill.style.width = `${pct}%`;
    return [
      settingsForm([
        field('Keep data (days)', input('retention_days', s.retention_days, { type: 'number', min: 1, step: 1 })),
        field('Free an account after no reports (hours)', input('timeout_hours', s.timeout_hours, { type: 'number', min: 1, step: 'any' })),
      ], (f) => ({
        retention_days: num(f, 'retention_days', 'Retention days', 1, 3650, true),
        timeout_hours: num(f, 'timeout_hours', 'Timeout hours', 1, 24 * 365),
      })),
      usage ? h('div', { class: 'usage' },
        h('div', { class: pct >= 90 ? 'bar hot' : pct >= 70 ? 'bar warm' : 'bar' }, fill),
        h('small', null, `Database: ${mb(usage.bytes)} of ${mb(usage.limit_bytes)} (${pct.toFixed(1)}%)`))
        : h('p', { class: 'muted' }, 'Database usage unavailable.'),
    ];
  });
}

// ---- Add a PC: name it, run one command on it, wait for its first report ----
function addPcArea() {
  let dev = null;      // { id, name } once created
  let token = null;    // plain token, in memory only while this page is open
  let seenAt = null;
  let timer = null;
  let code = null;     // one-time install code, { text, until }
  onStop(() => { clearInterval(timer); token = null; code = null; });

  async function newCode() {
    const { data, error } = await db.rpc('create_install_code', { p_device: dev.id });
    if (error) { status.className = 'error'; status.textContent = `Could not make an install code: ${error.message}`; code = null; return; }
    code = { text: data, until: Date.now() + 30 * 60000 };
  }
  const card = h('section', { class: 'card' });
  const status = h('small', { role: 'status' });

  const step = (n, state, title, ...body) => h('li', { class: `step ${state}` },
    h('span', { class: 'step-n', 'aria-label': state === 'done' ? 'Done' : null }, state === 'done' ? '✓' : String(n)),
    h('div', { class: 'step-body' }, h('h3', null, title), ...body));

  function watch() {
    clearInterval(timer);
    timer = setInterval(async () => {
      let r;
      try { r = await db.from('devices').select('id, last_seen_at').eq('id', dev.id).maybeSingle(); } catch { return; } // try again in 5 s
      if (r?.data?.last_seen_at) { seenAt = r.data.last_seen_at; clearInterval(timer); token = null; draw(); }
    }, 5000);
  }

  function draw() {
    const nameForm = h('form', { class: 'row-form', onsubmit: async (e) => {
      e.preventDefault();
      const name = e.target.name.value.trim();
      if (!name) { status.className = 'error'; status.textContent = 'Type a name for the PC.'; return; }
      const ok = await act(status, async () => {
        const r = await db.rpc('create_device', { p_name: name });
        check(r);
        token = r.data;
      }, 'Created.', e.submitter);
      if (!ok) return;
      const r = await db.from('devices').select('id, name').eq('name', name).maybeSingle();
      dev = r.data || { id: null, name };
      if (dev.id) { await newCode(); watch(); }
      draw();
    } }, field('PC name', input('name', '', { required: true, placeholder: 'e.g. Karim', autocomplete: 'off' })),
    h('button', { type: 'submit' }, 'Create'), status);

    const s1 = dev ? step(1, 'done', 'Name the PC', h('p', { class: 'muted' }, 'Named ', h('strong', null, dev.name), '. You can rename it later.'))
      : step(1, 'now', 'Name the PC', h('p', { class: 'muted' }, 'Usually the developer\'s name. It is how the PC shows up everywhere here.'), nameForm);
    const s2state = !dev ? '' : seenAt ? 'done' : 'now';
    const s2 = step(2, s2state, `On ${dev ? `${dev.name}'s` : 'the'} PC, run the install`,
      ...(s2state === 'now' ? [
        h('ol', { style: 'margin:0;padding-left:1.2rem;display:grid;gap:.3rem' },
          h('li', null, 'On that PC, open the Start menu, type ', h('strong', null, 'powershell'), ' and press Enter. A normal window, not "Run as administrator".'),
          h('li', null, 'Paste this one line and press Enter. It downloads the reporter, checks it and installs it. It ends with "Test call result: ok".')),
        code && code.until > Date.now() ? cmdBox(oneLine(code.text), 'Install line')
          : h('p', { class: 'error' }, 'No valid install code. Press "New code".'),
        h('small', null, 'The code works once, for 30 minutes, and is not the PC\'s secret token. Still, send it only to that developer.'),
        h('div', { class: 'pc-actions' }, h('button', { type: 'button', class: 'ghost', onclick: async () => { await newCode(); draw(); } }, 'New code')),
        token ? h('details', null, h('summary', null, 'Install from the ZIP instead'),
          h('ol', { style: 'margin:.5rem 0;padding-left:1.2rem;display:grid;gap:.3rem' },
            h('li', null, 'Download ', h('a', { href: ZIP_URL, target: '_blank', rel: 'noopener' }, 'the reporter ZIP'), ' and unzip it.'),
            h('li', null, 'Open its ', h('strong', null, 'reporter'), ' folder, click the address bar, type ', h('strong', null, 'powershell'), ' and press Enter.'),
            h('li', null, 'Paste this command. It holds the PC\'s secret token: send it privately, never in a group chat.')),
          cmdBox(installCommand(token), 'Install command')) : null,
      ] : s2state === 'done' ? [h('p', { class: 'muted' }, 'Installed.')] : [h('p', { class: 'muted' }, 'Comes after step 1.')]));
    const s3state = seenAt ? 'done' : '';
    const s3 = step(3, s3state, 'Wait for the first report',
      seenAt ? h('p', null, h('strong', null, `${dev.name} reported in at ${fmtDate(seenAt)}.`), ' All set. Restart Claude Code on that PC once.')
        : h('p', { class: 'muted' }, dev ? `Watching for ${dev.name}. This turns green by itself, no need to refresh.` : 'This turns green by itself once the PC reports in.'));
    card.replaceChildren(...[
      h('h2', null, 'Add a PC'),
      h('p', { class: 'muted', style: 'margin-top:-.4rem' }, 'Three steps, about two minutes. You need the PC in front of you, or someone sitting at it.'),
      h('ol', { class: 'steps' }, s1, s2, s3),
      seenAt || dev ? h('button', { type: 'button', class: 'ghost', onclick: () => { clearInterval(timer); dev = null; token = null; seenAt = null; code = null; draw(); } }, 'Add another PC') : null,
    ].filter(Boolean));
  }
  draw();
  return card;
}

const AREAS = [
  ['add', 'Add a PC', () => [addPcArea()]],
  ['pcs', 'PCs', () => [devicesSection(), installSection()]],
  ['accounts', 'Accounts', () => [accountsSection()]],
  ['fix', 'Fix a PC', () => [fixPcArea()]],
  ['updates', 'Reporter updates', () => [releaseSection()]],
  ['alerts', 'Telegram and alerts', () => [alertsSection()]],
  ['housekeeping', 'Housekeeping', () => [housekeepingSection()]],
];

export function renderSetup(main, _name, route) {
  stopPage();
  const sub = AREAS.some(([id]) => id === route?.sub) ? route.sub : 'add';
  const [, title, build] = AREAS.find(([id]) => id === sub);
  main.replaceChildren(
    h('div', { class: 'setup-layout' },
      h('nav', { class: 'setup-menu', 'aria-label': 'Setup areas' },
        h('h1', { style: 'margin:0 0 .6rem;flex:none' }, 'Setup'),
        AREAS.map(([id, label]) => h('a', { href: `#setup/${id}`, 'aria-current': id === sub ? 'page' : null }, label))),
      h('div', { class: 'setup-area', 'aria-label': title }, ...build())));
}
