-- Developer messages: Joe sends a task, a switch-account note or a plain note to a PC; the person
-- answers in a small window. Replaces auto switch and prompts, which are turned off here.
-- Text and replies are never sent to Telegram except the reply text itself, and are deleted after 7 days.
create table public.messages (
  id bigserial primary key,
  device_id uuid not null references public.devices on delete cascade,
  account_id uuid references public.accounts on delete set null,
  session_id text,
  kind text not null check (kind in ('task', 'switch', 'note')),
  text text not null,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  seen_at timestamptz,
  replied_at timestamptz,
  reply text,
  done_at timestamptz,
  cancelled_at timestamptz,
  expired_at timestamptz
);
create index messages_device_created_idx on public.messages (device_id, created_at);
alter table public.messages enable row level security;
create policy messages_admin_select on public.messages for select to authenticated using (is_admin());

-- Joe sends a message to one PC.
create or replace function public.send_message(p_device uuid, p_kind text, p_text text,
  p_account uuid default null, p_session text default null) returns bigint
language plpgsql security definer set search_path = public as $$
declare
  dev devices;
  v_text text;
  v_id bigint;
begin
  if not is_admin() then raise exception 'forbidden' using errcode = '42501'; end if;

  -- Lock the device row so two sends cannot both pass the open-message limit.
  select * into dev from devices where id = p_device for update;
  if dev.id is null then raise exception 'device not found' using errcode = '22023'; end if;
  if dev.revoked_at is not null then raise exception 'device revoked' using errcode = '22023'; end if;
  if not version_at_least(dev.reporter_version, '1.3.0') then
    raise exception 'update the reporter on this PC first' using errcode = '22023';
  end if;

  if p_kind is null or p_kind not in ('task', 'switch', 'note') then
    raise exception 'bad kind' using errcode = '22023';
  end if;
  v_text := regexp_replace(p_text, '^\s+|\s+$', '', 'g');
  if v_text is null or char_length(v_text) not between 1 and 1000 then
    raise exception 'message text must be 1 to 1000 characters' using errcode = '22023';
  end if;
  if p_kind = 'switch' and (p_account is null or p_session is null) then
    raise exception 'switch messages need an account and a session' using errcode = '22023';
  end if;
  if p_session is not null
     and p_session !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
    raise exception 'bad session id' using errcode = '22023';
  end if;

  if (select count(*) from messages
       where device_id = dev.id and cancelled_at is null and expired_at is null
         and done_at is null and replied_at is null) >= 10 then
    raise exception 'too many open messages on this PC' using errcode = '22023';
  end if;

  insert into messages (device_id, account_id, session_id, kind, text)
  values (dev.id, p_account, p_session, p_kind, v_text)
  returning id into v_id;
  return v_id;
end $$;

create or replace function public.cancel_message(p_id bigint) returns void
language plpgsql security definer set search_path = public as $$
declare
  m messages;
begin
  if not is_admin() then raise exception 'forbidden' using errcode = '42501'; end if;
  select * into m from messages where id = p_id for update;
  if m.id is null then raise exception 'message not found' using errcode = '22023'; end if;
  if m.cancelled_at is not null or m.expired_at is not null or m.done_at is not null or m.replied_at is not null then
    raise exception 'message already closed' using errcode = '22023';
  end if;
  update messages set cancelled_at = now() where id = p_id;
end $$;

-- The window was shown. Keeps the first time.
create or replace function public.message_seen(p_token text, p_id bigint) returns text
language plpgsql security definer set search_path = public as $$
declare
  dev devices;
  v_id bigint;
begin
  dev := device_from_token(p_token);
  if dev.id is null then return 'bad_token'; end if;
  if device_rpc_limited(dev.id) then return 'rate_limited'; end if;

  update messages set seen_at = coalesce(seen_at, now()) where id = p_id and device_id = dev.id
  returning id into v_id;
  if v_id is null then return 'not_found'; end if;
  return 'ok';
end $$;

-- The person answers (p_reply) or marks done (p_done, reply may be empty).
create or replace function public.message_reply(p_token text, p_id bigint, p_reply text, p_done boolean) returns text
language plpgsql security definer set search_path = public as $$
declare
  dev devices;
  m messages;
  v_reply text;
  v_time text;
