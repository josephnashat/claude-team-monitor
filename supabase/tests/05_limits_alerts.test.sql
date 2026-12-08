begin;
create extension if not exists pgtap;
\ir support/helpers.inc

select plan(27);

select tests.make_admin() as admin_id \gset
select tests.make_account('Main 1', 'main1@example.test', 'main') as m1 \gset
select tests.make_account('Main 2', 'main2@example.test', 'main') as m2 \gset
select tests.make_account('backup-1', 'b1@example.test', 'backup') as b1 \gset
select tests.make_account('backup-2', 'b2@example.test', 'backup') as b2 \gset
select tests.make_account('backup-3', 'b3@example.test', 'backup') as b3 \gset
update settings set summary_tz = 'UTC' where id = 1;

select tests.as_user(:'admin_id', 'aal2');
select create_device('pc-1') as tok1 \gset
reset role;
select id as d1 from devices where name = 'pc-1' \gset

create function tests.pl(p_event text, p_email text, p_extra jsonb default '{}') returns jsonb
language sql as $$
  select jsonb_build_object(
    'v','1.0.0','event',p_event,
    'account', jsonb_build_object('email',p_email),
    'session', jsonb_build_object('id','s1','project','proj'),
    'device', jsonb_build_object('computer','PC')) || p_extra
$$;
create function tests.rep(p_token text, p jsonb) returns text language sql as $$ select report(p_token, p) $$;
-- limits payload fragment; times given as timestamptz
create function tests.lim(p_fh numeric, p_fh_at timestamptz, p_sd numeric, p_sd_at timestamptz) returns jsonb
language sql as $$
  select jsonb_build_object('limits', jsonb_build_object(
    'five_hour', jsonb_build_object('pct', p_fh, 'resets_at', extract(epoch from p_fh_at)::bigint),
    'seven_day', jsonb_build_object('pct', p_sd, 'resets_at', extract(epoch from p_sd_at)::bigint)))
$$;
grant execute on function tests.pl(text,text,jsonb), tests.rep(text,jsonb),
  tests.lim(numeric,timestamptz,numeric,timestamptz) to anon;

-- 2026-12-11 is a Friday
-- no_free_backup_message
update accounts set state = 'in_use' where kind = 'backup';
select tests.as_anon();
select tests.rep(:'tok1', tests.pl('status', 'main1@example.test',
  tests.lim(100, '2026-12-11 14:00+00', 10, '2026-12-14 00:00+00'))) as r \gset
reset role;
select is((select message from alerts where key = 'limit:' || :'m1' || ':five_hour:' || extract(epoch from timestamptz '2026-12-11 14:00+00')::bigint),
  E'\u26D4 Main 1 hit its 5-hour limit on pc-1. Resets 14:00 Fri. No free backup.', 'no_free_backup_message');

-- limit_event_recorded_once
select tests.as_anon();
select tests.rep(:'tok1', tests.pl('status', 'main1@example.test',
  tests.lim(100, '2026-12-11 14:00+00', 10, '2026-12-14 00:00+00'))) as r \gset
reset role;
select is((select count(*)::int from limit_events where account_id = :'m1' and win = 'five_hour'), 1, 'limit_event_recorded_once: one row');
select is((select device_id from limit_events where account_id = :'m1' and win = 'five_hour'), :'d1'::uuid, 'limit_event_recorded_once: device');
select is((select count(*)::int from alerts where key like 'limit:' || :'m1' || ':%'), 1, 'limit_event_recorded_once: one alert');
select is((select count(*)::int from limit_events where account_id = :'m1' and win = 'seven_day'), 0, 'below 100 records nothing');

-- seven_day at 100 records a weekly event
select tests.as_anon();
select tests.rep(:'tok1', tests.pl('status', 'main2@example.test',
  tests.lim(5, '2026-12-11 14:00+00', 100, '2026-12-14 00:00+00'))) as r \gset
reset role;
select is((select message from alerts where key = 'limit:' || :'m2' || ':seven_day:' || extract(epoch from timestamptz '2026-12-14 00:00+00')::bigint),
  E'\u26D4 Main 2 hit its weekly limit on pc-1. Resets 00:00 Mon. No free backup.', 'seven_day limit message');

-- main_limit_alert_names_backup
update accounts set state = 'free' where id = :'b1';
select tests.as_anon();
select tests.rep(:'tok1', tests.pl('status', 'main1@example.test',
  tests.lim(100, '2026-12-11 19:00+00', 10, '2026-12-14 00:00+00'))) as r \gset
reset role;
select ok((select message from alerts where key = 'limit:' || :'m1' || ':five_hour:' || extract(epoch from timestamptz '2026-12-11 19:00+00')::bigint)
  like '%Suggested backup: backup-1 (lowest weekly use (0%)).', 'main_limit_alert_names_backup');

-- backup account limit: no suggestion appended
select tests.as_anon();
select tests.rep(:'tok1', tests.pl('status', 'b2@example.test',
  tests.lim(100, '2026-12-11 14:00+00', 10, '2026-12-14 00:00+00'))) as r \gset
reset role;
select is((select message from alerts where key = 'limit:' || :'b2' || ':five_hour:' || extract(epoch from timestamptz '2026-12-11 14:00+00')::bigint),
  E'\u26D4 backup-2 hit its 5-hour limit on pc-1. Resets 14:00 Fri.', 'backup limit alert has no suggestion');

-- rate_limit_failure_unknown_window
select tests.as_anon();
select tests.rep(:'tok1', tests.pl('stop_failure', 'main2@example.test',
  '{"reason":"rate_limit"}'::jsonb || tests.lim(20, '2026-12-11 14:00+00', 20, '2026-12-14 00:00+00'))) as r \gset
