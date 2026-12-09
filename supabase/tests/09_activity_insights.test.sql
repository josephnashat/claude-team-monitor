begin;
create extension if not exists pgtap;
\ir support/helpers.inc

select plan(37);

select tests.make_admin() as admin_id \gset
select tests.make_account('Main 1', 'main1@example.test', 'main') as m1 \gset
select tests.make_account('Main 2', 'main2@example.test', 'main') as m2 \gset
select tests.make_account('backup-1', 'b1@example.test', 'backup') as b1 \gset
select tests.make_account('backup-2', 'b2@example.test', 'backup') as b2 \gset
update settings set summary_tz = 'UTC', idle_alert_hours = 3 where id = 1;

-- ---------------------------------------------------------------------------
-- Trigger: activity buckets
insert into sessions (session_id, account_id, project, state, last_working_at, input_tokens, output_tokens, cost_usd)
  values ('s1', :'m1', 'projA', 'working', now(), 60, 40, 1.5);
select is((select count(*)::int from activity where account_id = :'m1'), 1,
  'activity_bucket_on_prompt: one activity row');
select ok((select working from activity where account_id = :'m1'),
  'activity_bucket_on_prompt: working is true');
select is((select tokens from activity where account_id = :'m1'), 100::bigint,
  'activity_bucket_on_prompt: tokens 100');
select is((select bucket from activity where account_id = :'m1'),
  date_bin('15 minutes', now(), timestamptz '2000-01-01 00:00:00+00'),
  'activity_bucket_on_prompt: bucket is the 15-minute bin of now');

update sessions set input_tokens = 150, output_tokens = 100, cost_usd = 2.5 where session_id = 's1';
select is((select tokens from activity where account_id = :'m1'), 250::bigint,
  'token_delta_only: only the delta (150) was added');
select is((select cost_usd from activity where account_id = :'m1'), 2.5::numeric,
  'token_delta_only: cost delta added');

update sessions set input_tokens = 30, output_tokens = 20, cost_usd = 0.1 where session_id = 's1';
select is((select tokens from activity where account_id = :'m1'), 250::bigint,
  'no_negative_delta: lower totals add nothing');
select is((select cost_usd from activity where account_id = :'m1'), 2.5::numeric,
  'no_negative_delta: lower cost adds nothing');

insert into sessions (session_id, account_id, project, state, last_working_at)
  values ('s2', :'b1', 'projB', 'working', now() - interval '7 hours');
update sessions set last_seen_at = now() where session_id = 's2';
select is((select count(*)::int from activity where account_id = :'b1'), 0,
  'stale_working_not_counted: stale working session without tokens records nothing');

-- ---------------------------------------------------------------------------
-- Prune
insert into activity (account_id, bucket, project, working) values
  (:'m2', now() - interval '91 days', 'old', true),
  (:'m2', now() - interval '89 days', 'new', true);
select prune_activity();
select is((select count(*)::int from activity where account_id = :'m2' and project = 'old'), 0,
  'prune_activity_90d: 91-day-old bucket deleted');
select is((select count(*)::int from activity where account_id = :'m2' and project = 'new'), 1,
  'prune_activity_90d: 89-day-old bucket kept');
delete from activity where account_id = :'m2';

-- ---------------------------------------------------------------------------
-- overview_insights
select tests.as_user(:'admin_id', 'aal2');
select is(jsonb_array_length(overview_insights() -> 'tokens_daily'), 14,
  'insights_shape: 14 daily entries');
select is(overview_insights() -> 'tokens_daily' -> 13 ->> 'day', to_char(now() at time zone 'UTC', 'YYYY-MM-DD'),
  'insights_shape: last day is today');
select is(((overview_insights() -> 'tokens_daily' -> 13) ->> 'main')::bigint, 250::bigint,
  'insights_shape: today main tokens summed');
select is(jsonb_array_length(overview_insights() -> 'backups'), 2,
  'insights_shape: every backup listed');
select is((select (e ->> 'hours')::numeric from jsonb_array_elements(overview_insights() -> 'backups') e
            where e ->> 'label' = 'backup-1'), 0::numeric,
  'insights_shape: backup with no activity has 0 hours');
select is(jsonb_array_length(overview_insights() -> 'today'), 1,
  'insights_shape: today lists only accounts with working slots');

reset role;
insert into limit_events (account_id, win, at, resets_at) values
  (:'m1', 'five_hour', now(), now() + interval '1 hour'),
  (:'m1', 'seven_day', now(), now() + interval '2 days'),
  (:'m1', 'five_hour', date_trunc('week', now() at time zone 'UTC') at time zone 'UTC' - interval '1 day', now() - interval '6 days');
select tests.as_user(:'admin_id', 'aal2');
select is(overview_insights() ->> 'limits_week' || '/' || (overview_insights() ->> 'limits_last_week'), '2/1',
  'insights_week_counts: 2 this week, 1 last week');

reset role;
delete from activity;
-- project pN gets exactly N working buckets, anchored at the UTC week start so the result does not
-- depend on the weekday or time of day the suite runs
insert into activity (account_id, bucket, project, working, tokens)
  select :'m1', (date_trunc('week', now() at time zone 'UTC') at time zone 'UTC') + (k * interval '15 minutes'),
         'p' || p, true, 1
    from generate_series(1, 9) p, generate_series(0, 8) k
   where k < p;
select tests.as_user(:'admin_id', 'aal2');
select is((select string_agg(e ->> 'project', ',') from jsonb_array_elements(overview_insights() -> 'projects') e),
  'p9,p8,p7,p6,p5,p4,p3,p2',
  'insights_projects_top8: 8 projects ordered by hours');

