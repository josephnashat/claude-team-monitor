begin;
create extension if not exists pgtap;
\ir support/helpers.inc

select plan(30);

select tests.make_admin() as admin_id \gset
select tests.make_account('main-1', 'm1@example.test', 'main') as main1 \gset
select tests.make_account('backup-1', 'b1@example.test', 'backup') as bak1 \gset
select tests.make_account('backup-2', 'b2@example.test', 'backup') as bak2 \gset
insert into devices (id, name, token_hash, reporter_version, last_seen_at)
  values ('00000000-0000-0000-0000-0000000000d1', 'pc-1', 'h1', '1.2.0', '2026-12-08 11:00+00');
select '00000000-0000-0000-0000-0000000000d1'::uuid as d1 \gset

-- semver helper
select ok(semver_lt('0.9.0', '1.0.0'), 'outdated_reporter_alert: 0.9.0 < 1.0.0');
select ok(not semver_lt('1.10.0', '1.9.0'), 'outdated_reporter_alert: 1.10.0 is not < 1.9.0');
select ok(semver_lt(null, '1.0.0'), 'semver: null treated as 0.0.0');

-- timeout_marks_possibly_free
update accounts set state = 'in_use', current_device_id = :'d1', current_project = 'proj', state_since = '2026-12-05 00:00+00'
  where id = :'main1';
insert into sessions (session_id, account_id, device_id, project, state, started_at, last_seen_at)
  values ('s-main', :'main1', :'d1', 'proj', 'idle', '2026-12-05 00:00+00', '2026-12-06 00:00+00');
select run_maintenance('2026-12-08 12:00+00');
select is((select state from accounts where id = :'main1'), 'possibly_free', 'timeout_marks_possibly_free: state');
select is((select count(*)::int from assignment_log where account_id = :'main1' and event = 'unassigned' and reason = 'timeout'), 1,
  'timeout_marks_possibly_free: logged');
select run_maintenance('2026-12-08 12:05+00');
select is((select count(*)::int from assignment_log where account_id = :'main1' and reason = 'timeout'), 1,
  'timeout_marks_possibly_free: not repeated');

-- main_account_not_idle_alerted: fresh, long not working, in_use main; only the kind filter excludes it
select tests.make_account('main-2', 'm2@example.test', 'main') as main2 \gset
update accounts set state = 'in_use', current_device_id = :'d1', state_since = '2026-12-08 06:00+00' where id = :'main2';
insert into sessions (session_id, account_id, device_id, project, state, started_at, last_seen_at, last_working_at)
  values ('s-main2', :'main2', :'d1', 'proj', 'idle', '2026-12-08 06:00+00', '2026-12-08 11:50+00', null);

-- idle_backup_alert_once
update accounts set state = 'in_use', current_device_id = :'d1', current_project = 'proj', state_since = '2026-12-08 06:00+00'
  where id = :'bak1';
insert into sessions (session_id, account_id, device_id, project, state, started_at, last_seen_at, last_working_at)
  values ('s-bak', :'bak1', :'d1', 'proj', 'idle', '2026-12-08 06:00+00', '2026-12-08 11:50+00', '2026-12-08 08:00+00');
select run_maintenance('2026-12-08 12:00+00');
select run_maintenance('2026-12-08 12:05+00');
select is((select count(*)::int from alerts where key = 'idle:' || :'bak1' || ':' || extract(epoch from timestamptz '2026-12-08 06:00+00')::bigint),
  1, 'idle_backup_alert_once: one alert');
select is((select message from alerts where key like 'idle:' || :'bak1' || '%'),
  E'\U0001F4A4 backup-1 has been idle on pc-1 for 4h while assigned.', 'idle_backup_alert_once: message');
select is((select state from accounts where id = :'bak1'), 'in_use', 'idle_backup_alert_once: still in_use');

select is((select count(*)::int from alerts where key like 'idle:' || :'main2' || '%'), 0,
  'main_account_not_idle_alerted: no idle alert for in_use main');

-- recently working backup is not idle-alerted
update accounts set state = 'in_use', current_device_id = :'d1', state_since = '2026-12-08 06:00+00' where id = :'bak2';
insert into sessions (session_id, account_id, device_id, project, state, started_at, last_seen_at, last_working_at)
  values ('s-bak2', :'bak2', :'d1', 'proj', 'working', '2026-12-08 06:00+00', '2026-12-08 11:59+00', '2026-12-08 11:59+00');
select run_maintenance('2026-12-08 12:00+00');
select is((select count(*)::int from alerts where key like 'idle:' || :'bak2' || '%'), 0, 'working backup not idle-alerted');

-- outdated_reporter_alert
update devices set reporter_version = '0.9.0' where id = :'d1';
select run_maintenance('2026-12-08 12:00+00');
select is((select message from alerts where key = 'outdated:pc-1:0.9.0'),
  E'\u2B06\uFE0F Reporter on pc-1 is outdated (0.9.0). Please reinstall.', 'outdated_reporter_alert: message');
update devices set reporter_version = '1.10.0' where id = :'d1';
select run_maintenance('2026-12-08 12:00+00');
select is((select count(*)::int from alerts where key like 'outdated:%'), 1, 'outdated_reporter_alert: 1.10.0 not flagged');

-- quiet_device_alert
insert into devices (name, token_hash, reporter_version, last_seen_at)
  values ('pc-quiet', 'h2', '1.2.0', '2026-11-20 10:00+00'),
         ('pc-revoked', 'h3', '1.2.0', '2026-11-01 10:00+00');
