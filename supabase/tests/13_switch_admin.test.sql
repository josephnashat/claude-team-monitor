begin;
create extension if not exists pgtap;
\ir support/helpers.inc

select plan(50);

select tests.make_admin() as admin_id \gset
select tests.make_account('Main S', 'src@example.test', 'main') as acc_s \gset
select tests.make_account('Bk A', 'a@example.test', 'backup') as acc_a \gset
select tests.make_account('Bk B', 'b@example.test', 'backup') as acc_b \gset
select tests.make_account('Bk C', 'c@example.test', 'backup') as acc_c \gset
select tests.make_account('Main D', 'd@example.test', 'main') as acc_d \gset
select tests.make_account('Main E', 'e@example.test', 'main') as acc_e \gset

select tests.as_user(:'admin_id', 'aal2');
select create_device('pc-1') as tok1 \gset
select create_device('pc-2') as tok2 \gset
select create_device('pc-old') as tok3 \gset
reset role;
select id as dev1 from devices where name = 'pc-1' \gset
select id as dev2 from devices where name = 'pc-2' \gset
select id as dev3 from devices where name = 'pc-old' \gset
update devices set reporter_version = '1.1.0' where id in (:'dev1', :'dev2');
update devices set reporter_version = '1.0.0' where id = :'dev3';

insert into sessions (session_id, account_id, device_id, title, state)
  values ('11111111-1111-1111-1111-111111111111', :'acc_s', :'dev1', 'First', 'idle') returning id as s1 \gset
insert into sessions (session_id, account_id, device_id, project, state)
  values ('22222222-2222-2222-2222-222222222222', :'acc_s', :'dev1', 'proj', 'idle') returning id as s2 \gset
insert into sessions (session_id, account_id, device_id, state, last_working_at)
  values ('33333333-3333-3333-3333-333333333333', :'acc_s', :'dev1', 'working', now()) returning id as s_work \gset
insert into sessions (session_id, account_id, device_id, state, ended_at)
  values ('44444444-4444-4444-4444-444444444444', :'acc_s', :'dev1', 'ended', now()) returning id as s_end \gset
insert into sessions (session_id, account_id, device_id, state, last_working_at)
  values ('55555555-5555-5555-5555-555555555555', :'acc_s', :'dev1', 'working', now() - interval '7 hours') returning id as s_stale \gset
insert into sessions (session_id, account_id, device_id, state)
  values ('66666666-6666-6666-6666-666666666666', :'acc_e', :'dev2', 'idle') returning id as s_dev2 \gset
insert into sessions (session_id, account_id, device_id, state)
  values ('77777777-7777-7777-7777-777777777777', :'acc_s', :'dev3', 'idle') returning id as s_old \gset

-- A: signed in on pc-1 until tomorrow; B: no login row; C: 5-hour window at 100%; D: in use on pc-2.
insert into device_logins (device_id, account_id, signed_in, ends_at, reported_at)
  values (:'dev1', :'acc_a', true, now() + interval '1 day', now());
insert into account_status (account_id, five_hour_pct, five_hour_resets_at, seven_day_pct, reported_at)
  values (:'acc_c', 100, timestamptz '2099-01-01 12:00:00+00', 40, now());
update accounts set state = 'in_use', current_device_id = :'dev2' where id = :'acc_d';

-- version_at_least
select ok(version_at_least('1.1.0', '1.1.0'), 'version_at_least: equal');
select ok(version_at_least('1.10.0', '1.9.0'), 'version_at_least: numeric parts');
select ok(not version_at_least('1.0.9', '1.1.0'), 'version_at_least: older');
select ok(version_at_least('1.1', '1.1.0'), 'version_at_least: missing part is 0');
select ok(not version_at_least(null, '1.1.0'), 'version_at_least: null is false');
select ok(not version_at_least('garbage', '1.1.0'), 'version_at_least: garbage is false');
select ok(not version_at_least('1.1.0-beta', '1.1.0'), 'version_at_least: suffix is garbage');

-- options_groups
select tests.as_user(:'admin_id', 'aal2');
select switch_options(array[:s1]::bigint[]) as opts \gset
reset role;
select is((select string_agg(e->>'label' || ':' || (e->>'group') || ':' || coalesce(e->>'reason', ''), '|' order by o)
             from jsonb_array_elements(:'opts'::jsonb->'accounts') with ordinality as t(e, o)),
  'Bk A:ready:|Bk B:sign_in:|Bk C:unavailable:at limit until 2099-01-01T12:00:00Z|Main D:unavailable:in use on pc-2|Main E:sign_in:',
  'options_groups: groups, reasons, backups first, current account left out');
select is(:'opts'::jsonb->'device', jsonb_build_object('id', :'dev1'::uuid, 'name', 'pc-1', 'capable', true),
  'options_groups: device');
