-- /notify-<pc>: PC-to-PC messages, a Telegram chat per PC (linked with a one-time /link code),
-- renaming PCs with unique command names, and reply routing back to the sending PC.

-- ---- Command names: "Hany" -> "hany", "Joe's laptop" -> "joe-s-laptop" ----
create or replace function public.command_name(p_name text) returns text
language sql immutable set search_path = public as $$
  select btrim(regexp_replace(lower(coalesce(p_name, '')), '[^a-z0-9]+', '-', 'g'), '-');
$$;
create unique index if not exists devices_command_name_uq on public.devices (public.command_name(name)) where revoked_at is null;

-- Checks a PC name for create/rename; returns the trimmed name or raises a readable error.
create or replace function public.valid_device_name(p_name text, p_except uuid default null) returns text
language plpgsql stable security definer set search_path = public as $$
declare
  v text := btrim(coalesce(p_name, ''), E' \t\r\n');
  other text;
begin
  if char_length(v) not between 1 and 40 then raise exception 'PC name must be 1 to 40 characters' using errcode = '22023'; end if;
  if command_name(v) = '' then raise exception 'PC name needs at least one letter or digit' using errcode = '22023'; end if;
  select name into other from devices
   where revoked_at is null and command_name(name) = command_name(v) and id is distinct from p_except limit 1;
  if other is not null then
    raise exception 'the PC "%" already uses the command /notify-%', other, command_name(v) using errcode = '22023';
  end if;
  return v;
end $$;

create or replace function public.create_device(p_name text) returns text
language plpgsql security definer set search_path = public, extensions as $$
declare tok text;
begin
  if not is_admin() then
    raise exception 'admin only' using errcode = 'insufficient_privilege';
  end if;
  tok := 'cam_' || translate(rtrim(encode(gen_random_bytes(32), 'base64'), '='), '+/', '-_');
  insert into devices (name, token_hash)
    values (valid_device_name(p_name), encode(digest(tok, 'sha256'), 'hex'));
  return tok;
end $$;

create or replace function public.rename_device(p_id uuid, p_name text) returns void
language plpgsql security definer set search_path = public as $$
declare v text;
begin
  if not is_admin() then raise exception 'admin only' using errcode = 'insufficient_privilege'; end if;
  if not exists (select 1 from devices where id = p_id and revoked_at is null) then
    raise exception 'PC not found' using errcode = '22023';
  end if;
  v := valid_device_name(p_name, p_id);
  update devices set name = v where id = p_id;
end $$;

-- ---- A Telegram chat per PC ----
alter table public.devices add column if not exists telegram_chat_id text;
update public.devices set telegram_chat_id = (select telegram_chat_id from public.settings where id = 1)
 where name in ('joe', 'joe2') and telegram_chat_id is null and revoked_at is null;

create table if not exists public.telegram_link_codes (
  device_id uuid primary key references public.devices on delete cascade,
  code text not null unique,
  expires_at timestamptz not null
);
alter table public.telegram_link_codes enable row level security;

create table if not exists public.telegram_link_failures (
  chat_id text not null,
  at timestamptz not null default now()
);
create index if not exists telegram_link_failures_idx on public.telegram_link_failures (chat_id, at);
alter table public.telegram_link_failures enable row level security;

-- A fresh 6-digit code for one PC, valid 15 minutes; replaces the PC's old code.
create or replace function public.create_link_code(p_device uuid) returns text
language plpgsql security definer set search_path = public as $$
declare v text;
begin
  if not is_admin() then raise exception 'admin only' using errcode = 'insufficient_privilege'; end if;
  if not exists (select 1 from devices where id = p_device and revoked_at is null) then
    raise exception 'PC not found' using errcode = '22023';
  end if;
  delete from telegram_link_codes where device_id = p_device or expires_at < now();
  loop
    v := lpad(floor(random() * 1000000)::int::text, 6, '0');
    exit when not exists (select 1 from telegram_link_codes where code = v);
  end loop;
  insert into telegram_link_codes (device_id, code, expires_at) values (p_device, v, now() + interval '15 minutes');
  return v;
