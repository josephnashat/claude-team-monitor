begin;
create extension if not exists pgtap;
\ir support/helpers.inc

select plan(42);

select tests.make_admin() as admin_id \gset
select tests.as_user(:'admin_id', 'aal2');
select create_device('Walid') as tok_w \gset
select create_device('Joseph-Work') as tok_jw \gset
select create_device('Joseph') as tok_j \gset
select create_device('Old') as tok_o \gset
reset role;
select id as dev_w from devices where name = 'Walid' \gset
select id as dev_jw from devices where name = 'Joseph-Work' \gset
select id as dev_j from devices where name = 'Joseph' \gset
update devices set reporter_version = '1.3.2' where name in ('Walid', 'Joseph-Work', 'Joseph');
update devices set reporter_version = '1.2.1' where name = 'Old';
update settings set telegram_chat_id = '555', summary_tz = 'UTC' where id = 1;
select vault.create_secret('s3cret', 'telegram_webhook_secret', 'test');

create function pg_temp.hdr(p text) returns void language sql as $$
  select set_config('request.headers', json_build_object('x-telegram-bot-api-secret-token', p)::text, true)::text, null::void
$$;
create function pg_temp.msg(p_text text, p_chat text default '555', p_reply text default null) returns jsonb language sql as $$
  select jsonb_build_object('chat', jsonb_build_object('id', p_chat::bigint), 'text', p_text)
    || case when p_reply is null then '{}'::jsonb else jsonb_build_object('reply_to_message', jsonb_build_object('text', p_reply)) end
$$;
create function pg_temp.last_reply() returns text language sql as $$
  select message from alerts where key like 'tg:%' order by id desc limit 1
$$;

-- Grants
select ok(has_function_privilege('anon', 'public.telegram_update(bigint, jsonb)', 'execute'), 'anon can call the webhook');
select ok(not has_function_privilege('anon', 'public.telegram_set_webhook(text)', 'execute'), 'anon cannot set the webhook');
select ok(not has_function_privilege('authenticated', 'public.send_message_core(uuid, text, text, uuid, text)', 'execute'), 'core not callable');
select ok(not has_function_privilege('anon', 'public.usage_summary(int, text)', 'execute'), 'anon cannot read usage');
select ok(not has_function_privilege('anon', 'public.pc_health()', 'execute'), 'anon cannot read pc health');

-- Secret and chat checks
select pg_temp.hdr('wrong');
select is(telegram_update(1, pg_temp.msg('/msg Walid hi')), 'forbidden', 'wrong secret refused');
select set_config('request.headers', '{}', true);
select is(telegram_update(2, pg_temp.msg('/msg Walid hi')), 'forbidden', 'missing secret refused');
select pg_temp.hdr('s3cret');
select is(telegram_update(3, pg_temp.msg('/msg Walid hi', '999')), 'ignored', 'other chat ignored');
select is((select count(*)::int from messages), 0, 'nothing sent so far');

-- /msg
select is(telegram_update(10, pg_temp.msg('/msg walid  please switch to AI-2 ')), 'sent', '/msg sends (name any case)');
select is((select text || '|' || kind from messages where device_id = :'dev_w'), 'please switch to AI-2|task', '/msg text and kind');
select is(pg_temp.last_reply(), E'✅ Sent to Walid.', '/msg confirmation');
select is(telegram_update(10, pg_temp.msg('/msg Walid again')), 'duplicate', 'a repeated update is ignored');
select is((select count(*)::int from messages), 1, 'duplicate not sent');
select is(telegram_update(11, pg_temp.msg('/msg Nobody hi')), 'unknown_pc', 'unknown PC');
select ok(pg_temp.last_reply() like E'⚠️ No PC called "Nobody".%', 'unknown PC reply');
select is(telegram_update(12, pg_temp.msg('/msg Old hi')), 'refused', 'old reporter refused');
select is(pg_temp.last_reply(), E'⚠️ Not sent to Old: update the reporter on this PC first.', 'refusal reply');
select is(telegram_update(13, pg_temp.msg('/msg@MonitorBot Joseph hello')), 'sent', '/msg@bot form');
select is((select text from messages where device_id = :'dev_j'), 'hello', '/msg@bot text');

