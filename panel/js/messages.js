// Messages to developers: the Messages page, the one-PC message dialog and the "Ask developer to switch" dialog.
// All text from messages and replies is shown with h() (text nodes), never as HTML.
import { db } from './db.js';
import { h } from './dom.js';
import {
  MESSAGE_MAX, messageState, messageStateText, messageOpen, messageBlockReason, messageTextError,
  switchMessageText, pickedHistory,
} from './logic.js';
import { mountPage, check, fmtDate, onStop } from './page.js';

const THREAD_DAYS = 30;
const MESSAGE_LIMIT = 500;
const NOTE_LIMIT = 200;
const BADGE_CLASS = {
  sent: 'msg-open', seen: 'msg-open', replied: 'msg-wait', done: 'msg-done', cancelled: 'msg-off', expired: 'msg-off',
};
const KIND_TEXT = { task: 'Task', note: 'Note', switch: 'Switch account', notify: 'From a PC' };

const errorLine = (e) => h('p', { class: 'error', role: 'alert' }, e?.message || String(e));

// "Send to": PC + Telegram, PC only or Telegram only. The choice stays while the dashboard is open.
function deliverPicker() {
  const btns = Object.entries(DELIVER_TEXT).map(([v, label]) => h('button', {
    type: 'button', class: 'chip', 'aria-pressed': String(deliver === v), 'data-v': v,
    onclick: () => { deliver = v; btns.forEach((b) => b.setAttribute('aria-pressed', String(b.dataset.v === deliver))); } }, label));
  const el = h('div', { style: 'display:grid;gap:.3rem' },
    h('div', { class: 'chips', role: 'group', 'aria-label': 'Send to' },
      h('span', { class: 'muted', style: 'align-self:center' }, 'Send to'), ...btns),
    h('small', { class: 'muted' }, 'Telegram is the chat linked to that PC (PCs page). With Telegram only, nothing pops up on the PC.'));
  return { btns, el };
}

// Text box with a live count and a Send button. send(kind, text) must throw on failure.
// onSent() runs after a successful send.
function sendBox({ send, onSent, initialText = '' }) {
  const { el: deliverEl } = deliverPicker();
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
    deliverEl,
    h('label', null, h('span', null, 'Message'), text), count,
    h('div', { class: 'actions' }, btn), error);
}

