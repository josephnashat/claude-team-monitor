-- Final review fixes. Migrations 01-07 are applied; everything here is create or replace.

-- Valid time zone name or 'UTC' (null or unknown names never throw).
create or replace function public.safe_tz(p_tz text) returns text
language plpgsql stable set search_path = public as $$
begin
  if p_tz is null then return 'UTC'; end if;
  perform now() at time zone p_tz;
  return p_tz;
exception when invalid_parameter_value then
  return 'UTC';
end $$;

-- Version parts are capped at 9 digits so huge numbers cannot overflow bigint.
create or replace function public.semver_lt(a text, b text) returns boolean
language sql immutable set search_path = public as $$
  select (
    coalesce(substring(split_part(coalesce(a, ''), '.', 1) from '^\d{1,9}')::bigint, 0),
    coalesce(substring(split_part(coalesce(a, ''), '.', 2) from '^\d{1,9}')::bigint, 0),
    coalesce(substring(split_part(coalesce(a, ''), '.', 3) from '^\d{1,9}')::bigint, 0)
  ) < (
    coalesce(substring(split_part(coalesce(b, ''), '.', 1) from '^\d{1,9}')::bigint, 0),
    coalesce(substring(split_part(coalesce(b, ''), '.', 2) from '^\d{1,9}')::bigint, 0),
    coalesce(substring(split_part(coalesce(b, ''), '.', 3) from '^\d{1,9}')::bigint, 0)
  )
$$;

-- report(): session_end with no account (e.g. after /logout cleared it) resolves the account
-- from this device's session; session_end never raises the unidentified alert; the no-limits
-- warning counts only status reports from sessions that have started working.
create or replace function public.report(p_token text, p_payload jsonb) returns text
language plpgsql security definer set search_path = public, extensions as $$
declare
  dev devices;
  acct accounts;
  sess sessions;
  ev text;
  reason text;
  lim jsonb;
  fh jsonb;
  sd jsonb;
  v_state text;
  v_ip text;
  v_hdr text;
  has_limits boolean;
  is_status boolean;
