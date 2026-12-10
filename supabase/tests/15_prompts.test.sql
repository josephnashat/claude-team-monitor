begin;
create extension if not exists pgtap;
\ir support/helpers.inc

select plan(82);

select tests.make_admin() as admin_id \gset
select tests.make_account('Main S', 'src@example.test', 'main') as acc_s \gset
select tests.make_account('Bk A', 'a@example.test', 'backup') as acc_a \gset
select tests.make_account('Main L', 'l@example.test', 'main') as acc_l \gset

select tests.as_user(:'admin_id', 'aal2');
select create_device('pc-1') as tok1 \gset
select create_device('pc-2') as tok2 \gset
select create_device('pc-old') as tok3 \gset
select create_device('pc-4') as tok4 \gset
reset role;
select id as dev1 from devices where name = 'pc-1' \gset
select id as dev2 from devices where name = 'pc-2' \gset
select id as dev3 from devices where name = 'pc-old' \gset
update devices set reporter_version = '1.2.0' where name in ('pc-1', 'pc-2', 'pc-4');
update devices set reporter_version = '1.1.0' where id = :'dev3';

-- Main L: 5-hour window at 100% until far in the future.
insert into account_status (account_id, five_hour_pct, five_hour_resets_at, seven_day_pct, reported_at)
  values (:'acc_l', 100, timestamptz '2099-01-01 12:00:00+00', 40, now());

insert into sessions (session_id, account_id, device_id, title, state)
  values ('sess-1', :'acc_s', :'dev1', 'First', 'idle') returning id as s1 \gset
insert into sessions (session_id, account_id, device_id, title, project, state)
  values ('sess-2', :'acc_a', :'dev2', '', 'proj2', 'idle') returning id as s2 \gset
insert into sessions (session_id, account_id, device_id, state)
  values ('sess-3', :'acc_s', :'dev1', 'idle') returning id as s3 \gset
insert into sessions (session_id, account_id, device_id, state)
  values ('sess-old', :'acc_s', :'dev3', 'idle') returning id as s_old \gset
insert into sessions (session_id, account_id, device_id, state, last_working_at)
  values ('sess-work', :'acc_s', :'dev1', 'working', now()) returning id as s_work \gset
insert into sessions (session_id, account_id, device_id, state)
  values ('sess-work-null', :'acc_s', :'dev1', 'working') returning id as s_work_null \gset
insert into sessions (session_id, account_id, device_id, state, last_working_at)
  values ('sess-stale', :'acc_a', :'dev2', 'working', now() - interval '7 hours') returning id as s_stale \gset
insert into sessions (session_id, account_id, device_id, state, ended_at)
  values ('sess-end', :'acc_s', :'dev1', 'ended', now()) returning id as s_end \gset
insert into sessions (session_id, account_id, device_id, state)
  values ('sess-lim', :'acc_l', :'dev1', 'idle') returning id as s_lim \gset
-- sess-moved: the acc_s row is superseded by a newer report under acc_a.
insert into sessions (session_id, account_id, device_id, state, last_seen_at)
  values ('sess-moved', :'acc_s', :'dev1', 'idle', now() - interval '1 hour') returning id as s_moved_old \gset
insert into sessions (session_id, account_id, device_id, state, last_seen_at)
  values ('sess-moved', :'acc_a', :'dev1', 'idle', now()) returning id as s_moved_new \gset

-- ---------------------------------------------------------------------------
-- Grants
select ok(not has_function_privilege('anon', 'public.request_prompt(bigint[], text)', 'execute'),
  'grants: anon cannot request_prompt');
select ok(has_function_privilege('authenticated', 'public.request_prompt(bigint[], text)', 'execute'),
  'grants: authenticated can request_prompt');
select ok(has_function_privilege('anon', 'public.prompt_answer(text, bigint, text)', 'execute'),
  'grants: anon can prompt_answer');
select ok(not has_function_privilege('authenticated', 'public.purge_prompt_text(timestamptz)', 'execute'),
  'grants: purge_prompt_text is internal');

