begin;
create extension if not exists pgtap;
\ir support/helpers.inc

select plan(75);

select tests.make_admin() as admin_id \gset
select tests.make_account('Main S', 'src@example.test', 'main') as acc_s \gset

select tests.as_user(:'admin_id', 'aal2');
select create_device('pc-1') as tok1 \gset
select create_device('pc-2') as tok2 \gset
select create_device('pc-old') as tok3 \gset
select create_device('pc-gone') as tok4 \gset
reset role;
select id as dev1 from devices where name = 'pc-1' \gset
select id as dev2 from devices where name = 'pc-2' \gset
select id as dev3 from devices where name = 'pc-old' \gset
select id as dev4 from devices where name = 'pc-gone' \gset
update devices set reporter_version = '1.3.0' where id in (:'dev1', :'dev2');
update devices set reporter_version = '1.2.1' where id = :'dev3';
update devices set reporter_version = '1.3.0', revoked_at = now() where id = :'dev4';

insert into sessions (session_id, account_id, device_id, title, state)
  values ('11111111-1111-1111-1111-111111111111', :'acc_s', :'dev1', 'First', 'idle');
insert into sessions (session_id, account_id, device_id, title, project, state, last_seen_at)
  values ('22222222-2222-2222-2222-222222222222', :'acc_s', :'dev1', '', 'proj', 'idle', now() - interval '1 hour');

-- Grants
select ok(not has_function_privilege('anon', 'public.send_message(uuid, text, text, uuid, text)', 'execute'), 'grants: anon cannot send_message');
select ok(has_function_privilege('authenticated', 'public.send_message(uuid, text, text, uuid, text)', 'execute'), 'grants: authenticated can send_message');
select ok(not has_function_privilege('anon', 'public.cancel_message(bigint)', 'execute'), 'grants: anon cannot cancel_message');
select ok(has_function_privilege('anon', 'public.message_seen(text, bigint)', 'execute'), 'grants: anon can message_seen');
select ok(has_function_privilege('anon', 'public.message_reply(text, bigint, text, boolean)', 'execute'), 'grants: anon can message_reply');
select ok(not has_function_privilege('authenticated', 'public.maintain_messages(timestamptz)', 'execute'), 'grants: maintain_messages is internal');
select ok(not has_function_privilege('authenticated', 'public.turn_off_switch_requests()', 'execute'), 'grants: turn_off_switch_requests is internal');
select ok((select relrowsecurity from pg_class where oid = 'public.messages'::regclass), 'messages: RLS on');
select is((select count(*)::int from cron.job where jobname = 'message-maintenance' and schedule = '*/15 * * * *'
            and command = 'select maintain_messages()'), 1, 'maintain_cron_job_exists: every 15 minutes');

-- send_message
select tests.as_user(gen_random_uuid(), 'aal2');
select throws_ok(format('select send_message(%L, ''note'', ''hi'')', :'dev1'), '42501', 'forbidden', 'send: non-admin refused');
select throws_ok('select cancel_message(1)', '42501', 'forbidden', 'cancel: non-admin refused');
reset role;

select tests.as_user(:'admin_id', 'aal2');
select throws_ok(format('select send_message(%L, ''note'', ''hi'')', :'dev4'), '22023', 'device revoked', 'send: revoked device');
select throws_ok(format('select send_message(%L, ''note'', ''hi'')', :'dev3'), '22023', 'update the reporter on this PC first',
  'send: reporter 1.2.1 refused');
select throws_ok(format('select send_message(%L, ''note'', ''   '')', :'dev1'), '22023', 'message text must be 1 to 1000 characters', 'send: blank text');
select throws_ok(format('select send_message(%L, ''note'', %L)', :'dev1', repeat('x', 1001)), '22023',
  'message text must be 1 to 1000 characters', 'send: 1001 characters');
select throws_ok(format('select send_message(%L, ''x'', ''hi'')', :'dev1'), '22023', 'bad kind', 'send: bad kind');
select throws_ok(format('select send_message(%L, ''switch'', ''hi'')', :'dev1'), '22023',
  'switch messages need an account and a session', 'send: switch without account and session');
select throws_ok(format('select send_message(%L, ''switch'', ''hi'', %L::uuid)', :'dev1', :'acc_s'), '22023',
  'switch messages need an account and a session', 'send: switch without session');
select throws_ok(format('select send_message(%L, ''task'', ''hi'', null, ''not-a-uuid'')', :'dev1'), '22023', 'bad session id', 'send: bad session id');
select send_message(:'dev1', 'note', E'  hello "there" $x \n') as m1 \gset
select send_message(:'dev1', 'task', repeat('y', 1000)) as m2 \gset
select send_message(:'dev1', 'switch', 'use this one', :'acc_s', '11111111-1111-1111-1111-111111111111') as m3 \gset
select send_message(:'dev1', 'task', 'with a session', null, '22222222-2222-2222-2222-222222222222') as m4 \gset
reset role;
select is((select text from messages where id = :m1), 'hello "there" $x', 'send: text trimmed and stored exactly');
select is((select char_length(text) from messages where id = :m2), 1000, 'send: exactly 1000 characters ok');
select is((select created_by from messages where id = :m1), :'admin_id'::uuid, 'send: created_by is the admin');
select is((select device_id::text || ':' || kind from messages where id = :m1), :'dev1' || ':note', 'send: device and kind');