begin
  dev := device_from_token(p_token);
  if dev.id is null then return 'bad_token'; end if;
  if device_rpc_limited(dev.id) then return 'rate_limited'; end if;

  select * into m from messages where id = p_id and device_id = dev.id for update;
  if m.id is null then return 'not_found'; end if;

  v_reply := regexp_replace(p_reply, '^\s+|\s+$', '', 'g');
  if v_reply = '' then v_reply := null; end if;
  if v_reply is null and not coalesce(p_done, false) then return 'bad_reply'; end if;
  if v_reply is not null and char_length(v_reply) > 1000 then return 'bad_reply'; end if;

  if m.cancelled_at is not null or m.expired_at is not null or m.done_at is not null or m.replied_at is not null then
    return 'closed';
  end if;

  if v_reply is not null then
    update messages set reply = v_reply, replied_at = now(), seen_at = coalesce(seen_at, now()),
      done_at = case when coalesce(p_done, false) then now() end
     where id = m.id;
    perform enqueue_alert('message:' || m.id, E'\U0001F4AC ' || dev.name || ' replied: ' || v_reply);
  else
    update messages set done_at = now(), seen_at = coalesce(seen_at, now()) where id = m.id;
    v_time := to_char(m.created_at at time zone safe_tz((select summary_tz from settings where id = 1)), 'HH24:MI');
    perform enqueue_alert('message:' || m.id, E'✅ ' || dev.name || ' marked done: ' || m.kind
      || ' message from ' || v_time);
  end if;
  return 'ok';
end $$;

-- As in 1.2.x (reporter_release), plus "messages": the open messages of this PC, oldest first, at most 5.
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

-- Auto switch and prompts are turned off: the admin checks stay, then every call is refused.
create or replace function public.request_switch(p_sessions bigint[], p_account uuid, p_mode text) returns bigint[]
language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'forbidden' using errcode = '42501'; end if;
  raise exception 'feature turned off' using errcode = '22023';
end $$;

create or replace function public.request_prompt(p_sessions bigint[], p_text text) returns bigint[]
language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'forbidden' using errcode = '42501'; end if;
  raise exception 'feature turned off' using errcode = '22023';
end $$;

-- Cancels switch requests that are still open. Called once below.
create or replace function public.turn_off_switch_requests() returns void
language sql security definer set search_path = public as $$
  update switch_requests set status = 'cancelled', updated_at = now()
   where status in ('pending', 'picked_up', 'started', 'needs_sign_in');
$$;

-- Unanswered messages expire after 3 days; text and reply are deleted after 7 days.
create or replace function public.maintain_messages(p_now timestamptz default now()) returns void
language plpgsql security definer set search_path = public as $$
begin
  update messages set expired_at = p_now
   where created_at < p_now - interval '3 days'
     and cancelled_at is null and expired_at is null and done_at is null and replied_at is null;
  update messages set text = '(deleted after 7 days)', reply = case when reply is null then null else '(deleted after 7 days)' end
   where created_at < p_now - interval '7 days'
     and (text <> '(deleted after 7 days)' or reply <> '(deleted after 7 days)');
end $$;

revoke execute on function public.send_message(uuid, text, text, uuid, text) from public, anon;
grant execute on function public.send_message(uuid, text, text, uuid, text) to authenticated;
revoke execute on function public.cancel_message(bigint) from public, anon;
grant execute on function public.cancel_message(bigint) to authenticated;
revoke execute on function public.message_seen(text, bigint) from public;
grant execute on function public.message_seen(text, bigint) to anon, authenticated;
revoke execute on function public.message_reply(text, bigint, text, boolean) from public;
grant execute on function public.message_reply(text, bigint, text, boolean) to anon, authenticated;
revoke execute on function public.turn_off_switch_requests() from public, anon, authenticated;
revoke execute on function public.maintain_messages(timestamptz) from public, anon, authenticated;

select public.turn_off_switch_requests();
select cron.schedule('message-maintenance', '*/15 * * * *', 'select maintain_messages()');
