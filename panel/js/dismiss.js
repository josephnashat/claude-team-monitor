// Shared ✕ dismiss button: disables on click, shows an inline role=alert error on failure,
// calls onDone() on success. Returns { btn, err }; the caller places both.
import { db } from './db.js';
import { h } from './dom.js';

export function dismissControl(rpcName, params, onDone, label = 'Dismiss') {
  const err = h('small', { class: 'error', role: 'alert', hidden: true });
  const btn = h('button', {
    type: 'button', class: 'dismiss', 'aria-label': label, title: label,
    onclick: async () => {
      btn.disabled = true;
      err.hidden = true;
      const { error } = await db.rpc(rpcName, params);
      if (error) {
        btn.disabled = false;
        err.textContent = `Could not dismiss: ${error.message}`;
        err.hidden = false;
        return;
      }
      onDone();
    },
  }, '✕');
  return { btn, err };
}
