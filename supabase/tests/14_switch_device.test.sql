begin;
create extension if not exists pgtap;
\ir support/helpers.inc

select plan(74);

select tests.make_admin() as admin_id \gset
select tests.make_account('Main S', 'src@example.test', 'main') as acc_s \gset
select tests.make_account('Bk A', 'a@example.test', 'backup') as acc_a \gset
select tests.make_account('Bk B', 'b@example.test', 'backup') as acc_b \gset
select tests.make_account('Bk C', 'c@example.test', 'backup') as acc_c \gset
select tests.make_account('Bk D', 'd@example.test', 'backup') as acc_d \gset

select tests.as_user(:'admin_id', 'aal2');
select create_device('pc-1') as tok1 \gset
select create_device('pc-2') as tok2 \gset
select create_device('pc-3') as tok3 \gset
select create_device('pc-4') as tok4 \gset
reset role;
select id as dev1 from devices where name = 'pc-1' \gset
select id as dev2 from devices where name = 'pc-2' \gset
update devices set reporter_version = '1.1.0';

insert into sessions (session_id, account_id, device_id, title, state)
  values ('sess-1', :'acc_s', :'dev1', 'First', 'idle') returning id as s1 \gset
insert into sessions (session_id, account_id, device_id, title, project, state)
  values ('sess-3', :'acc_s', :'dev1', '', 'proj3', 'idle') returning id as s3 \gset

-- ---------------------------------------------------------------------------
-- next_switch
insert into switch_requests (device_id, session_row, session_id, from_account, to_account, mode)
  values (:'dev1', :s1, 'sess-1', :'acc_s', :'acc_a', 'auto') returning id as r1 \gset

select tests.as_anon();
select next_switch(:'tok1') as ns \gset
select is(:'ns'::jsonb->'requests', jsonb_build_array(jsonb_build_object('id', :r1, 'kind', 'switch', 'session_id', 'sess-1',
    'mode', 'auto', 'email', 'a@example.test', 'label', 'Bk A', 'title', 'First')),
  'next_switch_picks_up: request with email, label and title');
select is(:'ns'::jsonb->'logins_due', 'true'::jsonb, 'next_switch_logins_due: true without logins');
reset role;
select is((select status from switch_requests where id = :r1), 'picked_up', 'next_switch_picks_up: status picked_up');
select ok((select picked_up_at is not null from switch_requests where id = :r1), 'next_switch_picks_up: picked_up_at set');
select tests.as_anon();
select is(next_switch(:'tok1')->'requests', '[]'::jsonb, 'next_switch_picks_up: second call returns empty list');
select is(next_switch('cam_nope'), '{"error":"bad_token"}'::jsonb, 'next_switch_bad_token');
select is(next_switch(:'tok2')->'requests', '[]'::jsonb, 'next_switch_picks_up: other device gets nothing');
reset role;

-- Oldest first, at most 10.
insert into switch_requests (device_id, session_id, to_account, mode, created_at)
  select :'dev2', 'many-' || g, :'acc_b', 'developer', now() - make_interval(mins => 9) + make_interval(secs => g)
    from generate_series(1, 12) g;
select tests.as_anon();
select next_switch(:'tok2') as ns2 \gset
reset role;
select is(jsonb_array_length(:'ns2'::jsonb->'requests'), 10, 'next_switch_max_10: ten returned');
select is(:'ns2'::jsonb->'requests'->0->>'session_id', 'many-1', 'next_switch_max_10: oldest first');
select is(:'ns2'::jsonb->'requests'->0->>'title', 'many-1', 'next_switch_max_10: title falls back to session id');
select is((select count(*)::int from switch_requests where device_id = :'dev2' and status = 'pending'), 2,
  'next_switch_max_10: two left pending');
delete from switch_requests where device_id = :'dev2';

select tests.as_anon();
select is((select count(*)::int from generate_series(1, 120) g where next_switch(:'tok3') ? 'requests'), 120,
  'next_switch_rate_limit: first 120 ok');
select is(next_switch(:'tok3'), '{"error":"rate_limited"}'::jsonb, 'next_switch_rate_limit: 121st refused');
reset role;
update devices set poll_window_start = now() - interval '61 minutes' where name = 'pc-3';
select tests.as_anon();
select ok(next_switch(:'tok3') ? 'requests', 'next_switch_rate_limit: window rolls over after an hour');

-- ---------------------------------------------------------------------------
-- report_logins
select is(report_logins(:'tok1', jsonb_build_array(
    jsonb_build_object('email', 'a@example.test', 'signed_in', true, 'ends_at', '2099-01-01T00:00:00Z'),
    jsonb_build_object('email', 'b@example.test', 'signed_in', false, 'ends_at', null))), 'ok',
  'report_logins_replaces: first report ok');
