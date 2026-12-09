// Account switch UI: the picker dialog and the status badge.
import { db } from './db.js';
import { h } from './dom.js';
import { optionGroups, switchStatusText, semverLt, limitText, optionalResult } from './logic.js';
import { fmtDate, onStop } from './page.js';

const POLL_MS = 3000;
export const OPEN_STATUSES = ['pending', 'picked_up', 'started', 'needs_sign_in'];
const BADGE_CLASS = {
  pending: 'sw-open', picked_up: 'sw-open', started: 'sw-open', needs_sign_in: 'sw-wait',
  done: 'sw-done', failed: 'sw-bad', wrong_account: 'sw-bad', expired: 'sw-bad', cancelled: 'sw-off',
};
const GROUPS = [
  ['ready', 'Ready now'],
  ['sign_in', 'Needs a sign-in on the PC once'],
  ['unavailable', 'Not available'],
];
export const UPDATE_REPORTER = 'Update the reporter on this PC';

// Same rule as switch_options' `capable`: not revoked and reporter >= 1.1.0.
export function switchCapable(device) {
  return !!device && device.revoked_at == null && !!device.reporter_version
    && !semverLt(device.reporter_version, '1.1.0');
}

export function switchStatusBadge(req, label) {
  return h('span', { class: `badge ${BADGE_CLASS[req.status] || 'sw-off'}`, title: fmtDate(req.updated_at) },
    switchStatusText(req, label || 'the new account'));
}

// Cancels a pending request; calls onDone() on success, shows the error inline otherwise.
export function cancelSwitchButton(req, onDone) {
  const err = h('small', { class: 'error', role: 'alert', hidden: true });
  const btn = h('button', { type: 'button', class: 'link', onclick: async () => {
    btn.disabled = true;
    err.hidden = true;
    const { error } = await db.rpc('cancel_switch', { p_id: req.id });
    if (error) {
      btn.disabled = false;
      err.textContent = `Could not cancel: ${error.message}`;
      err.hidden = false;
      return;
    }
    onDone();
  } }, 'Cancel');
  return h('span', { class: 'sw-cancel' }, btn, err);
}

// `st` is the account's account_status row (for the reset times), when it could be read.
function accountLine(a, st, now) {
  const parts = [a.label, a.kind, limitText(a.five_hour_pct, st?.five_hour_resets_at, now, '5h'),
    limitText(a.seven_day_pct, st?.seven_day_resets_at, now, 'week')];
  let reason = a.reason;
  if (reason && a.resets_at && reason.startsWith('at limit until')) reason = `at limit until ${fmtDate(a.resets_at)}`;
  return [parts.join(' · '), reason ? h('small', null, reason) : null];
}

