begin;
create extension if not exists pgtap;
\ir support/helpers.inc

select plan(9);

select tests.make_admin() as admin_id \gset
select enqueue_alert('t6:a', 'first');
select enqueue_alert('t6:b', 'second');

-- no_token_sends_nothing
select is(send_pending_alerts(), 0, 'no_token_sends_nothing: returns 0 without token');
select is((select count(*)::int from alerts where sent_at is not null), 0, 'no_token_sends_nothing: nothing marked sent');

-- token but no chat id still sends nothing
select vault.create_secret('test-token', 'telegram_bot_token');
select is(send_pending_alerts(), 0, 'no chat id: returns 0');

-- sends_and_marks
update settings set telegram_chat_id = '12345' where id = 1;
select is(send_pending_alerts(), 2, 'sends_and_marks: returns 2');
select is((select count(*)::int from alerts where sent_at is not null and request_id is not null), 2,
  'sends_and_marks: sent_at and request_id stored');
select is((select count(*)::int from net.http_request_queue where url like 'https://api.telegram.org/bot%'), 2,
  'sends_and_marks: 2 queued http requests');
select is(send_pending_alerts(), 0, 'sends_and_marks: nothing left to send');

-- test_alert_admin_only
select tests.as_anon();
select throws_ok($$select send_test_alert()$$, '42501', null, 'anon cannot send test alert');
select tests.as_user(:'admin_id', 'aal2');
select lives_ok($$select send_test_alert()$$, 'admin can send test alert');

select * from finish();
rollback;