begin
  dev := device_from_token(p_token);
  if dev.id is null then return 'bad_token'; end if;

  -- Rate limit: 60 per rolling minute per device (row lock serializes concurrent calls).
  update devices set
    rl_window_start = case when rl_window_start is null or now() - rl_window_start >= interval '1 minute' then now() else rl_window_start end,
    rl_count = case when rl_window_start is null or now() - rl_window_start >= interval '1 minute' then 1 else rl_count + 1 end
  where id = dev.id
  returning * into dev;
  if dev.rl_count > 60 then return 'rate_limited'; end if;

  if not report_payload_valid(p_payload) then return 'bad_payload'; end if;

  ev := p_payload->>'event';
  reason := p_payload->>'reason';
  is_status := ev = 'status';

  update devices set last_seen_at = now(), reporter_version = left(p_payload->>'v', 500)
  where id = dev.id;

  if jsonb_typeof(p_payload->'account') = 'object' then
    select * into acct from accounts where email = (p_payload->'account'->>'email')::citext;
  elsif ev = 'session_end' then
    select a.* into acct
      from sessions s join accounts a on a.id = s.account_id
     where s.session_id = p_payload->'session'->>'id' and s.device_id = dev.id
     order by s.last_seen_at desc, s.id desc
     limit 1;
  end if;
  if acct.id is null then
    if ev = 'session_end' then return 'ignored_unknown_account'; end if;
    update devices set warn_unidentified_at = now() where id = dev.id;
    perform enqueue_alert('unidentified:' || dev.id || ':' || current_date,
      'Unidentified Claude account on device ' || dev.name || '. Check the reporter on that PC.');
    return 'ignored_unknown_account';
  end if;

  if acct.account_uuid is null and nullif(p_payload->'account'->>'uuid', '') is not null then
    update accounts set account_uuid = p_payload->'account'->>'uuid' where id = acct.id;
  end if;

  v_hdr := nullif(current_setting('request.headers', true), '');
  if v_hdr is not null then
    v_ip := nullif(btrim(split_part(v_hdr::json->>'x-forwarded-for', ',', 1)), '');
  end if;

  sd := p_payload->'session';
  fh := p_payload->'device';
  v_state := case
    when ev in ('session_start','stop') then 'idle'
    when ev = 'prompt' then 'working'
    when ev = 'stop_failure' and reason = 'rate_limit' then 'limited'
    when ev = 'session_end' then 'ended'
    else null end;  -- status: keep existing, idle on insert

  insert into sessions as s (session_id, account_id, device_id, title, cwd, project, branch, computer, win_user,
      local_ip, public_ip, model, cc_version, state, last_seen_at, last_working_at, ended_at, end_reason,
      input_tokens, output_tokens, cost_usd, status_reports)
  values (sd->>'id', acct.id, dev.id, sd->>'title', sd->>'cwd', sd->>'project', sd->>'branch',
      fh->>'computer', fh->>'user', fh->>'local_ip', v_ip, sd->>'model', sd->>'cc_version',
      coalesce(v_state, 'idle'), now(),
      case when ev = 'prompt' then now() end,
      case when ev = 'session_end' then now() end,
      case when ev = 'session_end' then reason end,
      coalesce((p_payload->'usage'->>'input_tokens')::bigint, 0),
      coalesce((p_payload->'usage'->>'output_tokens')::bigint, 0),
      coalesce((p_payload->'usage'->>'cost_usd')::numeric, 0),
      0)  -- a new session has never worked, so its status reports do not count yet
  on conflict (session_id, account_id) do update set
    device_id = excluded.device_id,
    title = coalesce(excluded.title, s.title),
    cwd = coalesce(excluded.cwd, s.cwd),
    project = coalesce(excluded.project, s.project),
    branch = coalesce(excluded.branch, s.branch),
    computer = coalesce(excluded.computer, s.computer),
    win_user = coalesce(excluded.win_user, s.win_user),
    local_ip = coalesce(excluded.local_ip, s.local_ip),
    public_ip = coalesce(excluded.public_ip, s.public_ip),
    model = coalesce(excluded.model, s.model),
    cc_version = coalesce(excluded.cc_version, s.cc_version),
    state = coalesce(v_state, s.state),
    last_seen_at = now(),
    last_working_at = case when ev = 'prompt' then now() else s.last_working_at end,
    ended_at = case when ev = 'session_end' then now() else s.ended_at end,
    end_reason = case when ev = 'session_end' then reason else s.end_reason end,
    input_tokens = case when p_payload->'usage' ? 'input_tokens' then excluded.input_tokens else s.input_tokens end,
    output_tokens = case when p_payload->'usage' ? 'output_tokens' then excluded.output_tokens else s.output_tokens end,
    cost_usd = case when p_payload->'usage' ? 'cost_usd' then excluded.cost_usd else s.cost_usd end,
    status_reports = s.status_reports + case when is_status and s.last_working_at is not null then 1 else 0 end
  returning * into sess;

  lim := p_payload->'limits';
  has_limits := jsonb_typeof(lim) = 'object'
    and (jsonb_typeof(lim->'five_hour') = 'object' or jsonb_typeof(lim->'seven_day') = 'object');
  if has_limits then
    insert into account_status as a (account_id, five_hour_pct, five_hour_resets_at, seven_day_pct, seven_day_resets_at, device_id, reported_at)
    values (acct.id,
      (lim->'five_hour'->>'pct')::numeric, to_timestamp((lim->'five_hour'->>'resets_at')::double precision),
      (lim->'seven_day'->>'pct')::numeric, to_timestamp((lim->'seven_day'->>'resets_at')::double precision),
      dev.id, now())
    on conflict (account_id) do update set
      five_hour_pct = case when jsonb_typeof(lim->'five_hour') = 'object' then excluded.five_hour_pct else a.five_hour_pct end,
      five_hour_resets_at = case when jsonb_typeof(lim->'five_hour') = 'object' then excluded.five_hour_resets_at else a.five_hour_resets_at end,
      seven_day_pct = case when jsonb_typeof(lim->'seven_day') = 'object' then excluded.seven_day_pct else a.seven_day_pct end,
      seven_day_resets_at = case when jsonb_typeof(lim->'seven_day') = 'object' then excluded.seven_day_resets_at else a.seven_day_resets_at end,
      device_id = dev.id, reported_at = now();

    if not exists (select 1 from limit_samples where account_id = acct.id and at > now() - interval '5 minutes') then
      insert into limit_samples (account_id, at, five_hour_pct, seven_day_pct)
      select acct.id, now(), five_hour_pct, seven_day_pct from account_status where account_id = acct.id
      on conflict do nothing;
    end if;
    update devices set warn_no_limits = false where id = dev.id and warn_no_limits;
  elsif is_status and sess.status_reports >= 3 then
    update devices set warn_no_limits = true where id = dev.id;
  end if;

  perform apply_assignment(acct.id, dev.id, sess, ev, reason);
  perform process_limits(acct.id, dev.id, p_payload);
  return 'ok';