-- ---------------------------------------------------------------------------
-- request_prompt
select tests.as_user(gen_random_uuid(), 'aal2');
select throws_ok(format('select request_prompt(array[%s]::bigint[], %L)', :s1, 'hi'), '42501', 'forbidden',
  'request_prompt_forbidden: non-admin refused');
reset role;

select tests.as_user(:'admin_id', 'aal2');
select request_prompt(array[:s1, :s2]::bigint[], E'  continue with the tests \n') as ids \gset
reset role;
select is(cardinality(:'ids'::bigint[]), 2, 'request_prompt_happy: two ids returned');
select is((select string_agg(r.kind || ':' || r.session_id || ':' || d.name || ':' || r.prompt || ':'
                             || coalesce(r.mode, '-') || ':' || r.status, '|' order by r.id)
             from switch_requests r join devices d on d.id = r.device_id where r.id = any(:'ids'::bigint[])),
  'prompt:sess-1:pc-1:continue with the tests:-:pending|prompt:sess-2:pc-2:continue with the tests:-:pending',
  'request_prompt_happy: one prompt row per session, on each session''s own PC, text trimmed');
select is((select count(*)::int from switch_requests r join sessions s on s.id = r.session_row
            where r.id = any(:'ids'::bigint[]) and r.to_account = s.account_id and r.from_account = s.account_id
              and r.created_by = :'admin_id'::uuid), 2,
  'request_prompt_happy: to and from are the session''s own account, created_by set');
select id as rp1 from switch_requests where session_id = 'sess-1' and kind = 'prompt' \gset
select id as rp2 from switch_requests where session_id = 'sess-2' and kind = 'prompt' \gset

select tests.as_user(:'admin_id', 'aal2');
select is(cardinality(request_prompt(array[:s_stale]::bigint[], repeat('y', 2000))), 1,
  'request_prompt_text: 2000 characters accepted, stale working session allowed');
select throws_ok(format('select request_prompt(array[%s]::bigint[], %L)', :s_old, 'hi'), '22023',
  'device not prompt-capable', 'request_prompt_refuses: reporter older than 1.2.0');
select throws_ok(format('select request_prompt(array[%s]::bigint[], %L)', :s_work, 'hi'), '22023',
  'session busy or ended', 'request_prompt_refuses: working');
select throws_ok(format('select request_prompt(array[%s]::bigint[], %L)', :s_work_null, 'hi'), '22023',
  'session busy or ended', 'request_prompt_refuses: working without last_working_at counts as fresh');
select throws_ok(format('select request_prompt(array[%s]::bigint[], %L)', :s_end, 'hi'), '22023',
  'session busy or ended', 'request_prompt_refuses: ended');
select throws_ok(format('select request_prompt(array[%s]::bigint[], %L)', :s_lim, 'hi'), '22023',
  'account at limit', 'request_prompt_refuses: account at limit');
select throws_ok(format('select request_prompt(array[%s]::bigint[], %L)', :s3, E'  \n '), '22023',
  'bad prompt', 'request_prompt_refuses: empty text after trim');
select throws_ok(format('select request_prompt(array[%s]::bigint[], %L)', :s3, repeat('y', 2001)), '22023',
  'bad prompt', 'request_prompt_refuses: 2001 characters');
select throws_ok(format('select request_prompt(array[%s]::bigint[], null)', :s3), '22023',
  'bad prompt', 'request_prompt_refuses: null text');
select throws_ok(format('select request_prompt(array[%s]::bigint[], %L)', :s_moved_old, 'hi'), '22023',
  'session moved to another account', 'request_prompt_refuses: superseded row');
select throws_ok(format('select request_prompt(array[%s]::bigint[], %L)', :s1, 'again'), '22023',
  'switch already in progress', 'request_prompt_refuses: open (pending) request for the session');
select throws_ok('select request_prompt(array[0]::bigint[], ''hi'')', '22023',
  'session not found', 'request_prompt_refuses: unknown session');
