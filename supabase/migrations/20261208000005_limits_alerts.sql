-- Ranking of free backups, without the admin check (used by process_limits).
create or replace function public.next_backup_internal()
returns table(account_id uuid, label text, reason text)
language sql stable security definer set search_path = public as $$
  with c as (
    select a.id, a.label,
           coalesce(s.seven_day_pct, 0) as pct,
           s.seven_day_resets_at as resets
    from accounts a
    left join account_status s on s.account_id = a.id
    where a.kind = 'backup' and a.state in ('free', 'possibly_free')
  )
  select c.id, c.label,
         case when c.pct <= 90
              then 'lowest weekly use (' || round(c.pct)::int || '%)'
              else 'weekly resets soonest (' ||
                   coalesce(to_char(c.resets at time zone (select summary_tz from settings where id = 1), 'YYYY-MM-DD HH24:MI'), 'unknown') || ')'
         end
  from c
  order by (c.pct > 90), case when c.pct <= 90 then c.pct end, c.resets nulls last, c.label
  limit 1;
$$;

create or replace function public.next_backup()
returns table(account_id uuid, label text, reason text)
language plpgsql stable security definer set search_path = public as $$
begin
  if not is_admin() then
    raise exception 'admin only' using errcode = '42501';
  end if;
  return query select * from next_backup_internal();
end $$;

create or replace function public.process_limits(p_account uuid, p_device uuid, p_payload jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare
  acct accounts;
  dev_name text;
  tz text;
  lim jsonb := p_payload->'limits';
  st account_status;
  w text;
  pct numeric;
  rs timestamptz;
  hit boolean;
  any_hit boolean := false;
  is_rl boolean := p_payload->>'event' = 'stop_failure' and p_payload->>'reason' = 'rate_limit';
  weekly_pct numeric;
  threshold numeric;
begin
  select * into acct from accounts where id = p_account;
  select name into dev_name from devices where id = p_device;
  select summary_tz, weekly_alert_pct into tz, threshold from settings where id = 1;
  select * into st from account_status where account_id = p_account;

  foreach w in array array['five_hour', 'seven_day'] loop
    hit := coalesce(jsonb_typeof(lim->w) = 'object' and (lim->w->>'pct')::numeric >= 100, false);
    continue when not hit;
    any_hit := true;
    rs := coalesce(to_timestamp((lim->w->>'resets_at')::double precision),
                   case w when 'five_hour' then st.five_hour_resets_at else st.seven_day_resets_at end);
    perform record_limit(acct, p_device, dev_name, tz, w, rs);
  end loop;

  if is_rl and not any_hit then
    perform record_limit(acct, p_device, dev_name, tz, 'unknown', null);
  end if;

  if jsonb_typeof(lim->'seven_day') = 'object' then
    weekly_pct := (lim->'seven_day'->>'pct')::numeric;
    if weekly_pct >= threshold then
      rs := coalesce(to_timestamp((lim->'seven_day'->>'resets_at')::double precision), st.seven_day_resets_at);
      perform enqueue_alert(
        'weekly80:' || p_account || ':' || coalesce(extract(epoch from rs)::bigint, 0),
        E'\u26A0\uFE0F ' || acct.label || ' is at ' || round(weekly_pct)::int || '% of its weekly limit (resets '
          || coalesce(to_char(rs at time zone tz, 'HH24:MI Dy'), 'unknown') || ').');
    end if;
  end if;
end $$;

-- Records one limit event (deduped) and queues its alert.
create or replace function public.record_limit(acct accounts, p_device uuid, dev_name text, tz text, w text, rs timestamptz)
returns void language plpgsql security definer set search_path = public as $$
declare
  inserted int;
  akey text;
  msg text;
  sugg record;
begin
  if rs is null and exists (select 1 from limit_events where account_id = acct.id and win = w and at > now() - interval '1 hour') then
    return;
  end if;
  insert into limit_events (account_id, device_id, win, resets_at) values (acct.id, p_device, w, rs)
  on conflict do nothing;
  get diagnostics inserted = row_count;
  if inserted = 0 then return; end if;

  akey := 'limit:' || acct.id || ':' || w || ':' ||
          coalesce(extract(epoch from rs)::bigint, extract(epoch from date_trunc('hour', now()))::bigint);
  msg := E'\u26D4 ' || acct.label || ' hit ' ||
         case w when 'five_hour' then 'its 5-hour limit' when 'seven_day' then 'its weekly limit' else 'a usage limit' end
         || ' on ' || coalesce(dev_name, 'unknown device') || '.' ||
         case when rs is not null then ' Resets ' || to_char(rs at time zone tz, 'HH24:MI Dy') || '.' else '' end;
  if acct.kind = 'main' then
    select * into sugg from next_backup_internal();
    msg := msg || case when sugg.account_id is null then ' No free backup.'
                       else ' Suggested backup: ' || sugg.label || ' (' || sugg.reason || ').' end;
  end if;
  perform enqueue_alert(akey, msg);
end $$;

revoke execute on function public.next_backup_internal(), public.next_backup(), public.process_limits(uuid, uuid, jsonb),
  public.record_limit(accounts, uuid, text, text, text, timestamptz) from public, anon, authenticated;
grant execute on function public.next_backup() to authenticated;