-- Open message limit: dev1 has 4 open, add 6, the 11th refuses
select tests.as_user(:'admin_id', 'aal2');
select count(send_message(:'dev1', 'note', 'n' || g)) from generate_series(1, 6) g;
select throws_ok(format('select send_message(%L, ''note'', ''one too many'')', :'dev1'), '22023',
  'too many open messages on this PC', 'send_limit: 11th open message refused');
select is((select count(send_message(:'dev2', 'note', 'other pc'))::int), 1, 'send_limit: another PC is not affected');
select cancel_message(:m1);
select lives_ok(format('select send_message(%L, ''note'', ''fits again'')', :'dev1'), 'send_limit: works after cancelling one');
reset role;

-- cancel_message
select is((select cancelled_at is not null from messages where id = :m1), true, 'cancel: cancelled_at set');
select tests.as_user(:'admin_id', 'aal2');
select throws_ok(format('select cancel_message(%s)', :m1), '22023', 'message already closed', 'cancel: twice refused');
select throws_ok('select cancel_message(0)', '22023', 'message not found', 'cancel: unknown id');
reset role;

-- message_seen
select tests.as_anon();
select is(message_seen('cam_nope', :m2), 'bad_token', 'seen: bad token');
select is(message_seen(:'tok2', :m2), 'not_found', 'seen: other device''s message');
select is(message_seen(:'tok1', :m2), 'ok', 'seen: ok');
reset role;
select seen_at as first_seen from messages where id = :m2 \gset
update messages set seen_at = seen_at - interval '1 hour' where id = :m2;
select seen_at as first_seen from messages where id = :m2 \gset
select tests.as_anon();
select is(message_seen(:'tok1', :m2), 'ok', 'seen: second call ok');
reset role;
select is((select seen_at from messages where id = :m2), :'first_seen'::timestamptz, 'seen: second call keeps the first time');

-- message_reply
select tests.as_anon();
select is(message_reply('cam_nope', :m2, 'x', false), 'bad_token', 'reply: bad token');
select is(message_reply(:'tok2', :m2, 'x', false), 'not_found', 'reply: other device''s message');
select is(message_reply(:'tok1', :m2, '', false), 'bad_reply', 'reply: empty reply without done');
select is(message_reply(:'tok1', :m2, repeat('r', 1001), false), 'bad_reply', 'reply: 1001 characters');
select is(message_reply(:'tok1', :m3, E'  yes "ok" $x \n', false), 'ok', 'reply: ok');
reset role;
select is((select reply from messages where id = :m3), 'yes "ok" $x', 'reply: stored exactly, trimmed');
select is((select replied_at is not null and seen_at is not null and done_at is null from messages where id = :m3), true,
  'reply: replied_at and seen_at set, not done');
select is((select count(*)::int from alerts where key = 'message:' || :m3), 1, 'reply: one alert');
select is((select message from alerts where key = 'message:' || :m3), E'\U0001F4AC pc-1 replied: yes "ok" $x', 'reply: alert text');
select tests.as_anon();
select is(message_reply(:'tok1', :m3, 'again', false), 'closed', 'reply: second reply closed');
select is(message_reply(:'tok1', :m4, null, true), 'ok', 'done: ok without a reply');
reset role;
select is((select done_at is not null and reply is null and replied_at is null from messages where id = :m4), true, 'done: done_at set, no reply');
select is((select message from alerts where key = 'message:' || :m4),
  E'✅ pc-1 marked done: task message from ' || to_char((select created_at from messages where id = :m4) at time zone safe_tz((select summary_tz from settings where id = 1)), 'HH24:MI'),
  'done: alert text');
-- An invalid summary time zone must not roll back the done click.
select tests.as_user(:'admin_id', 'aal2');
select send_message(:'dev2', 'task', 'tz check') as m_tz \gset
reset role;
update settings set summary_tz = 'Not/AZone' where id = 1;
select tests.as_anon();
select is(message_reply(:'tok2', :m_tz, null, true), 'ok', 'done: invalid summary_tz does not fail');
reset role;
update settings set summary_tz = 'UTC' where id = 1;
select tests.as_anon();
select is(message_reply(:'tok1', :m1, 'late', false), 'closed', 'reply: cancelled message is closed');
select is(message_reply(:'tok1', :m1, 'late', true), 'closed', 'reply: cancelled message is closed (done)');
reset role;
select is((select count(*)::int from alerts where key = 'message:' || :m1), 0, 'reply: no alert for a closed message');

-- Rate limit: 60 per hour shared with the other device RPCs
update devices set rpc_count = 0, rpc_window_start = now() where id = :'dev2';
select tests.as_anon();
select is((select count(*)::int from generate_series(1, 60) g where message_seen(:'tok2', 0) = 'not_found'), 60,
  'rate_limit: first 60 calls counted');
