begin;
create extension if not exists pgtap;
\ir support/helpers.inc

select plan(25);

select tests.make_admin() as admin_id \gset
select tests.make_account('Main 1', 'main1@example.test', 'main') as a \gset
select tests.make_account('Main 2', 'main2@example.test', 'main') as b \gset

select tests.as_user(:'admin_id', 'aal2');
select create_device('pc-1') as tok1 \gset
select create_device('pc-2') as tok2 \gset
reset role;
select id as d1 from devices where name = 'pc-1' \gset
select id as d2 from devices where name = 'pc-2' \gset

create function tests.pl(p_event text, p_email text, p_session text default 's1', p_project text default 'proj', p_extra jsonb default '{}') returns jsonb
language sql as $$
  select jsonb_build_object(
    'v','1.0.0','event',p_event,
    'account', jsonb_build_object('email',p_email),
    'session', jsonb_build_object('id',p_session,'project',p_project),
    'device', jsonb_build_object('computer','PC')) || p_extra
$$;
create function tests.rep(p_token text, p jsonb) returns text language sql as $$ select report(p_token, p) $$;
grant execute on function tests.pl(text,text,text,text,jsonb), tests.rep(text,jsonb) to anon;

-- first_report_assigns
select tests.as_anon();
select is(tests.rep(:'tok1', tests.pl('session_start', 'main1@example.test')), 'ok', 'setup ok');
reset role;
select is((select state from accounts where id = :'a'), 'in_use', 'first_report_assigns: in_use');
select is((select current_device_id from accounts where id = :'a'), :'d1'::uuid, 'first_report_assigns: device set');
select is((select current_project from accounts where id = :'a'), 'proj', 'first_report_assigns: project set');
select is((select current_account_id from devices where id = :'d1'), :'a'::uuid, 'first_report_assigns: device current account');
select is((select count(*)::int from assignment_log where account_id = :'a' and event = 'assigned' and reason = 'sign_in' and device_id = :'d1' and project = 'proj'), 1, 'first_report_assigns: one sign_in log row');

-- repeat_report_no_duplicate_log
select tests.as_anon();
select tests.rep(:'tok1', tests.pl('prompt', 'main1@example.test')) as r \gset
select tests.rep(:'tok1', tests.pl('stop', 'main1@example.test')) as r \gset
reset role;
select is((select count(*)::int from assignment_log where account_id = :'a'), 1, 'repeat_report_no_duplicate_log');

-- project_change_logged
select tests.as_anon();
select tests.rep(:'tok1', tests.pl('prompt', 'main1@example.test', p_project => 'other')) as r \gset
reset role;
select is((select current_project from accounts where id = :'a'), 'other', 'project_change_logged: project updated');
select is((select count(*)::int from assignment_log where account_id = :'a' and event = 'project_changed' and project = 'other' and device_id = :'d1'), 1, 'project_change_logged: one row');
select is((select state from accounts where id = :'a'), 'in_use', 'project_change_logged: still in_use');

-- logout_frees
select tests.as_anon();
select tests.rep(:'tok1', tests.pl('session_end', 'main1@example.test', p_extra => '{"reason":"logout"}')) as r \gset
reset role;
select is((select state from accounts where id = :'a'), 'free', 'logout_frees: free');
select is((select current_device_id from accounts where id = :'a'), null, 'logout_frees: device cleared');
select is((select count(*)::int from assignment_log where account_id = :'a' and event = 'unassigned' and reason = 'logout' and device_id = :'d1' and project = 'other'), 1, 'logout_frees: log row');
select is((select current_account_id from devices where id = :'d1'), null, 'logout_frees: device current_account_id null');

-- other_account_frees_previous
select tests.as_anon();
select tests.rep(:'tok1', tests.pl('prompt', 'main1@example.test', 's2')) as r \gset
select tests.rep(:'tok1', tests.pl('prompt', 'main2@example.test', 's3')) as r \gset
reset role;
select is((select state from accounts where id = :'a'), 'free', 'other_account_frees_previous: A free');
select is((select current_device_id from accounts where id = :'a'), null, 'other_account_frees_previous: A device cleared');
select is((select count(*)::int from assignment_log where account_id = :'a' and event = 'unassigned' and reason = 'other_account' and device_id = :'d1'), 1, 'other_account_frees_previous: log row');
select is((select state from accounts where id = :'b'), 'in_use', 'other_account_frees_previous: B in_use');
select is((select current_account_id from devices where id = :'d1'), :'b'::uuid, 'other_account_frees_previous: device points to B');

-- account_switch_mid_session_keeps_rows_separate
select tests.as_anon();
select tests.rep(:'tok1', tests.pl('status', 'main1@example.test', 'sx', p_extra => '{"usage":{"input_tokens":100,"output_tokens":5,"cost_usd":0.1}}')) as r \gset
select tests.rep(:'tok1', tests.pl('status', 'main2@example.test', 'sx', p_extra => '{"usage":{"input_tokens":7,"output_tokens":1,"cost_usd":0.01}}')) as r \gset
reset role;
select is((select count(*)::int from sessions where session_id = 'sx'), 2, 'account_switch_mid_session: 2 rows');
select is((select input_tokens from sessions where session_id = 'sx' and account_id = :'a'), 100::bigint, 'account_switch_mid_session: A tokens unchanged');
select is((select input_tokens from sessions where session_id = 'sx' and account_id = :'b'), 7::bigint, 'account_switch_mid_session: B tokens own');

-- two_devices_alert_once: B is on pc-1 (recent), now appears on pc-2
select tests.as_anon();
select tests.rep(:'tok2', tests.pl('prompt', 'main2@example.test', 's9')) as r \gset
select tests.rep(:'tok2', tests.pl('prompt', 'main2@example.test', 's9')) as r \gset
select tests.rep(:'tok1', tests.pl('prompt', 'main2@example.test', 's3')) as r \gset
reset role;
select is((select count(*)::int from alerts where key like 'two_devices:%'), 1, 'two_devices_alert_once: one alert');
select is((select message from alerts where key like 'two_devices:%'), 'Main 2 is open on two devices: pc-2 and pc-1.', 'two_devices_alert_once: message');

-- a stale or ended session on another device does not alert
update sessions set last_seen_at = now() - interval '11 minutes' where account_id = :'b' and device_id = :'d1';
update sessions set state = 'ended' where account_id = :'b' and device_id = :'d1';
delete from alerts;
select tests.as_anon();
select tests.rep(:'tok2', tests.pl('prompt', 'main2@example.test', 's9')) as r \gset
reset role;
select is((select count(*)::int from alerts where key like 'two_devices:%'), 0, 'no alert when other-device session is ended/stale');


select * from finish();
rollback;
