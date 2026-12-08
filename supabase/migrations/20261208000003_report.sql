-- Count of status reports per session (drives the "no limits" warning).
alter table public.sessions add column status_reports int not null default 0;

create or replace function public.enqueue_alert(p_key text, p_message text) returns void
language sql security definer set search_path = public as $$
  insert into alerts (key, message) values (p_key, p_message) on conflict (key) do nothing;
$$;

-- Stubs; later tasks replace the bodies with create or replace.
create or replace function public.apply_assignment(p_account uuid, p_device uuid, p_session sessions, p_event text, p_reason text)
returns void language plpgsql security definer set search_path = public as $$
begin
  null;
end $$;

create or replace function public.process_limits(p_account uuid, p_device uuid, p_payload jsonb)
returns void language plpgsql security definer set search_path = public as $$
begin
  null;
end $$;

-- Returns true only for a well-formed payload. Never raises.
create or replace function public.report_payload_valid(p jsonb) returns boolean
language plpgsql immutable set search_path = public as $$
declare
  w text;
  v jsonb;
  k text;
begin
  if jsonb_typeof(p) <> 'object' then return false; end if;
  if (p->>'event') is null or (p->>'event') not in
     ('status','session_start','prompt','stop','stop_failure','session_end') then return false; end if;
  if jsonb_typeof(p->'session') <> 'object' or coalesce(p->'session'->>'id', '') = '' then return false; end if;
  if p ? 'account' and jsonb_typeof(p->'account') not in ('object','null') then return false; end if;
  foreach k in array array['v','reason'] loop
    if p ? k and jsonb_typeof(p->k) not in ('string','null') then return false; end if;
    if length(p->>k) > 500 then return false; end if;
  end loop;
  foreach k in array array['account','session','device'] loop
    if jsonb_typeof(p->k) = 'object' then
      for v in select value from jsonb_each(p->k) loop
        if jsonb_typeof(v) not in ('string','null') or length(v #>> '{}') > 500 then return false; end if;
      end loop;
    end if;
  end loop;
  if jsonb_typeof(p->'usage') = 'object' then
    perform (p->'usage'->>'input_tokens')::bigint, (p->'usage'->>'output_tokens')::bigint, (p->'usage'->>'cost_usd')::numeric;
  elsif p ? 'usage' and jsonb_typeof(p->'usage') <> 'null' then return false;
  end if;
  if p ? 'limits' and jsonb_typeof(p->'limits') <> 'null' then
    if jsonb_typeof(p->'limits') <> 'object' then return false; end if;
    foreach w in array array['five_hour','seven_day'] loop
      if p->'limits' ? w and jsonb_typeof(p->'limits'->w) <> 'null' then
        if jsonb_typeof(p->'limits'->w) <> 'object' then return false; end if;
        if jsonb_typeof(p->'limits'->w->'pct') is distinct from 'number'
           or (p->'limits'->w->>'pct')::numeric not between 0 and 100 then return false; end if;
        if p->'limits'->w ? 'resets_at' and jsonb_typeof(p->'limits'->w->'resets_at') <> 'null' then
          if jsonb_typeof(p->'limits'->w->'resets_at') <> 'number' then return false; end if;
          perform to_timestamp((p->'limits'->w->>'resets_at')::double precision);
        end if;
      end if;
    end loop;
  end if;
  return true;
exception when others then
  return false;
end $$;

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
  end if;
  if acct.id is null then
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
      case when is_status then 1 else 0 end)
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
    status_reports = s.status_reports + case when is_status then 1 else 0 end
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

revoke execute on function public.enqueue_alert(text, text), public.apply_assignment(uuid, uuid, sessions, text, text),
  public.process_limits(uuid, uuid, jsonb), public.report_payload_valid(jsonb), public.report(text, jsonb) from public, anon, authenticated;
grant execute on function public.report(text, jsonb) to anon;