select is(:'opts'::jsonb->'sessions'->0->>'account_label', 'Main S', 'options_groups: session account label');
select is(:'opts'::jsonb->'sessions'->0->>'title', 'First', 'options_groups: session title');
select is(:'opts'::jsonb->'sessions'->0->>'session_id', '11111111-1111-1111-1111-111111111111', 'options_groups: session id');
select is((select e->>'resets_at' from jsonb_array_elements(:'opts'::jsonb->'accounts') e where e->>'label' = 'Bk C'),
  '2099-01-01T12:00:00Z', 'options_groups: blocked account resets_at');
select is((select (e->>'five_hour_pct')::numeric from jsonb_array_elements(:'opts'::jsonb->'accounts') e where e->>'label' = 'Bk C'),
  100::numeric, 'options_groups: five_hour_pct');
select tests.as_user(:'admin_id', 'aal2');
select throws_ok(format('select switch_options(array[%s, %s]::bigint[])', :s1, :s_dev2), '22023',
  'sessions on different devices', 'options_groups: sessions on two devices refused');
select is((select switch_options(array[:s_old]::bigint[])->'device'->>'capable'), 'false',
  'options_groups: old reporter not capable');
reset role;

-- options_expired_login_is_sign_in
update device_logins set ends_at = now() - interval '1 day' where account_id = :'acc_a';
select tests.as_user(:'admin_id', 'aal2');
select is((select e->>'group' from jsonb_array_elements(switch_options(array[:s1]::bigint[])->'accounts') e
            where e->>'label' = 'Bk A'), 'sign_in', 'options_expired_login_is_sign_in');
reset role;
update device_logins set ends_at = now() + interval '1 day' where account_id = :'acc_a';

-- request_creates_rows
select tests.as_user(:'admin_id', 'aal2');
select request_switch(array[:s1, :s2]::bigint[], :'acc_a', 'developer') as ids \gset
reset role;
select is(cardinality(:'ids'::bigint[]), 2, 'request_creates_rows: two ids');
select is((select count(*)::int from switch_requests
            where id = any(:'ids'::bigint[]) and status = 'pending' and to_account = :'acc_a'
              and mode = 'developer' and from_account = :'acc_s' and device_id = :'dev1'
              and created_by = :'admin_id'::uuid),
  2, 'request_creates_rows: pending rows with target, mode, source and creator');
select is((select session_id from switch_requests where session_row = :s2),
  '22222222-2222-2222-2222-222222222222', 'request_creates_rows: session id copied');
select is((select count(*)::int from alerts), 0, 'request_creates_rows: no alert queued');

-- request_reserves
select tests.as_user(:'admin_id', 'aal2');
select is((select e->>'group' || ':' || (e->>'reason')
             from jsonb_array_elements(switch_options(array[:s_dev2]::bigint[])->'accounts') e where e->>'label' = 'Bk A'),
  'unavailable:being switched to pc-1', 'request_reserves: other device sees the reservation');
select is((select e->>'group'
             from jsonb_array_elements(switch_options(array[:s1]::bigint[])->'accounts') e where e->>'label' = 'Bk A'),
  'ready', 'request_reserves: same device still sees it as ready');
select throws_ok(format('select request_switch(array[%s]::bigint[], %L::uuid, ''auto'')', :s_dev2, :'acc_a'), '22023',
  'account not available', 'request_reserves: other device refused');
select throws_ok(format('select request_switch(array[%s]::bigint[], %L::uuid, ''auto'')', :s_dev2, :'acc_c'), '22023',
  'account not available', 'request_unavailable: account at limit refused');
select throws_ok(format('select request_switch(array[%s]::bigint[], %L::uuid, ''auto'')', :s1, :'acc_d'), '22023',
  'account not available', 'request_unavailable: account in use on another device refused');
select throws_ok(format('select request_switch(array[%s]::bigint[], %L::uuid, ''auto'')', :s_dev2, :'acc_e'), '22023',
  'account not available', 'request_unavailable: the session''s own account refused');

-- request_rejects_old_reporter
select throws_ok(format('select request_switch(array[%s]::bigint[], %L::uuid, ''auto'')', :s_old, :'acc_b'), '22023',
  'device not switch-capable', 'request_rejects_old_reporter');

-- request_rejects_working_and_ended
select throws_ok(format('select request_switch(array[%s]::bigint[], %L::uuid, ''auto'')', :s_work, :'acc_b'), '22023',
  'session not switchable', 'request_rejects_working_and_ended: working');
select throws_ok(format('select request_switch(array[%s]::bigint[], %L::uuid, ''auto'')', :s_end, :'acc_b'), '22023',
  'session not switchable', 'request_rejects_working_and_ended: ended');
