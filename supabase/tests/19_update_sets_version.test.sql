begin;
create extension if not exists pgtap;
\ir support/helpers.inc

select plan(6);

select tests.make_admin() as admin_id \gset
select tests.as_user(:'admin_id', 'aal2');
select create_device('pc-a') as tok_a \gset
select create_device('pc-b') as tok_b \gset
select create_device('pc-c') as tok_c \gset
reset role;
update devices set reporter_version = '1.2.1' where name = 'pc-a';
update devices set reporter_version = '1.2.1' where name = 'pc-b';
update devices set reporter_version = '1.5.0' where name = 'pc-c';

select is(update_result(:'tok_a', '1.3.1', 'ok', null), 'ok', 'ok result accepted');
select is((select reporter_version from devices where name = 'pc-a'), '1.3.1', 'ok sets the new version at once');
select is(update_result(:'tok_b', '1.3.1', 'failed', 'hash_mismatch'), 'ok', 'failed result accepted');
select is((select reporter_version from devices where name = 'pc-b'), '1.2.1', 'failed leaves the version alone');
select is(update_result(:'tok_c', '1.3.1', 'ok', null), 'ok', 'older ok accepted');
select is((select reporter_version from devices where name = 'pc-c'), '1.5.0', 'older ok never lowers the version');

select * from finish();
rollback;
