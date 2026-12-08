begin;
create extension if not exists pgtap;
\ir support/helpers.inc

select plan(6);

select tests.make_account('fixture', 'fixture@example.test', 'main');
select tests.make_admin() as admin_id \gset
select gen_random_uuid() as other_id \gset

select tests.as_anon();
select is((select count(*) from accounts), 0::bigint, 'anon_cannot_read_accounts');
reset role;

select tests.as_user(:'admin_id', 'aal1');
select is((select count(*) from accounts), 0::bigint, 'admin_aal1_sees_nothing');
reset role;

select tests.as_user(:'admin_id', 'aal2');
insert into accounts (label, email, kind) values ('second', 'second@example.test', 'backup');
select is((select count(*) from accounts), 2::bigint, 'admin_aal2_reads_and_writes');
reset role;

select tests.as_user(:'other_id', 'aal2');
select is((select count(*) from accounts), 0::bigint, 'non_admin_aal2_sees_nothing');
reset role;

select is((select weekly_alert_pct from settings where id = 1), 80::numeric, 'settings default weekly_alert_pct');
select is((select timeout_hours::text || '/' || retention_days::text from settings where id = 1), '24/90', 'settings default timeout/retention');

select * from finish();
rollback;
