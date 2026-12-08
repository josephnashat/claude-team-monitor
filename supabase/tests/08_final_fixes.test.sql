begin;
create extension if not exists pgtap;
\ir support/helpers.inc

select plan(48);

select tests.make_admin() as admin_id \gset
select tests.make_account('Main 1', 'main1@example.test', 'main') as m1 \gset
select tests.make_account('Main 2', 'main2@example.test', 'main') as m2 \gset
select tests.make_account('Main 3', 'main3@example.test', 'main') as m3 \gset
select tests.make_account('backup-1', 'b1@example.test', 'backup') as b1 \gset
select tests.make_account('backup-2', 'b2@example.test', 'backup') as b2 \gset
update settings set summary_tz = 'UTC', idle_alert_hours = 3 where id = 1;

select tests.as_user(:'admin_id', 'aal2');
select create_device('pc-1') as tok1 \gset
select create_device('pc-2') as tok2 \gset
reset role;
select id as d1 from devices where name = 'pc-1' \gset
select id as d2 from devices where name = 'pc-2' \gset

-- p_email null sends "account": null (what the hook sends after /logout cleared oauthAccount).
create function tests.pl(p_event text, p_email text, p_session text default 's1', p_project text default 'proj', p_extra jsonb default '{}') returns jsonb
language sql as $$
  select jsonb_build_object(
    'v','1.0.0','event',p_event,
    'account', case when p_email is null then null else jsonb_build_object('email',p_email) end,
    'session', jsonb_build_object('id',p_session,'project',p_project),
    'device', jsonb_build_object('computer','PC')) || p_extra
$$;
create function tests.rep(p_token text, p jsonb) returns text language sql as $$ select report(p_token, p) $$;
grant execute on function tests.pl(text,text,text,text,jsonb), tests.rep(text,jsonb) to anon;

-- ---------------------------------------------------------------------------
-- 1. logout_with_null_account_frees: /logout clears oauthAccount before SessionEnd
select tests.as_anon();
select tests.rep(:'tok1', tests.pl('prompt', 'main1@example.test', 's1', 'projA')) as r \gset
select is(tests.rep(:'tok1', tests.pl('session_end', null, 's1', 'projA', '{"reason":"logout"}')), 'ok',
  'logout_with_null_account_frees: report ok');
reset role;
select is((select state from accounts where id = :'m1'), 'free', 'logout_with_null_account_frees: account free');
select is((select current_device_id from accounts where id = :'m1'), null, 'logout_with_null_account_frees: device cleared');
select is((select count(*)::int from assignment_log where account_id = :'m1' and reason = 'logout' and project = 'projA'), 1,
  'logout_with_null_account_frees: logout logged with project');
select is((select state from sessions where session_id = 's1' and account_id = :'m1'), 'ended',
  'logout_with_null_account_frees: session ended');
select is((select count(*)::int from alerts where key like 'unidentified:%'), 0,
  'logout_with_null_account_frees: no unidentified alert');
select is((select warn_unidentified_at from devices where id = :'d1'), null,
  'logout_with_null_account_frees: device not flagged unidentified');

-- session_end with null account for an unknown session: ignored, no alert
select tests.as_anon();
select is(tests.rep(:'tok1', tests.pl('session_end', null, 's-unknown', 'projA', '{"reason":"logout"}')), 'ignored_unknown_account',
  'session_end_null_account_unknown_session: ignored');
-- the session lives on pc-1; pc-2 cannot end it
select tests.rep(:'tok1', tests.pl('prompt', 'main1@example.test', 's1b', 'projA')) as r \gset
select is(tests.rep(:'tok2', tests.pl('session_end', null, 's1b', 'projA', '{"reason":"logout"}')), 'ignored_unknown_account',
  'session_end_null_account_other_device: ignored');
reset role;
select is((select count(*)::int from alerts where key like 'unidentified:%'), 0,
  'session_end_null_account: never an unidentified alert');
select is((select state from accounts where id = :'m1'), 'in_use', 'session_end_null_account_other_device: still in_use');

-- other events with a null account still raise the alert
select tests.as_anon();
select is(tests.rep(:'tok1', tests.pl('status', null, 's1b')), 'ignored_unknown_account', 'status_null_account: still ignored');
reset role;
select is((select count(*)::int from alerts where key like 'unidentified:%'), 1, 'status_null_account: still alerts');
delete from alerts;

-- ---------------------------------------------------------------------------
-- 5. logout_from_non_holding_device: Main 2 held on pc-1, logout on pc-2 does not free it
select tests.as_anon();
select tests.rep(:'tok1', tests.pl('prompt', 'main2@example.test', 's2', 'projB')) as r \gset
select tests.rep(:'tok2', tests.pl('session_end', 'main2@example.test', 's3', 'projB', '{"reason":"logout"}')) as r \gset
reset role;
select is((select state from accounts where id = :'m2'), 'in_use', 'logout_from_non_holding_device: still in_use');
select is((select current_device_id from accounts where id = :'m2'), :'d1'::uuid, 'logout_from_non_holding_device: still on pc-1');
select is((select count(*)::int from assignment_log where account_id = :'m2' and reason = 'logout'), 0,
  'logout_from_non_holding_device: no logout log row');
