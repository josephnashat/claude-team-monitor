-- Where a message from Joe goes: 'both' (the PC's window and the PC's Telegram chat, as before), 'pc'
-- (window only) or 'telegram' (the PC's Telegram chat only; the PC never shows it, a reply in Telegram
-- answers it). The dashboard picks it per message; the bot uses Joe's choice from /sendto.

alter table public.messages add column if not exists deliver text not null default 'both'
  check (deliver in ('pc', 'telegram', 'both'));
alter table public.settings add column if not exists telegram_deliver text not null default 'both'
  check (telegram_deliver in ('pc', 'telegram', 'both'));

drop function if exists public.send_message(uuid, text, text, uuid, text);
drop function if exists public.send_message_core(uuid, text, text, uuid, text);

create or replace function public.send_message_core(p_device uuid, p_kind text, p_text text,
  p_account uuid default null, p_session text default null, p_deliver text default 'both') returns bigint
language plpgsql security definer set search_path = public as $$
declare
  dev devices;
  v_text text;
  v_id bigint;
  v_owner text;
begin
  select * into dev from devices where id = p_device for update;
  if dev.id is null then raise exception 'device not found' using errcode = '22023'; end if;
  if dev.revoked_at is not null then raise exception 'device revoked' using errcode = '22023'; end if;
  if p_deliver is null or p_deliver not in ('pc', 'telegram', 'both') then
    raise exception 'bad delivery' using errcode = '22023';
  end if;
  select nullif(telegram_chat_id, '') into v_owner from settings where id = 1;
  if p_deliver = 'telegram' and nullif(dev.telegram_chat_id, '') is null then
    raise exception 'no Telegram chat is linked to this PC' using errcode = '22023';
  end if;
  if p_deliver = 'telegram' and dev.telegram_chat_id = v_owner then
    raise exception 'this PC uses your own Telegram chat' using errcode = '22023';
  end if;
  if p_deliver <> 'telegram' and not version_at_least(dev.reporter_version, '1.3.0') then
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

  insert into messages (device_id, account_id, session_id, kind, text, deliver)
  values (dev.id, p_account, p_session, p_kind, v_text, p_deliver)
  returning id into v_id;
  if p_deliver <> 'pc' and nullif(dev.telegram_chat_id, '') is not null and dev.telegram_chat_id is distinct from v_owner then
    perform enqueue_alert_to('to-chat:' || v_id, E'\U0001F4E9 Joe → ' || dev.name || ' (#' || v_id || E'):\n' || v_text
      || case when p_deliver = 'telegram' then E'\n\nReply to this message to answer Joe.'
              else E'\n\nReply to this message to answer Joe (or use the window on the PC).' end, dev.telegram_chat_id);
    perform send_pending_alerts();
  end if;
  return v_id;
end $$;

create or replace function public.send_message(p_device uuid, p_kind text, p_text text,
  p_account uuid default null, p_session text default null, p_deliver text default 'both') returns bigint
language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'forbidden' using errcode = '42501'; end if;
  return send_message_core(p_device, p_kind, p_text, p_account, p_session, p_deliver);
end $$;

-- next_switch(): as in 20261214000001, without Telegram-only messages.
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

create or replace function public.telegram_cmd(p_name text) returns text
language sql immutable set search_path = public as $$
  select case when c in ('msg', 'all', 'pcs', 'link', 'help', 'start', 'sendto', '') then null else c end
    from (select left(replace(command_name(p_name), '-', '_'), 32) as c) x;
$$;

-- A bot answer with buttons (reply_markup); Joe's chat when p_chat is null.
create or replace function public.telegram_markup(p_update bigint, p_text text, p_markup jsonb, p_chat text default null) returns void
language plpgsql security definer set search_path = public as $$
begin
  insert into alerts (key, message, chat_id, reply_markup) values ('tg:' || p_update, p_text, p_chat, p_markup)
  on conflict (key) do nothing;
  perform send_pending_alerts();
end $$;

create or replace function public.telegram_set_commands() returns bigint
language plpgsql security definer set search_path = public, vault, net as $$
declare
  v_token text;
  v_owner text;
  v_pcs jsonb;
  v_cmds jsonb;
  v_req bigint;
  c record;