select throws_ok(format('select request_prompt(array[%s, %s]::bigint[], %L)', :s3, :s_end, 'hi'), '22023',
  'session busy or ended', 'request_prompt_atomic: one bad session refuses the batch');
reset role;
select is((select count(*)::int from switch_requests where session_id = 'sess-3'), 0,
  'request_prompt_atomic: nothing inserted for the good session');
select is((select count(*)::int from switch_requests where session_id = 'sess-moved'), 0,
  'request_prompt_refuses: nothing inserted for refused sessions');

-- A prompt keeps the session on its own account: it does not reserve that account against switches.
select tests.as_user(:'admin_id', 'aal2');
select is((select e->>'group' || ':' || coalesce(e->>'reason', '-') from jsonb_array_elements(switch_options(array[:s2]::bigint[])->'accounts') e
            where e->>'label' = 'Main S'), 'sign_in:-', 'prompt_not_a_reservation: Main S not "being switched to pc-1"');
reset role;

-- Schema checks
select throws_ok(format('insert into switch_requests (device_id, session_id, to_account, kind) values (%L, ''k'', %L, ''other'')',
  :'dev1', :'acc_s'), '23514', null, 'schema: unknown kind refused');
select throws_ok(format('insert into switch_requests (device_id, session_id, to_account, kind, mode) values (%L, ''k'', %L, ''prompt'', ''auto'')',
  :'dev1', :'acc_s'), '23514', null, 'schema: prompt with a mode refused');
select throws_ok(format('insert into switch_requests (device_id, session_id, to_account) values (%L, ''k'', %L)',
  :'dev1', :'acc_s'), '23514', null, 'schema: switch without a mode refused');
select lives_ok(format('insert into switch_requests (device_id, session_id, to_account, kind, status) values (%L, ''k2'', %L, ''prompt'', ''answered'')',
  :'dev1', :'acc_s'), 'schema: answered is a status');
delete from switch_requests where session_id = 'k2';

-- ---------------------------------------------------------------------------
-- next_switch carries kind and prompt
select tests.as_anon();
select next_switch(:'tok1') as ns \gset
reset role;
select is(:'ns'::jsonb->'requests', jsonb_build_array(jsonb_build_object('id', :rp1, 'kind', 'prompt', 'session_id', 'sess-1',
    'mode', null, 'email', 'src@example.test', 'label', 'Main S', 'title', 'First', 'prompt', 'continue with the tests')),
  'next_switch_prompt: kind and prompt text');
select is((select status from switch_requests where id = :rp1), 'picked_up', 'next_switch_prompt: picked up');
select tests.as_anon();
select is((select count(*)::int from jsonb_array_elements(next_switch(:'tok2')->'requests') e
            where e->>'kind' = 'prompt' and e ? 'prompt'), 2, 'next_switch_prompt: pc-2 gets its two prompts');
reset role;

-- ---------------------------------------------------------------------------
-- switch_result for prompts
insert into switch_requests (device_id, session_id, from_account, to_account, mode, status, picked_up_at)
  values (:'dev1', 'sess-sw', :'acc_s', :'acc_a', 'auto', 'picked_up', now()) returning id as rsw \gset

select tests.as_anon();
select is(switch_result(:'tok1', :rp1, 'needs_sign_in', null), 'bad_payload', 'result_prompt: needs_sign_in refused for a prompt');
select is(switch_result(:'tok1', :rsw, 'failed', 'not_signed_in'), 'bad_payload', 'result_prompt: not_signed_in refused for a switch');
reset role;
select is((select status from switch_requests where id = :rsw), 'picked_up', 'result_prompt: switch row unchanged');
select tests.as_anon();
select is(switch_result(:'tok1', :rp1, 'started', null), 'ok', 'result_prompt: picked_up -> started');
reset role;
select is((select status from switch_requests where id = :rp1), 'started', 'result_prompt: status started');
select is((select count(*)::int from alerts where key like 'prompt:' || :rp1 || ':%' or key like 'switch:' || :rp1 || ':%'), 0,
  'result_prompt: no alert when a prompt starts');
