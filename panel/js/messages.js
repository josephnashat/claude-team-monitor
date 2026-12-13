// Messages to developers: the Messages page, the one-PC message dialog and the "Ask developer to switch" dialog.
// All text from messages and replies is shown with h() (text nodes), never as HTML.
import { db } from './db.js';
import { h } from './dom.js';
import {
  MESSAGE_MAX, messageState, messageStateText, messageOpen, messageBlockReason, messageTextError,
  switchMessageText, threadItems, broadcastTargets, checkLate,
} from './logic.js';
import { mountPage, check, fmtDate, onStop } from './page.js';

const THREAD_DAYS = 30;
const MESSAGE_LIMIT = 500;
const NOTE_LIMIT = 200;
const BADGE_CLASS = {
  sent: 'msg-open', seen: 'msg-open', replied: 'msg-wait', done: 'msg-done', cancelled: 'msg-off', expired: 'msg-off',
};
const KIND_TEXT = { task: 'Task', note: 'Note', switch: 'Switch account' };

const errorLine = (e) => h('p', { class: 'error', role: 'alert' }, e?.message || String(e));

// Text box with a live count and a Send button. send(kind, text) must throw on failure.
// onSent() runs after a successful send.
function sendBox({ send, onSent, initialText = '' }) {
  const kind = h('select', { 'aria-label': 'Kind' },
    h('option', { value: 'task' }, 'Task'), h('option', { value: 'note' }, 'Note'));
  const text = h('textarea', { rows: 4, class: 'pr-input', 'aria-label': 'Message' });
  text.value = initialText;
  const count = h('small', { class: 'muted', 'aria-live': 'polite' });
  const btn = h('button', { type: 'button', class: 'primary' }, 'Send');
  const error = h('div');
  const update = () => {
    count.textContent = `${text.value.length} / ${MESSAGE_MAX}`;
    btn.disabled = messageTextError(text.value) !== null;
  };
  text.addEventListener('input', update);
  btn.addEventListener('click', async () => {
    btn.disabled = true;
    text.disabled = true;
    error.replaceChildren();
    try {
      await send(kind.value, text.value.trim());
    } catch (e) {
      text.disabled = false;
      update();
      error.replaceChildren(errorLine(e));
      return;
    }
    text.disabled = false;
    text.value = '';
    update();
    if (onSent) onSent();
  });
  update();
  return h('div', { class: 'msg-send' },
    h('label', null, h('span', null, 'Kind'), kind),
    h('label', null, h('span', null, 'Message'), text), count,
    h('div', { class: 'actions' }, btn), error);
}

const sendMessage = (args) => async (kind, text) => {
  const { error } = await db.rpc('send_message', {
    p_device: args.deviceId, p_kind: kind, p_text: text,
    p_account: args.accountId ?? null, p_session: args.sessionId ?? null,
  });
  if (error) throw error;
};

function cancelButton(m, onDone) {
  const err = h('small', { class: 'error', role: 'alert', hidden: true });
  const btn = h('button', { type: 'button', class: 'link', onclick: async () => {
    btn.disabled = true;
    err.hidden = true;
    const { error } = await db.rpc('cancel_message', { p_id: m.id });
    if (error) {
      btn.disabled = false;
      err.textContent = `Could not cancel: ${error.message}`;
      err.hidden = false;
      return;
    }
    onDone();
  } }, 'Cancel');
  return h('span', { class: 'msg-cancel' }, btn, err);
}

function threadRow(t, onChange) {
  const when = fmtDate(t.at);
  if (t.who === 'joe') {
    const m = t.item;
    const state = messageState(m);
    return h('li', { class: 'msg joe' },
      h('div', { class: 'msg-head' }, h('strong', null, `${KIND_TEXT[m.kind] || m.kind} from you`), ' ',
        h('span', { class: `badge ${BADGE_CLASS[state]}` }, messageStateText(state)),
        h('small', { class: 'muted' }, when),
        messageOpen(m) ? cancelButton(m, onChange) : null),
      h('div', { class: 'pr-text' }, m.text));
  }
  const isReply = t.item.reply !== undefined;
  return h('li', { class: 'msg pc' },
    h('div', { class: 'msg-head' }, h('strong', null, isReply ? 'Reply' : 'Note from the PC'), h('small', { class: 'muted' }, when)),
    h('div', { class: 'pr-text' }, isReply ? t.item.reply : t.item.text));
}

async function loadPage() {
  const since = new Date(Date.now() - THREAD_DAYS * 86400000).toISOString();
  const [devices, messages, notes] = await Promise.all([
    db.from('devices').select('*').is('revoked_at', null).order('name'),
    db.from('messages').select('*').gte('created_at', since)
      .order('created_at', { ascending: false }).limit(MESSAGE_LIMIT),
    db.from('notifications').select('*').gte('created_at', since)
      .order('created_at', { ascending: false }).limit(NOTE_LIMIT),
  ]);
  check(devices, messages, notes);
  return { devices: devices.data, messages: messages.data, notes: notes.data };
}