end $$;

create or replace function public.unlink_telegram(p_device uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'admin only' using errcode = 'insufficient_privilege'; end if;
  update devices set telegram_chat_id = null where id = p_device;
  delete from telegram_link_codes where device_id = p_device;
end $$;

-- ---- Alerts can go to any chat (null = Joe's chat from settings) ----
alter table public.alerts add column if not exists chat_id text;

create or replace function public.enqueue_alert_to(p_key text, p_message text, p_chat text) returns void
language sql security definer set search_path = public as $$
  insert into alerts (key, message, chat_id) values (p_key, p_message, p_chat) on conflict (key) do nothing;
$$;

create or replace function public.send_pending_alerts() returns int
language plpgsql security definer set search_path = public, vault, net, pg_temp as $$
declare
  v_token text;
  v_chat text;
  a record;
  v_req bigint;
  v_n int := 0;
begin
  select decrypted_secret into v_token from vault.decrypted_secrets where name = 'telegram_bot_token';
  if nullif(v_token, '') is null then return 0; end if;
  select nullif(telegram_chat_id, '') into v_chat from settings where id = 1;

  for a in
    select id, message, coalesce(nullif(chat_id, ''), v_chat) as chat from alerts
     where sent_at is null and coalesce(nullif(chat_id, ''), v_chat) is not null
     order by created_at, id limit 20
    for update skip locked
  loop
    v_req := net.http_post(
      'https://api.telegram.org/bot' || v_token || '/sendMessage',
      jsonb_build_object('chat_id', a.chat, 'text', a.message));
    update alerts set request_id = v_req, sent_at = now() where id = a.id;
    v_n := v_n + 1;
  end loop;
  return v_n;
end $$;

-- ---- Messages from one PC to another ----
alter table public.messages add column if not exists from_device_id uuid references public.devices on delete set null;
alter table public.messages drop constraint if exists messages_kind_check;
alter table public.messages add constraint messages_kind_check check (kind in ('task', 'switch', 'note', 'notify'));
create index if not exists messages_from_created_idx on public.messages (from_device_id, created_at) where from_device_id is not null;

-- As in 20261213000002, but only Joe's own open messages count towards the limit of 10.
create or replace function public.send_message_core(p_device uuid, p_kind text, p_text text,
  p_account uuid default null, p_session text default null) returns bigint
language plpgsql security definer set search_path = public as $$
declare
  dev devices;
  v_text text;
  v_id bigint;
begin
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
       where device_id = dev.id and from_device_id is null and cancelled_at is null and expired_at is null
         and done_at is null and replied_at is null) >= 10 then
    raise exception 'too many open messages on this PC' using errcode = '22023';
  end if;

  insert into messages (device_id, account_id, session_id, kind, text)
  values (dev.id, p_account, p_session, p_kind, v_text)
  returning id into v_id;
  return v_id;
end $$;

-- notify(): as in 20261213000002 when the payload has no "to" (old reporters: Joe's chat and the
-- dashboard). With "to" (a PC id): a pop-up on that PC (not when it is the sending PC) and a
-- Telegram message to that PC's linked chat. Returns ok, ok_no_chat, no_chat or an error word.
create or replace function public.notify(p_token text, p_payload jsonb) returns text
language plpgsql security definer set search_path = public, extensions as $$  -- extensions: citext operators
declare
  dev devices;
  target devices;
  v_text text;
  v_cond text;
  v_project text;
  v_email text;
  v_to text;
  acct accounts;
  v_id bigint;
  v_body text;
  msg text;
begin
  dev := device_from_token(p_token);
  if dev.id is null then return 'bad_token'; end if;

  if jsonb_typeof(p_payload) is distinct from 'object' then return 'bad_payload'; end if;
  if jsonb_typeof(p_payload->'text') is distinct from 'string' then return 'bad_payload'; end if;
  if jsonb_typeof(p_payload->'condition') not in ('string', 'null') and p_payload ? 'condition' then return 'bad_payload'; end if;
  if jsonb_typeof(p_payload->'project') not in ('string', 'null') and p_payload ? 'project' then return 'bad_payload'; end if;
  if jsonb_typeof(p_payload->'to') not in ('string', 'null') and p_payload ? 'to' then return 'bad_payload'; end if;
  if jsonb_typeof(p_payload->'account') not in ('object', 'null') and p_payload ? 'account' then return 'bad_payload'; end if;
  if jsonb_typeof(p_payload->'account') = 'object'
     and jsonb_typeof(p_payload->'account'->'email') not in ('string', 'null')
     and (p_payload->'account') ? 'email' then return 'bad_payload'; end if;

  v_text := left(btrim(p_payload->>'text', E' \t\r\n'), 500);
  if v_text = '' then return 'bad_payload'; end if;
  v_cond := left(nullif(btrim(p_payload->>'condition', E' \t\r\n'), ''), 200);
  v_project := left(nullif(btrim(p_payload->>'project', E' \t\r\n'), ''), 200);
  v_email := nullif(btrim(p_payload->'account'->>'email', E' \t\r\n'), '');
  v_to := nullif(btrim(p_payload->>'to'), '');

  if v_to is not null then
    if v_to !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then return 'unknown_pc'; end if;
    select * into target from devices where id = v_to::uuid and revoked_at is null;
    if target.id is null then return 'unknown_pc'; end if;
  end if;

  -- Serialize concurrent calls from one device, then rate limit: 20 per rolling hour (both kinds).
  perform 1 from devices where id = dev.id for update;
  if (select count(*) from notifications where device_id = dev.id and created_at > now() - interval '1 hour')
     + (select count(*) from messages where from_device_id = dev.id and kind = 'notify' and created_at > now() - interval '1 hour')
     + (select count(*) from alerts where key like 'notify-self:' || dev.id || ':%' and created_at > now() - interval '1 hour') >= 20 then
    return 'rate_limited';
  end if;

  if v_email is not null then
    select * into acct from accounts where email = v_email::citext;
  end if;

  if target.id is null then
    insert into notifications (device_id, account_id, project, text, condition)
    values (dev.id, acct.id, v_project, v_text, v_cond)
    returning id into v_id;
    msg := E'\U0001F4E3 ' || dev.name || E' · ' || coalesce(acct.label, 'unknown account')
      || ' (' || coalesce(v_project, 'no project') || '): ' || v_text
      || case when v_cond is not null then E'\nCondition: ' || v_cond else '' end;
    perform enqueue_alert('notify:' || v_id, msg);
    return 'ok';
  end if;

  v_body := v_text || case when v_cond is not null then E'\nCondition: ' || v_cond else '' end;
  msg := E'\U0001F4E3 ' || dev.name || case when target.id = dev.id then '' else E' → ' || target.name end
    || case when v_project is not null then ' (' || v_project || ')' else '' end || ': ' || v_body;

  if target.id = dev.id then
    -- Your own PC: Telegram only.
    if nullif(target.telegram_chat_id, '') is null then return 'no_chat'; end if;
    perform enqueue_alert_to('notify-self:' || dev.id || ':' || extract(epoch from clock_timestamp()), msg, target.telegram_chat_id);
    return 'ok';
  end if;

  insert into messages (device_id, from_device_id, account_id, kind, text)
  values (target.id, dev.id, acct.id, 'notify', v_body)
  returning id into v_id;
  if nullif(target.telegram_chat_id, '') is null then return 'ok_no_chat'; end if;
  perform enqueue_alert_to('notify-msg:' || v_id, msg, target.telegram_chat_id);
  return 'ok';
end $$;

-- message_reply(): as in 20261211000001. A reply to a message from another PC goes back to that PC
-- as a note (a pop-up there) and to that PC's linked chat, not to Joe's chat.
create or replace function public.message_reply(p_token text, p_id bigint, p_reply text, p_done boolean) returns text
language plpgsql security definer set search_path = public as $$
declare
  dev devices;
  m messages;
  sender devices;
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

  if m.from_device_id is not null then
    select * into sender from devices where id = m.from_device_id and revoked_at is null;
  end if;

  if v_reply is not null then
    update messages set reply = v_reply, replied_at = now(), seen_at = coalesce(seen_at, now()),
      done_at = case when coalesce(p_done, false) then now() end
     where id = m.id;
    if m.from_device_id is null then
      perform enqueue_alert('message:' || m.id, E'\U0001F4AC ' || dev.name || ' replied: ' || v_reply);
    elsif sender.id is not null then
      insert into messages (device_id, from_device_id, kind, text) values (sender.id, dev.id, 'note', v_reply);
      if nullif(sender.telegram_chat_id, '') is not null then
        perform enqueue_alert_to('message:' || m.id, E'\U0001F4AC ' || dev.name || ' replied to ' || sender.name || ': ' || v_reply,
          sender.telegram_chat_id);
      end if;
    end if;
  else
    update messages set done_at = now(), seen_at = coalesce(seen_at, now()) where id = m.id;
    v_time := to_char(m.created_at at time zone safe_tz((select summary_tz from settings where id = 1)), 'HH24:MI');
    if m.from_device_id is null then
      perform enqueue_alert('message:' || m.id, E'✅ ' || dev.name || ' marked done: ' || m.kind
        || ' message from ' || v_time);
    elsif nullif(sender.telegram_chat_id, '') is not null then
      perform enqueue_alert_to('message:' || m.id, E'✅ ' || dev.name || ' marked done: message from ' || sender.name
        || ' at ' || v_time, sender.telegram_chat_id);
    end if;
  end if;
  return 'ok';
end $$;

-- next_switch(): as in 20261213000001, plus
--   messages[].from / from_id   the sending PC (absent = from Joe); reporters before 1.4.0 get
--                               messages from PCs as a note that starts with "From <PC>: ";
--   history                     only when there are open messages: this PC's earlier messages of
--                               the last 3 days (to it and from it), newest last, at most 10;
--   targets                     the PCs for the /notify-<pc> commands: id, name, cmd.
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
             and m.done_at is null and m.replied_at is null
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

  select * into rel from reporter_release where id = 1;
  if rel.id is not null and not version_at_least(dev.reporter_version, rel.version) then
    v_update := jsonb_build_object('update', jsonb_build_object('version', rel.version, 'sha256', rel.sha256));
  end if;

  return jsonb_build_object(
    'requests', v_requests,
    'messages', v_messages,
    'history', v_history,
    'targets', v_targets,
    'logins_due', dev.logins_reported_at is null or dev.logins_reported_at < now() - interval '60 minutes')
    || v_update;
end $$;

-- ---- Telegram: /link from any chat; everything else only from Joe's chat ----
drop function if exists public.telegram_reply(bigint, text);
create or replace function public.telegram_reply(p_update bigint, p_text text, p_chat text default null) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform enqueue_alert_to('tg:' || p_update, p_text, p_chat);
  perform send_pending_alerts();
end $$;

create or replace function public.telegram_update(update_id bigint, message jsonb default null) returns text
language plpgsql security definer set search_path = public, vault as $$
declare
  v_secret text;
  v_given text;
  v_owner text;
  v_chat text;
  v_is_owner boolean;
  v_text text;
  v_rest text;
  v_name text;
  dev devices;
  lc telegram_link_codes;
  v_ok text[] := '{}';
  v_bad text[] := '{}';
  v_inserted int;
  pc record;
  c_help constant text := E'To message a PC: reply to an alert about it, or write\n/msg <PC> <text>  (one PC)\n/all <text>  (every PC)\n/pcs  (list the PCs)\n/link <code>  (link a PC to this chat; the code is on the dashboard, PCs page)\nNever send passwords or sign-in codes.';
  c_help_pc constant text := E'This chat gets the /notify messages for the PCs linked to it.\nTo link a PC, send /link and the 6-digit code from the dashboard (PCs page), for example /link 482913.\nTo answer a message, use the window on the PC.';
begin
  select decrypted_secret into v_secret from vault.decrypted_secrets where name = 'telegram_webhook_secret';
  begin
    v_given := current_setting('request.headers', true)::json ->> 'x-telegram-bot-api-secret-token';
  exception when others then
    v_given := null;
  end;
  if nullif(v_secret, '') is null or v_given is null or v_given <> v_secret then return 'forbidden'; end if;

  v_chat := message -> 'chat' ->> 'id';
  if message is null or v_chat is null then return 'ignored'; end if;
  select nullif(telegram_chat_id, '') into v_owner from settings where id = 1;
  v_is_owner := v_owner is not null and v_chat = v_owner;
  v_text := btrim(coalesce(message ->> 'text', ''), E' \t\r\n');

  -- Other chats: only /link and /help, and at most 5 wrong codes per hour; the rest is ignored silently.
  if not v_is_owner and v_text !~* '^/(link|help|start)(@\S+)?(\s|$)' then return 'ignored'; end if;
  if not v_is_owner and (select count(*) from telegram_link_failures where chat_id = v_chat and at > now() - interval '1 hour') >= 5 then
    return 'ignored';
  end if;

  insert into telegram_updates (update_id) values (telegram_update.update_id) on conflict do nothing;
  get diagnostics v_inserted = row_count;
  if v_inserted = 0 then return 'duplicate'; end if;
  delete from telegram_updates where received_at < now() - interval '7 days';
  delete from telegram_link_failures where at < now() - interval '1 day';

  if v_text ~* '^/link(@\S+)?(\s|$)' then
    v_rest := btrim(regexp_replace(v_text, '^/link(@\S+)?', '', 'i'), E' \t\r\n');
    select * into lc from telegram_link_codes where code = v_rest and expires_at > now();
    if lc.device_id is null then
      insert into telegram_link_failures (chat_id) values (v_chat);
      perform telegram_reply(telegram_update.update_id, E'⚠️ That code is wrong or has expired. Make a new one on the dashboard (PCs page, Link Telegram).', v_chat);
      return 'bad_code';
    end if;
    update devices set telegram_chat_id = v_chat where id = lc.device_id and revoked_at is null returning * into dev;
    delete from telegram_link_codes where device_id = lc.device_id;
    if dev.id is null then
      perform telegram_reply(telegram_update.update_id, E'⚠️ That PC no longer exists.', v_chat);
      return 'bad_code';
    end if;
    perform telegram_reply(telegram_update.update_id, E'✅ Linked to PC ' || dev.name || E'. /notify-' || command_name(dev.name)
      || E' messages for this PC now come here too.', v_chat);
    return 'linked';
  end if;

  if not v_is_owner then
    perform telegram_reply(telegram_update.update_id, c_help_pc, v_chat);
    return 'help';
  end if;

  if v_text = '' then
    perform telegram_reply(telegram_update.update_id, E'ℹ️ Only text can be sent to a PC.\n' || c_help);
    return 'help';
  end if;

  if v_text ~* '^/(start|help)(@\S+)?$' then
    perform telegram_reply(telegram_update.update_id, c_help);
    return 'help';
  end if;

  if v_text ~* '^/pcs(@\S+)?$' then
    perform telegram_reply(telegram_update.update_id, coalesce(
      (select E'PCs:\n' || string_agg(d.name || case when version_at_least(d.reporter_version, '1.3.0') then ''
                 else ' (cannot receive messages: reporter ' || coalesce(d.reporter_version, 'unknown') || ')' end
                 || case when nullif(d.telegram_chat_id, '') is null then '' else ' · Telegram linked' end,
               E'\n' order by d.name)
         from devices d where d.revoked_at is null), 'No PCs.') || E'\n\nWrite /msg <PC> <text>');
    return 'pcs';
  end if;

  if v_text ~* '^/all(@\S+)?\s' then
    v_rest := regexp_replace(v_text, '^/all(@\S+)?\s+', '', 'i');
    for pc in select id, name from devices where revoked_at is null order by name loop
      begin
        perform send_message_core(pc.id, 'task', v_rest);
        v_ok := v_ok || pc.name::text;
      exception when sqlstate '22023' then
        v_bad := v_bad || (pc.name || ': ' || sqlerrm);
      end;
    end loop;
    perform telegram_reply(telegram_update.update_id,
      case when cardinality(v_ok) > 0 then E'✅ Sent to ' || array_to_string(v_ok, ', ') || '.' else E'⚠️ Not sent to any PC.' end
      || case when cardinality(v_bad) > 0 then E'\nSkipped: ' || array_to_string(v_bad, '; ') else '' end);
    return 'sent_all';
  end if;

  if v_text ~* '^/msg(@\S+)?\s' then
    v_rest := regexp_replace(v_text, '^/msg(@\S+)?\s+', '', 'i');
    v_name := split_part(v_rest, ' ', 1);
    v_rest := btrim(substr(v_rest, char_length(v_name) + 1), E' \t\r\n');
    select * into dev from devices
     where (lower(name) = lower(v_name) or command_name(name) = lower(v_name)) and revoked_at is null limit 1;
    if dev.id is null then
      perform telegram_reply(telegram_update.update_id, E'⚠️ No PC called "' || left(v_name, 40) || E'".\n' || c_help);
      return 'unknown_pc';
    end if;
  elsif message ? 'reply_to_message' then
    dev := telegram_alert_device(message -> 'reply_to_message' ->> 'text');
    v_rest := v_text;
    if dev.id is null then
      perform telegram_reply(telegram_update.update_id, E'⚠️ That alert is not about a PC.\n' || c_help);
      return 'unknown_pc';
    end if;
  else
    perform telegram_reply(telegram_update.update_id, c_help);
    return 'help';
  end if;

  begin
    perform send_message_core(dev.id, 'task', v_rest);
  exception when sqlstate '22023' then
    perform telegram_reply(telegram_update.update_id, E'⚠️ Not sent to ' || dev.name || ': ' || sqlerrm || '.');
    return 'refused';
  end;
  perform telegram_reply(telegram_update.update_id, E'✅ Sent to ' || dev.name || '.');
  return 'sent';
end $$;

-- The bot's "/" menu, with /link. Run once after this migration (the token stays in the vault).
create or replace function public.telegram_set_commands() returns bigint
language plpgsql security definer set search_path = public, vault, net as $$
declare v_token text;
begin
  select decrypted_secret into v_token from vault.decrypted_secrets where name = 'telegram_bot_token';
  if nullif(v_token, '') is null then raise exception 'no telegram_bot_token in the vault' using errcode = '22023'; end if;
  return net.http_post('https://api.telegram.org/bot' || v_token || '/setMyCommands',
    jsonb_build_object('commands', jsonb_build_array(
      jsonb_build_object('command', 'msg', 'description', 'Message one PC: /msg <PC> <text>'),
      jsonb_build_object('command', 'all', 'description', 'Message every PC: /all <text>'),
      jsonb_build_object('command', 'pcs', 'description', 'List the PCs'),
      jsonb_build_object('command', 'link', 'description', 'Link a PC to this chat: /link <code>'),
      jsonb_build_object('command', 'help', 'description', 'How to message a PC'))));
end $$;

revoke execute on function public.command_name(text) from public, anon;
revoke execute on function public.valid_device_name(text, uuid), public.enqueue_alert_to(text, text, text),
  public.send_pending_alerts(), public.telegram_reply(bigint, text, text), public.telegram_set_commands(),
  public.send_message_core(uuid, text, text, uuid, text) from public, anon, authenticated;
revoke execute on function public.create_device(text), public.rename_device(uuid, text), public.create_link_code(uuid),
  public.unlink_telegram(uuid) from public, anon;
grant execute on function public.create_device(text), public.rename_device(uuid, text), public.create_link_code(uuid),
  public.unlink_telegram(uuid), public.command_name(text) to authenticated;
revoke execute on function public.notify(text, jsonb), public.message_reply(text, bigint, text, boolean),
  public.next_switch(text), public.telegram_update(bigint, jsonb) from public;
grant execute on function public.notify(text, jsonb), public.message_reply(text, bigint, text, boolean),
  public.next_switch(text), public.telegram_update(bigint, jsonb) to anon;