select is(message_seen(:'tok2', 0), 'rate_limited', 'rate_limit: seen 61st refused');
select is(message_reply(:'tok2', 0, 'x', false), 'rate_limited', 'rate_limit: reply refused too');
reset role;

-- next_switch
update messages set created_at = now() - interval '2 hours' where id = :m2;
select tests.as_anon();
select next_switch(:'tok1') as ns \gset
reset role;
select is(:'ns'::jsonb->'requests', '[]'::jsonb, 'next_switch: requests empty');
select is(jsonb_array_length(:'ns'::jsonb->'messages'), 5, 'next_switch: at most 5 messages');
select is(:'ns'::jsonb->'messages'->0->>'id', :'m2', 'next_switch: oldest first');
select is(:'ns'::jsonb->'messages'->0->>'text', repeat('y', 1000), 'next_switch: text');
select is((select count(*)::int from jsonb_array_elements(:'ns'::jsonb->'messages') e where (e->>'id')::bigint in (:m1, :m3, :m4)), 0,
  'next_switch: cancelled, replied and done messages left out');

-- Account and session title on messages (dev2 gets three)
update devices set rpc_count = 0 where id = :'dev2';
update messages set cancelled_at = now() where device_id = :'dev2';
select tests.as_user(:'admin_id', 'aal2');
select send_message(:'dev2', 'switch', 'go', :'acc_s', '11111111-1111-1111-1111-111111111111') as n1 \gset
select send_message(:'dev2', 'task', 'proj one', null, '22222222-2222-2222-2222-222222222222') as n2 \gset
select send_message(:'dev2', 'task', 'no session') as n3 \gset
reset role;
select tests.as_anon();
select next_switch(:'tok2') as ns2 \gset
reset role;
select is(:'ns2'::jsonb->'messages'->0,
  jsonb_build_object('id', :n1, 'kind', 'switch', 'text', 'go', 'created_at', (select created_at from messages where id = :n1),
    'session_id', '11111111-1111-1111-1111-111111111111', 'email', 'src@example.test', 'label', 'Main S', 'title', 'First'),
  'next_switch: switch message with account and title');
select is(:'ns2'::jsonb->'messages'->1->>'title', 'proj', 'next_switch: title falls back to project');
select is(:'ns2'::jsonb->'messages'->1->'email', 'null'::jsonb, 'next_switch: no account gives null email');
select is(:'ns2'::jsonb->'messages'->2->'title', 'null'::jsonb, 'next_switch: no session gives null title');
select is(jsonb_array_length(:'ns2'::jsonb->'messages'), 3, 'next_switch: only this device''s open messages');

-- A PC still on 1.2.1 gets a valid answer
select tests.as_anon();
select is(next_switch(:'tok3'), jsonb_build_object('requests', '[]'::jsonb, 'messages', '[]'::jsonb, 'logins_due', true),
  'next_switch: 1.2.1 PC still polls');
reset role;

-- Old features turned off
select tests.as_user(:'admin_id', 'aal2');
select throws_ok('select request_switch(array[1]::bigint[], null, ''auto'')', '22023', 'feature turned off', 'off: request_switch');
select throws_ok('select request_prompt(array[1]::bigint[], ''hi'')', '22023', 'feature turned off', 'off: request_prompt');
reset role;
select tests.as_user(gen_random_uuid(), 'aal2');
select throws_ok('select request_switch(array[1]::bigint[], null, ''auto'')', '42501', 'forbidden', 'off: request_switch still checks admin');
select throws_ok('select request_prompt(array[1]::bigint[], ''hi'')', '42501', 'forbidden', 'off: request_prompt still checks admin');
reset role;

insert into switch_requests (device_id, session_id, to_account, mode, status)
  select :'dev1', 'ts-' || st, :'acc_s', 'auto', st from unnest(array['pending', 'picked_up', 'started', 'needs_sign_in', 'done']) st;
select turn_off_switch_requests();
select is((select string_agg(session_id || ':' || status, ',' order by session_id) from switch_requests where session_id like 'ts-%'),
  'ts-done:done,ts-needs_sign_in:cancelled,ts-pending:cancelled,ts-picked_up:cancelled,ts-started:cancelled', 'turn_off_switch_requests: open requests cancelled, done kept');

-- maintain_messages
select maintain_messages(now() + interval '3 days 1 minute');
select is((select count(*)::int from messages where device_id = :'dev1' and expired_at is not null), 8,
  'maintain: open messages expire after 3 days');
select is((select expired_at is null from messages where id = :m3), true, 'maintain: replied message does not expire');
select is((select next_switch_open from (select jsonb_array_length(next_switch(:'tok1')->'messages') as next_switch_open) q), 0,
  'maintain: expired messages are not sent');
select maintain_messages(now() + interval '7 days 1 minute');
select is((select text || '|' || coalesce(reply, '-') from messages where id = :m2), '(deleted after 7 days)|-', 'purge: text replaced');
select is((select text || '|' || reply from messages where id = :m3), '(deleted after 7 days)|(deleted after 7 days)', 'purge: text and reply replaced');

select * from finish();
rollback;
