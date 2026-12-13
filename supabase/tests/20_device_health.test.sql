begin;
create extension if not exists pgtap;
\ir support/helpers.inc

select plan(9);

select tests.make_admin() as admin_id \gset
select tests.as_user(:'admin_id', 'aal2');
select create_device('pc-a') as tok_a \gset
select create_device('pc-quiet') as tok_q \gset
select create_device('pc-ok') as tok_ok \gset
select create_device('pc-never') as tok_n \gset
reset role;
select id as dev_a from devices where name = 'pc-a' \gset

select is((select last_poll_at from devices where name = 'pc-a'), null, 'no poll yet: last_poll_at empty');
select ok(next_switch(:'tok_a') ? 'messages', 'next_switch still answers');
select ok((select last_poll_at > now() - interval '1 minute' from devices where name = 'pc-a'), 'next_switch records the last check');

-- pc-a: in use (seen 5 min ago), last check 2 h ago -> warned
update devices set last_seen_at = now() - interval '5 minutes', last_poll_at = now() - interval '2 hours' where name = 'pc-a';
-- pc-quiet: check stopped but not in use for an hour -> no warning
update devices set last_seen_at = now() - interval '1 hour', last_poll_at = now() - interval '2 hours' where name = 'pc-quiet';
-- pc-ok: in use and checking -> no warning
update devices set last_seen_at = now() - interval '1 minute', last_poll_at = now() - interval '1 minute' where name = 'pc-ok';
-- pc-never: in use, never checked (old reporter) -> no warning
update devices set last_seen_at = now() - interval '1 minute' where name = 'pc-never';

select lives_ok($$select check_stalled_polls()$$, 'check runs');
select is((select count(*)::int from alerts where key like 'stalled:%'), 1, 'only the stalled PC in use is warned');
select ok((select message from alerts where key like 'stalled:' || :'dev_a' || ':%')
          like E'⚠️ pc-a: the background check stopped (last check __:__). Messages and updates will not arrive.%',
  'warning text');
select lives_ok($$select check_stalled_polls()$$, 'check runs again');
select is((select count(*)::int from alerts where key like 'stalled:%'), 1, 'at most one warning per PC per day');

select tests.as_anon();
select throws_ok($$select check_stalled_polls()$$, '42501', null, 'anon cannot run the check');
reset role;

select * from finish();
rollback;