select tests.as_anon();
select is(switch_result(:'tok2', :rp2, 'failed', 'not_signed_in'), 'ok', 'result_prompt: picked_up -> failed not_signed_in');
reset role;
select is((select status || ':' || reason from switch_requests where id = :rp2), 'failed:not_signed_in',
  'result_prompt: failed with not_signed_in');
select is((select message from alerts where key = 'prompt:' || :rp2 || ':failed'),
  E'⚠️ pc-2: prompt to "proj2" failed (not_signed_in)', 'result_prompt: failed alert text');
select tests.as_anon();
select is(switch_result(:'tok1', :rsw, 'failed', 'no_cwd'), 'ok', 'result_switch: switch reasons still accepted');
reset role;

-- ---------------------------------------------------------------------------
-- report() never completes a prompt
create function tests.rep(p_email text, p_sid text) returns jsonb language sql as $$
  select jsonb_build_object('v', '1.2.0', 'event', 'session_start',
    'account', jsonb_build_object('email', p_email), 'session', jsonb_build_object('id', p_sid))
$$;
grant execute on function tests.rep(text, text) to anon;

select tests.as_anon();
select is(report(:'tok1', tests.rep('src@example.test', 'sess-1')), 'ok', 'report_ignores_prompt: report under the same account ok');
reset role;
select is((select status from switch_requests where id = :rp1), 'started', 'report_ignores_prompt: still started, not done');
select tests.as_anon();
select is(report(:'tok1', tests.rep('a@example.test', 'sess-1')), 'ok', 'report_ignores_prompt: report under another account ok');
reset role;
select is((select status from switch_requests where id = :rp1), 'started', 'report_ignores_prompt: still started, not wrong_account');

-- ---------------------------------------------------------------------------
-- prompt_answer
select tests.as_anon();
select is(prompt_answer('cam_nope', :rp1, 'x'), 'bad_token', 'answer_bad_token');
select is(prompt_answer(:'tok1', null, 'x'), 'bad_payload', 'answer_bad_payload: no id');
select is(prompt_answer(:'tok2', :rp1, 'x'), 'not_found', 'answer_other_device: not_found');
select is(prompt_answer(:'tok1', :rsw, 'x'), 'not_found', 'answer_switch_row: not_found');
select is(prompt_answer(:'tok1', :rp1, E'All tests pass.\nDone.'), 'ok', 'answer_stores: ok');
reset role;
select is((select status || ':' || answer || ':' || (answered_at is not null) from switch_requests where id = :rp1),
  E'answered:All tests pass.\nDone.:true', 'answer_stores: status answered, answer and answered_at');
select is((select message from alerts where key = 'prompt:' || :rp1 || ':answered'),
  E'\U0001F4AC pc-1: "First" answered', 'answer_alert: exact text, no answer text');
select tests.as_anon();
select is(prompt_answer(:'tok1', :rp1, 'again'), 'not_found', 'answer_once: second answer not_found');
reset role;
select is((select answer from switch_requests where id = :rp1), E'All tests pass.\nDone.', 'answer_once: answer unchanged');

insert into switch_requests (device_id, session_id, from_account, to_account, kind, prompt, status, picked_up_at)
  values (:'dev1', 'cap-1', :'acc_s', :'acc_s', 'prompt', 'p', 'started', now()) returning id as rc1 \gset
insert into switch_requests (device_id, session_id, from_account, to_account, kind, prompt, status, picked_up_at)
  values (:'dev1', 'cap-2', :'acc_s', :'acc_s', 'prompt', 'p', 'started', now()) returning id as rc2 \gset
insert into switch_requests (device_id, session_id, from_account, to_account, kind, prompt, status, picked_up_at)
  values (:'dev1', 'cap-3', :'acc_s', :'acc_s', 'prompt', 'p', 'picked_up', now()) returning id as rc3 \gset