end $$;

-- apply_assignment(): logout frees only when this device holds the account; a freed
-- account loses its device and project.
create or replace function public.apply_assignment(p_account uuid, p_device uuid, p_session sessions, p_event text, p_reason text)
returns void language plpgsql security definer set search_path = public as $$
declare
  prev_id uuid;
  prev_project text;
  acct accounts;
  other_name text;
begin
  -- 1. Another account was current on this device: free it if it is still held here.
  select current_account_id into prev_id from devices where id = p_device;
  if prev_id is not null and prev_id <> p_account then
    select current_project into prev_project from accounts where id = prev_id and current_device_id = p_device;
    update accounts set state = 'free', current_device_id = null, current_project = null, state_since = now()
    where id = prev_id and current_device_id = p_device;
    if found then
      insert into assignment_log (account_id, device_id, project, event, reason)
      values (prev_id, p_device, prev_project, 'unassigned', 'other_account');
    end if;
  end if;

  -- 2.
  update devices set current_account_id = p_account where id = p_device;

  select * into acct from accounts where id = p_account;

  -- 3. Logout frees the device, and the account only when this device holds it.
  if p_event = 'session_end' and p_reason = 'logout' then
    if acct.current_device_id = p_device then
      update accounts set state = 'free', current_device_id = null, current_project = null, state_since = now()
      where id = p_account;
      insert into assignment_log (account_id, device_id, project, event, reason)
      values (p_account, p_device, acct.current_project, 'unassigned', 'logout');
    end if;
    update devices set current_account_id = null where id = p_device;
    return;
  end if;

  if acct.state is distinct from 'in_use' or acct.current_device_id is distinct from p_device then
    -- 4. Newly in use on this device.
    update accounts set state = 'in_use', current_device_id = p_device,
      current_project = p_session.project, state_since = now() where id = p_account;
    insert into assignment_log (account_id, device_id, project, event, reason)
    values (p_account, p_device, p_session.project, 'assigned', 'sign_in');
  elsif acct.current_project is distinct from p_session.project then
    -- 5. Same device, different project.
    update accounts set current_project = p_session.project where id = p_account;
    insert into assignment_log (account_id, device_id, project, event)
    values (p_account, p_device, p_session.project, 'project_changed');
  end if;

  -- 6. Live session of the same account on another device.
  select d.name into other_name
  from sessions s join devices d on d.id = s.device_id
  where s.account_id = p_account and s.device_id <> p_device
    and s.state <> 'ended' and s.last_seen_at > now() - interval '10 minutes'
  order by s.last_seen_at desc limit 1;
  if other_name is not null then
    perform enqueue_alert('two_devices:' || p_account || ':' || current_date,
      acct.label || ' is open on two devices: ' || (select name from devices where id = p_device) || ' and ' || other_name || '.');
  end if;
end $$;

-- next_backup_internal(): invalid settings time zone falls back to UTC.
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
                   coalesce(to_char(c.resets at time zone safe_tz((select summary_tz from settings where id = 1)), 'YYYY-MM-DD HH24:MI'), 'unknown') || ')'
         end
  from c
  order by (c.pct > 90), case when c.pct <= 90 then c.pct end, c.resets nulls last, c.label
  limit 1;
$$;

-- process_limits(): invalid settings time zone falls back to UTC.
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
  tz := safe_tz(tz);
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
        E'⚠️ ' || acct.label || ' is at ' || round(weekly_pct)::int || '% of its weekly limit (resets '
          || coalesce(to_char(rs at time zone tz, 'HH24:MI Dy'), 'unknown') || ').');
    end if;
  end if;
end $$;

