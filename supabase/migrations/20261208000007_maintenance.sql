-- Task 7: scheduled maintenance, weekly summary, DB size helper.

-- Numeric major.minor.patch comparison; null or non-numeric parts count as 0.
create or replace function public.semver_lt(a text, b text) returns boolean
language sql immutable set search_path = public as $$
  select (
    coalesce(substring(split_part(coalesce(a, ''), '.', 1) from '^\d+')::bigint, 0),
    coalesce(substring(split_part(coalesce(a, ''), '.', 2) from '^\d+')::bigint, 0),
    coalesce(substring(split_part(coalesce(a, ''), '.', 3) from '^\d+')::bigint, 0)
  ) < (
    coalesce(substring(split_part(coalesce(b, ''), '.', 1) from '^\d+')::bigint, 0),
    coalesce(substring(split_part(coalesce(b, ''), '.', 2) from '^\d+')::bigint, 0),
    coalesce(substring(split_part(coalesce(b, ''), '.', 3) from '^\d+')::bigint, 0)
  )
$$;

create or replace function public.weekly_summary(p_from timestamptz, p_to timestamptz) returns text
language plpgsql security definer set search_path = public as $$
declare
  v_out text;
  v_tz text;
  v_dev text;
  v_k int;
  r record;
begin
  select summary_tz into v_tz from settings where id = 1;
  begin
    perform now() at time zone v_tz;
  exception when invalid_parameter_value then
    v_tz := 'UTC';
  end;
  v_out := E'\U0001F4CA Weekly Claude usage ' || to_char(p_from at time zone v_tz, 'YYYY-MM-DD')
    || E'\u2013' || to_char(p_to at time zone v_tz, 'YYYY-MM-DD');

  for r in
    select a.label, a.kind,
      (select round(coalesce(sum(extract(epoch from
          least(coalesce(s.ended_at, s.last_seen_at), p_to) - greatest(s.started_at, p_from))), 0) / 3600.0, 1)
         from sessions s
        where s.account_id = a.id and s.started_at < p_to and coalesce(s.ended_at, s.last_seen_at) > p_from) as hours,
      (select coalesce(sum(s.input_tokens + s.output_tokens), 0)
         from sessions s where s.account_id = a.id and s.started_at >= p_from and s.started_at < p_to) as tokens,
      (select s.project from sessions s
        where s.account_id = a.id and s.started_at >= p_from and s.started_at < p_to and s.project is not null
        group by s.project order by sum(s.input_tokens + s.output_tokens) desc, s.project limit 1) as top_project,
      (select count(*) from limit_events e where e.account_id = a.id and e.at >= p_from and e.at < p_to) as hits
    from accounts a
    where exists (select 1 from sessions s
                   where s.account_id = a.id and s.started_at < p_to and coalesce(s.ended_at, s.last_seen_at) > p_from)
       or exists (select 1 from limit_events e where e.account_id = a.id and e.at >= p_from and e.at < p_to)
    order by (a.kind = 'main') desc, a.label
  loop
    v_out := v_out || E'\n' || r.label || ' (' || r.kind || '): ' || r.hours || 'h active · ' || r.tokens
      || ' tokens · top: ' || coalesce(r.top_project, '-') || ' · limit hits: ' || r.hits;
  end loop;

  select d.name, count(*) into v_dev, v_k
    from limit_events e join devices d on d.id = e.device_id
   where e.at >= p_from and e.at < p_to
   group by d.name order by count(*) desc, d.name limit 1;
  if v_dev is not null then
    v_out := v_out || E'\nRan out most: ' || v_dev || ' (' || v_k || ' times)';
  end if;
  return v_out;
end $$;

create or replace function public.run_maintenance(p_now timestamptz default now()) returns void
language plpgsql security definer set search_path = public as $$
declare
  st settings;
  r record;
  v_local timestamp;
