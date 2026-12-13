import { db } from './db.js';
import { h } from './dom.js';
import { SUPABASE_URL, SUPABASE_ANON_KEY } from './config.js';
import { withTimeout, onStop, stopPage, check, fmtDate } from './page.js';
import { openMessageDialog } from './messages.js';
import { ago, optionalResult, needsUpdate, checkLate, FALLBACK_REPORTER_VERSION } from './logic.js';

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
// A Copy button for a readonly textarea; falls back to selecting the text.
function copyButton(area, status) {
  return h('button', { type: 'button', onclick: async () => {
    try {
      await navigator.clipboard.writeText(area.value);
      status.textContent = 'Copied.';
    } catch {
      area.focus();
      area.select();
      status.textContent = 'Copy was refused. The text is selected, press Ctrl+C.';
    }
  } }, 'Copy');
}

// ---- Install the reporter (static: links and steps, no data) ----
const REPO_URL = 'https://github.com/josephnashat/claude-team-monitor';
const ZIP_URL = `${REPO_URL}/archive/refs/heads/main.zip`;
export const UPDATE_COMMAND = 'powershell -ExecutionPolicy Bypass -File install.ps1';

export function commandBox(label, text) {
  const area = h('textarea', { readonly: true, rows: 2, 'aria-label': label }, text);
  const status = h('small', { role: 'status' });
  return h('div', null, area, h('div', { class: 'actions' }, copyButton(area, status), status));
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

function installCommand(token) {
  return `powershell -ExecutionPolicy Bypass -File install.ps1 -SupabaseUrl ${SUPABASE_URL} -AnonKey ${SUPABASE_ANON_KEY} -DeviceToken ${token}`;
}

function tokenCard(box, name, token) {
  const area = h('textarea', { readonly: true, rows: 4, 'aria-label': 'Install command' }, installCommand(token));
  const status = h('small', { role: 'status' });
  const copy = copyButton(area, status);
  const done = h('button', { type: 'button', class: 'link', onclick: () => { issued = null; box.replaceChildren(); } }, 'Done, hide it');
  box.replaceChildren(h('div', { class: 'token-card' },
    h('strong', null, `Device "${name}" created.`),
    h('p', { class: 'error' }, 'This token is shown once. Copy the command now; it cannot be shown again.'),
    area, h('div', { class: 'actions' }, copy, done, status)));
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
const PC_COMMANDS = [
  ['Check the background check', 'Shows whether the once-a-minute check (updates and messages) is ready, when it last ran, and its result (0 means OK). Changes nothing.',
    "Get-ScheduledTask 'ClaudeMonitor switch' | Select-Object State; Get-ScheduledTaskInfo 'ClaudeMonitor switch' | Select-Object LastRunTime, LastTaskResult, NextRunTime"],
  ['Restart the background check', 'Runs the check now. Use it when a PC stops updating or does not get messages.',
    "Start-ScheduledTask 'ClaudeMonitor switch'"],
  ['Show the latest log lines', 'The last 20 lines of the reporter log: sends, updates, messages and errors. Message text is never logged.',
    'Get-Content "$env:LOCALAPPDATA\\ClaudeMonitor\\reporter.log" -Tail 20'],
  ['Show the installed version', 'The reporter version installed on this PC. Changes nothing.',
    'Select-String -Path "$env:LOCALAPPDATA\\ClaudeMonitor\\ClaudeMonitor.psm1" -Pattern "ReporterVersion = " | Select-Object -First 1 -ExpandProperty Line'],
  ['Open the reporter folder', 'Opens the folder where the reporter is installed, in File Explorer.',
    'explorer "$env:LOCALAPPDATA\\ClaudeMonitor"'],
  ['Reinstall or update by hand', 'Run inside the unzipped reporter folder (see "Install the reporter" above). Reuses the saved settings and recreates the background check if it is missing.',
    UPDATE_COMMAND],
  ['Uninstall', 'Removes the reporter and its hooks from this PC and restores the previous status line. Also revoke the device here.',
    'powershell -ExecutionPolicy Bypass -File "$env:LOCALAPPDATA\\ClaudeMonitor\\uninstall.ps1"'],
];

function pcCommandsSection() {
  return h('section', { class: 'card setup' },
    h('h2', null, 'PC commands'),
    h('p', { class: 'muted' }, 'On the PC: open the Start menu, type PowerShell, open it, paste a command and press Enter. Send Joe or Claude what it prints if something looks wrong.'),
    ...PC_COMMANDS.map(([title, what, cmd]) => h('div', null,
      h('h3', null, title), h('p', null, what), commandBox(title, cmd))));
}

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

export function renderSetup(main) {
  stopPage();
  main.replaceChildren(h('h1', null, 'Setup'), installSection(), accountsSection(), devicesSection(), releaseSection(), pcCommandsSection(), alertsSection(), housekeepingSection());
}
