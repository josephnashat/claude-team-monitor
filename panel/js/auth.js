import { db } from './db.js';
import { h } from './dom.js';

export async function signOut() {
  await db.auth.signOut();
  location.reload();
}

function card(root, title, ...body) {
  root.replaceChildren(h('section', { class: 'auth-card' }, h('h1', null, title), ...body));
}

function field(label, attrs) {
  const input = h('input', { required: true, ...attrs });
  return { input, row: h('label', null, h('span', null, label), input) };
}

// Shows a form; resolves with whatever `submit` resolves with, retrying on thrown errors.
function form(root, title, intro, fields, button, submit, extra) {
  return new Promise((resolve) => {
    const err = h('p', { class: 'error', role: 'alert' });
    const btn = h('button', { type: 'submit' }, button);
    const f = h('form', { autocomplete: 'on' }, ...fields.map((x) => x.row), err, btn);
    f.addEventListener('submit', async (e) => {
      e.preventDefault();
      btn.disabled = true;
      err.textContent = '';
      try {
        resolve(await submit());
      } catch (ex) {
        err.textContent = ex.message || 'Something went wrong';
        btn.disabled = false;
      }
    });
    card(root, title, intro && h('p', { class: 'muted' }, intro), ...(extra || []), f,
      h('button', { type: 'button', class: 'link', onclick: signOut }, 'Sign out'));
    fields[0].input.focus();
  });
}

async function passwordStep(root) {
  const email = field('Email', { type: 'email', autocomplete: 'username' });
  const password = field('Password', { type: 'password', autocomplete: 'current-password' });
  await form(root, 'Sign in', null, [email, password], 'Continue', async () => {
    const { error } = await db.auth.signInWithPassword({
      email: email.input.value.trim(), password: password.input.value,
    });
    if (error) throw error;
  });
}

const codeField = () => field('6-digit code', {
  type: 'text', inputmode: 'numeric', pattern: '[0-9]{6}', maxlength: 6, autocomplete: 'one-time-code',
});

async function challengeVerify(factorId, code) {
  const { data: ch, error: e1 } = await db.auth.mfa.challenge({ factorId });
  if (e1) throw e1;
  const { error: e2 } = await db.auth.mfa.verify({ factorId, challengeId: ch.id, code: code.trim() });
  if (e2) throw e2;
}

async function verifyStep(root, factorId) {
  const code = codeField();
  await form(root, 'Two-factor code', 'Enter the code from your authenticator app.',
    [code], 'Verify', () => challengeVerify(factorId, code.input.value));
}

async function enrollStep(root) {
  // Drop abandoned enrollments, otherwise a new one can be rejected.
  const { data: all } = await db.auth.mfa.listFactors();
  for (const f of all?.all || []) {
    if (f.factor_type === 'totp' && f.status === 'unverified') await db.auth.mfa.unenroll({ factorId: f.id });
  }
  const { data, error } = await db.auth.mfa.enroll({ factorType: 'totp', friendlyName: 'Admin panel' });
  if (error) {
    card(root, 'Two-factor setup failed', h('p', { class: 'error' }, error.message),
      h('button', { type: 'button', class: 'link', onclick: signOut }, 'Sign out'));
    return new Promise(() => {});
  }
  const qr = data.totp.qr_code;
  const extra = [
    qr && qr.startsWith('data:image/') ? h('img', { class: 'qr', src: qr, alt: 'TOTP QR code', width: 180, height: 180 }) : null,
    h('p', { class: 'muted' }, 'Or enter this key manually:'),
    h('code', { class: 'secret' }, data.totp.secret),
  ];
  const code = codeField();
  await form(root, 'Set up two-factor sign-in',
    'Scan the QR code with an authenticator app, then enter the code it shows.',
    [code], 'Verify and continue', () => challengeVerify(data.id, code.input.value), extra);
}

// Resolves once the user is signed in at assurance level aal2.
export async function ensureAdmin(root) {
  for (;;) {
    const { data: { session } } = await db.auth.getSession();
    if (!session) { await passwordStep(root); continue; }
    const { data: aal } = await db.auth.mfa.getAuthenticatorAssuranceLevel();
    if (aal?.currentLevel === 'aal2') { root.replaceChildren(); return; }
    const { data: factors } = await db.auth.mfa.listFactors();
    const verified = (factors?.totp || []).find((f) => f.status === 'verified');
    if (verified) await verifyStep(root, verified.id);
    else await enrollStep(root);
  }
}
