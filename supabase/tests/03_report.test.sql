begin;
create extension if not exists pgtap;
\ir support/helpers.inc

select plan(36);

select tests.make_admin() as admin_id \gset
select tests.make_account('Main 1', 'Main1@Example.test', 'main') as acct \gset

select tests.as_user(:'admin_id', 'aal2');
select create_device('pc-1') as tok \gset
select create_device('pc-2') as tok2 \gset
reset role;

-- payload builders
create function tests.pl(p_event text, p_email text default 'main1@example.test', p_extra jsonb default '{}') returns jsonb
language sql as $$
  select jsonb_build_object(
    'v','1.0.0','event',p_event,
    'account', case when p_email is null then null else jsonb_build_object('email',p_email,'uuid','u-1') end,
    'session', jsonb_build_object('id','s1','title','My title','cwd','C:\x\proj','project','proj','branch','main','model','opus','cc_version','2.0'),
    'device', jsonb_build_object('computer','PC1','user','bob','local_ip','10.0.0.5')) || p_extra
$$;
grant execute on function tests.pl(text,text,jsonb) to anon;


select tests.as_anon();

select is(report('cam_nope', tests.pl('status')), 'bad_token', 'bad_token');
select is(report(:'tok', tests.pl('status', 'nobody@example.test')), 'ignored_unknown_account', 'unknown_email_ignored: status');
select is(report(:'tok', tests.pl('status', null)), 'ignored_unknown_account', 'null_account_ignored: status');
select is(report(:'tok', tests.pl('bogus')), 'bad_payload', 'unknown event is bad_payload');
select is(report(:'tok', tests.pl('status', p_extra => '{"session":{"title":"x"}}')), 'bad_payload', 'missing session.id is bad_payload');
select is(report(:'tok', tests.pl('status', p_extra => jsonb_build_object('session', jsonb_build_object('id','s9','title',repeat('a',501))))), 'bad_payload', 'long string is bad_payload');
select is(report(:'tok', tests.pl('status', p_extra => '{"limits":{"five_hour":{"pct":150,"resets_at":1796728800}}}')), 'bad_payload', 'pct_out_of_range_bad_payload');
select is(report(:'tok', tests.pl('status', p_extra => '{"limits":{"five_hour":{"pct":"abc"}}}')), 'bad_payload', 'non-numeric pct is bad_payload, no raise');
reset role;

select is((select count(*)::int from sessions), 0, 'unknown_email_ignored: no session rows');
select isnt((select warn_unidentified_at from devices where name='pc-1'), null, 'unknown_email_ignored: warn_unidentified_at set');
select is((select count(*)::int from alerts where key like 'unidentified:%'), 1, 'null_account_ignored: one alert after two calls same day');
select is((select message from alerts where key like 'unidentified:%'),
  'Unidentified Claude account on device pc-1. Check the reporter on that PC.', 'alert message text');

select tests.as_anon();
select is(report(:'tok', tests.pl('status', p_extra => '{"usage":{"input_tokens":1234,"output_tokens":56,"cost_usd":0.5},"limits":{"five_hour":{"pct":19,"resets_at":1796728800},"seven_day":{"pct":34,"resets_at":1796965200}}}')), 'ok', 'status ok');
reset role;
select is((select title||'|'||project||'|'||cwd||'|'||input_tokens from sessions where session_id='s1'), 'My title|proj|C:\x\proj|1234', 'status_creates_session_and_status: session fields');
select is((select seven_day_pct from account_status where account_id=:'acct'), 34::numeric, 'status_creates_session_and_status: seven_day_pct');
select is((select seven_day_resets_at from account_status where account_id=:'acct'), to_timestamp(1796965200), 'status_creates_session_and_status: seven_day_resets_at');
select is((select account_uuid from accounts where id=:'acct'), 'u-1', 'account_uuid filled');
select is((select count(*)::int from limit_samples where account_id=:'acct'), 1, 'sample inserted');

select tests.as_anon();
select is(report(:'tok', tests.pl('status', p_extra => '{"limits":{"five_hour":{"pct":20,"resets_at":1796728800}}}')), 'ok', 'setup call 1 ok');
reset role;
select is((select count(*)::int from limit_samples where account_id=:'acct'), 1, 'samples_throttled');

select tests.as_anon();
select is(report(:'tok', tests.pl('prompt')), 'ok', 'setup call 2 ok');
reset role;
select is((select state from sessions where session_id='s1'), 'working', 'prompt_sets_working');
select tests.as_anon();
select is(report(:'tok', tests.pl('stop')), 'ok', 'setup call 3 ok');
reset role;
select is((select state from sessions where session_id='s1'), 'idle', 'stop_sets_idle');
select tests.as_anon();
select is(report(:'tok', tests.pl('stop_failure', p_extra => '{"reason":"rate_limit"}')), 'ok', 'setup call 4 ok');
reset role;
select is((select state from sessions where session_id='s1'), 'limited', 'rate_limit_failure_sets_limited');

select set_config('request.headers', '{"x-forwarded-for":"203.0.113.7, 10.0.0.1"}', true);
select tests.as_anon();
select is(report(:'tok', tests.pl('status')), 'ok', 'setup call 5 ok');
reset role;
select is((select public_ip from sessions where session_id='s1'), '203.0.113.7', 'public_ip_from_header');

-- window without pct is rejected and leaves account_status untouched
select tests.as_anon();
select is(report(:'tok', tests.pl('status', p_extra => '{"limits":{"five_hour":{}}}')), 'bad_payload', 'window_without_pct_bad_payload');
reset role;
select is((select five_hour_pct from account_status where account_id=:'acct'), 20::numeric, 'window_without_pct_bad_payload: account_status unchanged');

-- no_limits_warning: fresh session s2 on pc-2 gets 3 status reports with no limits
-- (only status reports after the session has worked count, so s2 starts as a working session)
insert into sessions (session_id, account_id, device_id, last_working_at)
  select 's2', :'acct', id, now() from devices where name = 'pc-2';
select tests.as_anon();
select is(report(:'tok2', jsonb_set(tests.pl('status'), '{session,id}', '"s2"')), 'ok', 'setup call 6 ok');
select is(report(:'tok2', jsonb_set(tests.pl('status'), '{session,id}', '"s2"')), 'ok', 'setup call 7 ok');
reset role;
select is((select warn_no_limits from devices where name='pc-2'), false, 'no warning after two');
select tests.as_anon();
select is(report(:'tok2', jsonb_set(tests.pl('status'), '{session,id}', '"s2"')), 'ok', 'setup call 8 ok');
reset role;
select is((select warn_no_limits from devices where name='pc-2'), true, 'no_limits_warning_after_three_status');

-- rate limit: pc-2 has used 3 this minute; 57 more are ok, then limited
select tests.as_anon();
select count(*) filter (where r = 'ok') as oks, count(*) filter (where r = 'rate_limited') as rls
from (select report(:'tok2', tests.pl('prompt')) as r from generate_series(1, 58)) q \gset
reset role;
select is(:rls, 1, 'sixty_first_report_in_minute_rate_limited');

select * from finish();
rollback;