update devices set revoked_at = '2026-11-02+00' where name = 'pc-revoked';
select run_maintenance('2026-12-08 12:00+00');
select is((select message from alerts where key = 'quiet:pc-quiet:2026-11-20'),
  E'\U0001F507 Device pc-quiet has not reported since 2026-11-20.', 'quiet_device_alert: message');
select is((select count(*)::int from alerts where key like 'quiet:%'), 1, 'quiet_device_alert: revoked and active devices skipped');

-- retention_deletes_old_keeps_assignment_log
insert into sessions (session_id, account_id, started_at, last_seen_at)
  values ('s-old', :'bak2', '2026-08-01+00', '2026-08-01+00');
insert into limit_samples (account_id, at) values (:'bak2', '2026-08-01+00'), (:'bak2', '2026-12-01+00');
insert into limit_events (account_id, win, at, resets_at) values (:'bak2', 'five_hour', '2026-08-01+00', '2026-08-01 05:00+00');
insert into assignment_log (account_id, event, reason, at) values (:'bak2', 'assigned', 'sign_in', '2026-08-01+00');
insert into alerts (key, message, created_at, sent_at) values ('old:sent', 'x', '2026-10-01+00', '2026-10-01+00'),
  ('old:unsent', 'x', '2026-10-01+00', null);
select run_maintenance('2026-12-08 12:00+00');
select is((select count(*)::int from sessions where session_id = 's-old'), 0, 'retention: old session deleted');
select is((select count(*)::int from limit_samples where account_id = :'bak2'), 1, 'retention: old sample deleted, new kept');
select is((select count(*)::int from limit_events where account_id = :'bak2'), 0, 'retention: old limit event deleted');
select is((select count(*)::int from assignment_log where at = '2026-08-01+00'), 1, 'retention: assignment_log kept');
select is((select array_agg(key order by key) from alerts where key like 'old:%'), array['old:unsent'], 'retention: old sent alert deleted, unsent kept');

-- weekly_summary_lines
insert into sessions (session_id, account_id, device_id, project, started_at, last_seen_at, ended_at, input_tokens, output_tokens, state)
  values ('s-sum1', :'bak1', :'d1', 'alpha', '2026-12-02 10:00+00', '2026-12-02 12:00+00', '2026-12-02 12:00+00', 1000, 500, 'ended'),
         ('s-sum2', :'bak1', :'d1', 'beta', '2026-12-03 10:00+00', '2026-12-03 10:30+00', '2026-12-03 10:30+00', 100, 0, 'ended');
insert into limit_events (account_id, device_id, win, at, resets_at)
  values (:'bak1', :'d1', 'five_hour', '2026-12-04 10:00+00', '2026-12-04 15:00+00');
select matches(weekly_summary('2026-12-01+00', '2026-12-08+00'), 'backup-1 \(backup\): 2\.5h active · 1600 tokens · top: alpha · limit hits: 1',
  'weekly_summary_lines: backup line');
select matches(weekly_summary('2026-12-01+00', '2026-12-08+00'), 'Ran out most: pc-1 \(1 times\)\nBy PC: ',
  'weekly_summary_lines: ran out most');

-- invalid summary_tz must not abort the rest of maintenance
select tests.make_account('main-3', 'm3@example.test', 'main') as main3 \gset
update accounts set state = 'in_use', state_since = '2026-12-01+00' where id = :'main3';
insert into sessions (session_id, account_id, started_at, last_seen_at)
  values ('s-main3', :'main3', '2026-12-01+00', '2026-12-01+00');
update settings set summary_tz = 'Not/AZone' where id = 1;
select lives_ok($$select run_maintenance('2026-12-08 12:00+00')$$, 'bad_summary_tz: run_maintenance does not raise');
select is((select state from accounts where id = :'main3'), 'possibly_free', 'bad_summary_tz: timeout still applied');

-- header dates follow summary_tz (invalid tz falls back to UTC)
update settings set summary_tz = 'Africa/Cairo' where id = 1;
select matches(weekly_summary('2026-11-29+00', '2026-12-06 23:30+00'), '^.* 2026-11-29.2026-12-07',
  'weekly_summary_header: dates in summary_tz');
update settings set summary_tz = 'Not/AZone' where id = 1;
select matches(weekly_summary('2026-11-29+00', '2026-12-06 23:30+00'), '^.* 2026-11-29.2026-12-06',
  'weekly_summary_header: invalid tz falls back to UTC');

-- summary_enqueued_once_at_configured_hour (Sunday 2026-12-13 20:30 UTC)
update settings set summary_dow = 0, summary_hour = 20, summary_tz = 'UTC', last_summary_at = null where id = 1;
select run_maintenance('2026-12-13 19:30+00');
select is((select count(*)::int from alerts where key like 'summary:%'), 0, 'summary: not enqueued off-hour');
select run_maintenance('2026-12-13 20:30+00');
select run_maintenance('2026-12-13 20:35+00');
select is((select count(*)::int from alerts where key = 'summary:2026-12-13'), 1, 'summary_enqueued_once_at_configured_hour');

-- db_usage_admin_only
select tests.as_anon();
select throws_ok($$select * from db_usage()$$, '42501', null, 'db_usage_admin_only: anon denied');
select tests.as_user(:'admin_id', 'aal2');
select is((select limit_bytes from db_usage()), 524288000::bigint, 'db_usage_admin_only: admin gets limit');

select * from finish();
rollback;