select is(cardinality(request_switch(array[:s_stale]::bigint[], :'acc_b', 'auto')), 1,
  'request_rejects_working_and_ended: working but silent for 2 x idle hours is switchable');
select throws_ok(format('select request_switch(array[%s]::bigint[], %L::uuid, ''sideways'')', :s1, :'acc_b'), '22023',
  'bad mode', 'request_bad_mode');

-- request_replaces_pending
select request_switch(array[:s1]::bigint[], :'acc_b', 'auto') as new_ids \gset
reset role;
select is((select status from switch_requests where id = (:'ids'::bigint[])[1]), 'cancelled',
  'request_replaces_pending: old pending cancelled');
select is((select to_account || ':' || status from switch_requests where id = (:'new_ids'::bigint[])[1]),
  :'acc_b' || ':pending', 'request_replaces_pending: new pending to the new account');

-- request_busy
update switch_requests set status = 'picked_up', picked_up_at = now() where session_row = :s2 and status = 'pending';
select tests.as_user(:'admin_id', 'aal2');
select throws_ok(format('select request_switch(array[%s]::bigint[], %L::uuid, ''auto'')', :s2, :'acc_b'), '22023',
  'switch already in progress', 'request_busy');

-- cancel_switch
select cancel_switch((:'new_ids'::bigint[])[1]);
select cancel_switch((select id from switch_requests where session_row = :s2 and status = 'picked_up'));
reset role;
select is((select status from switch_requests where id = (:'new_ids'::bigint[])[1]), 'cancelled',
  'cancel_switch: pending cancelled');
select is((select count(*)::int from switch_requests where session_row = :s2 and status = 'picked_up'), 1,
  'cancel_switch: picked_up left alone');

-- account_blocked
select ok(account_blocked(:'acc_c'), 'account_blocked: window at 100 with future reset');
select ok(not account_blocked(:'acc_c', timestamptz '2099-01-02 00:00:00+00'), 'account_blocked: reset passed');
insert into limit_events (account_id, win, resets_at) values (:'acc_e', 'unknown', null);
select ok(not account_blocked(:'acc_e'), 'account_blocked: unknown event does not block');
insert into limit_events (account_id, win, resets_at) values (:'acc_e', 'seven_day', now() + interval '2 days');
select ok(account_blocked(:'acc_e'), 'account_blocked: unresolved event with future reset blocks');

-- request_rejects_moved: the old row of a session that now reports under another account
reset role;
insert into sessions (session_id, account_id, device_id, state, last_seen_at)
  values ('88888888-8888-8888-8888-888888888888', :'acc_s', :'dev1', 'idle', now() - interval '1 hour') returning id as s_moved_old \gset
insert into sessions (session_id, account_id, device_id, state, last_seen_at)
  values ('88888888-8888-8888-8888-888888888888', :'acc_e', :'dev1', 'idle', now()) returning id as s_moved_new \gset
insert into sessions (session_id, account_id, device_id, state, last_working_at)
  values ('99999999-9999-9999-9999-999999999999', :'acc_s', :'dev1', 'working', null) returning id as s_work_null \gset
select tests.as_user(:'admin_id', 'aal2');
select throws_ok(format('select request_switch(array[%s]::bigint[], %L::uuid, ''auto'')', :s_moved_old, :'acc_b'), '22023',
  'session moved to another account', 'request_rejects_moved: superseded row refused');
select is(cardinality(request_switch(array[:s_moved_new]::bigint[], :'acc_b', 'auto')), 1,
  'request_rejects_moved: the newest row is switchable');

-- request_rejects_working_and_ended: working without last_working_at counts as fresh
select throws_ok(format('select request_switch(array[%s]::bigint[], %L::uuid, ''auto'')', :s_work_null, :'acc_b'), '22023',
  'session not switchable', 'request_rejects_working_and_ended: working with no last_working_at');
reset role;

-- admin_only
select tests.as_user(:'admin_id', 'aal1');
select throws_ok(format('select switch_options(array[%s]::bigint[])', :s1), '42501', null, 'admin_only: switch_options aal1');
select throws_ok(format('select request_switch(array[%s]::bigint[], %L::uuid, ''auto'')', :s1, :'acc_b'), '42501', null,
  'admin_only: request_switch aal1');
select throws_ok('select cancel_switch(1)', '42501', null, 'admin_only: cancel_switch aal1');
select tests.as_anon();
select throws_ok(format('select switch_options(array[%s]::bigint[])', :s1), '42501', null, 'admin_only: switch_options anon');
select throws_ok(format('select request_switch(array[%s]::bigint[], %L::uuid, ''auto'')', :s1, :'acc_b'), '42501', null,
  'admin_only: request_switch anon');
select throws_ok('select cancel_switch(1)', '42501', null, 'admin_only: cancel_switch anon');
reset role;

select * from finish();
rollback;
