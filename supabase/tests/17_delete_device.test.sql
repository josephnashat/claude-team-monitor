begin;
create extension if not exists pgtap;
\ir support/helpers.inc

select plan(8);

select tests.make_admin() as admin_id \gset
select gen_random_uuid() as other_id \gset

select tests.as_user(:'admin_id', 'aal2');
select create_device('pc-del') as tok \gset
select create_device('pc-live') as tok2 \gset
reset role;

select tests.make_account('acct-del', 'acct-del@example.com', 'backup') as acct \gset
update accounts set state = 'in_use', current_device_id = (select id from devices where name = 'pc-del') where id = :'acct';
insert into sessions (session_id, account_id, device_id) values ('11111111-1111-1111-1111-111111111111', :'acct', (select id from devices where name = 'pc-del'));

select tests.as_user(:'admin_id', 'aal2');
select throws_ok(format('select delete_device(%L)', (select id from devices where name = 'pc-live')), '22023', 'only revoked devices can be deleted', 'live_device_not_deletable');
select throws_ok(format('select delete_device(%L)', gen_random_uuid()), '22023', 'device not found', 'unknown_device');
select revoke_device((select id from devices where name = 'pc-del'));
reset role;

select tests.as_user(:'other_id', 'aal2');
select throws_ok(format('select delete_device(%L)', (select id from devices where name = 'pc-del')), '42501', null, 'non_admin_cannot_delete');
reset role;
select tests.as_anon();
select throws_ok(format('select delete_device(%L)', gen_random_uuid()), '42501', null, 'anon_cannot_delete');
reset role;

select tests.as_user(:'admin_id', 'aal2');
select lives_ok(format('select delete_device(%L)', (select id from devices where name = 'pc-del')), 'revoked_device_deleted');
reset role;

select is((select count(*)::int from devices where name = 'pc-del'), 0, 'device_row_gone');
select is((select device_id from sessions where session_id = '11111111-1111-1111-1111-111111111111'), null::uuid, 'session_history_kept_without_device');
select is((select state from accounts where id = :'acct'), 'free', 'account_in_use_on_it_freed');

select * from finish();
rollback;
