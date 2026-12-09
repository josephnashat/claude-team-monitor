import { h } from './dom.js';

const LOAD_TIMEOUT_MS = 10000;
let stops = [];

export function withTimeout(promise, ms = LOAD_TIMEOUT_MS) {
  let t;
  const timeout = new Promise((_, reject) => {
    t = setTimeout(() => reject(new Error(`request timed out after ${ms / 1000} s`)), ms);
  });
  return Promise.race([promise, timeout]).finally(() => clearTimeout(t));
}

// Register cleanup to run when the router leaves the page.
export function onStop(fn) { stops.push(fn); }

export function stopPage() {
  const fns = stops;
  stops = [];
  for (const fn of fns) fn();
}

// Runs load(); shows Loading..., then draw(data), or an error with Retry. Returns reload().
export function mountPage(main, load, draw) {
  stopPage();
  let alive = true;
  onStop(() => { alive = false; });
  async function go() {
    if (!alive) return; // the page was left: never touch main for it again
    main.replaceChildren(h('p', { class: 'muted' }, 'Loading...'));
    try {
      const d = await withTimeout(load());
      if (alive) draw(d);
    } catch (e) {
      if (alive) {
        main.replaceChildren(h('div', { class: 'load-error' },
          h('p', { class: 'error', role: 'alert' }, `Could not load data: ${e.message}`),
          h('button', { type: 'button', onclick: go }, 'Retry')));
      }
    }
  }
  go();
  return go;
}

export function check(...results) {
  for (const r of results) if (r.error) throw r.error;
}

export const fmtDate = (ts) => (ts ? new Date(ts).toLocaleString('en-GB', {
  day: '2-digit', month: 'short', hour: '2-digit', minute: '2-digit', hour12: false,
}) : '-');

export function fmtDuration(from, to) {
  const m = Math.max(0, Math.round((new Date(to) - new Date(from)) / 60000));
  return m < 60 ? `${m} min` : `${Math.floor(m / 60)} h ${String(m % 60).padStart(2, '0')} min`;
}