-- record_limit(): a known window recorded within an hour of an 'unknown' event (the
-- StopFailure for the same hit) upgrades that event instead of counting and alerting twice.
create or replace function public.record_limit(acct accounts, p_device uuid, dev_name text, tz text, w text, rs timestamptz)
returns void language plpgsql security definer set search_path = public as $$
declare
  inserted int;
  akey text;
  msg text;
  sugg record;
  unknown_id bigint;
begin
  tz := safe_tz(tz);
  if rs is null and exists (select 1 from limit_events where account_id = acct.id and win = w and at > now() - interval '1 hour') then
    return;
  end if;

  if w <> 'unknown' and not exists (
       select 1 from limit_events where account_id = acct.id and win = w and resets_at is not distinct from rs) then
    select id into unknown_id from limit_events
     where account_id = acct.id and win = 'unknown' and at > now() - interval '1 hour'
     order by at desc, id desc limit 1;
    if unknown_id is not null then
      update limit_events set win = w, resets_at = rs where id = unknown_id;
      return;
    end if;
  end if;

  insert into limit_events (account_id, device_id, win, resets_at) values (acct.id, p_device, w, rs)
  on conflict do nothing;
  get diagnostics inserted = row_count;
  if inserted = 0 then return; end if;

  akey := 'limit:' || acct.id || ':' || w || ':' ||
          coalesce(extract(epoch from rs)::bigint, extract(epoch from date_trunc('hour', now()))::bigint);
  msg := E'⛔ ' || acct.label || ' hit ' ||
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

-- run_maintenance(): a 'working' session silent for 2 x idle_alert_hours (Esc skips the Stop
-- hook) counts as idle; pg_cron run history older than 7 days is pruned.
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
     where a.state = 'in_use' and a.kind = 'backup'
       and (ls.state <> 'working'
            or ls.last_working_at < p_now - make_interval(secs => 2 * st.idle_alert_hours * 3600))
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
      E'⬆️ Reporter on ' || r.name || ' is outdated (' || r.reporter_version || '). Please reinstall.');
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

  -- pg_cron keeps every run (two jobs, ~1700 rows a day). A failure here must not abort maintenance.
  begin
    delete from cron.job_run_details where end_time < now() - interval '7 days';
  exception when others then
    raise warning 'cron history cleanup skipped: %', sqlerrm;
  end;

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

-- demand_summary(): limit-event counts for the Demand view, grouped on the server so the
-- panel never hits the 1000-row API cap. One row per (period, kind, key); kind is
-- 'device' (device name), 'account' (label) or 'week' (Monday, YYYY-MM-DD, in p_tz).
create or replace function public.demand_summary(p_tz text default 'UTC')
returns table(days int, kind text, key text, n bigint)
language plpgsql stable security definer set search_path = public as $$
declare
  v_tz text := safe_tz(p_tz);
begin
  if not is_admin() then
    raise exception 'admin only' using errcode = '42501';
  end if;
  return query
  with p(days) as (values (30), (90)),
  ev as (
    select p.days, e.at,
           coalesce(d.name, '(unknown device)') as device,
           coalesce(a.label, '(unknown account)') as account
      from p
      join limit_events e on e.at >= now() - make_interval(days => p.days)
      left join devices d on d.id = e.device_id
      left join accounts a on a.id = e.account_id
  )
  select ev.days, 'device'::text, ev.device, count(*) from ev group by ev.days, ev.device
  union all
  select ev.days, 'account'::text, ev.account, count(*) from ev group by ev.days, ev.account
  union all
  select ev.days, 'week'::text, to_char(date_trunc('week', ev.at at time zone v_tz), 'YYYY-MM-DD'), count(*)
    from ev group by 1, 3;
end $$;

revoke execute on function public.safe_tz(text) from public, anon, authenticated;
revoke execute on function public.report(text, jsonb), public.apply_assignment(uuid, uuid, sessions, text, text),
  public.process_limits(uuid, uuid, jsonb), public.next_backup_internal(),
  public.record_limit(accounts, uuid, text, text, text, timestamptz), public.run_maintenance(timestamptz)
  from public, anon, authenticated;
grant execute on function public.report(text, jsonb) to anon;
revoke execute on function public.demand_summary(text) from public, anon;
grant execute on function public.demand_summary(text) to authenticated;
