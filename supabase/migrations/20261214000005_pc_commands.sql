-- Telegram: one command per PC (/hany, /joe2 ...) and /all, shown in the bot's "/" menu in Joe's chat.
-- Tapping a command alone makes the bot ask for the text (with Telegram's reply box opened);
-- "/hany Check the build" sends in one go. /msg <PC> <text> keeps working. The menu is refreshed
-- whenever a PC is added, renamed or removed.

alter table public.alerts add column if not exists reply_markup jsonb;

-- The Telegram command of a PC: its /notify- name with "_" for "-", at most 32 characters
-- (Telegram allows a-z, 0-9 and _). Null for names the bot already uses.
create or replace function public.telegram_cmd(p_name text) returns text
language sql immutable set search_path = public as $$
  select case when c in ('msg', 'all', 'pcs', 'link', 'help', 'start', '') then null else c end
    from (select left(replace(command_name(p_name), '-', '_'), 32) as c) x;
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
    select id, message, reply_markup, coalesce(nullif(chat_id, ''), v_chat) as chat from alerts
     where sent_at is null and coalesce(nullif(chat_id, ''), v_chat) is not null
     order by created_at, id limit 20
    for update skip locked
  loop
    v_req := net.http_post(
      'https://api.telegram.org/bot' || v_token || '/sendMessage',
      jsonb_build_object('chat_id', a.chat, 'text', a.message)
        || case when a.reply_markup is null then '{}'::jsonb else jsonb_build_object('reply_markup', a.reply_markup) end);
    update alerts set request_id = v_req, sent_at = now() where id = a.id;
    v_n := v_n + 1;
  end loop;
  return v_n;
end $$;

-- Asks Joe for the message text: Telegram opens the reply box on the bot's question.
create or replace function public.telegram_ask(p_update bigint, p_text text, p_placeholder text) returns void
language plpgsql security definer set search_path = public as $$
begin
  insert into alerts (key, message, reply_markup)
  values ('tg:' || p_update, p_text,
          jsonb_build_object('force_reply', true, 'input_field_placeholder', left(p_placeholder, 64)))
  on conflict (key) do nothing;
  perform send_pending_alerts();
end $$;

-- The "/" menu: other chats see /link and /help; Joe's chat sees a command per PC, /all, /pcs, /link, /help.
create or replace function public.telegram_set_commands() returns bigint
language plpgsql security definer set search_path = public, vault, net as $$
declare
  v_token text;
  v_owner text;
  v_cmds jsonb;
  v_req bigint;
begin
  select decrypted_secret into v_token from vault.decrypted_secrets where name = 'telegram_bot_token';
  if nullif(v_token, '') is null then raise exception 'no telegram_bot_token in the vault' using errcode = '22023'; end if;
  select nullif(telegram_chat_id, '') into v_owner from settings where id = 1;

  v_req := net.http_post('https://api.telegram.org/bot' || v_token || '/setMyCommands',
    jsonb_build_object('commands', jsonb_build_array(
      jsonb_build_object('command', 'link', 'description', 'Link a PC to this chat: /link <code>'),
      jsonb_build_object('command', 'help', 'description', 'How this bot works'))));
  if v_owner is null then return v_req; end if;

  select coalesce(jsonb_agg(jsonb_build_object('command', c, 'description', left('Message ' || name, 256)) order by c), '[]')
    into v_cmds
    from (select distinct on (telegram_cmd(name)) telegram_cmd(name) as c, name
            from devices where revoked_at is null and telegram_cmd(name) is not null
           order by telegram_cmd(name), created_at) d;
  v_cmds := coalesce((select jsonb_agg(x) from (select x from jsonb_array_elements(v_cmds) x limit 95) y), '[]'::jsonb)
    || jsonb_build_array(
      jsonb_build_object('command', 'all', 'description', 'Message every PC'),
      jsonb_build_object('command', 'pcs', 'description', 'List the PCs'),
      jsonb_build_object('command', 'link', 'description', 'Link a PC to this chat: /link <code>'),
      jsonb_build_object('command', 'help', 'description', 'How this bot works'));
  return net.http_post('https://api.telegram.org/bot' || v_token || '/setMyCommands',
    jsonb_build_object('commands', coalesce(v_cmds, '[]'::jsonb),
      'scope', jsonb_build_object('type', 'chat', 'chat_id',
        case when v_owner ~ '^-?\d+$' then to_jsonb(v_owner::bigint) else to_jsonb(v_owner) end)));
end $$;

-- Refresh the menu when PCs are added, renamed or removed. A failure never blocks the change.
create or replace function public.devices_refresh_commands() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  begin
    perform telegram_set_commands();
  exception when others then null;
  end;
  return null;
end $$;
drop trigger if exists devices_refresh_commands on public.devices;
create trigger devices_refresh_commands after insert or delete or update of name, revoked_at on public.devices
  for each statement execute function public.devices_refresh_commands();

-- telegram_update(): as in 20261214000004, plus the per-PC commands and /all asking for the text.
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
  dev devices;
  lc telegram_link_codes;
  v_ok text[] := '{}';
  v_bad text[] := '{}';
  v_inserted int;
  pc record;
  c_all_ask constant text := E'✍️ Message for all PCs';
  c_help constant text := E'To message a PC: tap it in the menu (the / button), or /all for every PC, then type your message.\nOr in one go: /hany Check the build\nYou can also reply to an alert about a PC.\n/pcs  list the PCs\n/link <code>  link a PC to this chat (the code is on the dashboard, PCs page)\nNever send passwords or sign-in codes.';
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

revoke execute on function public.telegram_cmd(text), public.telegram_ask(bigint, text, text),
  public.send_pending_alerts(), public.telegram_set_commands(), public.devices_refresh_commands()
  from public, anon, authenticated;
revoke execute on function public.telegram_update(bigint, jsonb) from public;
grant execute on function public.telegram_update(bigint, jsonb) to anon;

select public.telegram_set_commands();
