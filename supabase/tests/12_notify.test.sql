begin;
create extension if not exists pgtap;
\ir support/helpers.inc

select plan(26);

select tests.make_admin() as admin_id \gset
select tests.make_account('Main 1', 'Main1@Example.test', 'main') as acct \gset

select tests.as_user(:'admin_id', 'aal2');
select create_device('pc-1') as tok \gset
select create_device('pc-2') as tok2 \gset
select create_device('pc-3') as tok3 \gset
reset role;

select tests.as_anon();
select is(notify(:'tok', jsonb_build_object('account', jsonb_build_object('email', 'main1@example.test'),
  'project', 'proj', 'text', '  Tests are green  ', 'condition', 'tests pass')), 'ok', 'notify_ok_queues_alert: ok');
reset role;
select is((select message from alerts where key = 'notify:' || (select min(id) from notifications)),
  E'\U0001F4E3 pc-1 \u00b7 Main 1 (proj): Tests are green\nCondition met: tests pass',
  'notify_ok_queues_alert: exact message with condition');
select is((select account_id from notifications where text = 'Tests are green'), :'acct'::uuid,
  'notify_ok_queues_alert: account resolved, text trimmed');

select tests.as_anon();
select is(notify(:'tok', jsonb_build_object('account', jsonb_build_object('email', 'main1@example.test'),
  'text', 'Done', 'condition', '   ')), 'ok', 'notify_no_condition: ok (blank condition ignored)');
reset role;
select is((select message from alerts where key = 'notify:' || (select max(id) from notifications)),
  E'\U0001F4E3 pc-1 \u00b7 Main 1 (no project): Done',
  'notify_no_condition: exact message without condition');

select tests.as_anon();
select is(notify('cam_nope', jsonb_build_object('text', 'x')), 'bad_token', 'notify_bad_token');
reset role;

select tests.as_user(:'admin_id', 'aal2');
select create_device('pc-rev') as tokrev \gset
select revoke_device((select id from devices where name = 'pc-rev'));
reset role;
select tests.as_anon();
select is(notify(:'tokrev', jsonb_build_object('text', 'x')), 'bad_token', 'notify_revoked_token');

select is(notify(:'tok', jsonb_build_object('text', '   ')), 'bad_payload', 'notify_blank_text');
select is(notify(:'tok', jsonb_build_object('text', E' \n\t\r\n ')), 'bad_payload', 'notify_blank_text: newlines and tabs only');
select is(notify(:'tok', jsonb_build_object('text', 'x', 'condition', E'\n\t ')), 'ok', 'notify_blank_condition_ws: ok');
reset role;
select ok((select condition is null from notifications where id = (select max(id) from notifications)),
  'notify_blank_condition_ws: whitespace-only condition stored as null');
select tests.as_anon();
select is(notify(:'tok', jsonb_build_object('text', 5)), 'bad_payload', 'notify_text_not_string');
select is(notify(:'tok', '[1,2]'::jsonb), 'bad_payload', 'notify_payload_not_object');

select is(notify(:'tok2', jsonb_build_object('text', repeat('a', 600))), 'ok', 'notify_truncates: ok');
reset role;
select is((select length(text) from notifications where device_id = (select id from devices where name = 'pc-2')),
  500, 'notify_truncates: stored as 500');

select tests.as_anon();
select is((select count(*) from generate_series(1, 20) g
  where notify(:'tok3', jsonb_build_object('text', 'n' || g)) = 'ok'), 20::bigint, 'notify_rate_limit: first 20 ok');
select is(notify(:'tok3', jsonb_build_object('text', 'one too many')), 'rate_limited', 'notify_rate_limit: 21st refused');

select is(notify(:'tok', jsonb_build_object('account', jsonb_build_object('email', 'ghost@example.test'),
  'text', 'Hello')), 'ok', 'notify_unknown_account_ok');
reset role;
select ok((select account_id is null from notifications where text = 'Hello'),
  'notify_unknown_account_ok: account_id null');

select tests.as_anon();
select is((select count(*) from notifications), 0::bigint, 'notifications_admin_read_only: anon sees 0');
select tests.as_user(:'admin_id', 'aal1');
select is((select count(*) from notifications), 0::bigint, 'notifications_admin_read_only: aal1 admin sees 0');
select tests.as_user(:'admin_id', 'aal2');
select ok((select count(*) from notifications) > 0, 'notifications_admin_read_only: aal2 admin sees rows');

select dismiss_notification((select min(id) from notifications));
select ok((select dismissed_at is not null from notifications where id = (select min(id) from notifications)),
  'dismiss_notification_admin_only: admin dismisses');
reset role;
select tests.as_user(:'admin_id', 'aal1');
select throws_ok($$select dismiss_notification(1)$$, '42501', null, 'dismiss_notification_admin_only: aal1 refused');
select tests.as_anon();
select throws_ok($$select dismiss_notification(1)$$, '42501', null, 'dismiss_notification_admin_only: anon refused');
reset role;
select is((select roles::text from pg_policies where tablename = 'notifications' and policyname = 'notifications_admin_select'),
  '{authenticated}', 'notifications_policy_authenticated_only: policy is for authenticated');

select * from finish();
rollback;