insert into switch_requests (device_id, session_id, from_account, to_account, kind, prompt, status, picked_up_at)
  values (:'dev1', 'cap-4', :'acc_s', :'acc_s', 'prompt', 'p', 'started', now()) returning id as rc4 \gset
insert into switch_requests (device_id, session_id, from_account, to_account, kind, prompt, status)
  values (:'dev1', 'cap-5', :'acc_s', :'acc_s', 'prompt', 'p', 'pending') returning id as rc5 \gset
select tests.as_anon();
select is(prompt_answer(:'tok1', :rc1, repeat('x', 8001)), 'ok', 'answer_cap: long answer ok');
select is(prompt_answer(:'tok1', :rc2, repeat('z', 8000)), 'ok', 'answer_cap: 8000 ok');
select is(prompt_answer(:'tok1', :rc3, ''), 'ok', 'answer_empty: empty ok, from picked_up');
select is(prompt_answer(:'tok1', :rc4, null), 'ok', 'answer_empty: null ok');
select is(prompt_answer(:'tok1', :rc5, 'x'), 'not_found', 'answer_pending: pending prompt not_found');
reset role;
select is((select answer from switch_requests where id = :rc1), repeat('x', 8000) || E'\n(cut)', 'answer_cap: first 8000 plus (cut)');
select is((select answer from switch_requests where id = :rc2), repeat('z', 8000), 'answer_cap: 8000 kept whole');
select is((select answer from switch_requests where id = :rc3), '(no text answer)', 'answer_empty: empty stored as (no text answer)');
select is((select answer from switch_requests where id = :rc4), '(no text answer)', 'answer_empty: null stored as (no text answer)');
select is((select status from switch_requests where id = :rc3), 'answered', 'answer_empty: picked_up prompt answered');

-- Answers share the 60 per hour budget with switch_result and report_logins.
select tests.as_anon();
select is((select count(*)::int from generate_series(1, 60) g
            where case when g % 2 = 0 then prompt_answer(:'tok4', 0, 'x') else switch_result(:'tok4', 0, 'started', null) end
                  = 'not_found'), 60, 'answer_rate_limit: first 60 counted');
select is(prompt_answer(:'tok4', 0, 'x'), 'rate_limited', 'answer_rate_limit: 61st refused');
reset role;

-- ---------------------------------------------------------------------------
-- Expiry
insert into switch_requests (device_id, session_id, from_account, to_account, kind, prompt, status, created_at, updated_at)
  values (:'dev2', 'exp-pend', :'acc_a', :'acc_a', 'prompt', 'p', 'pending', now() - interval '11 minutes', now() - interval '11 minutes')
  returning id as e1 \gset
insert into switch_requests (device_id, session_id, from_account, to_account, kind, prompt, status, created_at, picked_up_at, updated_at)
  values (:'dev2', 'keep-pick', :'acc_a', :'acc_a', 'prompt', 'p', 'picked_up', now() - interval '12 minutes',
          now() - interval '11 minutes', now() - interval '11 minutes') returning id as e2 \gset
insert into switch_requests (device_id, session_id, from_account, to_account, kind, prompt, status, created_at, picked_up_at, updated_at)
  values (:'dev2', 'exp-pick', :'acc_a', :'acc_a', 'prompt', 'p', 'picked_up', now() - interval '4 hours',
          now() - interval '3 hours', now() - interval '3 hours') returning id as e3 \gset
insert into switch_requests (device_id, session_id, from_account, to_account, kind, prompt, status, created_at, updated_at)
  values (:'dev2', 'exp-start', :'acc_a', :'acc_a', 'prompt', 'p', 'started', now() - interval '4 hours', now() - interval '3 hours')
  returning id as e4 \gset
insert into switch_requests (device_id, session_id, from_account, to_account, kind, prompt, status, created_at, updated_at)
  values (:'dev2', 'keep-start', :'acc_a', :'acc_a', 'prompt', 'p', 'started', now() - interval '4 hours', now() - interval '1 hour')
  returning id as e5 \gset