select is((select current_account_id from devices where id = :'d2'), null, 'logout_from_non_holding_device: pc-2 has no account');

-- freed_account_clears_project: Main 3 signs in on pc-1, Main 2 is freed (other_account)
select tests.as_anon();
select tests.rep(:'tok1', tests.pl('prompt', 'main3@example.test', 's4', 'projC')) as r \gset
reset role;
select is((select state from accounts where id = :'m2'), 'free', 'freed_account_clears_project: Main 2 free');
select is((select current_project from accounts where id = :'m2'), null, 'freed_account_clears_project: project cleared');
select is((select project from assignment_log where account_id = :'m2' and reason = 'other_account'), 'projB',
  'freed_account_clears_project: log keeps the project');
select is((select current_project from accounts where id = :'m1'), null, 'freed_account_clears_project: logout cleared project');

-- ---------------------------------------------------------------------------
-- 6. unknown_then_known_counts_once: StopFailure rate_limit, then status at 100
select tests.as_anon();
select tests.rep(:'tok1', tests.pl('stop_failure', 'main3@example.test', 's4', 'projC', '{"reason":"rate_limit"}')) as r \gset
select tests.rep(:'tok1', tests.pl('status', 'main3@example.test', 's4', 'projC',
  jsonb_build_object('limits', jsonb_build_object(
    'five_hour', jsonb_build_object('pct', 100, 'resets_at', extract(epoch from timestamptz '2026-12-11 14:00+00')::bigint),
    'seven_day', jsonb_build_object('pct', 10, 'resets_at', extract(epoch from timestamptz '2026-12-14 00:00+00')::bigint))))) as r \gset
reset role;
select is((select count(*)::int from limit_events where account_id = :'m3'), 1, 'unknown_then_known_counts_once: one event');
select is((select win from limit_events where account_id = :'m3'), 'five_hour', 'unknown_then_known_counts_once: upgraded to five_hour');
select is((select resets_at from limit_events where account_id = :'m3'), '2026-12-11 14:00+00'::timestamptz,
  'unknown_then_known_counts_once: resets_at set');
select is((select count(*)::int from alerts where key like 'limit:' || :'m3' || ':%'), 1, 'unknown_then_known_counts_once: one alert');

-- ---------------------------------------------------------------------------
-- warn_no_limits counts only status reports after the session started working
select tests.as_anon();
select tests.rep(:'tok2', tests.pl('status', 'main1@example.test', 's-nl')) as r \gset
select tests.rep(:'tok2', tests.pl('status', 'main1@example.test', 's-nl')) as r \gset
select tests.rep(:'tok2', tests.pl('status', 'main1@example.test', 's-nl')) as r \gset
reset role;
select is((select warn_no_limits from devices where id = :'d2'), false, 'warn_no_limits: idle status reports do not count');
select tests.as_anon();
select tests.rep(:'tok2', tests.pl('prompt', 'main1@example.test', 's-nl')) as r \gset
select tests.rep(:'tok2', tests.pl('status', 'main1@example.test', 's-nl')) as r \gset
select tests.rep(:'tok2', tests.pl('status', 'main1@example.test', 's-nl')) as r \gset
select tests.rep(:'tok2', tests.pl('status', 'main1@example.test', 's-nl')) as r \gset
reset role;
select is((select warn_no_limits from devices where id = :'d2'), true, 'warn_no_limits: three status reports after working');

-- ---------------------------------------------------------------------------
-- 4. stale_working_counts_as_idle: Esc leaves a session 'working' with no Stop hook
update accounts set state = 'in_use', current_device_id = :'d1', state_since = now() - interval '8 hours' where id in (:'b1', :'b2');
insert into sessions (session_id, account_id, device_id, state, started_at, last_seen_at, last_working_at) values
  ('s-stale', :'b1', :'d1', 'working', now() - interval '8 hours', now() - interval '1 minute', now() - interval '7 hours'),
  ('s-busy',  :'b2', :'d1', 'working', now() - interval '8 hours', now() - interval '1 minute', now() - interval '5 hours');
select run_maintenance(now());
select is((select count(*)::int from alerts where key like 'idle:' || :'b1' || ':%'), 1,
  'stale_working_counts_as_idle: working for > 2x idle_alert_hours is idle');
select is((select count(*)::int from alerts where key like 'idle:' || :'b2' || ':%'), 0,
  'stale_working_counts_as_idle: working within 2x idle_alert_hours is not idle');

