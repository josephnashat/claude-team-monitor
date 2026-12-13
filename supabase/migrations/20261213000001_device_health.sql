-- Device health: each PC's last background check is recorded (next_switch), and Joe is warned on
-- Telegram when a PC is using Claude Code but its once-a-minute check has stopped (the cause of
-- messages and updates not arriving). Dedup: at most one warning per PC per day.
alter table public.devices add column if not exists last_poll_at timestamptz;

-- As in 20261211000001, plus last_poll_at.
create or replace function public.next_switch(p_token text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  dev devices;
  v_requests jsonb;
  v_messages jsonb;
  rel reporter_release;
  v_update jsonb := '{}'::jsonb;
begin
  dev := device_from_token(p_token);
  if dev.id is null then return jsonb_build_object('error', 'bad_token'); end if;

  -- Rate limit: 120 per rolling hour per device (row lock serializes concurrent polls).
  update devices set
    poll_window_start = case when poll_window_start is null or now() - poll_window_start >= interval '1 hour' then now() else poll_window_start end,
    poll_count = case when poll_window_start is null or now() - poll_window_start >= interval '1 hour' then 1 else poll_count + 1 end,
    last_poll_at = now()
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

  select coalesce(jsonb_agg(jsonb_build_object(
           'id', o.id, 'kind', o.kind, 'text', o.text, 'created_at', o.created_at, 'session_id', o.session_id,
           'email', a.email, 'label', a.label,
           'title', (select coalesce(nullif(s.title, ''), nullif(s.project, ''), left(s.session_id, 8))
                       from sessions s where s.session_id = o.session_id
                      order by s.last_seen_at desc, s.id desc limit 1))
         order by o.created_at, o.id), '[]')
    into v_messages
    from (select * from messages m
           where m.device_id = dev.id and m.cancelled_at is null and m.expired_at is null
             and m.done_at is null and m.replied_at is null
           order by m.created_at, m.id
           limit 5) o
    left join accounts a on a.id = o.account_id;

  select * into rel from reporter_release where id = 1;
  if rel.id is not null and not version_at_least(dev.reporter_version, rel.version) then
    v_update := jsonb_build_object('update', jsonb_build_object('version', rel.version, 'sha256', rel.sha256));
  end if;

  return jsonb_build_object(
    'requests', v_requests,
    'messages', v_messages,
    'logins_due', dev.logins_reported_at is null or dev.logins_reported_at < now() - interval '60 minutes')
    || v_update;
end $$;

create or replace function public.check_stalled_polls(p_now timestamptz default now()) returns void
language plpgsql security definer set search_path = public as $$
declare
  r record;
  v_tz text := safe_tz((select summary_tz from settings where id = 1));
begin
  for r in
    select d.id, d.name, d.last_poll_at from devices d
     where d.revoked_at is null
       and d.last_poll_at is not null
       and d.last_seen_at > p_now - interval '15 minutes'
       and d.last_poll_at < p_now - interval '30 minutes'
  loop
    perform enqueue_alert('stalled:' || r.id || ':' || to_char(p_now at time zone v_tz, 'YYYY-MM-DD'),
      E'⚠️ ' || r.name || ': the background check stopped (last check ' ||
      to_char(r.last_poll_at at time zone v_tz, 'HH24:MI') ||
      '). Messages and updates will not arrive. Run "Restart the background check" from Setup, PC commands.');
  end loop;
end $$;

revoke execute on function public.check_stalled_polls(timestamptz) from public, anon, authenticated;
select cron.schedule('stalled-polls', '*/5 * * * *', 'select check_stalled_polls()');