select is(next_switch(:'tok1')->'logins_due', 'false'::jsonb, 'next_switch_logins_due: false right after report_logins');
reset role;
select is((select string_agg(a.label || ':' || l.signed_in || ':' || coalesce(to_char(l.ends_at at time zone 'UTC', 'YYYY-MM-DD'), '-'), '|' order by a.label)
             from device_logins l join accounts a on a.id = l.account_id where l.device_id = :'dev1'),
  'Bk A:true:2099-01-01|Bk B:false:-', 'report_logins_replaces: rows stored');
update devices set logins_reported_at = now() - interval '61 minutes' where id = :'dev1';
select tests.as_anon();
select is(next_switch(:'tok1')->'logins_due', 'true'::jsonb, 'next_switch_logins_due: true when last report is over an hour old');
select is(report_logins(:'tok1', jsonb_build_array(
    jsonb_build_object('email', 'a@example.test', 'signed_in', true, 'ends_at', null))), 'ok',
  'report_logins_replaces: second report ok');
reset role;
select is((select string_agg(a.label, '|') from device_logins l join accounts a on a.id = l.account_id where l.device_id = :'dev1'),
  'Bk A', 'report_logins_replaces: second report drops a row');

select tests.as_anon();
select is(report_logins(:'tok2', jsonb_build_array(
    jsonb_build_object('email', 'ghost@example.test', 'signed_in', true, 'ends_at', null),
    jsonb_build_object('email', 'C@Example.TEST', 'signed_in', true, 'ends_at', null))), 'ok',
  'report_logins_ignores_unknown: ok');
reset role;
select is((select string_agg(a.label, '|') from device_logins l join accounts a on a.id = l.account_id where l.device_id = :'dev2'),
  'Bk C', 'report_logins_ignores_unknown: unknown email ignored, case-insensitive match kept');

-- logins_due follows the last successful report, even one that stored no rows.
select tests.as_anon();
select is(next_switch(:'tok3')->'logins_due', 'true'::jsonb, 'logins_due_empty_report: true before any report');
select is(report_logins(:'tok3', '[]'::jsonb), 'ok', 'logins_due_empty_report: empty list ok');
select is(next_switch(:'tok3')->'logins_due', 'false'::jsonb, 'logins_due_empty_report: false after an empty list');
reset role;
update devices set logins_reported_at = null where name = 'pc-3';
select tests.as_anon();
select is(report_logins(:'tok3', '[{"email":"ghost@example.test","signed_in":true,"ends_at":null}]'::jsonb), 'ok',
  'logins_due_unknown_only: ok');
select is(next_switch(:'tok3')->'logins_due', 'false'::jsonb, 'logins_due_unknown_only: false after unknown emails only');
reset role;
select is((select count(*)::int from device_logins l join devices d on d.id = l.device_id where d.name = 'pc-3'), 0,
  'logins_due_unknown_only: no rows stored');

select tests.as_anon();
select is(report_logins('cam_nope', '[]'::jsonb), 'bad_token', 'report_logins_bad_token');
select is(report_logins(:'tok2', '{"email":"a@example.test"}'::jsonb), 'bad_payload', 'report_logins_bad_payload: not an array');
select is(report_logins(:'tok2', (select jsonb_agg(jsonb_build_object('email', 'x' || g || '@example.test', 'signed_in', true, 'ends_at', null))
    from generate_series(1, 51) g)), 'bad_payload', 'report_logins_bad_payload: 51 entries');
select is(report_logins(:'tok2', '[{"email":"a@example.test","signed_in":"yes","ends_at":null}]'::jsonb), 'bad_payload',
  'report_logins_bad_payload: signed_in not boolean');
select is(report_logins(:'tok2', '[{"email":5,"signed_in":true,"ends_at":null}]'::jsonb), 'bad_payload',
  'report_logins_bad_payload: email not a string');
select is(report_logins(:'tok2', '[{"email":"a@example.test","signed_in":true,"ends_at":"garbage"}]'::jsonb), 'bad_payload',
  'report_logins_bad_payload: ends_at not a time');
select is(report_logins(:'tok2', '[1]'::jsonb), 'bad_payload', 'report_logins_bad_payload: entry not an object');
reset role;
select is((select string_agg(a.label, '|') from device_logins l join accounts a on a.id = l.account_id where l.device_id = :'dev2'),
  'Bk C', 'report_logins_bad_payload: rows unchanged');

-- ---------------------------------------------------------------------------
-- switch_result
insert into switch_requests (device_id, session_id, from_account, to_account, mode, status, picked_up_at)
  values (:'dev1', 'sess-2', :'acc_s', :'acc_a', 'auto', 'picked_up', now()) returning id as r2 \gset

