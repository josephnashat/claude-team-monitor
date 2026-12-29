// Preview-only stand-in for panel/js/db.js: sample data, no network. Used by tools/preview/index.html
// through an import map so the real page modules render without signing in. Never deployed.
const NOW = Date.now();
const iso = (minFromNow) => new Date(NOW + minFromNow * 60000).toISOString();
const id = (n) => `00000000-0000-4000-8000-${String(n).padStart(12, '0')}`;

const PCS = ['Hany', 'Issac', 'joe', 'joe2', 'Magdy', 'Osama', 'Sameh', 'Walid'];
const devices = PCS.map((name, i) => ({
  id: id(100 + i), name, reporter_version: '1.3.3', revoked_at: null, telegram_chat_id: ['joe', 'joe2'].includes(name) ? '1' : null,
  last_seen_at: iso(name === 'joe2' ? -720 : -(i + 1)), last_poll_at: iso(name === 'joe2' ? -720 : -1),
  warn_no_limits: false, created_at: iso(-20000),
}));
const dev = (name) => devices.find((d) => d.name === name).id;

const ACC = [
  ['Main A', 'main', 'in_use', 'Hany', 72, 41, 98, 98 * 60 / 2, 'checkout-api'],
  ['Main B', 'main', 'in_use', 'Osama', 91, 88, 33, 26 * 60, 'mobile-app'],
  ['Main C', 'main', 'in_use', 'joe', 34, 12, 248, 4 * 24 * 60, 'team-monitor'],
  ['Backup 1', 'backup', 'in_use', 'Magdy', 18, 55, 168, 3 * 24 * 60, 'reports'],
  ['Backup 2', 'backup', 'free', null, 6, null, null, 2 * 24 * 60, null],
  ['Backup 4', 'backup', 'free', null, 33, 100, 51, 2 * 24 * 60, null],
  ['Backup 3', 'backup', 'possibly_free', 'Sameh', 49, 22, 143, 6 * 24 * 60, 'billing'],
];
const accounts = ACC.map(([label, kind, state, pc, , , , , project], i) => ({
  id: id(i + 1), label, kind, state, owner: null, state_since: iso(-40 - i * 30),
  current_device_id: pc ? dev(pc) : null, current_project: project,
}));
const account_status = ACC.map(([, , , , w, s, sMin, wMin], i) => ({
  account_id: id(i + 1), seven_day_pct: w, five_hour_pct: s, reported_at: iso(-2),
  seven_day_resets_at: iso(wMin), five_hour_resets_at: sMin == null ? null : iso(sMin),
}));
const TITLES = { Hany: 'Fix rounding in invoice totals', Osama: 'Offline mode for the cart', joe: 'Messages page redesign', Magdy: 'Monthly sales export', Sameh: 'Billing report cleanup' };
const sessions = ACC.filter((a) => a[3] && a[2] !== 'possibly_free').map(([, , , pc, , , , , project], i) => ({
  id: 500 + i, session_id: `s-${i}`, account_id: id(ACC.findIndex((a) => a[3] === pc) + 1), device_id: dev(pc),
  title: TITLES[pc], project, state: pc === 'Magdy' ? 'waiting' : 'working', computer: pc, win_user: null,
  started_at: iso(-90 - i * 20), last_seen_at: iso(-1), last_activity_at: iso(pc === 'Magdy' ? -25 : -1),
}));
const limit_samples = [];
for (const [i, a] of ACC.entries()) for (let k = 0; k < 6; k++) {
  limit_samples.push({ account_id: id(i + 1), at: iso(-300 + k * 60), seven_day_pct: Math.max(0, a[4] - (5 - k) * (a[4] > 80 ? 3 : 1)), five_hour_pct: a[5] });
}
const messages = [
  { id: 20, device_id: dev('Hany'), from_device_id: dev('Osama'), kind: 'notify', text: 'Payment API is deployed to staging, please test the checkout.', created_at: iso(-50), seen_at: iso(-48), replied_at: iso(-45), reply: 'Testing now' },
  { id: 21, device_id: dev('Osama'), from_device_id: dev('Hany'), kind: 'note', text: 'Testing now', created_at: iso(-45) },
  { id: 1, device_id: dev('Hany'), kind: 'task', text: 'Can you check the invoice rounding today?', created_at: iso(-230), seen_at: iso(-228), replied_at: iso(-227), reply: 'On it' },
  { id: 2, device_id: dev('Magdy'), kind: 'task', text: 'Standup moves to 11:00 tomorrow.', created_at: iso(-1500), seen_at: iso(-1490) },
  { id: 3, device_id: dev('Osama'), kind: 'task', text: 'Standup moves to 11:00 tomorrow.', created_at: iso(-1500), seen_at: iso(-1480), done_at: iso(-1470) },
  { id: 4, device_id: dev('Sameh'), kind: 'task', text: 'Please update the reporter when you can.', created_at: iso(-1400) },
];
const notifications = [
  { id: 11, device_id: dev('Osama'), text: 'Build done, the payment tests pass.', condition: 'when the build passes', project: 'mobile-app', created_at: iso(-10), dismissed_at: null },
  { id: 12, device_id: dev('Magdy'), text: 'Switched to Backup 1 after the 5-hour limit.', created_at: iso(-60), dismissed_at: null },
];
const settings = { id: 1, idle_alert_hours: 3, weekly_alert_pct: 80, timeout_hours: 24, retention_days: 90, quiet_device_days: 7, min_reporter_version: '1.0.0', summary_dow: 0, summary_hour: 20, summary_tz: 'Africa/Cairo', telegram_chat_id: '1' };
const TABLES = {
  accounts, account_status, sessions, devices, limit_samples, messages, notifications,
  settings: [settings], warning_dismissals: [], reporter_release: [{ id: 1, version: '1.3.3', sha256: '49028fe58cf1c70128b9552d5192c1424dd718420ab0460bd85ec81867d12bcb', published_at: iso(-1200) }],
  device_logins: [], assignment_log: [], limit_events: [],
};