const sendMessage = (args) => async (kind, text) => {
  const { error } = await db.rpc('send_message', {
    p_device: args.deviceId, p_kind: kind, p_text: text, p_deliver: deliver,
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


function bubble(t, devName, onChange, names) {
  const when = fmtDate(t.at);
  const from = t.item.from_device_id && t.item.device_id ? names.get(t.item.from_device_id) || 'A PC' : null;
  if (t.who === 'joe' && from) {
    // Sent by one PC to another with /notify-<pc>, or a reply coming back to the sending PC.
    const m = t.item;
    const state = messageState(m);
    return h('li', { class: 'bubble' },
      h('div', { class: 'head' }, h('strong', null, `${from} to ${devName}`), h('small', null, when),
        m.kind === 'note' ? null : h('span', { class: `badge ${BADGE_CLASS[state]}` }, messageStateText(state))),
      h('div', { class: 'pr-text' }, m.text));
  }
  if (t.who === 'joe') {
    const m = t.item;
    const state = messageState(m);
    return h('li', { class: 'bubble you' },
      h('div', { class: 'head' }, h('strong', null, `You to ${devName}`), h('small', null, when),
        h('span', { class: `badge ${BADGE_CLASS[state]}` }, messageStateText(state)),
        m.deliver && m.deliver !== 'both' ? h('span', { class: 'badge' }, DELIVER_TEXT[m.deliver]) : null,
        messageOpen(m) ? cancelButton(m, onChange) : null),
      h('div', { class: 'pr-text' }, m.text));
  }
  const isReply = t.item.replied_at && t.at === t.item.replied_at;
  return h('li', { class: 'bubble' },
    h('div', { class: 'head' }, h('strong', null, isReply ? `${devName} replied` : `Note from ${devName}`), h('small', null, when)),
    h('div', { class: 'pr-text' }, isReply ? t.item.reply : t.item.text));
}

// Remembers the ticked PCs while the dashboard is open (survives Refresh and coming back to the page).
let picked = null;
// Unsent text and the last send result also survive the redraw that follows a send.
let draft = '';
let notice = null;
let appliedWant = null;
// Where messages go: the PC's window and its Telegram chat, the window only, or Telegram only.
let deliver = 'both';
const DELIVER_TEXT = { both: 'PC + Telegram', pc: 'PC only', telegram: 'Telegram only' };

function composeCard(devices, onSent) {
  const usable = devices.filter((d) => !messageBlockReason(d));
  const blocked = devices.filter((d) => messageBlockReason(d));
  const usableIds = new Set(usable.map((d) => d.id));
  for (const id of [...picked]) if (!usableIds.has(id)) picked.delete(id);
  const chips = new Map();
  let onPick = () => {};
  const all = h('button', { type: 'button', class: 'chip', onclick: () => {
    const on = picked.size !== usable.length;
    picked.clear();
    if (on) usable.forEach((d) => picked.add(d.id));
    refreshPicks();
  } }, 'All');
  for (const d of devices) {
    const reason = messageBlockReason(d);
    chips.set(d.id, h('button', { type: 'button', class: 'chip', disabled: !!reason, title: reason || null, onclick: () => {
      if (picked.has(d.id)) picked.delete(d.id); else picked.add(d.id);
      refreshPicks();
    } }, d.name));
  }
  const legend = h('legend', { style: 'padding:0;font-weight:700' });
  const { btns: deliverBtns, el: deliverEl } = deliverPicker();
  const kind = h('select', { 'aria-label': 'Kind' }, h('option', { value: 'task' }, 'Task'), h('option', { value: 'note' }, 'Note'));
  const text = h('textarea', { rows: 4, class: 'pr-input', 'aria-label': 'Message', placeholder: 'Write your message' });
  const count = h('small', { class: 'muted grow', 'aria-live': 'polite' });
  const btn = h('button', { type: 'button', class: 'primary' });
  const result = h('p', { class: notice?.cls || 'muted', role: 'status', style: 'margin:0' }, notice?.text || '');
  notice = null;
  text.value = draft;
  let sending = false;
  function update() {
    count.textContent = `${text.value.length} / ${MESSAGE_MAX}`;
    btn.textContent = sending ? 'Sending...' : picked.size === 1 ? 'Send to 1 PC' : `Send to ${picked.size} PCs`;
    btn.disabled = sending || picked.size === 0 || messageTextError(text.value) !== null;
    for (const c of [all, kind, ...deliverBtns, ...chips.values()]) if (!c.title) c.disabled = sending;
  }
  function refreshPicks() {
    all.setAttribute('aria-pressed', String(usable.length > 0 && picked.size === usable.length));
    for (const [id, c] of chips) c.setAttribute('aria-pressed', String(picked.has(id)));
    legend.textContent = `To (${picked.size} picked)`;
    update();
    onPick();
  }
  text.addEventListener('input', () => { draft = text.value; update(); });
  btn.addEventListener('click', async () => {
    if (sending) return;
    const targets = usable.filter((d) => picked.has(d.id));
    const body = text.value.trim();
    sending = true;
    text.disabled = true;
    update();
    const failed = [];
    for (const d of targets) {
      let error;
      try {
        ({ error } = await db.rpc('send_message', { p_device: d.id, p_kind: kind.value, p_text: body, p_account: null, p_session: null, p_deliver: deliver }));
      } catch (e) { error = e; }
      if (error) failed.push({ d, why: error.message || String(error) });
      else picked.delete(d.id); // sent: un-pick, so sending again only goes to the PCs that failed
    }
    sending = false;
    text.disabled = false;
    const failText = failed.map((f) => `${f.d.name} (${f.why})`).join(', ');
    if (failed.length === targets.length) {
      targets.forEach((d) => picked.add(d.id));
      result.className = 'error';
      result.textContent = `Not sent: ${failText}`;
      refreshPicks();
      return;
    }
    if (failed.length === 0) {
      targets.forEach((d) => picked.add(d.id)); // keep the same picks for the next message
      draft = '';
      notice = { cls: 'muted', text: `Sent to ${targets.map((d) => d.name).join(', ')}.` };
    } else {
      draft = body; // keep the text; only the failed PCs stay picked
      notice = { cls: 'error', text: `Sent to ${targets.length - failed.length} of ${targets.length}. Not sent: ${failText}. Press Send to try those again.` };
    }
    onSent();
  });
  const el = h('section', { class: 'card msg-compose', 'aria-label': 'New message' },
    h('fieldset', { style: 'border:0;margin:0;padding:0;display:grid;gap:.6rem;min-width:0' }, legend,
      h('div', { class: 'chips' }, all, ...chips.values()),
      blocked.length ? h('small', null, blocked.map((d) => `${d.name}: ${messageBlockReason(d).toLowerCase()}`).join('. ') + '.') : null),
    deliverEl,
    h('label', null, h('span', null, 'Message'), text),
    h('div', { class: 'compose-foot' }, count, kind, btn),
    result);
  return { el, setOnPick: (fn) => { onPick = fn; refreshPicks(); } };
}

export function renderMessages(main, _name, route) {
  const want = route?.params?.get('pc');
  const reload = mountPage(main, loadPage, (d) => {
    if (want && want !== appliedWant) {
      appliedWant = want; // #messages?pc=<id> picks that PC once, not on every refresh
      picked = new Set([want]);
    } else if (picked === null) {
      picked = new Set(d.devices.filter((x) => !messageBlockReason(x)).map((x) => x.id));
    }
    if (!want) appliedWant = null;
    const names = new Map(d.devices.map((x) => [x.id, x.name]));
    const history = h('ul', { class: 'thread' });
    const drawHistory = () => {
      // A reply between two picked PCs shows once (as "X replied"), not again as a note to the sender.
      const items = pickedHistory(d.messages, d.notes, picked)
        .filter((t) => !(t.who === 'joe' && t.item.kind === 'note' && t.item.from_device_id && picked.has(t.item.from_device_id)));
      history.replaceChildren(...(items.length ? items.map((t) => bubble(t, names.get(t.deviceId) || 'PC', reload, names))
        : [h('li', { class: 'empty' }, picked.size ? `Nothing in the last ${THREAD_DAYS} days for the PCs you picked.` : 'Pick one or more PCs above to see their messages.')]));
    };
    const compose = composeCard(d.devices, reload);
    main.replaceChildren(
      h('div', { class: 'page-head' }, h('h1', { class: 'grow' }, 'Messages'),
        h('button', { type: 'button', class: 'ghost', onclick: reload }, 'Refresh')),
      h('p', { class: 'lede' }, 'A developer sees your message in a small window on their PC. Messages never use any Claude usage.'),
      d.devices.length === 0 ? h('p', { class: 'empty' }, 'No PCs yet. Add one in Setup.') : compose.el,
      h('h2', null, `Last ${THREAD_DAYS} days`, h('small', { style: 'display:inline;font-weight:400;font-family:var(--text)' }, 'for the PCs you picked')),
      history);
    compose.setOnPick(drawHistory);
  });
}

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