select tests.as_anon();
select is(switch_result(:'tok2', :r1, 'started', null), 'not_found', 'result_transitions: other device''s request not_found');
select is(switch_result(:'tok1', :r1, 'needs_sign_in', null), 'ok', 'result_transitions: picked_up -> needs_sign_in');
reset role;
select is((select status from switch_requests where id = :r1), 'needs_sign_in', 'result_transitions: status needs_sign_in');
select is((select message from alerts where key = 'switch:' || :r1 || ':needs_sign_in'),
  E'\U0001F511 pc-1: "First" is waiting for a sign-in to Bk A', 'result_transitions: needs_sign_in alert text');
select tests.as_anon();
select is(switch_result(:'tok1', :r1, 'needs_sign_in', null), 'not_found', 'result_transitions: needs_sign_in -> needs_sign_in not_found');
select is(switch_result(:'tok1', :r1, 'started', null), 'ok', 'result_transitions: needs_sign_in -> started');
reset role;
select is((select message from alerts where key = 'switch:' || :r1 || ':started'),
  E'\U0001F501 pc-1: switching "First" to Bk A…', 'result_transitions: started alert text');
select tests.as_anon();
select is(switch_result(:'tok1', :r1, 'failed', 'launch_error'), 'not_found', 'result_transitions: started -> failed not_found');
select is(switch_result(:'tok1', :r2, 'failed', 'rm -rf'), 'bad_payload', 'result_transitions: unknown reason bad_payload');
select is(switch_result(:'tok1', :r2, 'failed', null), 'bad_payload', 'result_transitions: failed without reason bad_payload');
select is(switch_result(:'tok1', :r2, 'started', 'no_cwd'), 'bad_payload', 'result_transitions: reason on started bad_payload');
select is(switch_result(:'tok1', :r2, 'done', null), 'bad_payload', 'result_transitions: status done bad_payload');
select is(switch_result('cam_nope', :r2, 'started', null), 'bad_token', 'result_bad_token');
select is(switch_result(:'tok1', :r2, 'failed', 'no_cwd'), 'ok', 'result_transitions: picked_up -> failed');
reset role;
select is((select status || ':' || reason from switch_requests where id = :r2), 'failed:no_cwd', 'result_transitions: failed with reason');
select is((select message from alerts where key = 'switch:' || :r2 || ':failed'),
  E'⚠️ pc-1: switch to Bk A failed (no_cwd)', 'result_transitions: failed alert text');

-- Results and login reports share 60 per hour.
select tests.as_anon();
select is((select count(*)::int from generate_series(1, 60) g
            where case when g % 2 = 0 then report_logins(:'tok4', '[]'::jsonb) else switch_result(:'tok4', 0, 'started', null) end
                  in ('ok', 'not_found')), 60, 'rpc_rate_limit: first 60 ok');
select is(report_logins(:'tok4', '[]'::jsonb), 'rate_limited', 'rpc_rate_limit: 61st report_logins refused');
select is(switch_result(:'tok4', 0, 'started', null), 'rate_limited', 'rpc_rate_limit: switch_result shares the limit');
reset role;

-- ---------------------------------------------------------------------------
-- Completion trigger
create function tests.rep(p_email text, p_sid text) returns jsonb language sql as $$
  select jsonb_build_object('v', '1.1.0', 'event', 'session_start',
    'account', jsonb_build_object('email', p_email), 'session', jsonb_build_object('id', p_sid))
$$;
grant execute on function tests.rep(text, text) to anon;

select tests.as_anon();
select is(report(:'tok1', tests.rep('a@example.test', 'sess-1')), 'ok', 'done_on_report: report ok');
reset role;
select is((select status from switch_requests where id = :r1), 'done', 'done_on_report: status done');
select is((select message from alerts where key = 'switch:' || :r1 || ':done'),
  E'✅ pc-1: "First" now running on Bk A', 'done_on_report: alert text');

insert into switch_requests (device_id, session_row, session_id, from_account, to_account, mode, status, picked_up_at)
  values (:'dev1', :s3, 'sess-3', :'acc_s', :'acc_a', 'auto', 'needs_sign_in', now()) returning id as r3 \gset