begin
  select * into st from settings where id = 1;

  -- Timeout: in_use accounts whose latest session went quiet.
  for r in
    select a.id, a.current_device_id, a.current_project
      from accounts a
     where a.state = 'in_use'
       and coalesce((select max(s.last_seen_at) from sessions s where s.account_id = a.id), a.state_since)
           < p_now - make_interval(secs => st.timeout_hours * 3600)
  loop
    update accounts set state = 'possibly_free', state_since = p_now where id = r.id;
    insert into assignment_log (account_id, device_id, project, event, reason, at)
      values (r.id, r.current_device_id, r.current_project, 'unassigned', 'timeout', p_now);
  end loop;

  -- Idle backups.
  for r in
    select a.id, a.label, a.state_since, d.name as device,
           p_now - coalesce(ls.last_working_at, ls.started_at) as idle_for
      from accounts a
      join lateral (select s.* from sessions s where s.account_id = a.id
                     order by s.last_seen_at desc, s.id desc limit 1) ls on true
      left join devices d on d.id = a.current_device_id
     where a.state = 'in_use' and a.kind = 'backup' and ls.state <> 'working'
       and coalesce(ls.last_working_at, ls.started_at) < p_now - make_interval(secs => st.idle_alert_hours * 3600)
  loop
    perform enqueue_alert('idle:' || r.id || ':' || extract(epoch from r.state_since)::bigint,
      E'\U0001F4A4 ' || r.label || ' has been idle on ' || coalesce(r.device, 'unknown device') || ' for '
        || round(extract(epoch from r.idle_for) / 3600)::int || 'h while assigned.');
  end loop;

  -- Outdated reporters.
  for r in
    select name, reporter_version from devices
     where revoked_at is null and reporter_version is not null
       and semver_lt(reporter_version, st.min_reporter_version)
  loop
    perform enqueue_alert('outdated:' || r.name || ':' || r.reporter_version,
      E'\u2B06\uFE0F Reporter on ' || r.name || ' is outdated (' || r.reporter_version || '). Please reinstall.');
  end loop;

  -- Quiet devices.
  for r in
    select name, last_seen_at from devices
     where revoked_at is null and last_seen_at < p_now - make_interval(days => st.quiet_device_days)
  loop
    perform enqueue_alert('quiet:' || r.name || ':' || to_char(r.last_seen_at at time zone 'UTC', 'YYYY-MM-DD'),
      E'\U0001F507 Device ' || r.name || ' has not reported since ' || to_char(r.last_seen_at at time zone 'UTC', 'YYYY-MM-DD') || '.');
  end loop;

  -- Retention (assignment_log is kept).
  delete from sessions where last_seen_at < p_now - make_interval(days => st.retention_days);
  delete from limit_samples where at < p_now - make_interval(days => st.retention_days);
  delete from limit_events where at < p_now - make_interval(days => st.retention_days);
  delete from alerts where sent_at is not null and sent_at < p_now - interval '30 days';

  -- Weekly summary.
  -- An invalid summary_tz must only skip the summary, not roll back the rest.
  begin
    v_local := p_now at time zone st.summary_tz;
    if extract(dow from v_local)::int = st.summary_dow
       and extract(hour from v_local)::int = st.summary_hour
       and (st.last_summary_at is null or st.last_summary_at < p_now - interval '6 days') then
      perform enqueue_alert('summary:' || to_char(v_local, 'YYYY-MM-DD'),
        weekly_summary(p_now - interval '7 days', p_now));
      update settings set last_summary_at = p_now where id = 1;
    end if;
  exception when invalid_parameter_value then
    raise warning 'weekly summary skipped: %', sqlerrm;
  end;
end $$;

create or replace function public.db_usage() returns table(bytes bigint, limit_bytes bigint)
language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then
    raise exception 'admin only' using errcode = '42501';
  end if;
  return query select pg_database_size(current_database()), 524288000::bigint;
end $$;

revoke execute on function public.run_maintenance(timestamptz), public.weekly_summary(timestamptz, timestamptz)
  from public, anon, authenticated;
revoke execute on function public.db_usage() from public, anon;
grant execute on function public.db_usage() to authenticated;

select cron.schedule('maintenance', '*/5 * * * *', 'select run_maintenance()');