function deviceCard(dev, d, reload) {
  const items = threadItems(d.messages.filter((m) => m.device_id === dev.id),
    d.notes.filter((n) => n.device_id === dev.id));
  const reason = messageBlockReason(dev);
  return h('section', { class: 'card msg-card' },
    h('h2', null, dev.name, h('small', { class: 'muted' }, `reporter ${dev.reporter_version || '-'}`),
      checkLate(dev) ? h('span', { class: 'badge outdated' }, 'Background check stopped') : null),
    items.length === 0 ? h('p', { class: 'muted' }, `Nothing in the last ${THREAD_DAYS} days.`)
      : h('ul', { class: 'msg-thread' }, items.map((t) => threadRow(t, reload))),
    reason ? h('p', { class: 'error' }, reason)
      : sendBox({ send: sendMessage({ deviceId: dev.id }), onSent: reload }));
}

// One message to every PC that can receive it (one send_message per PC). A failure on one PC does
// not stop the others; the result line lists who got it and who did not.
function broadcastCard(devices) {
  const { targets, skipped } = broadcastTargets(devices);
  const result = h('p', { class: 'muted', role: 'status' });
  const skippedLine = skipped.length === 0 ? null
    : h('p', { class: 'muted' }, `Skipped: ${skipped.map((s) => `${s.name} (${s.reason.toLowerCase()})`).join(', ')}.`);
  return h('section', { class: 'card msg-card' },
    h('h2', null, 'Message all PCs', h('small', { class: 'muted' }, `${targets.length} PC${targets.length === 1 ? '' : 's'}`)),
    skippedLine,
    targets.length === 0 ? h('p', { class: 'error' }, 'No PC can receive messages yet.')
      : sendBox({
        send: async (kind, text) => {
          const failed = [];
          for (const dev of targets) {
            const { error } = await db.rpc('send_message', { p_device: dev.id, p_kind: kind, p_text: text, p_account: null, p_session: null });
            if (error) failed.push(`${dev.name} (${error.message})`);
          }
          if (failed.length === targets.length) throw new Error(`Not sent: ${failed.join(', ')}`);
          result.textContent = failed.length === 0 ? `Sent to ${targets.length} PCs. Press Refresh to see them below.`
            : `Sent to ${targets.length - failed.length} of ${targets.length}. Not sent: ${failed.join(', ')}.`;
        },
      }),
    result);
}

export function renderMessages(main) {
  const reload = mountPage(main, loadPage, (d) => {
    main.replaceChildren(
      h('h1', null, 'Messages', h('button', { type: 'button', class: 'link', onclick: reload }, 'Refresh')),
      h('p', { class: 'muted' }, `The last ${THREAD_DAYS} days. A developer sees your message in a small window on their PC. Messages never use any Claude usage.`),
      ...(d.devices.length === 0 ? [h('p', { class: 'muted' }, 'No devices.')]
        : [broadcastCard(d.devices), ...d.devices.map((dev) => deviceCard(dev, d, reload))]));
  });
}

// A modal dialog that belongs to the current page: leaving the page closes it without onDone.
function makeDialog(title, onDone) {
  const body = h('div', { class: 'sw-body' }, h('p', { class: 'muted' }, 'Loading...'));
  const closeBtn = h('button', { type: 'button', onclick: () => dlg.close() }, 'Close');
  const dlg = h('dialog', { class: 'switch-dialog', 'aria-labelledby': 'msg-title' },
    h('h2', { id: 'msg-title' }, title), body, h('div', { class: 'actions' }, closeBtn));
  let stopped = false;
  let changed = false;
  dlg.addEventListener('close', () => {
    dlg.remove();
    if (onDone && changed && !stopped) onDone();
  });
  onStop(() => {
    stopped = true;
    if (dlg.open) dlg.close();
    else dlg.remove();
  });
  document.body.append(dlg);
  dlg.showModal();
  return { dlg, body, changed: () => { changed = true; } };
}

