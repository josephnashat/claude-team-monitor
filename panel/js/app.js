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

function route() {
  const name = location.hash.slice(1) || 'overview';
  stopOverview();
  stopPage();
  const view = ACCOUNT_RE.test(name) ? renderAccount : routes[name];
  document.querySelectorAll('#nav a').forEach((a) => {
    a.toggleAttribute('aria-current', a.dataset.route === name);
  });
  if (!view) { location.hash = '#overview'; return; }
  view(main, name);
}

async function start() {
  await ensureAdmin(document.getElementById('auth'));
  const { data: { user } } = await db.auth.getUser();
  document.getElementById('who').textContent = user?.email || '';
  document.getElementById('signout').addEventListener('click', signOut);
  db.auth.onAuthStateChange((event) => { if (event === 'SIGNED_OUT') location.reload(); });
  document.getElementById('top').hidden = false;
  main.hidden = false;
  window.addEventListener('hashchange', route);
  route();
}

start();
