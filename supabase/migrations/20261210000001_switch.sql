-- Account switch: Joe asks a PC to move a session to another account.
-- switch_requests: one row per session to move; open = pending, picked_up, started, needs_sign_in.
-- device_logins: which accounts each PC is signed in to (from `claude auth status`, never credentials).

create table public.switch_requests (
  id bigserial primary key,
  device_id uuid not null references public.devices(id) on delete cascade,
  session_row bigint references public.sessions(id) on delete set null,
  session_id text not null,
  from_account uuid references public.accounts(id) on delete set null,
  to_account uuid not null references public.accounts(id) on delete cascade,
  mode text check (mode in ('auto', 'developer')),
  status text not null default 'pending' check (status in ('pending', 'picked_up', 'started', 'needs_sign_in',
    'done', 'failed', 'wrong_account', 'expired', 'cancelled')),
  reason text,
  created_at timestamptz not null default now(),
  created_by uuid,
  picked_up_at timestamptz,
  updated_at timestamptz not null default now()
);
create unique index switch_requests_one_open_idx on public.switch_requests (device_id, session_id)
  where status in ('pending', 'picked_up', 'started', 'needs_sign_in');
create index switch_requests_to_open_idx on public.switch_requests (to_account)
  where status in ('pending', 'picked_up', 'started', 'needs_sign_in');

create table public.device_logins (
  device_id uuid not null references public.devices(id) on delete cascade,
  account_id uuid not null references public.accounts(id) on delete cascade,
  signed_in boolean not null,
  ends_at timestamptz,
  reported_at timestamptz not null,
  primary key (device_id, account_id)
);

alter table public.switch_requests enable row level security;
create policy switch_requests_admin_select on public.switch_requests for select to authenticated using (is_admin());
alter table public.device_logins enable row level security;
create policy device_logins_admin_select on public.device_logins for select to authenticated using (is_admin());

-- True when v >= min, comparing up to three numeric dot parts (missing parts count as 0).
-- Null or anything that is not plain digits and dots gives false.
create or replace function public.version_at_least(v text, min text) returns boolean
language sql immutable set search_path = public as $$
  -- case, not and: the casts must only run once both inputs have passed the pattern check.
  select case
    when v is null or min is null
      or v !~ '^\d{1,9}(\.\d{1,9}){0,2}$' or min !~ '^\d{1,9}(\.\d{1,9}){0,2}$' then false
    else (
      coalesce(nullif(split_part(v, '.', 1), '')::bigint, 0),
      coalesce(nullif(split_part(v, '.', 2), '')::bigint, 0),
      coalesce(nullif(split_part(v, '.', 3), '')::bigint, 0)
    ) >= (
      coalesce(nullif(split_part(min, '.', 1), '')::bigint, 0),
      coalesce(nullif(split_part(min, '.', 2), '')::bigint, 0),
      coalesce(nullif(split_part(min, '.', 3), '')::bigint, 0)
    )
  end
$$;

-- When an account stops being at a limit: the latest future reset among the windows that block it,
-- or null when it is not blocked. Same rule as notify_available_again(): a window at 100% with a
-- future reset, or an unresolved, non-unknown limit event with a future reset.
create or replace function public.account_blocked_until(p_account uuid, p_now timestamptz default now())
returns timestamptz language sql stable security definer set search_path = public as $$
  select max(t) from (
    select s.five_hour_resets_at as t from account_status s
     where s.account_id = p_account and s.five_hour_pct >= 100 and s.five_hour_resets_at > p_now
    union all
    select s.seven_day_resets_at from account_status s
     where s.account_id = p_account and s.seven_day_pct >= 100 and s.seven_day_resets_at > p_now
    union all
    select e.resets_at from limit_events e
     where e.account_id = p_account and e.resolved_at is null
       and e.win <> 'unknown' and e.resets_at > p_now
  ) b
$$;

create or replace function public.account_blocked(p_account uuid, p_now timestamptz default now())
returns boolean language sql stable security definer set search_path = public as $$
  select account_blocked_until(p_account, p_now) is not null
$$;

