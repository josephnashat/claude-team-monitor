begin;
create extension if not exists pgtap;
\ir support/helpers.inc

select plan(22);

select tests.make_account('Alpha', 'alpha@example.test', 'main') as a1 \gset
select tests.make_account('Beta', 'beta@example.test', 'main') as a2 \gset
select tests.make_account('Gamma', 'gamma@example.test', 'main') as a3 \gset
select tests.make_account('Delta', 'delta@example.test', 'main') as a4 \gset
select tests.make_account('Eps', 'eps@example.test', 'main') as a5 \gset
select tests.make_account('Zeta', 'zeta@example.test', 'main') as a6 \gset
select tests.make_account('Eta', 'eta@example.test', 'main') as a7 \gset
select tests.make_account('Theta', 'theta@example.test', 'main') as a8 \gset
select tests.make_account('Iota', 'iota@example.test', 'main') as a9 \gset
select tests.make_account('Kappa', 'kappa@example.test', 'main') as a10 \gset

-- fixed "now" for every call
\set now '''2030-01-10 12:00:00+00'''

-- 5-hour reset: event with past resets_at, status below limit
insert into limit_events (account_id, win, at, resets_at)
  values (:'a1', 'five_hour', timestamptz '2030-01-10 06:00:00+00', timestamptz '2030-01-10 11:00:00+00')
  returning id as e1 \gset
insert into account_status (account_id, five_hour_pct, seven_day_pct, reported_at)
  values (:'a1', 40, 60, timestamptz '2030-01-10 11:30:00+00');
select notify_available_again(:now);
select is((select message from alerts where key = 'available:' || :'e1'),
  E'\u2705 Alpha is available again (5-hour limit reset)', 'five_hour_reset_alerts: exact copy');
select ok((select resolved_at is not null from limit_events where id = :'e1'),
  'five_hour_reset_alerts: event resolved');

-- weekly copy
insert into limit_events (account_id, win, at, resets_at)
  values (:'a2', 'seven_day', timestamptz '2030-01-05 06:00:00+00', timestamptz '2030-01-10 11:00:00+00')
  returning id as e2 \gset
select notify_available_again(:now);
select is((select message from alerts where key = 'available:' || :'e2'),
  E'\u2705 Beta is available again (weekly limit reset)', 'weekly_copy: exact copy');

-- unknown: status reported before the event does not count
insert into limit_events (account_id, win, at)
  values (:'a3', 'unknown', timestamptz '2030-01-10 10:00:00+00') returning id as e3 \gset
insert into account_status (account_id, five_hour_pct, seven_day_pct, reported_at)
  values (:'a3', 10, null, timestamptz '2030-01-10 09:00:00+00');
select notify_available_again(:now);
select is((select count(*)::int from alerts where key = 'available:' || :'e3'), 0,
  'unknown_needs_fresh_status: stale status gives no alert');
update account_status set reported_at = timestamptz '2030-01-10 11:00:00+00' where account_id = :'a3';
select notify_available_again(:now);
select is((select message from alerts where key = 'available:' || :'e3'),
  E'\u2705 Gamma is available again (limit reset)', 'unknown_needs_fresh_status: fresh status alerts');

-- other window blocks
insert into limit_events (account_id, win, at, resets_at)
  values (:'a4', 'five_hour', timestamptz '2030-01-10 06:00:00+00', timestamptz '2030-01-10 11:00:00+00')
  returning id as e4 \gset
insert into account_status (account_id, five_hour_pct, seven_day_pct, seven_day_resets_at, reported_at)
  values (:'a4', 20, 100, timestamptz '2030-01-11 12:00:00+00', timestamptz '2030-01-10 11:30:00+00');
select notify_available_again(:now);
select is((select count(*)::int from alerts where key = 'available:' || :'e4'), 0,
  'other_window_blocks: no alert while weekly is blocked');
select ok((select resolved_at is null from limit_events where id = :'e4'),
  'other_window_blocks: stays unresolved');
-- once the weekly reset has passed, it fires
select notify_available_again(timestamptz '2030-01-11 13:00:00+00');
select is((select count(*)::int from alerts where key = 'available:' || :'e4'), 1,
  'other_window_blocks: alerts after the weekly reset');

-- sent once
select notify_available_again(:now);
select notify_available_again(timestamptz '2030-01-11 13:00:00+00');
select is((select count(*)::int from alerts where key like 'available:%'), 4,
  'sent_once: running again adds no alert rows');

