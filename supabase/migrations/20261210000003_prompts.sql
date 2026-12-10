-- Prompts: Joe sends a prompt to a stopped session; the PC reopens it with that prompt and sends back
-- the final answer of the turn. A prompt is a switch_requests row with kind 'prompt' whose target is
-- the session's own account; it reuses next_switch polling, switch_result, the alerts and expiry.
-- Prompt and answer text are kept 7 days (purge_prompt_text).

alter table public.switch_requests
  add column kind text not null default 'switch' check (kind in ('switch', 'prompt')),
  add column prompt text,
  add column answer text,
  add column answered_at timestamptz;

alter table public.switch_requests drop constraint switch_requests_status_check;
alter table public.switch_requests add constraint switch_requests_status_check check (status in ('pending', 'picked_up',
  'started', 'needs_sign_in', 'done', 'failed', 'wrong_account', 'expired', 'cancelled', 'answered'));

-- A switch has a mode; a prompt has none.
alter table public.switch_requests drop constraint switch_requests_mode_check;
alter table public.switch_requests add constraint switch_requests_mode_check check (
  case kind when 'switch' then coalesce(mode in ('auto', 'developer'), false) else mode is null end);

-- Only switches reserve their target account: a prompt stays on the session's own account.
create or replace function public.switch_unavailable_reason(p_account uuid, p_device uuid)
returns text language sql stable security definer set search_path = public as $$
  select coalesce(
    (select 'at limit until ' || to_char(u at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"')
       from account_blocked_until(p_account) u where u is not null),
    (select 'in use on ' || d.name from accounts a join devices d on d.id = a.current_device_id
      where a.id = p_account and a.state = 'in_use' and a.current_device_id <> p_device),
    (select 'being switched to ' || d.name from switch_requests r join devices d on d.id = r.device_id
      where r.to_account = p_account and r.device_id <> p_device and r.kind = 'switch'
        and r.status in ('pending', 'picked_up', 'started', 'needs_sign_in')
      order by r.created_at limit 1)
  )
$$;

-- One prompt row per session; the sessions may be on different PCs. All or nothing.
create or replace function public.request_prompt(p_sessions bigint[], p_text text) returns bigint[]
language plpgsql security definer set search_path = public as $$
declare
  s sessions;
  dev devices;
  v_text text;
  v_idle numeric;
  v_id bigint;
  v_ids bigint[] := '{}';
begin
  if not is_admin() then raise exception 'forbidden' using errcode = '42501'; end if;

  v_text := regexp_replace(p_text, '^\s+|\s+$', '', 'g');
  if v_text is null or char_length(v_text) not between 1 and 2000 then
    raise exception 'bad prompt' using errcode = '22023';
  end if;

  if (select count(*) from sessions where id = any(p_sessions)) = 0 then
    raise exception 'session not found' using errcode = '22023';
  end if;

  v_idle := coalesce((select idle_alert_hours from settings where id = 1), 3);
  for s in select * from sessions where id = any(p_sessions) order by id loop
    dev := null;
    select d.* into dev from devices d where d.id = s.device_id;
    if dev.id is null or dev.revoked_at is not null or not version_at_least(dev.reporter_version, '1.2.0') then
      raise exception 'device not prompt-capable' using errcode = '22023';
    end if;
    -- Same rules as request_switch: working with no last_working_at counts as fresh.
    if s.state = 'ended'
       or (s.state = 'working' and (s.last_working_at is null
                                    or s.last_working_at > now() - make_interval(secs => 2 * v_idle * 3600))) then
      raise exception 'session busy or ended' using errcode = '22023';
    end if;
    if exists (select 1 from sessions o
                where o.device_id = s.device_id and o.session_id = s.session_id
                  and o.account_id is distinct from s.account_id and o.last_seen_at > s.last_seen_at) then
      raise exception 'session moved to another account' using errcode = '22023';
    end if;
    if exists (select 1 from switch_requests r
                where r.device_id = dev.id and r.session_id = s.session_id
                  and r.status in ('pending', 'picked_up', 'started', 'needs_sign_in')) then
      raise exception 'switch already in progress' using errcode = '22023';
    end if;
    if account_blocked(s.account_id) then
      raise exception 'account at limit' using errcode = '22023';
    end if;

    insert into switch_requests (device_id, session_row, session_id, from_account, to_account, mode, kind, prompt, created_by)
    values (dev.id, s.id, s.session_id, s.account_id, s.account_id, null, 'prompt', v_text, auth.uid())
    returning id into v_id;
    v_ids := v_ids || v_id;
  end loop;
  return v_ids;
end $$;

-- Queues the Telegram alert for a request's current status. Switches: key switch:<id>:<status>.
-- Prompts: key prompt:<id>:<status>, only answered / failed / expired, never the prompt or answer text.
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

  if r.kind = 'prompt' then
    msg := case r.status
      when 'answered' then E'\U0001F4AC ' || v_device || ': "' || v_title || '" answered'
      when 'failed' then E'⚠️ ' || v_device || ': prompt to "' || v_title || '" failed (' || r.reason || ')'
      when 'expired' then E'⌛ ' || v_device || ': prompt to "' || v_title || '" expired'
    end;
    if msg is not null then
      perform enqueue_alert('prompt:' || r.id || ':' || r.status, msg);
    end if;
    return;
  end if;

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

-- As before, plus "kind" on every request and "prompt" on prompts.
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
           'id', u.id, 'kind', u.kind, 'session_id', u.session_id, 'mode', u.mode, 'email', a.email, 'label', a.label,
           'title', coalesce(nullif(s.title, ''), nullif(s.project, ''), left(u.session_id, 8)))
           || case when u.kind = 'prompt' then jsonb_build_object('prompt', u.prompt) else '{}'::jsonb end
         order by u.created_at, u.id), '[]')
    into v_requests
    from upd u join accounts a on a.id = u.to_account
    left join sessions s on s.id = u.session_row;

  return jsonb_build_object(
    'requests', v_requests,
    'logins_due', dev.logins_reported_at is null or dev.logins_reported_at < now() - interval '60 minutes');
