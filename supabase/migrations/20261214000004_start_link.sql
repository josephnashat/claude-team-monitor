-- telegram_update(): as in 20261214000001, plus "/start 123456" links a PC like "/link 123456",
-- so the dashboard can show a one-tap link t.me/<bot>?start=<code>.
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
