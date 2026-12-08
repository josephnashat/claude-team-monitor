import { db } from './db.js';
import { ensureAdmin, signOut } from './auth.js';
import { h } from './dom.js';
import { renderOverview, stopOverview } from './overview.js';

const main = document.getElementById('main');

function placeholder(title) {
  return (el) => el.replaceChildren(h('h1', null, title), h('p', { class: 'muted' }, 'Not available yet.'));
}

const ACCOUNT_RE = /^account-[0-9a-f-]{36}$/i;
const routes = {
  overview: renderOverview,
  demand: placeholder('Demand'),
  setup: placeholder('Setup'),
};

function route() {
  const name = location.hash.slice(1) || 'overview';
  stopOverview();
  const view = ACCOUNT_RE.test(name) ? placeholder('Account') : routes[name];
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
