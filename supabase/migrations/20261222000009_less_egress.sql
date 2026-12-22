-- Less data per request.
-- 1. next_switch (each PC, about once a minute): the list of PCs (for the /notify-<pc> commands) is sent
--    only when it changed, when the PC's reporter version changed, or once an hour. The reporter already
--    leaves its commands alone when the list is missing.
-- 2. overview_samples(): the Overview's weekly-limit forecast points in a compact form
--    {account_id: [[unix seconds, seven_day_pct], ...]} instead of one object per row.

alter table public.devices add column if not exists targets_hash text;
alter table public.devices add column if not exists targets_sent_at timestamptz;

create or replace function public.next_switch(p_token text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  dev devices;
  v_requests jsonb;
  v_messages jsonb;
  v_history jsonb := '[]'::jsonb;
  v_targets jsonb;
  v_new boolean;
  rel reporter_release;
  v_update jsonb := '{}'::jsonb;
  v_hash text;
  v_extra jsonb := '{}'::jsonb;
begin
  dev := device_from_token(p_token);
  if dev.id is null then return jsonb_build_object('error', 'bad_token'); end if;

  update devices set
    poll_window_start = case when poll_window_start is null or now() - poll_window_start >= interval '1 hour' then now() else poll_window_start end,
    poll_count = case when poll_window_start is null or now() - poll_window_start >= interval '1 hour' then 1 else poll_count + 1 end,
    last_poll_at = now()
  where id = dev.id
  returning * into dev;
  if dev.poll_count > 120 then return jsonb_build_object('error', 'rate_limited'); end if;
  v_new := version_at_least(dev.reporter_version, '1.4.0');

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

  select coalesce(jsonb_agg(jsonb_build_object(
           'id', o.id,
           'kind', case when o.kind = 'notify' and not v_new then 'note' else o.kind end,
           'text', case when f.id is not null and not v_new then 'From ' || f.name || ': ' || o.text else o.text end,
           'created_at', o.created_at, 'session_id', o.session_id,
           'email', a.email, 'label', a.label,
           'title', (select coalesce(nullif(s.title, ''), nullif(s.project, ''), left(s.session_id, 8))
                       from sessions s where s.session_id = o.session_id
                      order by s.last_seen_at desc, s.id desc limit 1))
           || case when f.id is not null and v_new then jsonb_build_object('from', f.name, 'from_id', f.id) else '{}'::jsonb end
         order by o.created_at, o.id), '[]')
    into v_messages
    from (select * from messages m
           where m.device_id = dev.id and m.cancelled_at is null and m.expired_at is null
             and m.done_at is null and m.replied_at is null and m.deliver <> 'telegram'
           order by m.created_at, m.id
           limit 5) o
    left join accounts a on a.id = o.account_id
    left join devices f on f.id = o.from_device_id;

  if v_new and jsonb_array_length(v_messages) > 0 then
    select coalesce(jsonb_agg(jsonb_build_object(
             'id', h.id, 'at', h.created_at, 'mine', h.from_device_id is not distinct from dev.id,
             'from', case when h.from_device_id is null then null else fd.name end, 'from_id', h.from_device_id,
             'to', td.name, 'to_id', h.device_id, 'kind', h.kind, 'text', h.text,
             'reply', h.reply, 'replied_at', h.replied_at)
           order by h.created_at, h.id), '[]')
      into v_history
      from (select * from messages m
             where (m.device_id = dev.id or m.from_device_id = dev.id)
               and m.created_at > now() - interval '3 days'
               and m.text <> '(deleted after 7 days)'
               and m.deliver <> 'telegram'
               and not (m.device_id = dev.id and m.cancelled_at is null and m.expired_at is null
                        and m.done_at is null and m.replied_at is null)
             order by m.created_at desc, m.id desc
             limit 10) h
      left join devices fd on fd.id = h.from_device_id
      left join devices td on td.id = h.device_id;
  end if;

  select coalesce(jsonb_agg(jsonb_build_object('id', d.id, 'name', d.name, 'cmd', command_name(d.name)) order by d.name), '[]')
    into v_targets
    from devices d where d.revoked_at is null and command_name(d.name) <> '';
  -- The PC list only when it (or this PC's reporter version) changed, or at least once an hour.
  v_hash := md5(v_targets::text || coalesce(dev.reporter_version, ''));
  if dev.targets_hash is distinct from v_hash or dev.targets_sent_at is null
     or dev.targets_sent_at < now() - interval '1 hour' then
    update devices set targets_hash = v_hash, targets_sent_at = now() where id = dev.id;
    v_extra := jsonb_build_object('targets', v_targets);
  end if;

  select * into rel from reporter_release where id = 1;
  if rel.id is not null and not version_at_least(dev.reporter_version, rel.version) then
    v_update := jsonb_build_object('update', jsonb_build_object('version', rel.version, 'sha256', rel.sha256));
  end if;

  return jsonb_build_object(
    'requests', v_requests,
    'messages', v_messages,
    'history', v_history,
    'logins_due', dev.logins_reported_at is null or dev.logins_reported_at < now() - interval '60 minutes')
    || v_extra || v_update;
end $$;

create or replace function public.overview_samples(p_hours int default 6) returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not is_admin() then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  return coalesce((
    select jsonb_object_agg(account_id, pts)
      from (select account_id,
                   jsonb_agg(jsonb_build_array(extract(epoch from at)::bigint, seven_day_pct) order by at) as pts
              from limit_samples
             where at > now() - make_interval(hours => least(greatest(coalesce(p_hours, 6), 1), 48))
               and seven_day_pct is not null
             group by account_id) s), '{}'::jsonb);
end $$;

revoke execute on function public.overview_samples(int) from public, anon;
grant execute on function public.overview_samples(int) to authenticated;
revoke execute on function public.next_switch(text) from public;
grant execute on function public.next_switch(text) to anon;
