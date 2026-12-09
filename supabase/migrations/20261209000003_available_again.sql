-- "Available again" alerts: when an account's limit has reset (and no other window
-- still blocks it) queue one Telegram alert.

alter table public.limit_events add column resolved_at timestamptz;

-- Events that exist at deploy must not all fire at once.
update public.limit_events set resolved_at = now() where resolved_at is null;

create or replace function public.notify_available_again(p_now timestamptz default now())
returns void language plpgsql security definer set search_path = public as $$
declare
  acc record;
  newest record;
  clear_ids bigint[];
begin
  -- Events without a known reset time (unknown window, or null resets_at) older than
  -- 7 days: resolve silently.
  update limit_events set resolved_at = p_now
   where resolved_at is null and (win = 'unknown' or resets_at is null)
     and at < p_now - interval '7 days';

  for acc in select distinct account_id from limit_events where resolved_at is null loop
    -- Blocked while an unresolved event still has a reset in the future (status may be stale).
    if exists (
      select 1 from limit_events b
       where b.account_id = acc.account_id and b.resolved_at is null
         and b.win <> 'unknown' and b.resets_at > p_now
    ) then
      continue;
    end if;

    -- Blocked while a window is at 100% with a reset still in the future.
    if exists (
      select 1 from account_status s
       where s.account_id = acc.account_id
         and ((s.five_hour_pct >= 100 and s.five_hour_resets_at > p_now)
           or (s.seven_day_pct >= 100 and s.seven_day_resets_at > p_now))
    ) then
      continue;
    end if;

    select array_agg(e.id) into clear_ids
      from limit_events e
      left join account_status s on s.account_id = e.account_id
     where e.account_id = acc.account_id and e.resolved_at is null
       and ((e.resets_at <= p_now)
         or (e.resets_at is null and s.reported_at > e.at
             and coalesce(s.five_hour_pct, 0) < 100 and coalesce(s.seven_day_pct, 0) < 100));
    if clear_ids is null then continue; end if;

    select e.id, e.win, a.label into newest
      from limit_events e join accounts a on a.id = e.account_id
     where e.id = any(clear_ids)
     order by e.at desc, e.id desc limit 1;

    update limit_events set resolved_at = p_now where id = any(clear_ids);
    perform enqueue_alert('available:' || newest.id,
      E'\u2705 ' || newest.label || ' is available again (' ||
      case newest.win when 'five_hour' then '5-hour limit reset'
                      when 'seven_day' then 'weekly limit reset'
                      else 'limit reset' end || ')');
  end loop;
end $$;

revoke execute on function public.notify_available_again(timestamptz) from public, anon, authenticated;

-- Two jobs, so a failing alert run can never stop the activity prune (and vice versa).
select cron.schedule('available-again', '*/5 * * * *', 'select notify_available_again()');
select cron.schedule('prune-activity', '7 * * * *', 'select prune_activity()');
