-- Account switch, device side: the PC polls for requests, reports results and its sign-ins;
-- reports under the target account complete a request; stale requests expire.

alter table public.devices
  add column poll_window_start timestamptz,
  add column poll_count int not null default 0,
  add column rpc_window_start timestamptz,
  add column rpc_count int not null default 0,
  add column logins_reported_at timestamptz;  -- last successful report_logins, even one that stored no rows

-- Queues the Telegram alert for a request's current status (key switch:<id>:<status>).
-- p_other: label of the account the session actually reported under (wrong_account only).
create or replace function public.switch_alert(p_id bigint, p_other text default null) returns void
language plpgsql security definer set search_path = public as $$
declare
  r switch_requests;
  v_device text;
  v_label text;
  v_title text;
  msg text;
begin
  select * into r from switch_requests where id = p_id;
  select name into v_device from devices where id = r.device_id;
  select label into v_label from accounts where id = r.to_account;
  select coalesce(nullif(s.title, ''), nullif(s.project, ''), left(r.session_id, 8)) into v_title
    from (select 1) one left join sessions s on s.id = r.session_row;

  msg := case r.status
    when 'started' then E'\U0001F501 ' || v_device || ': switching "' || v_title || '" to ' || v_label || E'…'
    when 'needs_sign_in' then E'\U0001F511 ' || v_device || ': "' || v_title || '" is waiting for a sign-in to ' || v_label
    when 'done' then E'✅ ' || v_device || ': "' || v_title || '" now running on ' || v_label
    when 'failed' then E'⚠️ ' || v_device || ': switch to ' || v_label || ' failed (' || r.reason || ')'
    when 'wrong_account' then E'⚠️ ' || v_device || ': "' || v_title || '" signed in to ' || p_other
      || ' instead of ' || v_label
    when 'expired' then E'⌛ ' || v_device || ': switch to ' || v_label || ' expired'
  end;
  if msg is not null then
    perform enqueue_alert('switch:' || r.id || ':' || r.status, msg);
  end if;
end $$;

create or replace function public.next_switch(p_token text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  dev devices;
  v_requests jsonb;
begin
  dev := device_from_token(p_token);
  if dev.id is null then return jsonb_build_object('error', 'bad_token'); end if;

  -- Rate limit: 120 per rolling hour per device (row lock serializes concurrent polls).
  update devices set
    poll_window_start = case when poll_window_start is null or now() - poll_window_start >= interval '1 hour' then now() else poll_window_start end,
    poll_count = case when poll_window_start is null or now() - poll_window_start >= interval '1 hour' then 1 else poll_count + 1 end
  where id = dev.id
  returning * into dev;
  if dev.poll_count > 120 then return jsonb_build_object('error', 'rate_limited'); end if;

  with picked as (
    select r.id from switch_requests r
     where r.device_id = dev.id and r.status = 'pending'
     order by r.created_at, r.id
     limit 10
     for update
  ), upd as (
    update switch_requests r set status = 'picked_up', picked_up_at = now(), updated_at = now()
      from picked where r.id = picked.id
    returning r.*
  )
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', u.id, 'session_id', u.session_id, 'mode', u.mode, 'email', a.email, 'label', a.label,
           'title', coalesce(nullif(s.title, ''), nullif(s.project, ''), left(u.session_id, 8)))
         order by u.created_at, u.id), '[]')
    into v_requests
    from upd u join accounts a on a.id = u.to_account
    left join sessions s on s.id = u.session_row;

  return jsonb_build_object(
    'requests', v_requests,
    'logins_due', dev.logins_reported_at is null or dev.logins_reported_at < now() - interval '60 minutes');
end $$;

-- Shared limit for switch_result and report_logins: 60 per rolling hour per device.
-- Returns true when the call is over the limit.
create or replace function public.device_rpc_limited(p_device uuid) returns boolean
language plpgsql security definer set search_path = public as $$
declare
  v_count int;
begin
  update devices set
    rpc_window_start = case when rpc_window_start is null or now() - rpc_window_start >= interval '1 hour' then now() else rpc_window_start end,
    rpc_count = case when rpc_window_start is null or now() - rpc_window_start >= interval '1 hour' then 1 else rpc_count + 1 end
  where id = p_device
  returning rpc_count into v_count;
  return v_count > 60;
end $$;

create or replace function public.switch_result(p_token text, p_id bigint, p_status text, p_reason text) returns text
language plpgsql security definer set search_path = public as $$
declare
  dev devices;
  v_id bigint;