select expire_switches();
select is((select string_agg(session_id || ':' || status, '|' order by id) from switch_requests where id in (:e1, :e2, :e3, :e4, :e5)),
  'exp-pend:expired|keep-pick:picked_up|exp-pick:expired|exp-start:expired|keep-start:started',
  'expiry_prompt: pending 10 min, picked_up / started 2 h');
select is((select message from alerts where key = 'prompt:' || :e1 || ':expired'),
  E'⌛ pc-2: prompt to "exp-pend" expired', 'expiry_prompt: alert text');
select is((select count(*)::int from alerts where key like 'prompt:%:expired'), 3, 'expiry_prompt: one alert per expired prompt');

-- ---------------------------------------------------------------------------
-- Purge
insert into switch_requests (device_id, session_id, from_account, to_account, kind, prompt, answer, status, created_at, answered_at)
  values (:'dev2', 'old-1', :'acc_a', :'acc_a', 'prompt', 'old prompt', 'old answer', 'answered',
          now() - interval '8 days', now() - interval '8 days') returning id as p_old \gset
insert into switch_requests (device_id, session_id, from_account, to_account, kind, prompt, answer, status, created_at, answered_at)
  values (:'dev2', 'mid-1', :'acc_a', :'acc_a', 'prompt', 'mid prompt', 'mid answer', 'answered',
          now() - interval '6 days', now() - interval '6 days') returning id as p_mid \gset
select purge_prompt_text();
select is((select coalesce(prompt, '-') || ':' || coalesce(answer, '-') || ':' || status from switch_requests where id = :p_old),
  '-:-:answered', 'purge: text older than 7 days nulled, row kept');
select is((select prompt || ':' || answer from switch_requests where id = :p_mid), 'mid prompt:mid answer',
  'purge: 6-day-old text kept');
select is((select answer from switch_requests where id = :rp1), E'All tests pass.\nDone.', 'purge: fresh text kept');
select purge_prompt_text(now() + interval '2 days');
select is((select coalesce(prompt, '-') || ':' || coalesce(answer, '-') from switch_requests where id = :p_mid), '-:-',
  'purge: p_now moves the cutoff');
select is((select count(*)::int from cron.job where jobname = 'prompt-purge' and command = 'select purge_prompt_text()'
            and schedule = '0 * * * *'), 1, 'purge_cron_job_exists: hourly');

-- ---------------------------------------------------------------------------
-- An open prompt never locks the session against a switch; cancel_switch cancels open prompts.
insert into sessions (session_id, account_id, device_id, state)
  values ('sess-r1', :'acc_s', :'dev1', 'idle') returning id as r1 \gset
insert into sessions (session_id, account_id, device_id, state)
  values ('sess-r2', :'acc_s', :'dev1', 'idle') returning id as r2 \gset
insert into sessions (session_id, account_id, device_id, state)
  values ('sess-r3', :'acc_s', :'dev1', 'idle') returning id as r3 \gset
insert into sessions (session_id, account_id, device_id, state)
  values ('sess-r4', :'acc_s', :'dev1', 'idle') returning id as r4 \gset
insert into switch_requests (device_id, session_row, session_id, from_account, to_account, kind, prompt, status)
  values (:'dev1', :r1, 'sess-r1', :'acc_s', :'acc_s', 'prompt', 'p', 'pending') returning id as rq1 \gset
insert into switch_requests (device_id, session_row, session_id, from_account, to_account, kind, prompt, status, picked_up_at)
  values (:'dev1', :r2, 'sess-r2', :'acc_s', :'acc_s', 'prompt', 'p', 'picked_up', now()) returning id as rq2 \gset
insert into switch_requests (device_id, session_row, session_id, from_account, to_account, kind, prompt, status, picked_up_at)
  values (:'dev1', :r3, 'sess-r3', :'acc_s', :'acc_s', 'prompt', 'p', 'started', now()) returning id as rq3 \gset