-- Why an account cannot take a switch from p_device right now, or null when it can.
create or replace function public.switch_unavailable_reason(p_account uuid, p_device uuid)
returns text language sql stable security definer set search_path = public as $$
  select coalesce(
    (select 'at limit until ' || to_char(u at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"')
       from account_blocked_until(p_account) u where u is not null),
    (select 'in use on ' || d.name from accounts a join devices d on d.id = a.current_device_id
      where a.id = p_account and a.state = 'in_use' and a.current_device_id <> p_device),
    (select 'being switched to ' || d.name from switch_requests r join devices d on d.id = r.device_id
      where r.to_account = p_account and r.device_id <> p_device
        and r.status in ('pending', 'picked_up', 'started', 'needs_sign_in')
      order by r.created_at limit 1)
  )
$$;

create or replace function public.switch_options(p_sessions bigint[]) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  dev devices;
  v_sessions jsonb;
  v_accounts jsonb;
begin
  if not is_admin() then raise exception 'forbidden' using errcode = '42501'; end if;

  if (select count(*) from sessions where id = any(p_sessions)) = 0 then
    raise exception 'session not found' using errcode = '22023';
  end if;
  if (select count(distinct device_id) from sessions where id = any(p_sessions)) <> 1
     or exists (select 1 from sessions where id = any(p_sessions) and device_id is null) then
    raise exception 'sessions on different devices' using errcode = '22023';
  end if;
  select d.* into dev from devices d where d.id = (select device_id from sessions where id = any(p_sessions) limit 1);

  select coalesce(jsonb_agg(jsonb_build_object(
           'id', s.id, 'session_id', s.session_id,
           'title', coalesce(nullif(s.title, ''), nullif(s.project, ''), left(s.session_id, 8)),
           'account_label', a.label, 'state', s.state) order by s.id), '[]')
    into v_sessions
    from sessions s join accounts a on a.id = s.account_id
   where s.id = any(p_sessions);

  select coalesce(jsonb_agg(jsonb_build_object(
           'id', x.id, 'label', x.label, 'kind', x.kind,
           'group', case when x.reason is not null then 'unavailable'
                         when x.signed_in then 'ready' else 'sign_in' end,
           'reason', x.reason,
           'five_hour_pct', x.five_hour_pct, 'seven_day_pct', x.seven_day_pct,
           'resets_at', to_char(x.blocked_until at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'))
         order by x.kind = 'main', x.label), '[]')
    into v_accounts
    from (
      select a.id, a.label, a.kind, st.five_hour_pct, st.seven_day_pct,
             account_blocked_until(a.id) as blocked_until,
             switch_unavailable_reason(a.id, dev.id) as reason,
             exists (select 1 from device_logins l
                      where l.device_id = dev.id and l.account_id = a.id and l.signed_in
                        and (l.ends_at is null or l.ends_at > now())) as signed_in
        from accounts a left join account_status st on st.account_id = a.id
       where a.id not in (select account_id from sessions where id = any(p_sessions))
    ) x;

  return jsonb_build_object(
    'device', jsonb_build_object('id', dev.id, 'name', dev.name,
      'capable', dev.revoked_at is null and version_at_least(dev.reporter_version, '1.1.0')),
    'sessions', v_sessions,
    'accounts', v_accounts);
end $$;

create or replace function public.request_switch(p_sessions bigint[], p_account uuid, p_mode text) returns bigint[]
language plpgsql security definer set search_path = public as $$
declare
  dev devices;
  s sessions;
  v_idle numeric;
  v_id bigint;
  v_ids bigint[] := '{}';
begin
  if not is_admin() then raise exception 'forbidden' using errcode = '42501'; end if;
  if p_mode is null or p_mode not in ('auto', 'developer') then
    raise exception 'bad mode' using errcode = '22023';
  end if;

  if (select count(*) from sessions where id = any(p_sessions)) = 0 then
    raise exception 'session not found' using errcode = '22023';
  end if;
  if (select count(distinct device_id) from sessions where id = any(p_sessions)) <> 1
     or exists (select 1 from sessions where id = any(p_sessions) and device_id is null) then
    raise exception 'sessions on different devices' using errcode = '22023';
  end if;
  select d.* into dev from devices d where d.id = (select device_id from sessions where id = any(p_sessions) limit 1);
  if dev.revoked_at is not null or not version_at_least(dev.reporter_version, '1.1.0') then
    raise exception 'device not switch-capable' using errcode = '22023';
  end if;

  -- Serialize requests for the same target, then check availability with the lock held, so two
  -- devices can never both reserve one account.
  perform 1 from accounts where id = p_account for update;
  if not found
     or switch_unavailable_reason(p_account, dev.id) is not null
     or exists (select 1 from sessions where id = any(p_sessions) and account_id = p_account) then
    raise exception 'account not available' using errcode = '22023';
  end if;

  v_idle := coalesce((select idle_alert_hours from settings where id = 1), 3);
  for s in select * from sessions where id = any(p_sessions) order by id loop
    -- Working with no last_working_at counts as fresh (as in the panel).
    if s.state = 'ended'
       or (s.state = 'working' and (s.last_working_at is null
                                    or s.last_working_at > now() - make_interval(secs => 2 * v_idle * 3600))) then
      raise exception 'session not switchable' using errcode = '22023';
    end if;
    -- Sessions are unique per (session_id, account_id): after a switch the old row stays. Only the
    -- row the session reports under now can be switched.
    if exists (select 1 from sessions o
                where o.device_id = s.device_id and o.session_id = s.session_id
                  and o.account_id is distinct from s.account_id and o.last_seen_at > s.last_seen_at) then
      raise exception 'session moved to another account' using errcode = '22023';
    end if;
    if exists (select 1 from switch_requests r
                where r.device_id = dev.id and r.session_id = s.session_id
                  and r.status in ('picked_up', 'started', 'needs_sign_in')) then
      raise exception 'switch already in progress' using errcode = '22023';
    end if;

    update switch_requests set status = 'cancelled', updated_at = now()
     where device_id = dev.id and session_id = s.session_id and status = 'pending';

    insert into switch_requests (device_id, session_row, session_id, from_account, to_account, mode, created_by)
    values (dev.id, s.id, s.session_id, s.account_id, p_account, p_mode, auth.uid())
    returning id into v_id;
    v_ids := v_ids || v_id;
  end loop;
  return v_ids;
end $$;

create or replace function public.cancel_switch(p_id bigint) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'forbidden' using errcode = '42501'; end if;
  update switch_requests set status = 'cancelled', updated_at = now() where id = p_id and status = 'pending';
end $$;

revoke execute on function public.account_blocked_until(uuid, timestamptz) from public, anon, authenticated;
revoke execute on function public.account_blocked(uuid, timestamptz) from public, anon, authenticated;
revoke execute on function public.switch_unavailable_reason(uuid, uuid) from public, anon, authenticated;
revoke execute on function public.switch_options(bigint[]) from public, anon;
grant execute on function public.switch_options(bigint[]) to authenticated;
revoke execute on function public.request_switch(bigint[], uuid, text) from public, anon;
grant execute on function public.request_switch(bigint[], uuid, text) to authenticated;
revoke execute on function public.cancel_switch(bigint) from public, anon;
grant execute on function public.cancel_switch(bigint) to authenticated;
