import { db } from './db.js';
import { ensureAdmin, signOut } from './auth.js';
import { h } from './dom.js';
import { renderOverview, stopOverview } from './overview.js';
import { renderAccount } from './account.js';
import { renderDemand } from './demand.js';
import { renderMessages } from './messages.js';
import { renderUsage } from './usage.js';
import { renderPcs } from './pcs.js';
import { renderSetup } from './setup.js';
import { renderHelp } from './help.js';
import { stopPage } from './page.js';
import { parseRoute, updateAction } from './logic.js';
import { BUILD } from './build.js';

const main = document.getElementById('main');

const ACCOUNT_RE = /^account-[0-9a-f-]{36}$/i;
const routes = {
  overview: renderOverview,
  demand: renderDemand,
  usage: renderUsage,
  pcs: renderPcs,
  messages: renderMessages,
  setup: renderSetup,
  help: renderHelp,
};

const MORE = new Set(['demand', 'setup', 'help']);

function route() {
  const r = parseRoute(location.hash);
  stopOverview();
  stopPage();
  const view = ACCOUNT_RE.test(r.name) ? renderAccount : routes[r.page];
  document.querySelectorAll('#nav a, #tabbar a').forEach((a) => {
    a.toggleAttribute('aria-current', a.dataset.route === r.page);
  });
  const more = document.getElementById('more');
  more.open = false;
  more.classList.toggle('on', MORE.has(r.page));
  if (!view) { location.hash = '#overview'; return; }
  window.scrollTo(0, 0);
  view(main, r.name, r);
}

async function start() {
  await ensureAdmin(document.getElementById('auth'));
  const { data: { user } } = await db.auth.getUser();
  document.getElementById('who').textContent = user?.email || '';
  document.getElementById('signout').addEventListener('click', signOut);
  document.getElementById('signout2').addEventListener('click', signOut);
  db.auth.onAuthStateChange((event) => { if (event === 'SIGNED_OUT') location.reload(); });
  document.getElementById('top').hidden = false;
  document.getElementById('tabbar').hidden = false;
  main.hidden = false;
  window.addEventListener('hashchange', route);
  route();
}

// After a dashboard update, load the new files: a small version.json is checked every 5 minutes
// while the tab is visible and when it becomes visible again. The page reloads by itself unless
// something is being typed; then a bar offers Reload, so no typed text is lost.
function watchForUpdates() {
  if (BUILD.startsWith('__')) return;
  let bar = null;
  const typing = () => [...document.querySelectorAll('textarea, input:not([type=checkbox]):not([type=radio]):not([type=hidden])')]
    .some((e) => e.value !== e.defaultValue);
  const check = async () => {
    if (document.hidden) return;
    let remote = null;
    try {
      const r = await fetch(`version.json?t=${Date.now()}`, { cache: 'no-store' });
      if (r.ok) remote = (await r.json()).v;
    } catch { return; }
    let tried = null;
    try { tried = sessionStorage.getItem('reloadedFor'); } catch { /* storage off */ }
    const act = updateAction(BUILD, remote, tried, typing());
    if (act === 'reload') {
      try { sessionStorage.setItem('reloadedFor', remote); } catch { /* storage off */ }
      location.reload();
    } else if (act === 'banner' && !bar) {
      bar = h('div', { class: 'update-bar', role: 'status' },
        h('span', null, 'A new version of the dashboard is ready.'),
        h('button', { type: 'button', class: 'primary', onclick: () => location.reload() }, 'Reload'));
      document.body.append(bar);
    }
  };
  setInterval(check, 5 * 60000);
  document.addEventListener('visibilitychange', () => { if (!document.hidden) check(); });
}

watchForUpdates();
start();
