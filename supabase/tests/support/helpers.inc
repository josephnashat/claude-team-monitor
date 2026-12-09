create schema if not exists tests;

create or replace function tests.as_anon() returns void language plpgsql as $$
begin
  perform set_config('request.jwt.claims', '', true);
  execute 'set local role anon';
end $$;

create or replace function tests.as_user(uid uuid, aal text) returns void language plpgsql as $$
begin
  perform set_config('request.jwt.claims',
    json_build_object('sub', uid, 'role', 'authenticated', 'aal', aal)::text, true);
  execute 'set local role authenticated';
end $$;

create or replace function tests.make_admin() returns uuid language plpgsql as $$
declare uid uuid := gen_random_uuid();
begin
  insert into auth.users (id, email) values (uid, 'admin-' || uid || '@example.test');
  insert into public.admins (user_id) values (uid);
  return uid;
end $$;

create or replace function tests.make_account(p_label text, p_email text, p_kind text) returns uuid language plpgsql as $$
declare aid uuid := gen_random_uuid();
begin
  insert into public.accounts (id, label, email, kind) values (aid, p_label, p_email, p_kind);
  return aid;
end $$;

grant usage on schema tests to anon, authenticated;
grant execute on all functions in schema tests to anon, authenticated;

-- Start every test file from empty data (rolled back with the test transaction),
-- so the local dev seed does not interfere.
truncate public.accounts, public.devices, public.sessions, public.account_status,
  public.limit_samples, public.limit_events, public.assignment_log, public.alerts, public.admins, public.activity, public.warning_dismissals, public.notifications,
  public.switch_requests, public.device_logins, public.reporter_release
  restart identity cascade;