// One PC; `sessionId` is the Claude session id (text) and `title` its title, when the message is about a session.
export function openMessageDialog({ deviceId, deviceName, sessionId = null, title = null }, onDone) {
  const { dlg, body, changed } = makeDialog(`Message to ${deviceName}`, onDone);
  (async () => {
    const { data, error } = await db.from('devices').select('id, name, reporter_version, revoked_at').eq('id', deviceId).maybeSingle();
    if (!dlg.isConnected) return;
    if (error) { body.replaceChildren(errorLine(error)); return; }
    const reason = messageBlockReason(data);
    if (reason) { body.replaceChildren(h('p', { class: 'error' }, reason)); return; }
    const sent = h('p', { class: 'muted', role: 'status' });
    // replaceChildren (unlike h) turns null and arrays into text, so pass only nodes.
    body.replaceChildren(
      ...(title ? [h('p', null, `About: ${title}`)] : []),
      sendBox({
        send: sendMessage({ deviceId, sessionId }),
        initialText: title ? `About: ${title}\n` : '',
        onSent: () => { changed(); sent.textContent = 'Sent. You can see it on the Messages page.'; },
      }), sent);
  })().catch((e) => { if (dlg.isConnected) body.replaceChildren(errorLine(e)); });
}

// Asks the developer on each session's PC to move that session to another account (one message per session).
export function openSwitchAskDialog(sessionRowIds, onDone) {
  const { dlg, body, changed } = makeDialog('Ask developer to switch', onDone);
  (async () => {
    const [sess, accts, devs] = await Promise.all([
      db.from('sessions').select('id, session_id, title, project, device_id, account_id').in('id', sessionRowIds).order('id'),
      db.from('accounts').select('id, label, kind').order('label'),
      db.from('devices').select('id, name'),
    ]);
    if (!dlg.isConnected) return;
    check(sess, accts, devs);
    const names = new Map(devs.data.map((x) => [x.id, x.name]));
    const rows = sess.data.map((s) => ({ ...s, name: s.title || s.project || s.session_id.slice(0, 8), pc: names.get(s.device_id) || 'PC' }));
    const current = new Set(rows.map((s) => s.account_id));
    draw(rows, accts.data.filter((a) => !current.has(a.id)));
  })().catch((e) => { if (dlg.isConnected) body.replaceChildren(errorLine(e)); });

  function draw(rows, accounts) {
    if (accounts.length === 0) { body.replaceChildren(h('p', { class: 'muted' }, 'No other accounts.')); return; }
    let target = null;
    const edited = new Set();
    const boxes = new Map();
    const status = new Map();
    const sendBtn = h('button', { type: 'button', class: 'primary', disabled: true }, 'Send');

    const ready = () => {
      const open = rows.filter((s) => !status.get(s.id).ok);
      sendBtn.disabled = !target || open.length === 0 || open.some((s) => messageTextError(boxes.get(s.id).value) !== null);
    };
    const choose = (a) => {
      target = a;
      for (const s of rows) if (!edited.has(s.id) && !status.get(s.id).ok) boxes.get(s.id).value = switchMessageText(s.name, a.label);
      ready();
    };

    const picker = h('fieldset', { class: 'sw-group' }, h('legend', null, 'Move to'),
      accounts.map((a) => h('label', { class: 'sw-option' },
        h('input', { type: 'radio', name: 'switch-target', value: a.id, onchange: () => choose(a) }),
        h('span', null, `${a.label} · ${a.kind}`))));

    const items = rows.map((s) => {
      const box = h('textarea', { rows: 2, class: 'pr-input', 'aria-label': `Message for ${s.name}` });
      box.addEventListener('input', () => { edited.add(s.id); ready(); });
      boxes.set(s.id, box);
      const line = h('small', { role: 'status' });
      status.set(s.id, { line });
      return h('li', null, h('strong', null, s.name), h('small', null, s.pc), box, line);
    });

    sendBtn.addEventListener('click', async () => {
      sendBtn.disabled = true;
      const chosen = target; // fixed for this whole send
      const setPicker = (off) => { for (const i of picker.querySelectorAll('input')) i.disabled = off; };
      setPicker(true);
      for (const s of rows) {
        const st = status.get(s.id);
        if (st.ok) continue;
        boxes.get(s.id).disabled = true;
        st.line.className = 'muted';
        st.line.textContent = 'Sending...';
        const { error: e } = await db.rpc('send_message', {
          p_device: s.device_id, p_kind: 'switch', p_text: boxes.get(s.id).value.trim(),
          p_account: chosen.id, p_session: s.session_id,
        });
        if (!dlg.isConnected) return;
        if (e) {
          st.line.className = 'error';
          st.line.textContent = e.message;
          boxes.get(s.id).disabled = false;
        } else {
          st.ok = true;
          st.line.className = 'muted';
          st.line.textContent = 'Sent.';
          changed();
        }
      }
      // Failed sessions can be sent again; sent ones stay locked, and so does the account once any went.
      if (!rows.some((s) => status.get(s.id).ok)) setPicker(false);
      ready();
    });

    body.replaceChildren(picker, h('ul', { class: 'sw-sessions' }, items),
      h('p', { class: 'muted' }, 'The developer sees this in a small window and moves the session by hand.'),
      h('div', { class: 'actions' }, sendBtn));
  }
}
