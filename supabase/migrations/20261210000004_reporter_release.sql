-- Auto-update, only for the version Joe publishes: one release row (version + SHA-256 of the zip).
create table public.reporter_release (
  id int primary key check (id = 1),
  version text not null,
  sha256 text not null,
  published_at timestamptz not null,
  published_by uuid
);
alter table public.reporter_release enable row level security;
create policy reporter_release_admin_select on public.reporter_release for select to authenticated using (is_admin());

create or replace function public.publish_reporter_release(p_version text, p_sha256 text) returns void
language plpgsql security definer set search_path = public as $$
declare
  v_sha text := lower(p_sha256);
begin
  if not is_admin() then raise exception 'forbidden' using errcode = '42501'; end if;
  if p_version is null or p_version !~ '^[0-9]+\.[0-9]+\.[0-9]+$' then
    raise exception 'bad version' using errcode = '22023';
  end if;
  if v_sha is null or v_sha !~ '^[0-9a-f]{64}$' then
    raise exception 'bad sha256' using errcode = '22023';
  end if;
  insert into reporter_release (id, version, sha256, published_at, published_by)
    values (1, p_version, v_sha, now(), auth.uid())
  on conflict (id) do update set version = excluded.version, sha256 = excluded.sha256,
    published_at = excluded.published_at, published_by = excluded.published_by;
end $$;

-- As before, plus "update":{"version","sha256"} when a published release is newer than this PC's reporter.
create or replace function public.next_switch(p_token text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  dev devices;
  v_requests jsonb;
  rel reporter_release;
  v_update jsonb := '{}'::jsonb;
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
           'id', u.id, 'kind', u.kind, 'session_id', u.session_id, 'mode', u.mode, 'email', a.email, 'label', a.label,
           'title', coalesce(nullif(s.title, ''), nullif(s.project, ''), left(u.session_id, 8)))
           || case when u.kind = 'prompt' then jsonb_build_object('prompt', u.prompt) else '{}'::jsonb end
         order by u.created_at, u.id), '[]')
    into v_requests
    from upd u join accounts a on a.id = u.to_account
    left join sessions s on s.id = u.session_row;

  select * into rel from reporter_release where id = 1;
  if rel.id is not null and not version_at_least(dev.reporter_version, rel.version) then
    v_update := jsonb_build_object('update', jsonb_build_object('version', rel.version, 'sha256', rel.sha256));
  end if;

  return jsonb_build_object(
    'requests', v_requests,
    'logins_due', dev.logins_reported_at is null or dev.logins_reported_at < now() - interval '60 minutes')
    || v_update;
end $$;

-- The PC reports the outcome of an update attempt. Shares the 60 per hour result budget.
create or replace function public.update_result(p_token text, p_version text, p_status text, p_reason text) returns text
language plpgsql security definer set search_path = public as $$
declare
  dev devices;
begin
  dev := device_from_token(p_token);
  if dev.id is null then return 'bad_token'; end if;
  if device_rpc_limited(dev.id) then return 'rate_limited'; end if;

  if p_version is null or p_version !~ '^[0-9]+\.[0-9]+\.[0-9]+$'
     or p_status is null or p_status not in ('ok', 'failed') then
    return 'bad_payload';
  end if;
  if p_status = 'ok' then
    if p_reason is not null then return 'bad_payload'; end if;
    perform enqueue_alert('update:' || dev.id || ':' || p_version || ':ok',
      E'⬆️ ' || dev.name || ' updated the reporter to ' || p_version);
  else
    if p_reason is null or p_reason not in ('hash_mismatch', 'version_mismatch', 'download_failed', 'install_failed') then
      return 'bad_payload';
    end if;
    perform enqueue_alert('update:' || dev.id || ':' || p_version || ':failed',
      E'⚠️ ' || dev.name || ': reporter update to ' || p_version || ' failed (' || p_reason || ')');
  end if;
  return 'ok';
end $$;

revoke execute on function public.publish_reporter_release(text, text) from public, anon;
grant execute on function public.publish_reporter_release(text, text) to authenticated;
revoke execute on function public.update_result(text, text, text, text) from public;
grant execute on function public.update_result(text, text, text, text) to anon, authenticated;