select tests.as_user(:'admin_id', 'aal1');
select throws_ok($$select overview_insights()$$, '42501', null, 'insights_admin_only: aal1 admin rejected');
select tests.as_anon();
select throws_ok($$select overview_insights()$$, '42501', null, 'insights_admin_only: anon rejected');

reset role;
update settings set summary_tz = 'Mars/Base' where id = 1;
select tests.as_user(:'admin_id', 'aal2');
select is(overview_insights() ->> 'tz', 'UTC', 'insights_bad_tz: falls back to UTC');

-- ---------------------------------------------------------------------------
-- Non-UTC time zone (Asia/Kolkata, +05:30): slots, weekly totals, week boundary, backup hours
reset role;
delete from activity;
update settings set summary_tz = 'Asia/Kolkata' where id = 1;
select (date_trunc('day', now() at time zone 'Asia/Kolkata') + interval '10 hours 15 minutes') at time zone 'Asia/Kolkata' as t1 \gset
select (date_trunc('day', now() at time zone 'Asia/Kolkata') + interval '10 hours 30 minutes') at time zone 'Asia/Kolkata' as t2 \gset
select date_trunc('week', now() at time zone 'Asia/Kolkata') at time zone 'Asia/Kolkata' as wk \gset
insert into activity (account_id, bucket, project, working, tokens, cost_usd) values
  (:'m1', :'t1', 'x', true, 10, 0.5),
  (:'m1', :'t2', 'y', true, 20, 0.25),
  (:'b2', :'t1', 'x', true, 0, 0),
  (:'b2', :'t1', 'y', true, 0, 0),
  (:'b2', :'t2', 'x', true, 0, 0),
  -- backup account (not 'main'), so the main-token day total stays 30 even when the week start is today (Monday)
  (:'b1', :'wk'::timestamptz, 'edge', false, 7, 0),
  (:'b1', :'wk'::timestamptz - interval '15 minutes', 'edge', false, 1000, 0);
select tests.as_user(:'admin_id', 'aal2');
select is(overview_insights() ->> 'tz', 'Asia/Kolkata', 'insights_tz: configured zone used');
select is((select e -> 'slots' from jsonb_array_elements(overview_insights() -> 'today') e where e ->> 'label' = 'Main 1'),
  '[41, 42]'::jsonb, 'insights_today_slots: 10:15 and 10:30 local are slots 41 and 42');
select is(jsonb_array_length(overview_insights() -> 'today'), 2,
  'insights_today_slots: only accounts with working slots (Main 1, backup-2)');
select is((overview_insights() ->> 'tokens_week')::bigint, 37::bigint,
  'insights_tokens_week: includes the local week-start bucket, excludes the one before it');
select is((overview_insights() ->> 'cost_week')::numeric, 0.75::numeric,
  'insights_cost_week: summed for this week');
select is((select (e ->> 'hours')::numeric from jsonb_array_elements(overview_insights() -> 'backups') e
            where e ->> 'label' = 'backup-2'), 0.5::numeric,
  'insights_backup_hours: 2 distinct buckets across 2 projects = 0.5 h');
select is(overview_insights() -> 'tokens_daily' -> 13 ->> 'day', to_char(now() at time zone 'Asia/Kolkata', 'YYYY-MM-DD'),
  'insights_tz: last day is today in the configured zone');
select is(((overview_insights() -> 'tokens_daily' -> 13) ->> 'main')::bigint, 30::bigint,
  'insights_tz: today main tokens bucketed by local day');

-- ---------------------------------------------------------------------------
-- record_activity() must never break report(): huge totals are clamped and saturate
reset role;
delete from activity;
update settings set summary_tz = 'UTC' where id = 1;
select tests.as_user(:'admin_id', 'aal2');
select create_device('pc-big') as tok \gset
select tests.as_anon();
select is(report(:'tok', jsonb_build_object('v', '1.0.0', 'event', 'prompt',
    'account', jsonb_build_object('email', 'main2@example.test'),
    'session', jsonb_build_object('id', 'big1', 'project', 'huge'),
    'usage', jsonb_build_object('input_tokens', 9000000000000000000, 'output_tokens', 9000000000000000000, 'cost_usd', 99999999))),
  'ok', 'activity_huge_tokens: report() with 9e18 input and output tokens returns ok');
reset role;
select is((select tokens from activity where account_id = :'m2' and project = 'huge'), 100000000000::bigint,
  'activity_huge_tokens: token delta clamped to 1e11');
select is((select cost_usd from activity where account_id = :'m2' and project = 'huge'), 100000::numeric,
  'activity_huge_tokens: cost delta clamped to 100000');
select tests.as_user(:'admin_id', 'aal2');
select lives_ok($q$select overview_insights()$q$, 'activity_huge_tokens: overview_insights() still succeeds');
reset role;

-- bucket additions saturate instead of overflowing bigint / numeric(12,4)
update activity set tokens = 9223372036854000000, cost_usd = 99999999.9999 where account_id = :'m2' and project = 'huge';
select lives_ok($q$update sessions set input_tokens = 9100000000000000000, cost_usd = 99999999.9999 where session_id = 'big1'$q$,
  'activity_saturates: session update on a full bucket does not fail');
select ok((select tokens = 9223372036854775807 and cost_usd = 99999999.9999 from activity where account_id = :'m2' and project = 'huge'),
  'activity_saturates: bucket stays at its ceiling');
select tests.as_user(:'admin_id', 'aal2');
select lives_ok($q$select overview_insights()$q$, 'activity_saturates: overview_insights() succeeds with a full bucket');

select * from finish();
rollback;