-- ---------------------------------------------------------------------------
-- 7. cron_history_pruned
insert into cron.job_run_details (jobid, runid, username, command, status, start_time, end_time) values
  (424242, 990000001, current_user, 'old', 'succeeded', now() - interval '8 days', now() - interval '8 days'),
  (424242, 990000002, current_user, 'new', 'succeeded', now() - interval '1 day', now() - interval '1 day');
select run_maintenance(now());
select is((select count(*)::int from cron.job_run_details where jobid = 424242 and command = 'old'), 0, 'cron_history_pruned: old row deleted');
select is((select count(*)::int from cron.job_run_details where jobid = 424242 and command = 'new'), 1, 'cron_history_pruned: recent row kept');

-- ---------------------------------------------------------------------------
-- semver_lt caps version parts so huge numbers cannot overflow
select lives_ok($$select semver_lt('99999999999999999999.0.0', '1.0.0')$$, 'semver_huge_part: no overflow');
select ok(not semver_lt('99999999999999999999.0.0', '1.0.0'), 'semver_huge_part: huge major is not older');
select ok(semver_lt('1.0.0', '1.0.99999999999999999999'), 'semver_huge_part: huge patch is newer');

-- ---------------------------------------------------------------------------
-- invalid time zone falls back to UTC instead of throwing
update settings set summary_tz = 'Not/AZone' where id = 1;
update accounts set state = 'free' where id = :'b2';
select lives_ok($$select * from next_backup_internal()$$, 'bad_tz: next_backup_internal does not throw');
select lives_ok(format($$select report(%L, %L::jsonb)$$, :'tok1', tests.pl('status', 'main3@example.test', 's4', 'projC',
  jsonb_build_object('limits', jsonb_build_object(
    'seven_day', jsonb_build_object('pct', 100, 'resets_at', extract(epoch from timestamptz '2026-12-14 00:00+00')::bigint))))),
  'bad_tz: report with a limit hit does not throw');
select is((select message from alerts where key = 'limit:' || :'m3' || ':seven_day:' || extract(epoch from timestamptz '2026-12-14 00:00+00')::bigint),
  E'⛔ Main 3 hit its weekly limit on pc-1. Resets 00:00 Mon. Suggested backup: backup-2 (lowest weekly use (0%)).',
  'bad_tz: alert formatted in UTC');
select lives_ok(format($$select record_limit((select a from accounts a where id = %L), %L, 'pc-1', 'Bad/Zone', 'five_hour', '2026-12-20 10:00+00')$$, :'m1', :'d1'),
  'bad_tz: record_limit does not throw');
update settings set summary_tz = 'UTC' where id = 1;

-- ---------------------------------------------------------------------------
-- 8. demand_summary: server-side counts, not truncated at 1000 rows
delete from limit_events;
insert into limit_events (account_id, device_id, win, at, resets_at)
select :'m1', :'d1', 'five_hour', now() - (i % 20) * interval '1 day' - interval '1 minute', now() + i * interval '1 second'
from generate_series(1, 1200) i;
insert into limit_events (account_id, device_id, win, at, resets_at)
select :'b1', null, 'seven_day', now() - interval '60 days', now() + i * interval '1 second'
from generate_series(1, 5) i;

select tests.as_user(:'admin_id', 'aal2');
select is((select n from demand_summary('UTC') where days = 30 and kind = 'device' and key = 'pc-1'), 1200::bigint,
  'demand_summary: 1200 events on pc-1 in 30 days');
select is((select n from demand_summary('UTC') where days = 30 and kind = 'account' and key = 'Main 1'), 1200::bigint,
  'demand_summary: 1200 events for Main 1 in 30 days');
select is((select sum(n) from demand_summary('UTC') where days = 30 and kind = 'week'), 1200::numeric,
  'demand_summary: weeks sum to the total');
select is((select n from demand_summary('UTC') where days = 90 and kind = 'account' and key = 'backup-1'), 5::bigint,
  'demand_summary: older events only in 90 days');
select is((select n from demand_summary('UTC') where days = 90 and kind = 'device' and key = '(unknown device)'), 5::bigint,
  'demand_summary: events without a device');
select is((select count(*)::int from demand_summary('UTC') where days = 30 and kind = 'account' and key = 'backup-1'), 0,
  'demand_summary: 30 days excludes older events');
select lives_ok($$select * from demand_summary('Not/AZone')$$, 'demand_summary: bad tz falls back');
select is((select min(key) from demand_summary('UTC') where kind = 'week'),
  (select min(to_char(date_trunc('week', at at time zone 'UTC'), 'YYYY-MM-DD')) from limit_events),
  'demand_summary: week keys are Monday dates');
select tests.as_user(:'admin_id', 'aal1');
select throws_ok($$select * from demand_summary('UTC')$$, '42501', null, 'demand_summary: needs aal2 admin');
select tests.as_anon();
select throws_ok($$select * from demand_summary('UTC')$$, '42501', null, 'demand_summary: anon denied');
reset role;

select * from finish();
rollback;