insert into switch_requests (device_id, session_row, session_id, from_account, to_account, mode, status, picked_up_at)
  values (:'dev1', :r4, 'sess-r4', :'acc_s', :'acc_a', 'auto', 'started', now()) returning id as rq4 \gset

select tests.as_user(:'admin_id', 'aal2');
select is(cardinality(request_switch(array[:r1, :r2, :r3]::bigint[], :'acc_a', 'auto')), 3,
  'switch_replaces_prompt: pending, picked_up and started prompts do not refuse a switch');
select throws_ok(format('select request_switch(array[%s]::bigint[], %L, ''auto'')', :r4, :'acc_a'), '22023',
  'switch already in progress', 'switch_replaces_prompt: a started switch still refuses');
reset role;
select is((select string_agg(status, ',' order by id) from switch_requests where id in (:rq1, :rq2, :rq3)),
  'cancelled,cancelled,cancelled', 'switch_replaces_prompt: the open prompts are cancelled');
select is((select count(*)::int from switch_requests where session_id in ('sess-r1', 'sess-r2', 'sess-r3')
            and kind = 'switch' and status = 'pending' and to_account = :'acc_a'), 3,
  'switch_replaces_prompt: one pending switch per session');
select is((select count(*)::int from alerts where key in ('prompt:' || :rq1 || ':cancelled', 'prompt:' || :rq2 || ':cancelled',
            'prompt:' || :rq3 || ':cancelled')), 0, 'switch_replaces_prompt: no alert for the cancelled prompts');
select tests.as_anon();
select is(prompt_answer(:'tok1', :rq3, 'late'), 'not_found', 'switch_replaces_prompt: late answer for the cancelled prompt');
reset role;

insert into switch_requests (device_id, session_id, from_account, to_account, kind, prompt, status)
  values (:'dev1', 'cx-1', :'acc_s', :'acc_s', 'prompt', 'p', 'pending') returning id as cx1 \gset
insert into switch_requests (device_id, session_id, from_account, to_account, kind, prompt, status, picked_up_at)
  values (:'dev1', 'cx-2', :'acc_s', :'acc_s', 'prompt', 'p', 'picked_up', now()) returning id as cx2 \gset
insert into switch_requests (device_id, session_id, from_account, to_account, kind, prompt, status, picked_up_at)
  values (:'dev1', 'cx-3', :'acc_s', :'acc_s', 'prompt', 'p', 'started', now()) returning id as cx3 \gset
insert into switch_requests (device_id, session_id, from_account, to_account, kind, prompt, answer, status)
  values (:'dev1', 'cx-4', :'acc_s', :'acc_s', 'prompt', 'p', 'a', 'answered') returning id as cx4 \gset
insert into switch_requests (device_id, session_id, from_account, to_account, mode, status, picked_up_at)
  values (:'dev1', 'cx-5', :'acc_s', :'acc_a', 'auto', 'picked_up', now()) returning id as cx5 \gset
insert into switch_requests (device_id, session_id, from_account, to_account, mode, status, picked_up_at)
  values (:'dev1', 'cx-6', :'acc_s', :'acc_a', 'auto', 'started', now()) returning id as cx6 \gset
select tests.as_user(:'admin_id', 'aal2');
select cancel_switch(id) from switch_requests where id in (:cx1, :cx2, :cx3, :cx4, :cx5, :cx6);
reset role;
select is((select string_agg(session_id || ':' || status, '|' order by id) from switch_requests
            where id in (:cx1, :cx2, :cx3, :cx4, :cx5, :cx6)),
  'cx-1:cancelled|cx-2:cancelled|cx-3:cancelled|cx-4:answered|cx-5:picked_up|cx-6:started',
  'cancel_prompt: pending, picked_up and started prompts cancelled; answered prompt and non-pending switches kept');
select tests.as_anon();
select is(prompt_answer(:'tok1', :cx3, 'late'), 'not_found', 'cancel_prompt: late answer for a cancelled prompt');
reset role;

select * from finish();
rollback;
