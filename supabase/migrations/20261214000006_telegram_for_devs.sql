-- Telegram for developers:
--   * A message from Joe (dashboard or bot) also goes to the Telegram chat linked to that PC, when that
--     chat is not Joe's; replying to it there answers Joe, like the window on the PC.
--   * A chat linked to a PC gets a "/" menu with every other PC: it sends like /notify-<pc> (20 an hour),
--     and replying to a message from another PC answers it.
-- notify_as() and message_reply_core() are notify() and message_reply() without the token, shared with Telegram.

create or replace function public.notify_as(p_device uuid, p_payload jsonb) returns text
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
  select * into dev from devices where id = p_device and revoked_at is null;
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
  msg := E'\U0001F4E3 ' || dev.name || E' → ' || target.name || ' (#' || v_id || ')'
    || case when v_project is not null then ' (' || v_project || ')' else '' end || E':\n' || v_body
    || E'\n\nReply to this message to answer ' || dev.name || '.';
  if nullif(target.telegram_chat_id, '') is null then return 'ok_no_chat'; end if;
  perform enqueue_alert_to('notify-msg:' || v_id, msg, target.telegram_chat_id);
  return 'ok';
end $$;


create or replace function public.notify(p_token text, p_payload jsonb) returns text
language plpgsql security definer set search_path = public as $$
declare dev devices;
begin
  dev := device_from_token(p_token);
  if dev.id is null then return 'bad_token'; end if;
  return notify_as(dev.id, p_payload);
end $$;

create or replace function public.message_reply_core(p_device uuid, p_id bigint, p_reply text, p_done boolean) returns text
language plpgsql security definer set search_path = public as $$
declare
  dev devices;
  m messages;
  sender devices;
  v_reply text;
  v_time text;
begin
  select * into dev from devices where id = p_device;
  if dev.id is null then return 'bad_token'; end if;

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
    elsif m.kind <> 'note' and nullif(sender.telegram_chat_id, '') is not null then
      perform enqueue_alert_to('message:' || m.id, E'✅ ' || dev.name || ' marked done: message from ' || sender.name
        || ' at ' || v_time, sender.telegram_chat_id);
    end if;
  end if;
  return 'ok';
end $$;


create or replace function public.message_reply(p_token text, p_id bigint, p_reply text, p_done boolean) returns text
language plpgsql security definer set search_path = public as $$
declare dev devices;
begin
  dev := device_from_token(p_token);
  if dev.id is null then return 'bad_token'; end if;
  if device_rpc_limited(dev.id) then return 'rate_limited'; end if;
  return message_reply_core(dev.id, p_id, p_reply, p_done);
end $$;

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
  if nullif(dev.telegram_chat_id, '') is not null
     and dev.telegram_chat_id is distinct from (select nullif(telegram_chat_id, '') from settings where id = 1) then
    perform enqueue_alert_to('to-chat:' || v_id, E'\U0001F4E9 Joe → ' || dev.name || ' (#' || v_id || E'):\n' || v_text
      || E'\n\nReply to this message to answer Joe (or use the window on the PC).', dev.telegram_chat_id);
    perform send_pending_alerts();
  end if;
  return v_id;
end $$;

-- telegram_ask(): as in 20261214000005, with the chat (Joe's when null).
drop function if exists public.telegram_ask(bigint, text, text);
create or replace function public.telegram_ask(p_update bigint, p_text text, p_placeholder text, p_chat text default null) returns void
language plpgsql security definer set search_path = public as $$
begin
  insert into alerts (key, message, chat_id, reply_markup)
  values ('tg:' || p_update, p_text, p_chat,
          jsonb_build_object('force_reply', true, 'input_field_placeholder', left(p_placeholder, 64)))
  on conflict (key) do nothing;
  perform send_pending_alerts();
end $$;

-- The "/" menu: as in 20261214000005, plus a menu in each chat linked to a PC: every other PC and /help.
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

drop trigger if exists devices_refresh_commands on public.devices;
create trigger devices_refresh_commands after insert or delete or update of name, revoked_at, telegram_chat_id on public.devices
  for each statement execute function public.devices_refresh_commands();

-- telegram_update(): as in 20261214000005, plus chats linked to a PC (see the top).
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
  v_id bigint;
  dev devices;
  lc telegram_link_codes;
  v_ok text[] := '{}';
  v_bad text[] := '{}';
  v_inserted int;
  pc record;
  c_all_ask constant text := E'✍️ Message for all PCs';
  c_help constant text := E'To message a PC: tap it in the menu (the / button), or /all for every PC, then type your message.\nOr in one go: /hany Check the build\nYou can also reply to an alert about a PC.\n/pcs  list the PCs\n/link <code>  link a PC to this chat (the code is on the dashboard, PCs page)\nNever send passwords or sign-in codes.';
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
        perform telegram_ask(telegram_update.update_id, c_all_ask || E'\nType your message below.', 'Message for all PCs');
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
        perform telegram_ask(telegram_update.update_id, E'✍️ Message for ' || dev.name || E'\nType your message below.',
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

  begin
    perform send_message_core(dev.id, 'task', v_rest);
  exception when sqlstate '22023' then
    perform telegram_reply(telegram_update.update_id, E'⚠️ Not sent to ' || dev.name || ': ' || sqlerrm || '.');
    return 'refused';
  end;
  perform telegram_reply(telegram_update.update_id, E'✅ Sent to ' || dev.name || '.');
  return 'sent';
end $$;


revoke execute on function public.notify_as(uuid, jsonb), public.message_reply_core(uuid, bigint, text, boolean),
  public.telegram_ask(bigint, text, text, text), public.send_message_core(uuid, text, text, uuid, text),
  public.telegram_set_commands() from public, anon, authenticated;
revoke execute on function public.notify(text, jsonb), public.message_reply(text, bigint, text, boolean),
  public.telegram_update(bigint, jsonb) from public;
grant execute on function public.notify(text, jsonb), public.message_reply(text, bigint, text, boolean),
  public.telegram_update(bigint, jsonb) to anon;

select public.telegram_set_commands();