begin
  dev := device_from_token(p_token);
  if dev.id is null then return 'bad_token'; end if;
  if device_rpc_limited(dev.id) then return 'rate_limited'; end if;

  if p_id is null or p_status is null or p_status not in ('started', 'needs_sign_in', 'failed') then
    return 'bad_payload';
  end if;
  if p_status = 'failed' then
    if p_reason is null or p_reason not in ('no_transcript', 'no_cwd', 'launch_error', 'bad_request') then
      return 'bad_payload';
    end if;
  elsif p_reason is not null then
    return 'bad_payload';
  end if;

  update switch_requests set status = p_status, reason = p_reason, updated_at = now()
   where id = p_id and device_id = dev.id
     and (status = 'picked_up' or (status = 'needs_sign_in' and p_status = 'started'))
  returning id into v_id;
  if v_id is null then return 'not_found'; end if;

  perform switch_alert(v_id);
  return 'ok';
end $$;

create or replace function public.report_logins(p_token text, p_logins jsonb) returns text
language plpgsql security definer set search_path = public, extensions as $$  -- extensions: citext operators
declare
  dev devices;
  e jsonb;
begin
  dev := device_from_token(p_token);
  if dev.id is null then return 'bad_token'; end if;
  if device_rpc_limited(dev.id) then return 'rate_limited'; end if;

  if jsonb_typeof(p_logins) is distinct from 'array' or jsonb_array_length(p_logins) > 50 then
    return 'bad_payload';
  end if;
  for e in select * from jsonb_array_elements(p_logins) loop
    if jsonb_typeof(e) <> 'object'
       or jsonb_typeof(e->'email') is distinct from 'string'
       or jsonb_typeof(e->'signed_in') is distinct from 'boolean'
       or coalesce(jsonb_typeof(e->'ends_at'), 'null') not in ('string', 'null') then
      return 'bad_payload';
    end if;
    if jsonb_typeof(e->'ends_at') = 'string' then
      begin
        perform (e->>'ends_at')::timestamptz;
      exception when others then
        return 'bad_payload';
      end;
    end if;
  end loop;

  delete from device_logins where device_id = dev.id;
  insert into device_logins (device_id, account_id, signed_in, ends_at, reported_at)
  select distinct on (a.id) dev.id, a.id, (x->>'signed_in')::boolean, (x->>'ends_at')::timestamptz, now()
    from jsonb_array_elements(p_logins) with ordinality as t(x, n)
    join accounts a on a.email = (x->>'email')::citext
   order by a.id, n desc;
  update devices set logins_reported_at = now() where id = dev.id;
  return 'ok';
end $$;

-- A report for a session with an open, picked-up request completes it: under the target account
-- it is done, under any account other than source and target it is wrong_account.
create or replace function public.switch_on_session_report() returns trigger
language plpgsql security definer set search_path = public as $$
-- Bookkeeping only: a failure here must never break report(), so every error becomes a warning.
declare
  r switch_requests;
  v_other text;
begin
  begin
    for r in
      update switch_requests set
        status = case when to_account = NEW.account_id then 'done' else 'wrong_account' end,
        updated_at = now()
       where device_id = NEW.device_id and session_id = NEW.session_id
         and status in ('picked_up', 'started', 'needs_sign_in')
         and (to_account = NEW.account_id
              or (from_account is distinct from NEW.account_id and to_account is distinct from NEW.account_id))
      returning *
    loop
      if r.status = 'wrong_account' then
        select label into v_other from accounts where id = NEW.account_id;
      end if;
      perform switch_alert(r.id, v_other);
    end loop;
  exception when others then
    raise warning 'switch_on_session_report: %', sqlerrm;
  end;
  return NEW;
end $$;

create trigger sessions_switch_done after insert or update of account_id, last_seen_at on public.sessions
  for each row execute function public.switch_on_session_report();

-- PC offline or stuck: pending / picked_up after 10 minutes, started / needs_sign_in after 2 hours.
-- Expiring releases the target account's reservation (it is only held by open requests).
create or replace function public.expire_switches(p_now timestamptz default now()) returns void
language plpgsql security definer set search_path = public as $$
declare
  v_id bigint;
begin
  for v_id in
    update switch_requests set status = 'expired', updated_at = p_now
     where (status = 'pending' and created_at < p_now - interval '10 minutes')
        or (status = 'picked_up' and picked_up_at < p_now - interval '10 minutes')
        or (status in ('started', 'needs_sign_in') and updated_at < p_now - interval '2 hours')
    returning id
  loop
    perform switch_alert(v_id);
  end loop;
end $$;

revoke execute on function public.switch_alert(bigint, text), public.device_rpc_limited(uuid),
  public.switch_on_session_report(), public.expire_switches(timestamptz) from public, anon, authenticated;
revoke execute on function public.next_switch(text), public.switch_result(text, bigint, text, text),
  public.report_logins(text, jsonb) from public;
grant execute on function public.next_switch(text), public.switch_result(text, bigint, text, text),
  public.report_logins(text, jsonb) to anon, authenticated;

select cron.schedule('switch-expiry', '* * * * *', 'select expire_switches()');
