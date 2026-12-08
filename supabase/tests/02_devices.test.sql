begin;
create extension if not exists pgtap;
\ir support/helpers.inc

select plan(6);

select tests.make_admin() as admin_id \gset
select gen_random_uuid() as other_id \gset

select tests.as_user(:'admin_id', 'aal2');
select create_device('pc-1') as tok \gset
reset role;

select matches(:'tok'::text, '^cam_[A-Za-z0-9_-]{43}$', 'create_device_returns_token_once: token format');
select isnt((select token_hash from devices where name = 'pc-1'), :'tok'::text, 'create_device_returns_token_once: stored hash differs from token');
select is((select (device_from_token(:'tok')).name), 'pc-1', 'device_from_token resolves a live token');

select tests.as_user(:'other_id', 'aal2');
select throws_ok($$select create_device('pc-2')$$, '42501', null, 'non_admin_cannot_create_device');
reset role;

select tests.as_user(:'admin_id', 'aal2');
select revoke_device((select id from devices where name = 'pc-1'));
reset role;
select is((select device_from_token(:'tok')), null::devices, 'revoked_token_not_resolved');

select tests.as_anon();
select throws_ok($$select device_from_token('cam_x')$$, '42501', null, 'anon_cannot_call_device_from_token');
reset role;

select * from finish();
rollback;