-- old unknown: silent
insert into limit_events (account_id, win, at)
  values (:'a5', 'unknown', timestamptz '2030-01-02 10:00:00+00') returning id as e5 \gset
select notify_available_again(:now);
select ok((select resolved_at is not null from limit_events where id = :'e5')
  and (select count(*)::int from alerts where key = 'available:' || :'e5') = 0,
  'old_unknown_silent: resolved without alert');

-- events with resolved_at set are ignored
insert into limit_events (account_id, win, at, resets_at, resolved_at)
  values (:'a6', 'five_hour', timestamptz '2030-01-10 06:00:00+00', timestamptz '2030-01-10 11:00:00+00',
          timestamptz '2030-01-10 11:10:00+00') returning id as e6 \gset
select notify_available_again(:now);
select is((select count(*)::int from alerts where key = 'available:' || :'e6'), 0,
  'resolved_events_ignored: no alert');

-- future-reset unresolved event blocks even with no status row
insert into limit_events (account_id, win, at, resets_at)
  values (:'a7', 'five_hour', timestamptz '2030-01-10 06:00:00+00', timestamptz '2030-01-10 11:00:00+00'),
         (:'a7', 'seven_day', timestamptz '2030-01-10 07:00:00+00', timestamptz '2030-01-12 00:00:00+00');
select notify_available_again(:now);
select is((select count(*)::int from alerts where message like '%Eta%'), 0,
  'future_event_blocks: no status row, no alert');
-- ... and with a stale status showing 60%
insert into account_status (account_id, five_hour_pct, seven_day_pct, reported_at)
  values (:'a7', 10, 60, timestamptz '2030-01-10 05:00:00+00');
select notify_available_again(:now);
select is((select count(*)::int from alerts where message like '%Eta%'), 0,
  'future_event_blocks: stale status, no alert');
select is((select count(*)::int from limit_events where account_id = :'a7' and resolved_at is null), 2,
  'future_event_blocks: both stay unresolved');

-- two clear events in one run: one alert, newest event's window
insert into limit_events (account_id, win, at, resets_at)
  values (:'a8', 'seven_day', timestamptz '2030-01-08 06:00:00+00', timestamptz '2030-01-09 00:00:00+00'),
         (:'a8', 'five_hour', timestamptz '2030-01-10 06:00:00+00', timestamptz '2030-01-10 11:00:00+00');
select notify_available_again(:now);
select is((select array_agg(message) from alerts where message like '%Theta%'),
  array[E'\u2705 Theta is available again (5-hour limit reset)'], 'multi_clear: one alert for newest event');
select is((select count(*)::int from limit_events where account_id = :'a8' and resolved_at is null), 0,
  'multi_clear: both resolved');

-- known window with null resets_at clears on fresh status, keeps window copy
insert into limit_events (account_id, win, at, resets_at)
  values (:'a9', 'seven_day', timestamptz '2030-01-10 10:00:00+00', null);
insert into account_status (account_id, five_hour_pct, seven_day_pct, reported_at)
  values (:'a9', null, null, timestamptz '2030-01-10 11:00:00+00');
select notify_available_again(:now);
select is((select message from alerts where message like '%Iota%'),
  E'\u2705 Iota is available again (weekly limit reset)', 'null_resets_at: clears on fresh status with null pcts');

-- null resets_at older than 7 days: silent
insert into limit_events (account_id, win, at, resets_at)
  values (:'a10', 'five_hour', timestamptz '2030-01-02 10:00:00+00', null);
select notify_available_again(:now);
select is((select count(*)::int from alerts where message like '%Kappa%')
  + (select count(*)::int from limit_events where account_id = :'a10' and resolved_at is null), 0,
  'null_resets_at_old: resolved silently');

-- internal function is not callable by clients
select tests.as_anon();
select throws_ok($q$select notify_available_again()$q$, '42501', null, 'internal_only: anon cannot call it');
reset role;

select is((select count(*)::int from cron.job where jobname = 'available-again'), 1, 'cron_job_exists');
select is((select command from cron.job where jobname = 'available-again'), 'select notify_available_again()',
  'cron_prune_independent: available-again job only sends alerts');
select is((select count(*)::int from cron.job where jobname = 'prune-activity' and command = 'select prune_activity()'), 1,
  'cron_prune_independent: prune_activity has its own job, so a failing alert run cannot skip it');

select * from finish();
rollback;
