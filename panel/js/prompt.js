// Prompts to sessions: the send dialog, the status line and the prompt/answer box of a session row.
import { db } from './db.js';
import { h } from './dom.js';
import { promptStatusText } from './logic.js';
import { fmtDate, onStop } from './page.js';
import { cancelSwitchButton } from './switch.js';

const POLL_MS = 3000;
const MAX_PROMPT = 2000;
const OPEN = ['pending', 'picked_up', 'started'];
const BADGE_CLASS = {
  pending: 'sw-open', picked_up: 'sw-open', started: 'sw-open',
  answered: 'sw-done', failed: 'sw-bad', expired: 'sw-bad', cancelled: 'sw-off',
};
// Prompt/answer boxes the admin has opened; survives the Overview refresh.
const openBoxes = new Set();

const hm = (ts) => (ts ? new Date(ts).toLocaleTimeString('en-US', { hour: '2-digit', minute: '2-digit', hour12: false }) : '');

export function promptStatusBadge(req) {
  return h('span', { class: `badge ${BADGE_CLASS[req.status] || 'sw-off'}`, title: fmtDate(req.updated_at) },
    promptStatusText(req));
}

// "Prompt sent 10:42 → answered 10:47", or "Prompt sent 10:42" with a status badge (and Cancel while pending).
export function promptStatusLine(req, onChange) {
  if (req.status === 'answered') {
    const s = promptStatusText(req);
    return h('span', { class: 'pr-line' }, `Prompt sent ${hm(req.created_at)} → ${s.charAt(0).toLowerCase()}${s.slice(1)}`);
  }
  return h('span', { class: 'pr-line' }, `Prompt sent ${hm(req.created_at)} `, promptStatusBadge(req),
    req.status === 'pending' ? cancelSwitchButton(req, onChange) : null);
}

// Expandable box with Joe's prompt and Claude's answer (text is removed after 7 days).
export function promptAnswerBox(req) {
  const gone = '(removed after 7 days)';
  const answer = req.answer != null ? req.answer
    : req.status === 'answered' ? gone
      : OPEN.includes(req.status) ? '(no answer yet)' : '(no answer)';
  const box = h('details', { class: 'pr-box', open: openBoxes.has(req.id),
    ontoggle: () => { if (box.open) openBoxes.add(req.id); else openBoxes.delete(req.id); } },
  h('summary', null, req.status === 'answered' ? 'Prompt and answer' : 'Prompt'),
  h('div', { class: 'pr-label' }, 'Prompt'),
  h('div', { class: 'pr-text' }, req.prompt ?? gone),
  h('div', { class: 'pr-label' }, `Answer${req.answered_at ? ` · ${fmtDate(req.answered_at)}` : ''}`),
  h('div', { class: 'pr-text' }, answer));
  return box;
}

// Opens the dialog that sends one prompt to each of the given sessions (rows of `sessions`, any PCs).
// onDone() runs once when the dialog closes; leaving the page closes it without calling onDone.
export function openPromptDialog(sessionRowIds, onDone) {
  const body = h('div', { class: 'sw-body' }, h('p', { class: 'muted' }, 'Loading...'));
  const closeBtn = h('button', { type: 'button', onclick: () => dlg.close() }, 'Close');
  const dlg = h('dialog', { class: 'switch-dialog', 'aria-labelledby': 'prompt-title' },
    h('h2', { id: 'prompt-title' }, 'Send a prompt'), body, h('div', { class: 'actions' }, closeBtn));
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
    const [sess, devs] = await Promise.all([
      db.from('sessions').select('id, session_id, title, project, device_id').in('id', sessionRowIds).order('id'),
      db.from('devices').select('id, name'),
    ]);
    if (!dlg.isConnected) return;
    if (sess.error) { body.replaceChildren(fail(sess.error)); return; }
    const names = new Map((devs.error ? [] : devs.data).map((d) => [d.id, d.name]));
    drawForm(sess.data.map((s) => ({
      id: s.id, title: s.title || s.project || s.session_id.slice(0, 8), pc: names.get(s.device_id) || 'PC',
    })));
  })().catch((e) => { if (dlg.isConnected) body.replaceChildren(fail(e)); });

  function sessionList(rows) {
    return h('ul', { class: 'sw-sessions' }, rows.map((s) =>
      h('li', null, h('strong', null, s.title), h('small', null, s.pc))));
  }

  function drawForm(rows) {
    const text = h('textarea', { rows: 6, maxlength: MAX_PROMPT, class: 'pr-input', 'aria-label': 'Prompt' });
    const count = h('small', { class: 'muted', 'aria-live': 'polite' }, `0 / ${MAX_PROMPT}`);
    const send = h('button', { type: 'button', class: 'primary', disabled: true }, 'Send prompt');
    const error = h('div');
    text.addEventListener('input', () => {
      count.textContent = `${text.value.length} / ${MAX_PROMPT}`;
      send.disabled = text.value.trim() === '';
    });
    send.addEventListener('click', async () => {
      send.disabled = true;
      text.disabled = true;
      error.replaceChildren();
      try {
        const { data, error: e } = await db.rpc('request_prompt', { p_sessions: rows.map((s) => s.id), p_text: text.value });
        if (e) throw e;
        if (dlg.isConnected) drawStatus(rows, data || []);
      } catch (e) {
        if (!dlg.isConnected) return;
        send.disabled = text.value.trim() === '';
        text.disabled = false;
        error.replaceChildren(fail(e));
      }
    });
    body.replaceChildren(
      h('p', null, `Sending to ${rows.length} session${rows.length === 1 ? '' : 's'}:`), sessionList(rows),
      h('p', { class: 'muted' }, 'Each PC warns the developer, waits 30 s, then closes that session\'s window and reopens it in a new window with this prompt. The answer appears in the session row.'),
      h('label', null, h('span', null, 'Prompt'), text), count,
      h('div', { class: 'actions' }, send), error);
    text.focus();
  }

  function drawStatus(rows, ids) {
    const titles = new Map(rows.map((s) => [s.id, `${s.title} · ${s.pc}`]));
    const list = h('ul', { class: 'sw-sessions' });
    const error = h('div');
    body.replaceChildren(h('p', null, 'Prompt sent.'), list, error);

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
          h('strong', null, titles.get(r.session_row) || r.session_id), ' ',
          promptStatusBadge(r),
          r.status === 'pending' ? cancelSwitchButton(r, refresh) : null)));
        again = data.some((r) => OPEN.includes(r.status));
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
