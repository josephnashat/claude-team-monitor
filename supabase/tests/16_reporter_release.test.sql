begin;
create extension if not exists pgtap;
\ir support/helpers.inc

select plan(40);

select tests.make_admin() as admin_id \gset
select tests.as_user(:'admin_id', 'aal2');
select create_device('pc-new') as tok_new \gset
select create_device('pc-old') as tok_old \gset
select create_device('pc-none') as tok_none \gset
select create_device('pc-lim') as tok_lim \gset
reset role;
select id as dev_new from devices where name = 'pc-new' \gset
select id as dev_old from devices where name = 'pc-old' \gset
select id as dev_lim from devices where name = 'pc-lim' \gset
update devices set reporter_version = '1.3.0' where name = 'pc-new';
update devices set reporter_version = '1.2.0' where name = 'pc-old';

-- Grants
select ok(not has_function_privilege('anon', 'public.publish_reporter_release(text, text)', 'execute'),
  'grants: anon cannot publish');
select ok(has_function_privilege('authenticated', 'public.publish_reporter_release(text, text)', 'execute'),
  'grants: authenticated can publish');
select ok(has_function_privilege('anon', 'public.update_result(text, text, text, text)', 'execute'),
  'grants: anon can update_result');

-- No release yet: no update key
select ok(not (next_switch(:'tok_old') ? 'update'), 'next_switch: no update key without a release');

-- publish
select tests.as_anon();
select throws_ok($$select publish_reporter_release('1.3.0', repeat('a', 64))$$, '42501', null, 'publish: anon refused');
reset role;
select tests.as_user(:'admin_id', 'aal1');
select throws_ok($$select publish_reporter_release('1.3.0', repeat('a', 64))$$, '42501', 'forbidden', 'publish: aal1 refused');
reset role;
select tests.as_user(gen_random_uuid(), 'aal2');
select throws_ok($$select publish_reporter_release('1.3.0', repeat('a', 64))$$, '42501', 'forbidden', 'publish: non-admin refused');
reset role;

select tests.as_user(:'admin_id', 'aal2');
select throws_ok($$select publish_reporter_release('1.3', repeat('a', 64))$$, '22023', 'bad version', 'publish: short version refused');
select throws_ok($$select publish_reporter_release('v1.3.0', repeat('a', 64))$$, '22023', 'bad version', 'publish: v prefix refused');
select throws_ok($$select publish_reporter_release(null, repeat('a', 64))$$, '22023', 'bad version', 'publish: null version refused');
select throws_ok($$select publish_reporter_release('1.3.0', repeat('a', 63))$$, '22023', 'bad sha256', 'publish: short hash refused');
select throws_ok($$select publish_reporter_release('1.3.0', repeat('g', 64))$$, '22023', 'bad sha256', 'publish: non-hex hash refused');
select throws_ok($$select publish_reporter_release('1.3.0', null)$$, '22023', 'bad sha256', 'publish: null hash refused');
select lives_ok($$select publish_reporter_release('1.3.0', upper(repeat('ab', 32)))$$, 'publish: valid release accepted');
select is((select version || ':' || sha256 || ':' || (published_by is not null)::text from reporter_release),
  '1.3.0:' || repeat('ab', 32) || ':true', 'publish: stored, hash lower-cased, publisher recorded');
select lives_ok($$select publish_reporter_release('1.4.0', repeat('c', 64))$$, 'publish: republish accepted');
select is((select count(*)::int from reporter_release), 1, 'publish: still one row');
select is((select version from reporter_release), '1.4.0', 'publish: row updated');
reset role;

select tests.as_user(gen_random_uuid(), 'aal2');
select is((select count(*)::int from reporter_release), 0, 'rls: non-admin sees no release');
reset role;
select tests.as_anon();
select is((select count(*)::int from reporter_release), 0, 'rls: anon sees no release');
reset role;

-- next_switch update key
select is(next_switch(:'tok_old') -> 'update', jsonb_build_object('version', '1.4.0', 'sha256', repeat('c', 64)),
  'next_switch: older device gets update');
update devices set reporter_version = '1.4.0' where name = 'pc-new';
select ok(not (next_switch(:'tok_new') ? 'update'), 'next_switch: up-to-date device gets no update key');
update devices set reporter_version = '1.5.0' where name = 'pc-new';
select ok(not (next_switch(:'tok_new') ? 'update'), 'next_switch: newer device gets no update key');
select is(next_switch(:'tok_none') -> 'update' ->> 'version', '1.4.0', 'next_switch: device with unknown version gets update');
select ok(next_switch(:'tok_old') ? 'requests', 'next_switch: requests still present');

-- update_result
select is(update_result('nope', '1.4.0', 'ok', null), 'bad_token', 'update_result: bad token');
select is(update_result(:'tok_old', '1.4', 'ok', null), 'bad_payload', 'update_result: bad version');
select is(update_result(:'tok_old', '1.4.0', 'weird', null), 'bad_payload', 'update_result: bad status');
select is(update_result(:'tok_old', '1.4.0', 'ok', 'hash_mismatch'), 'bad_payload', 'update_result: ok with reason refused');
select is(update_result(:'tok_old', '1.4.0', 'failed', null), 'bad_payload', 'update_result: failed needs reason');
select is(update_result(:'tok_old', '1.4.0', 'failed', 'because'), 'bad_payload', 'update_result: unknown reason refused');
select is(update_result(:'tok_old', '1.4.0', 'ok', null), 'ok', 'update_result: ok');
select is((select message from alerts where key = 'update:' || :'dev_old' || ':1.4.0:ok'),
  E'⬆️ pc-old updated the reporter to 1.4.0', 'update_result: ok alert text');
select is(update_result(:'tok_old', '1.4.0', 'ok', null), 'ok', 'update_result: repeat ok');
select is((select count(*)::int from alerts where key like 'update:%:ok'), 1, 'update_result: alert deduplicated');
select is(update_result(:'tok_none', '1.4.0', 'failed', 'hash_mismatch'), 'ok', 'update_result: failed');
select is((select message from alerts where key like 'update:%:1.4.0:failed'),
  E'⚠️ pc-none: reporter update to 1.4.0 failed (hash_mismatch)', 'update_result: failed alert text');
select is((select count(*)::int from alerts where key like 'update:' || :'dev_new' || ':%'), 0, 'update_result: other device untouched');

-- rate limit (shared 60/h)
select is((select count(*)::int from generate_series(1, 60) g
            where update_result(:'tok_lim', '1.4.0', 'ok', 'x') = 'bad_payload'), 60, 'rate: first 60 counted');
select is(update_result(:'tok_lim', '1.4.0', 'ok', null), 'rate_limited', 'rate: 61st refused');

select * from finish();
rollback;