end $$;

-- Switches: picked_up -> started | needs_sign_in | failed, needs_sign_in -> started.
-- Prompts: picked_up -> started | failed; not_signed_in is a prompt-only reason.
create or replace function public.switch_result(p_token text, p_id bigint, p_status text, p_reason text) returns text
language plpgsql security definer set search_path = public as $$
declare
  dev devices;
  v_kind text;
  v_id bigint;
begin
  dev := device_from_token(p_token);
  if dev.id is null then return 'bad_token'; end if;
  if device_rpc_limited(dev.id) then return 'rate_limited'; end if;

  if p_id is null or p_status is null or p_status not in ('started', 'needs_sign_in', 'failed') then
    return 'bad_payload';
  end if;
  if p_status = 'failed' then
    if p_reason is null or p_reason not in ('no_transcript', 'no_cwd', 'launch_error', 'bad_request', 'not_signed_in') then
      return 'bad_payload';
    end if;
  elsif p_reason is not null then
    return 'bad_payload';
  end if;

  select kind into v_kind from switch_requests where id = p_id and device_id = dev.id;
  if (v_kind = 'switch' and p_reason = 'not_signed_in')
     or (v_kind = 'prompt' and p_status = 'needs_sign_in') then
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

-- The PC sends the final answer of the prompted turn. Shares the 60 per hour result budget.
create or replace function public.prompt_answer(p_token text, p_id bigint, p_answer text) returns text
language plpgsql security definer set search_path = public as $$
declare
  dev devices;
  v_answer text;
  v_id bigint;