-- Reply to an alert
select is(telegram_update(20, pg_temp.msg('ok, take AI-3', '555', E'\U0001F4AC Joseph-Work replied: done?')), 'sent', 'reply to alert sends');
select is((select text from messages where device_id = :'dev_jw'), 'ok, take AI-3', 'reply goes to the PC named in the alert (longest name)');
select is(telegram_update(21, pg_temp.msg('hi', '555', E'\U0001F4CA Weekly Claude usage')), 'unknown_pc', 'reply to an alert without a PC');

-- /all, /pcs, help
select is(telegram_update(30, pg_temp.msg('/all stand-up in 5 minutes')), 'sent_all', '/all');
select is((select count(*)::int from messages where text = 'stand-up in 5 minutes'), 3, '/all reaches the 3 up-to-date PCs');
select ok(pg_temp.last_reply() like E'✅ Sent to Joseph, Joseph-Work, Walid.\nSkipped: Old: update the reporter on this PC first', '/all reply');
select is(telegram_update(31, pg_temp.msg('/pcs')), 'pcs', '/pcs');
select ok(pg_temp.last_reply() like E'PCs:\nJoseph\nJoseph-Work\nOld (cannot receive messages: reporter 1.2.1)\nWalid%', '/pcs list');
select is(telegram_update(32, pg_temp.msg('hello there')), 'help', 'plain text shows help');
select is(telegram_update(33, pg_temp.msg('/help')), 'help', '/help');
select is(telegram_update(34, jsonb_build_object('chat', jsonb_build_object('id', 555))), 'help', 'no text shows help');

-- usage_summary and pc_health
insert into accounts (label, email, kind) values ('Main-A', 'a@example.test', 'main');
select id as acc_a from accounts where label = 'Main-A' \gset
insert into sessions (session_id, account_id, device_id, project, started_at, last_seen_at, ended_at, input_tokens, output_tokens, state)
  values ('u1', :'acc_a', :'dev_w', 'p', now() - interval '2 hours', now() - interval '30 minutes', now() - interval '30 minutes', 100, 50, 'ended');
select tests.as_user(:'admin_id', 'aal2');
select is((usage_summary(7, 'UTC') -> 'accounts' -> 0 ->> 'hours')::numeric, 1.5, 'usage: hours per account');
select is((usage_summary(7, 'UTC') -> 'accounts' -> 0 ->> 'tokens')::int, 150, 'usage: tokens per account');
select is((select (x ->> 'hours')::numeric from jsonb_array_elements(usage_summary(7, 'UTC') -> 'devices') x where x ->> 'name' = 'Walid'), 1.5, 'usage: hours per PC');
select ok(jsonb_array_length(usage_summary(7, 'UTC') -> 'daily') >= 1, 'usage: daily rows');
select throws_ok($$select usage_summary(0, 'UTC')$$, '22023', 'bad period', 'usage: bad period');
select is((select (x ->> 'outdated')::boolean from jsonb_array_elements(pc_health() -> 'devices') x where x ->> 'name' = 'Old'), false, 'health: no release, nothing outdated');
reset role;
insert into reporter_release (id, version, sha256, published_at) values (1, '1.3.2', repeat('a', 64), now());
select tests.as_user(:'admin_id', 'aal2');
select is((select (x ->> 'outdated')::boolean from jsonb_array_elements(pc_health() -> 'devices') x where x ->> 'name' = 'Old'), true, 'health: old PC outdated');
select is((select (x ->> 'open_messages')::int from jsonb_array_elements(pc_health() -> 'devices') x where x ->> 'name' = 'Walid'), 2, 'health: open messages');
reset role;
select tests.as_user(gen_random_uuid(), 'aal2');
select throws_ok($$select pc_health()$$, '42501', 'forbidden', 'health: non-admin refused');
reset role;

-- weekly summary additions
update devices set last_seen_at = now() where name <> 'Old';
select matches(weekly_summary(now() - interval '7 days', now()), E'\nBy PC: Walid 1\\.5h', 'weekly: hours per PC');
select matches(weekly_summary(now() - interval '7 days', now()), E'\nNeeds attention: Old \\(not seen for 7\\+ days; reporter 1\\.2\\.1, latest 1\\.3\\.2\\)$', 'weekly: needs attention');

select * from finish();
rollback;