begin
  select decrypted_secret into v_token from vault.decrypted_secrets where name = 'telegram_bot_token';
  if nullif(v_token, '') is null then raise exception 'no telegram_bot_token in the vault' using errcode = '22023'; end if;
  select nullif(telegram_chat_id, '') into v_owner from settings where id = 1;

  v_req := net.http_post('https://api.telegram.org/bot' || v_token || '/setMyCommands',
    jsonb_build_object('commands', jsonb_build_array(
      jsonb_build_object('command', 'link', 'description', 'Link a PC to this chat: /link <code>'),
      jsonb_build_object('command', 'help', 'description', 'How this bot works'))));

  for c in
    select v_owner as chat, true as is_owner where v_owner is not null
    union
    select distinct telegram_chat_id, false from devices
     where revoked_at is null and nullif(telegram_chat_id, '') is not null and telegram_chat_id is distinct from v_owner
  loop
    select coalesce(jsonb_agg(jsonb_build_object('command', cmd, 'description', left('Message ' || name, 256)) order by cmd), '[]')
      into v_pcs
      from (select distinct on (telegram_cmd(name)) telegram_cmd(name) as cmd, name
              from devices
             where revoked_at is null and telegram_cmd(name) is not null
               and (c.is_owner or telegram_chat_id is distinct from c.chat)
             order by telegram_cmd(name), created_at) d;
    v_cmds := coalesce((select jsonb_agg(x) from (select x from jsonb_array_elements(v_pcs) x limit 95) y), '[]'::jsonb)
      || case when c.is_owner then jsonb_build_array(
           jsonb_build_object('command', 'all', 'description', 'Message every PC'),
           jsonb_build_object('command', 'sendto', 'description', 'Choose: PC + Telegram, PC only or Telegram only'),
           jsonb_build_object('command', 'pcs', 'description', 'List the PCs'),
           jsonb_build_object('command', 'link', 'description', 'Link a PC to this chat: /link <code>'),
           jsonb_build_object('command', 'help', 'description', 'How this bot works'))
         else jsonb_build_array(
           jsonb_build_object('command', 'help', 'description', 'How to message and answer')) end;
    v_req := net.http_post('https://api.telegram.org/bot' || v_token || '/setMyCommands',
      jsonb_build_object('commands', v_cmds,
        'scope', jsonb_build_object('type', 'chat', 'chat_id',
          case when c.chat ~ '^-?\d+$' then to_jsonb(c.chat::bigint) else to_jsonb(c.chat) end)));
  end loop;
  return v_req;
end $$;