select tests.as_anon();
select is(report(:'tok1', tests.rep('src@example.test', 'sess-3')), 'ok', 'wrong_account_on_report: old session report ok');
reset role;
select is((select status from switch_requests where id = :r3), 'needs_sign_in', 'wrong_account_on_report: from_account report changes nothing');
select tests.as_anon();
select is(report(:'tok1', tests.rep('b@example.test', 'sess-3')), 'ok', 'wrong_account_on_report: report ok');
reset role;
select is((select status from switch_requests where id = :r3), 'wrong_account', 'wrong_account_on_report: status wrong_account');
select is((select message from alerts where key = 'switch:' || :r3 || ':wrong_account'),
  E'⚠️ pc-1: "proj3" signed in to Bk B instead of Bk A', 'wrong_account_on_report: alert text');

-- Ruled race: the report completes a picked_up request before the PC says started.
insert into switch_requests (device_id, session_id, from_account, to_account, mode, status, picked_up_at)
  values (:'dev1', 'sess-race', :'acc_s', :'acc_a', 'auto', 'picked_up', now()) returning id as r10 \gset
select tests.as_anon();
select is(report(:'tok1', tests.rep('a@example.test', 'sess-race')), 'ok', 'race_done_before_started: report ok');
select is(switch_result(:'tok1', :r10, 'started', null), 'not_found', 'race_done_before_started: late started not_found');
reset role;
select is((select status from switch_requests where id = :r10), 'done', 'race_done_before_started: status stays done');

-- ---------------------------------------------------------------------------
-- Expiry
insert into switch_requests (device_id, session_id, to_account, mode, status, created_at)
  values (:'dev2', 'exp-pending', :'acc_c', 'auto', 'pending', now() - interval '11 minutes') returning id as r4 \gset
insert into switch_requests (device_id, session_id, to_account, mode, status, created_at)
  values (:'dev2', 'fresh-pending', :'acc_d', 'auto', 'pending', now() - interval '5 minutes') returning id as r5 \gset
insert into switch_requests (device_id, session_id, to_account, mode, status, created_at, picked_up_at)
  values (:'dev2', 'exp-picked', :'acc_d', 'auto', 'picked_up', now() - interval '12 minutes', now() - interval '11 minutes') returning id as r6 \gset
insert into switch_requests (device_id, session_id, to_account, mode, status, created_at, updated_at)
  values (:'dev2', 'exp-sign-in', :'acc_d', 'auto', 'needs_sign_in', now() - interval '4 hours', now() - interval '3 hours') returning id as r7 \gset
insert into switch_requests (device_id, session_id, to_account, mode, status, created_at, updated_at)
  values (:'dev2', 'fresh-started', :'acc_d', 'auto', 'started', now() - interval '4 hours', now() - interval '1 hour') returning id as r8 \gset

select tests.as_user(:'admin_id', 'aal2');
select is((select e->>'reason' from jsonb_array_elements(switch_options(array[:s1]::bigint[])->'accounts') e where e->>'label' = 'Bk C'),
  'being switched to pc-2', 'expiry: reserved before expiry');
reset role;
select expire_switches();
select is((select string_agg(session_id || ':' || status, '|' order by id) from switch_requests where device_id = :'dev2'),
  'exp-pending:expired|fresh-pending:pending|exp-picked:expired|exp-sign-in:expired|fresh-started:started',
  'expiry: pending 11 min, picked_up 11 min, needs_sign_in 3 h expired; fresh ones kept');
select is((select message from alerts where key = 'switch:' || :r4 || ':expired'),
  E'⌛ pc-2: switch to Bk C expired', 'expiry: alert text');
select is((select count(*)::int from alerts where key like 'switch:%:expired'), 3, 'expiry: one alert per expired request');
select tests.as_user(:'admin_id', 'aal2');
select is((select e->>'group' from jsonb_array_elements(switch_options(array[:s1]::bigint[])->'accounts') e where e->>'label' = 'Bk C'),
  'sign_in', 'expiry: reservation released');
reset role;

select is((select count(*)::int from cron.job where jobname = 'switch-expiry' and command = 'select expire_switches()'
            and schedule = '* * * * *'), 1, 'cron_job_exists');

-- ---------------------------------------------------------------------------
-- A failing trigger never breaks report(). Last: replaces the alert helper for the rest of the file.
insert into switch_requests (device_id, session_id, from_account, to_account, mode, status, picked_up_at)
  values (:'dev1', 'sess-9', :'acc_s', :'acc_a', 'auto', 'picked_up', now()) returning id as r9 \gset
create or replace function public.switch_alert(p_id bigint, p_other text default null) returns void
language plpgsql as $$ begin raise exception 'boom'; end $$;
set local client_min_messages = error;
select tests.as_anon();
select is(report(:'tok1', tests.rep('a@example.test', 'sess-9')), 'ok', 'report_still_ok_when_trigger_fails: report ok');
reset role;
select is((select status from switch_requests where id = :r9), 'picked_up',
  'report_still_ok_when_trigger_fails: request left open');

select * from finish();
rollback;