begin
  dev := device_from_token(p_token);
  if dev.id is null then return 'bad_token'; end if;
  if device_rpc_limited(dev.id) then return 'rate_limited'; end if;
  if p_id is null then return 'bad_payload'; end if;

  v_answer := case
    when coalesce(regexp_replace(p_answer, '^\s+|\s+$', '', 'g'), '') = '' then '(no text answer)'
    when char_length(p_answer) > 8000 then left(p_answer, 8000) || E'\n(cut)'
    else p_answer
  end;

  update switch_requests set status = 'answered', answer = v_answer, answered_at = now(), updated_at = now()
   where id = p_id and device_id = dev.id and kind = 'prompt' and status in ('picked_up', 'started')
  returning id into v_id;
  if v_id is null then return 'not_found'; end if;

  perform switch_alert(v_id);
  return 'ok';
end $$;

-- Switches only: a prompt stays on the same account, so a report never completes it (it ends answered).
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
       where device_id = NEW.device_id and session_id = NEW.session_id and kind = 'switch'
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

-- Switches: pending / picked_up after 10 minutes, started / needs_sign_in after 2 hours.
-- Prompts: pending after 10 minutes, picked_up / started (waiting for the answer) after 2 hours.
create or replace function public.expire_switches(p_now timestamptz default now()) returns void
language plpgsql security definer set search_path = public as $$
declare
  v_id bigint;
begin
  for v_id in
    update switch_requests set status = 'expired', updated_at = p_now
     where (status = 'pending' and created_at < p_now - interval '10 minutes')
        or (kind = 'switch' and status = 'picked_up' and picked_up_at < p_now - interval '10 minutes')
        or (kind = 'switch' and status in ('started', 'needs_sign_in') and updated_at < p_now - interval '2 hours')
        or (kind = 'prompt' and status in ('picked_up', 'started') and updated_at < p_now - interval '2 hours')
    returning id
  loop
    perform switch_alert(v_id);
  end loop;
end $$;

-- As before, but an open prompt (pending, picked_up or started) on the session never locks it: the
-- switch replaces it (the prompt is cancelled). Open switches past pending still refuse.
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
                where r.device_id = dev.id and r.session_id = s.session_id and r.kind = 'switch'
                  and r.status in ('picked_up', 'started', 'needs_sign_in')) then
      raise exception 'switch already in progress' using errcode = '22023';
    end if;

    update switch_requests set status = 'cancelled', updated_at = now()
     where device_id = dev.id and session_id = s.session_id
       and (status = 'pending' or (kind = 'prompt' and status in ('picked_up', 'started')));

    insert into switch_requests (device_id, session_row, session_id, from_account, to_account, mode, created_by)
    values (dev.id, s.id, s.session_id, s.account_id, p_account, p_mode, auth.uid())
    returning id into v_id;
    v_ids := v_ids || v_id;
  end loop;
  return v_ids;
end $$;

-- Switches: pending only. Prompts: pending, picked_up or started (a late answer then gets not_found).
create or replace function public.cancel_switch(p_id bigint) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'forbidden' using errcode = '42501'; end if;
  update switch_requests set status = 'cancelled', updated_at = now()
   where id = p_id
     and (status = 'pending' or (kind = 'prompt' and status in ('picked_up', 'started')));
end $$;

-- Prompt and answer text are kept 7 days; the rows stay.
create or replace function public.purge_prompt_text(p_now timestamptz default now()) returns void
language sql security definer set search_path = public as $$
  update switch_requests set prompt = null, answer = null
   where kind = 'prompt' and created_at < p_now - interval '7 days'
     and (prompt is not null or answer is not null);
$$;

revoke execute on function public.request_prompt(bigint[], text) from public, anon;
grant execute on function public.request_prompt(bigint[], text) to authenticated;
revoke execute on function public.prompt_answer(text, bigint, text) from public;
grant execute on function public.prompt_answer(text, bigint, text) to anon, authenticated;
revoke execute on function public.purge_prompt_text(timestamptz) from public, anon, authenticated;

select cron.schedule('prompt-purge', '0 * * * *', 'select purge_prompt_text()');