-- telegram_update(): as in 20261214000006, plus /sendto.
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
  v_cmd text;
  v_quoted text;
  v_all boolean := false;
  sender devices;
  m messages;
  v_res text;
  v_mode text;
  v_mode_text text;
  v_id bigint;
  dev devices;
  lc telegram_link_codes;
  v_ok text[] := '{}';
  v_bad text[] := '{}';
  v_inserted int;
  pc record;
  c_all_ask constant text := E'✍️ Message for all PCs';
  c_help constant text := E'To message a PC: tap it in the menu (the / button), or /all for every PC, then type your message.\n/sendto  choose where it goes: PC + Telegram, PC only or Telegram only\nOr in one go: /hany Check the build\nYou can also reply to an alert about a PC.\n/pcs  list the PCs\n/link <code>  link a PC to this chat (the code is on the dashboard, PCs page)\nNever send passwords or sign-in codes.';
  c_help_pc constant text := E'This chat is not linked to a PC yet.\nTo link a PC, send /link and the 6-digit code from the dashboard (PCs page), for example /link 482913.';
  c_help_dev constant text := E'Messages for your PC also come here.\nTo answer one: reply to it (swipe it, or tap and hold, then Reply).\nTo message someone: tap the / button and pick their PC, then type your message. Or in one go: /hany Can you check the build?\nAt most 20 messages an hour. Never send passwords or sign-in codes.';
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
  if not v_is_owner then
    select * into sender from devices where telegram_chat_id = v_chat and revoked_at is null
     order by last_seen_at desc nulls last limit 1;
  end if;
  if not v_is_owner and sender.id is null and v_text !~* '^/(link|help|start)(@\S+)?(\s|$)' then return 'ignored'; end if;
  if not v_is_owner and (select count(*) from telegram_link_failures where chat_id = v_chat and at > now() - interval '1 hour') >= 5 then
    return 'ignored';
  end if;

  insert into telegram_updates (update_id) values (telegram_update.update_id) on conflict do nothing;
  get diagnostics v_inserted = row_count;
  if v_inserted = 0 then return 'duplicate'; end if;
  delete from telegram_updates where received_at < now() - interval '7 days';
  delete from telegram_link_failures where at < now() - interval '1 day';

  if v_text ~* '^/link(@\S+)?(\s|$)' or v_text ~* '^/start(@\S+)?\s+\d{6}$' then
    v_rest := btrim(regexp_replace(v_text, '^/(link|start)(@\S+)?', '', 'i'), E' \t\r\n');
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

  if not v_is_owner and sender.id is not null then
    -- A chat linked to a PC: it acts as that PC (like /notify-<pc>).
    if v_text = '' then
      perform telegram_reply(telegram_update.update_id, E'ℹ️ Only text can be sent.', v_chat);
      return 'help';
    end if;
    if v_text ~* '^/(start|help)(@\S+)?$' then
      perform telegram_reply(telegram_update.update_id, c_help_dev, v_chat);
      return 'help';
    end if;
    v_quoted := split_part(coalesce(message -> 'reply_to_message' ->> 'text', ''), E'\n', 1);
    if v_text !~ '^/' and message ? 'reply_to_message' and v_quoted ~ '\(#\d+\)' then
      -- An answer to a message sent to this chat's PC.
      v_id := substring(v_quoted from '\(#(\d+)\)')::bigint;
      select * into m from messages where id = v_id;
      if m.id is null or not exists (select 1 from devices where id = m.device_id and telegram_chat_id = v_chat) then
        perform telegram_reply(telegram_update.update_id, E'⚠️ That message was not for your PC.', v_chat);
        return 'refused';
      end if;
      v_res := message_reply_core(m.device_id, m.id, v_text, false);
      perform telegram_reply(telegram_update.update_id, case v_res
        when 'ok' then E'✅ Reply sent.'
        when 'closed' then E'⚠️ That message is already answered or closed.'
        else E'⚠️ Reply not sent: ' || v_res end, v_chat);
      return 'reply_' || v_res;
    end if;
    if v_text ~ '^/' then
      v_cmd := lower(substring(v_text from '^/([A-Za-z0-9_]+)'));
      v_rest := btrim(regexp_replace(v_text, '^/[A-Za-z0-9_]+(@\S+)?', ''), E' \t\r\n');
      select * into dev from devices where revoked_at is null and telegram_cmd(name) = v_cmd order by created_at limit 1;
      if dev.id is null then
        perform telegram_reply(telegram_update.update_id, E'⚠️ No PC has the command /' || left(coalesce(v_cmd, ''), 40) || E'.\n' || c_help_dev, v_chat);
        return 'unknown_pc';
      end if;
      if v_rest = '' then
        perform telegram_ask(telegram_update.update_id, E'\u270D\uFE0F Message for ' || dev.name || E'\nType your message below.',
          'Message for ' || dev.name, v_chat);
        return 'ask';
      end if;
    elsif message ? 'reply_to_message' and v_quoted like E'\u270D\uFE0F Message for %' then
      select * into dev from devices
       where revoked_at is null and name = substr(v_quoted, char_length(E'\u270D\uFE0F Message for ') + 1) limit 1;
      v_rest := v_text;
      if dev.id is null then
        perform telegram_reply(telegram_update.update_id, E'⚠️ That PC no longer exists.', v_chat);
        return 'unknown_pc';
      end if;
    else
      perform telegram_reply(telegram_update.update_id, c_help_dev, v_chat);
      return 'help';
    end if;
    v_res := notify_as(sender.id, jsonb_build_object('text', v_rest, 'to', dev.id::text));
    perform telegram_reply(telegram_update.update_id, case
      when v_res in ('ok', 'ok_no_chat') then E'✅ Sent to ' || dev.name || '.'
      when v_res = 'rate_limited' then E'⚠️ Not sent: at most 20 messages an hour.'
      when v_res = 'no_chat' then E'⚠️ Not sent: that is your own PC.'
      else E'⚠️ Not sent: ' || v_res end, v_chat);
    return 'notify_' || v_res;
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

  select coalesce(telegram_deliver, 'both') into v_mode from settings where id = 1;
  if v_text ~* '^/sendto(@\S+)?$' then
    perform telegram_markup(telegram_update.update_id,
      E'Where should your messages go? Now: ' || case v_mode when 'pc' then 'PC only' when 'telegram' then 'Telegram only' else 'PC + Telegram' end
      || E'.\n"Telegram" is the developer''s own Telegram chat (linked on the PCs page).',
      jsonb_build_object('keyboard', jsonb_build_array(jsonb_build_array(
        jsonb_build_object('text', 'PC + Telegram'), jsonb_build_object('text', 'PC only'), jsonb_build_object('text', 'Telegram only'))),
        'one_time_keyboard', true, 'resize_keyboard', true));
    return 'sendto';
  end if;
  if v_text in ('PC + Telegram', 'PC only', 'Telegram only') and not (message ? 'reply_to_message') then
    v_mode := case v_text when 'PC only' then 'pc' when 'Telegram only' then 'telegram' else 'both' end;
    update settings set telegram_deliver = v_mode where id = 1;
    perform telegram_markup(telegram_update.update_id, E'✅ Your messages now go to: ' || v_text || E'. Change it any time with /sendto.',
      jsonb_build_object('remove_keyboard', true));
    return 'sendto_set';
  end if;
  v_mode_text := case v_mode when 'pc' then 'PC only' when 'telegram' then 'Telegram only' else 'PC + Telegram' end;

  if v_text ~* '^/pcs(@\S+)?$' then
    perform telegram_reply(telegram_update.update_id, coalesce(
      (select E'PCs:\n' || string_agg(coalesce('/' || telegram_cmd(d.name) || '  ', '') || d.name
                 || case when version_at_least(d.reporter_version, '1.3.0') then ''
                 else ' (cannot receive messages: reporter ' || coalesce(d.reporter_version, 'unknown') || ')' end
                 || case when nullif(d.telegram_chat_id, '') is null then '' else ' · Telegram linked' end,
               E'\n' order by d.name)
         from devices d where d.revoked_at is null), 'No PCs.') || E'\n\nTap a PC to message it.');
    return 'pcs';
  end if;

  v_quoted := split_part(coalesce(message -> 'reply_to_message' ->> 'text', ''), E'\n', 1);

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
  elsif v_text ~ '^/' then
    -- /all or a PC's command, with the text after it or alone (then the bot asks for the text).
    v_cmd := lower(substring(v_text from '^/([A-Za-z0-9_]+)'));
    v_rest := btrim(regexp_replace(v_text, '^/[A-Za-z0-9_]+(@\S+)?', ''), E' \t\r\n');
    if v_cmd = 'all' then
      v_all := true;
      if v_rest = '' then
        perform telegram_ask(telegram_update.update_id, c_all_ask || E'\nType your message below. It goes to: ' || v_mode_text || ' (/sendto to change).', 'Message for all PCs');
        return 'ask';
      end if;
    else
      select * into dev from devices
       where revoked_at is null and telegram_cmd(name) = v_cmd order by created_at limit 1;
      if dev.id is null then
        perform telegram_reply(telegram_update.update_id, E'⚠️ No PC has the command /' || left(coalesce(v_cmd, ''), 40) || E'.\n' || c_help);
        return 'unknown_pc';
      end if;
      if v_rest = '' then
        perform telegram_ask(telegram_update.update_id, E'✍️ Message for ' || dev.name || E'\nType your message below. It goes to: ' || v_mode_text || ' (/sendto to change).',
          'Message for ' || dev.name);
        return 'ask';
      end if;
    end if;
  elsif message ? 'reply_to_message' then
    v_rest := v_text;
    if v_quoted = c_all_ask then
      v_all := true;
    else
      if v_quoted like E'✍️ Message for %' then
        select * into dev from devices
         where revoked_at is null and name = substr(v_quoted, char_length(E'✍️ Message for ') + 1) limit 1;
      end if;
      if dev.id is null then dev := telegram_alert_device(v_quoted); end if;
      if dev.id is null then
        perform telegram_reply(telegram_update.update_id, E'⚠️ That message is not about a PC.\n' || c_help);
        return 'unknown_pc';
      end if;
    end if;
  else
    perform telegram_reply(telegram_update.update_id, c_help);
    return 'help';
  end if;

  if v_all then
    for pc in select id, name from devices where revoked_at is null order by name loop
      begin
        perform send_message_core(pc.id, 'task', v_rest, null, null, v_mode);
        v_ok := v_ok || pc.name::text;
      exception when sqlstate '22023' then
        v_bad := v_bad || (pc.name || ': ' || sqlerrm);
      end;
    end loop;
    perform telegram_reply(telegram_update.update_id,
      case when cardinality(v_ok) > 0 then E'✅ Sent to ' || array_to_string(v_ok, ', ') || ' (' || v_mode_text || ').' else E'⚠️ Not sent to any PC.' end
      || case when cardinality(v_bad) > 0 then E'\nSkipped: ' || array_to_string(v_bad, '; ') else '' end);
    return 'sent_all';
  end if;

  begin
    perform send_message_core(dev.id, 'task', v_rest, null, null, v_mode);
  exception when sqlstate '22023' then
    perform telegram_reply(telegram_update.update_id, E'⚠️ Not sent to ' || dev.name || ': ' || sqlerrm || '.');
    return 'refused';
  end;
  perform telegram_reply(telegram_update.update_id, E'✅ Sent to ' || dev.name || ' (' || v_mode_text || ').');
  return 'sent';
end $$;

revoke execute on function public.send_message_core(uuid, text, text, uuid, text, text),
  public.telegram_markup(bigint, text, jsonb, text), public.telegram_set_commands() from public, anon, authenticated;
revoke execute on function public.send_message(uuid, text, text, uuid, text, text) from public, anon;
grant execute on function public.send_message(uuid, text, text, uuid, text, text) to authenticated;
revoke execute on function public.next_switch(text), public.telegram_update(bigint, jsonb) from public;
grant execute on function public.next_switch(text), public.telegram_update(bigint, jsonb) to anon;

select public.telegram_set_commands();
