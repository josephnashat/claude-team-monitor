// Developer notifications (/notify-joe) shown above the insight cards. DOM only via h().
import { h } from './dom.js';
import { ago, notificationItems } from './logic.js';
import { dismissControl } from './dismiss.js';

export function renderNotifications(list, devices, accounts, now, onDismiss) {
  const items = notificationItems(list, devices, accounts);
  if (!items.length) return null;
  return h('section', { class: 'notifications', 'aria-label': 'Notifications' },
    h('h2', null, 'Notifications', h('span', { class: 'count' }, items.length)),
    items.map((n) => {
      const { btn, err } = dismissControl('dismiss_notification', { p_id: n.id }, onDismiss, 'Dismiss notification');
      return h('div', { class: 'banner notice', role: 'status' },
        h('span', null,
          h('small', { class: 'muted' }, [ago(n.createdAt, now), n.who, n.project].filter(Boolean).join(' · ')),
          h('span', { class: 'note-text' }, n.text),
          n.condition ? h('small', { class: 'muted' }, `Condition: ${n.condition}`) : null,
          err),
        btn);
    }));
}