select tests.rep(:'tok1', tests.pl('stop_failure', 'main2@example.test', '{"reason":"rate_limit"}')) as r \gset
reset role;
select is((select count(*)::int from limit_events where account_id = :'m2' and win = 'unknown'), 1, 'rate_limit_failure_unknown_window: one unknown row, deduped');
select is((select resets_at from limit_events where account_id = :'m2' and win = 'unknown'), null, 'unknown window has null resets_at');
select is((select count(*)::int from alerts where key = 'limit:' || :'m2' || ':unknown:' || extract(epoch from date_trunc('hour', now()))::bigint), 1, 'unknown alert keyed by hour');
select ok((select message from alerts where key = 'limit:' || :'m2' || ':unknown:' || extract(epoch from date_trunc('hour', now()))::bigint)
  like E'\u26D4 Main 2 hit a usage limit on pc-1.%' and (select message from alerts where key = 'limit:' || :'m2' || ':unknown:' || extract(epoch from date_trunc('hour', now()))::bigint) not like '%Resets%',
  'unknown message wording, no reset time');
select is((select count(*)::int from limit_events where account_id = :'m2' and win = 'seven_day'), 1, 'unknown did not touch other windows');

-- weekly_threshold_alert_once_per_window
select tests.as_anon();
select tests.rep(:'tok1', tests.pl('status', 'b3@example.test',
  tests.lim(10, '2026-12-11 14:00+00', 85, '2026-12-14 00:00+00'))) as r \gset
select tests.rep(:'tok1', tests.pl('status', 'b3@example.test',
  tests.lim(10, '2026-12-11 14:00+00', 90, '2026-12-14 00:00+00'))) as r \gset
reset role;
select is((select count(*)::int from alerts where key like 'weekly80:' || :'b3' || ':%'), 1, 'weekly_threshold_alert_once_per_window: once');
select is((select message from alerts where key = 'weekly80:' || :'b3' || ':' || extract(epoch from timestamptz '2026-12-14 00:00+00')::bigint),
  E'\u26A0\uFE0F backup-3 is at 85% of its weekly limit (resets 00:00 Mon).', 'weekly threshold message');
select tests.as_anon();
select tests.rep(:'tok1', tests.pl('status', 'b3@example.test',
  tests.lim(10, '2026-12-11 14:00+00', 85, '2026-12-21 00:00+00'))) as r \gset
reset role;
select is((select count(*)::int from alerts where key like 'weekly80:' || :'b3' || ':%'), 2, 'weekly alert re-fires in next window');

-- next_backup tests (reset state)
update accounts set state = 'in_use' where kind = 'backup';
update accounts set state = 'free' where id in (:'b1', :'b2', :'b3');
delete from account_status where account_id in (:'b1', :'b2', :'b3');
insert into account_status (account_id, seven_day_pct, seven_day_resets_at) values
  (:'b1', 50, '2026-12-14 00:00+00'), (:'b2', 20, '2026-12-15 00:00+00'), (:'b3', 40, '2026-12-13 00:00+00');

select tests.as_user(:'admin_id', 'aal2');
select is((select label from next_backup()), 'backup-2', 'next_backup_prefers_lowest_weekly');
select is((select reason from next_backup()), 'lowest weekly use (20%)', 'next_backup reason lowest');
reset role;

-- over 90: all above 90, rank by soonest reset
update account_status set seven_day_pct = 95 where account_id in (:'b1', :'b2', :'b3');
select tests.as_user(:'admin_id', 'aal2');
select is((select label from next_backup()), 'backup-3', 'next_backup_over_90_ranks_by_reset');
select is((select reason from next_backup()), 'weekly resets soonest (2026-12-13 00:00)', 'next_backup reason reset');
reset role;

-- excludes in_use
update accounts set state = 'in_use' where id = :'b3';
select tests.as_user(:'admin_id', 'aal2');
select is((select label from next_backup()), 'backup-1', 'next_backup_excludes_in_use');
reset role;
select tests.as_user(gen_random_uuid(), 'aal2');
select throws_ok($$select * from next_backup()$$, '42501', null, 'next_backup is admin-gated');
reset role;

-- no-limits payload and one-window payload fabricate nothing
select tests.make_account('Main 3', 'main3@example.test', 'main') as m3 \gset
select tests.make_account('Main 4', 'main4@example.test', 'main') as m4 \gset
select tests.as_anon();
select tests.rep(:'tok1', tests.pl('prompt', 'main3@example.test')) as r \gset
reset role;
select is((select count(*)::int from limit_events where account_id = :'m3'), 0, 'no-limits payload: no limit_events');
select is((select count(*)::int from alerts where key like '%' || :'m3' || '%'), 0, 'no-limits payload: no alerts');
select tests.as_anon();
select tests.rep(:'tok1', tests.pl('status', 'main3@example.test',
  '{"limits":{"five_hour":{"pct":50,"resets_at":1797000000}}}'::jsonb)) as r \gset
select tests.rep(:'tok1', tests.pl('status', 'main3@example.test',
  '{"limits":{"seven_day":{"pct":50,"resets_at":1797000000}}}'::jsonb)) as r \gset
reset role;
select is((select count(*)::int from limit_events where account_id = :'m3'), 0, 'one-window payload under 100: no limit_events');
select is((select count(*)::int from alerts where key like '%' || :'m3' || '%'), 0, 'one-window payload under 100: no alerts');
select tests.as_anon();
select tests.rep(:'tok1', tests.pl('stop_failure', 'main4@example.test', '{"reason":"rate_limit"}')) as r \gset
reset role;
select is((select string_agg(win, ',') from limit_events where account_id = :'m4'), 'unknown', 'rate_limit with no limits on fresh account: exactly one unknown row');

select * from finish();
rollback;