const days = (n, f) => Array.from({ length: n }, (_, i) => f(new Date(NOW - (n - 1 - i) * 86400000).toISOString().slice(0, 10), i));
const RPC = {
  create_link_code: () => '482913',
  create_install_code: () => 'K7Q-29F-XM4',
  create_device: () => 'cam_preview',
  rename_device: () => null,
  unlink_telegram: () => null,
  overview_samples: () => limit_samples.reduce((o, r) => ((o[r.account_id] ||= []).push([Math.floor(Date.parse(r.at) / 1000), r.seven_day_pct]), o), {}),
  next_backup: () => [{ label: 'Backup 2', reason: 'free, lowest weekly use' }],
  overview_insights: () => ({
    tz: 'Africa/Cairo', limits_week: 3, limits_prev_week: 5, tokens_week: 18400000, cost_week: 61.2,
    today: ACC.slice(0, 4).map(([label, kind], i) => ({ label, kind, slots: Array.from({ length: 10 + i * 4 }, (_, k) => 32 + k + i) })),
    tokens_daily: days(14, (day, i) => ({ day, main: 600000 + (i % 5) * 220000, backup: (i % 3) * 150000 })),
    projects: [{ project: 'checkout-api', hours: 21, tokens: 5200000 }, { project: 'mobile-app', hours: 17, tokens: 4100000 }, { project: 'team-monitor', hours: 9, tokens: 1900000 }],
    backups: [{ label: 'Backup 1', hours: 6 }, { label: 'Backup 2', hours: 0 }, { label: 'Backup 3', hours: 3.5 }],
  }),
  pc_health: () => ({ latest: '1.3.3', devices: devices.map((d) => ({ ...d, outdated: false, open_messages: d.name === 'Sameh' ? 1 : 0, signed_in: [], problems: d.name === 'joe2' ? [{ at: iso(-700), text: 'Background check stopped' }] : [] })) }),
  usage_summary: ({ p_days: n = 7 } = {}) => ({
    tz: 'Africa/Cairo',
    accounts: ACC.map(([label, kind], i) => ({ label, kind, hours: [21, 17, 9, 6, 0, 3.5][i] * n / 7, tokens: 3000000 * (6 - i), limit_hits: i === 1 ? 2 : 0 })),
    devices: PCS.map((name, i) => ({ name, hours: (8 - i) * 2.2 * n / 7, tokens: 900000 * (8 - i), limit_hits: name === 'Osama' ? 2 : 0 })),
    daily: days(n, (day, i) => [{ day, kind: 'main', hours: 6 + (i % 4) * 2 }, { day, kind: 'backup', hours: i % 3 }]).flat(),
  }),
  demand_summary: () => [7, 30].flatMap((d) => [
    ...PCS.slice(0, 5).map((key, i) => ({ days: d, kind: 'device', key, n: Math.round((5 - i) * (d / 7)) })),
    ...ACC.slice(0, 3).map(([key], i) => ({ days: d, kind: 'account', key, n: Math.round((3 - i) * 2 * (d / 7)) })),
    ...[0, 1, 2, 3].map((w) => ({ days: d, kind: 'week', key: new Date(NOW - w * 7 * 86400000).toISOString().slice(0, 10), n: 4 + w })),
  ]),
  db_usage: () => ({ db_bytes: 31000000, limit_bytes: 500000000 }),
};

class Query {
  constructor(table) { this.rows = (TABLES[table] || []).slice(); this.single = false; }
  select() { return this; }
  eq(k, v) { this.rows = this.rows.filter((r) => r[k] === v); return this; }
  neq(k, v) { this.rows = this.rows.filter((r) => r[k] !== v); return this; }
  is(k, v) { this.rows = this.rows.filter((r) => (r[k] ?? null) === v); return this; }
  in(k, vs) { this.rows = this.rows.filter((r) => vs.includes(r[k])); return this; }
  gte(k, v) { this.rows = this.rows.filter((r) => r[k] == null || r[k] >= v); return this; }
  order(k, o = {}) { const dir = o.ascending === false ? -1 : 1; this.rows.sort((a, b) => (a[k] > b[k] ? dir : a[k] < b[k] ? -dir : 0)); return this; }
  limit(n) { this.rows = this.rows.slice(0, n); return this; }
  maybeSingle() { this.single = true; return this; }
  insert() { return this; }
  update() { return this; }
  then(ok, bad) { return Promise.resolve({ data: this.single ? this.rows[0] || null : this.rows, error: null }).then(ok, bad); }
}

const channel = { on() { return channel; }, subscribe() { return channel; } };
export const db = {
  from: (t) => new Query(t),
  rpc: async (name, args) => ({ data: RPC[name] ? RPC[name](args) : null, error: null }),
  channel: () => channel,
  removeChannel() {},
  auth: {
    getUser: async () => ({ data: { user: { email: 'owner@example.com' } } }),
    onAuthStateChange() {},
    signOut: async () => {},
  },
};