// Opens the switch dialog for one or more sessions (rows of `sessions`, all on one PC).
// onDone() runs once when the dialog closes, so the caller can refresh. Leaving the page
// closes the dialog without calling onDone (it belongs to the page that is gone).
export function openSwitchPicker(sessionRowIds, onDone) {
  const body = h('div', { class: 'sw-body' }, h('p', { class: 'muted' }, 'Loading...'));
  const closeBtn = h('button', { type: 'button', onclick: () => dlg.close() }, 'Close');
  const dlg = h('dialog', { class: 'switch-dialog', 'aria-labelledby': 'switch-title' },
    h('h2', { id: 'switch-title' }, 'Switch account'), body, h('div', { class: 'actions' }, closeBtn));
  let poll = null;
  let stopped = false;
  dlg.addEventListener('close', () => {
    clearTimeout(poll);
    poll = null;
    dlg.remove();
    if (onDone && !stopped) onDone();
  });
  onStop(() => {
    stopped = true;
    clearTimeout(poll);
    poll = null;
    if (dlg.open) dlg.close();
    else dlg.remove();
  });
  document.body.append(dlg);
  dlg.showModal();

  const fail = (e) => h('p', { class: 'error', role: 'alert' }, e.message || String(e));

  (async () => {
    const [{ data, error }, status] = await Promise.all([
      db.rpc('switch_options', { p_sessions: sessionRowIds }),
      // Optional: only used to show "5h reset" / "week reset" once a window has reset.
      optionalResult(db.from('account_status').select('account_id, five_hour_resets_at, seven_day_resets_at'), 8000),
    ]);
    if (!dlg.isConnected) return;
    if (error) { body.replaceChildren(fail(error)); return; }
    drawPicker(data, new Map((status.error ? [] : status.data).map((x) => [x.account_id, x])));
  })().catch((e) => { if (dlg.isConnected) body.replaceChildren(fail(e)); });

  function sessionList(opts) {
    return [
      h('p', null, `On ${opts.device.name}, moving:`),
      h('ul', { class: 'sw-sessions' }, opts.sessions.map((s) =>
        h('li', null, h('strong', null, s.title), h('small', null, `${s.account_label} · ${s.state}`)))),
    ];
  }

  function drawPicker(opts, statusBy) {
    const now = new Date();
    if (!opts.device.capable) {
      body.replaceChildren(...sessionList(opts), h('p', { class: 'error' }, UPDATE_REPORTER));
      return;
    }
    const groups = optionGroups(opts);
    const actions = h('div', { class: 'sw-actions' });
    const error = h('div');
    let chosen = null;

    const choose = (a) => {
      chosen = a;
      error.replaceChildren();
      const note = a.group === 'sign_in'
        ? h('p', { class: 'muted' }, `This PC is not signed in to ${a.label} yet: the developer will be asked to sign in.`)
        : null;
      // An account this PC is not signed in to cannot be switched to automatically.
      const auto = a.group === 'sign_in' ? null
        : h('button', { type: 'button', class: 'primary', onclick: () => send('auto') }, 'Auto switch');
      const dev = h('button', { type: 'button', class: auto ? null : 'primary', onclick: () => send('developer') }, 'Send to developer');
      actions.replaceChildren(h('div', { class: 'actions' }, auto, dev), note);
    };

    const send = async (mode) => {
      const target = chosen;
      // Lock the choice (radios and both buttons) while the request is in flight.
      const controls = [...body.querySelectorAll('input[name="switch-target"]:not([disabled])'),
        ...actions.querySelectorAll('button')];
      controls.forEach((c) => { c.disabled = true; });
      error.replaceChildren();
      try {
        const { data, error: e } = await db.rpc('request_switch',
          { p_sessions: sessionRowIds, p_account: target.id, p_mode: mode });
        if (e) throw e;
        if (dlg.isConnected) drawStatus(opts, target, data || []);
      } catch (e) {
        if (!dlg.isConnected) return;
        controls.forEach((c) => { c.disabled = false; });
        error.replaceChildren(fail(e));
      }
    };

    const lists = GROUPS.filter(([g]) => groups[g].length).map(([g, title]) =>
      h('fieldset', { class: `sw-group ${g}` }, h('legend', null, title),
        groups[g].map((a) => h('label', { class: 'sw-option' },
          h('input', { type: 'radio', name: 'switch-target', value: a.id, disabled: g === 'unavailable',
            onchange: () => choose(a) }),
          h('span', null, ...accountLine(a, statusBy.get(a.id), now))))));

    body.replaceChildren(...sessionList(opts),
      ...(lists.length ? lists : [h('p', { class: 'muted' }, 'No other accounts.')]),
      actions, error);
  }

  function drawStatus(opts, target, ids) {
    const titles = new Map(opts.sessions.map((s) => [s.session_id, s.title]));
    const list = h('ul', { class: 'sw-sessions' });
    const error = h('div');
    body.replaceChildren(h('p', null, `Moving to ${target.label} on ${opts.device.name}.`), list, error);

    const refresh = async () => {
      clearTimeout(poll); // a Cancel click refreshes early: keep a single polling loop
      poll = null;
      let again = true; // on any error keep polling while the dialog is open
      try {
        const { data, error: e } = await db.from('switch_requests').select('*').in('id', ids).order('id');
        if (e) throw e;
        if (!dlg.isConnected) return;
        error.replaceChildren();
        list.replaceChildren(...data.map((r) => h('li', null,
          h('strong', null, titles.get(r.session_id) || r.session_id), ' ',
          switchStatusBadge(r, target.label),
          r.status === 'pending' ? cancelSwitchButton(r, refresh) : null)));
        again = data.some((r) => OPEN_STATUSES.includes(r.status));
      } catch (e) {
        if (dlg.isConnected) error.replaceChildren(fail(e));
      }
      if (again && dlg.isConnected && !stopped) {
        clearTimeout(poll);
        poll = setTimeout(refresh, POLL_MS);
      }
    };
    refresh();
  }
}
