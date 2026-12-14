// Preview-only stand-in for panel/js/auth.js: always signed in, except #signin shows a copy of the sign-in card.
import { h } from '/panel/js/dom.js';
export async function ensureAdmin(root) {
  if (location.hash !== '#signin') { root.replaceChildren(); return; }
  const row = (label, attrs) => h('label', null, h('span', null, label), h('input', attrs));
  root.replaceChildren(h('section', { class: 'auth-card' }, h('h1', null, 'Sign in'),
    h('form', null, row('Email', { type: 'email' }), row('Password', { type: 'password' }), h('button', { type: 'submit' }, 'Sign in'))));
  await new Promise(() => {});
}
export async function signOut() {}
