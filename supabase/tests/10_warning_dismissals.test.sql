begin;
create extension if not exists pgtap;
\ir support/helpers.inc

select plan(14);

select tests.make_admin() as admin_id \gset
insert into devices (name, token_hash) values ('dev-a', 'hash-a') returning id as d1 \gset
insert into devices (name, token_hash, warn_no_limits) values ('dev-b', 'hash-b', true) returning id as d2 \gset

-- ---------------------------------------------------------------------------
-- Trigger: warn_no_limits_at
select ok((select warn_no_limits_at is null from devices where id = :'d1'),
  'no_limits_at_null_by_default');
select ok((select warn_no_limits_at is not null from devices where id = :'d2'),
  'no_limits_at_set_on_insert_true');

update devices set warn_no_limits = true where id = :'d1';
select ok((select warn_no_limits_at is not null from devices where id = :'d1'),
  'no_limits_at_set_on_flip: false->true sets it');

-- pin to a known past value, then true->true must not move it
alter table devices disable trigger devices_stamp_no_limits;
update devices set warn_no_limits_at = timestamptz '2020-01-01 00:00:00+00' where id = :'d1';
alter table devices enable trigger devices_stamp_no_limits;
update devices set warn_no_limits = true, last_seen_at = now() where id = :'d1';
select is((select warn_no_limits_at from devices where id = :'d1'), timestamptz '2020-01-01 00:00:00+00',
  'no_limits_at_set_on_flip: true->true keeps it');

-- recurrence: true->false->true gets a fresh timestamp (a new fingerprint)
update devices set warn_no_limits = false where id = :'d1';
update devices set warn_no_limits = true where id = :'d1';
select ok((select warn_no_limits_at > timestamptz '2020-01-01 00:00:00+00' from devices where id = :'d1'),
  'no_limits_recurrence: re-flip gives a new timestamp');

-- ---------------------------------------------------------------------------
-- dismiss_warning
select tests.as_user(:'admin_id', 'aal2');
select lives_ok(format($q$select dismiss_warning(%L, 'outdated', '0.1.0')$q$, :'d1'),
  'dismiss_warning: admin can dismiss');
select is((select fingerprint from warning_dismissals where device_id = :'d1' and kind = 'outdated'), '0.1.0',
  'dismiss_warning: fingerprint stored');

select dismiss_warning(:'d1', 'outdated', '0.2.0');
select is((select count(*)::int from warning_dismissals where device_id = :'d1' and kind = 'outdated'), 1,
  'dismiss_upserts: still one row');
select is((select fingerprint from warning_dismissals where device_id = :'d1' and kind = 'outdated'), '0.2.0',
  'dismiss_upserts: second call replaces fingerprint');

select throws_ok(format($q$select dismiss_warning(%L, 'other', 'x')$q$, :'d1'), '23514',
  null, 'bad_kind_rejected: kind other violates the check');

select tests.as_user(:'admin_id', 'aal1');
select throws_ok(format($q$select dismiss_warning(%L, 'quiet', 'x')$q$, :'d1'), '42501',
  null, 'dismiss_admin_only: aal1 is forbidden');
select tests.as_anon();
select throws_ok(format($q$select dismiss_warning(%L, 'quiet', 'x')$q$, :'d1'), '42501',
  null, 'dismiss_admin_only: anon is forbidden');

-- ---------------------------------------------------------------------------
-- Cascade
reset role;
insert into warning_dismissals (device_id, kind, fingerprint) values (:'d2', 'quiet', 'q');
select is((select count(*)::int from warning_dismissals where device_id = :'d2'), 1,
  'dismissals_cascade: dismissal exists');
delete from devices where id = :'d2';
select is((select count(*)::int from warning_dismissals where device_id = :'d2'), 0,
  'dismissals_cascade: deleting the device removes it');

select * from finish();
rollback;
