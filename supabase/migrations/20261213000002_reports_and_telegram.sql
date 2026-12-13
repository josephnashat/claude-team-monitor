-- Reports and Telegram replies:
--   * usage_summary(): hours, tokens and limit hits per account, per PC and per day (Usage page).
--   * pc_health(): one row per PC with version, last report, last check and recent problems (PCs page).
--   * weekly_summary(): adds hours per PC and a "Needs attention" list.
--   * telegram_update(): Telegram calls this (webhook) when Joe writes to the bot. Joe can reply to an
--     alert about a PC, or use /msg <PC> <text> or /all <text>; the text becomes a message to that PC.
--     Checked: Telegram's secret header (vault 'telegram_webhook_secret') and Joe's chat id.
--   * send_message_core(): the checks and insert of send_message without the admin check, shared by
--     send_message (dashboard) and telegram_update.

create or replace function public.send_message_core(p_device uuid, p_kind text, p_text text,
  p_account uuid default null, p_session text default null) returns bigint
language plpgsql security definer set search_path = public as $$
declare
  dev devices;
  v_text text;
  v_id bigint;
begin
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

create or replace function public.send_message(p_device uuid, p_kind text, p_text text,
  p_account uuid default null, p_session text default null) returns bigint
language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'forbidden' using errcode = '42501'; end if;
  return send_message_core(p_device, p_kind, p_text, p_account, p_session);
end $$;

revoke execute on function public.send_message_core(uuid, text, text, uuid, text) from public, anon, authenticated;

-- ---- Usage page ----
create or replace function public.usage_summary(p_days int, p_tz text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_tz text := safe_tz(p_tz);
  v_to timestamptz := now();
  v_from timestamptz;
  v_accounts jsonb;
  v_devices jsonb;
  v_daily jsonb;
begin
  if not is_admin() then raise exception 'forbidden' using errcode = '42501'; end if;
  if p_days is null or p_days not between 1 and 90 then raise exception 'bad period' using errcode = '22023'; end if;
  v_from := v_to - make_interval(days => p_days);

  with s as (
    select s.account_id, s.device_id,
           greatest(s.started_at, v_from) as a, least(coalesce(s.ended_at, s.last_seen_at), v_to) as b,
           (s.started_at >= v_from) as started_in, coalesce(s.input_tokens, 0) + coalesce(s.output_tokens, 0) as tokens
      from sessions s
     where s.started_at < v_to and coalesce(s.ended_at, s.last_seen_at) > v_from
  )
  select coalesce(jsonb_agg(x order by x.kind_main desc, x.label), '[]') into v_accounts from (
    select a.label, a.kind, (a.kind = 'main') as kind_main,
      round(coalesce((select sum(extract(epoch from s.b - s.a)) from s where s.account_id = a.id), 0) / 3600.0, 1) as hours,
      coalesce((select sum(s.tokens) from s where s.account_id = a.id and s.started_in), 0) as tokens,
      (select count(*) from s where s.account_id = a.id and s.started_in) as sessions,
      (select count(*) from limit_events e where e.account_id = a.id and e.at >= v_from and e.at < v_to) as limit_hits
    from accounts a
  ) x;

  with s as (
    select s.device_id,
           greatest(s.started_at, v_from) as a, least(coalesce(s.ended_at, s.last_seen_at), v_to) as b,
           (s.started_at >= v_from) as started_in, coalesce(s.input_tokens, 0) + coalesce(s.output_tokens, 0) as tokens
      from sessions s
     where s.started_at < v_to and coalesce(s.ended_at, s.last_seen_at) > v_from
  )
  select coalesce(jsonb_agg(x order by x.hours desc, x.name), '[]') into v_devices from (
    select d.name,
      round(coalesce((select sum(extract(epoch from s.b - s.a)) from s where s.device_id = d.id), 0) / 3600.0, 1) as hours,
      coalesce((select sum(s.tokens) from s where s.device_id = d.id and s.started_in), 0) as tokens,
      (select count(*) from s where s.device_id = d.id and s.started_in) as sessions,
      (select count(*) from limit_events e where e.device_id = d.id and e.at >= v_from and e.at < v_to) as limit_hits
    from devices d where d.revoked_at is null
  ) x;

  -- Hours per account per local day (sessions split at local midnight).
  with days as (
    select g::date as day,
           (g::timestamp at time zone v_tz) as d0, ((g + interval '1 day')::timestamp at time zone v_tz) as d1
      from generate_series((v_from at time zone v_tz)::date, (v_to at time zone v_tz)::date, interval '1 day') g
  ), parts as (
    select dy.day, s.account_id,
           extract(epoch from least(coalesce(s.ended_at, s.last_seen_at), v_to, dy.d1) - greatest(s.started_at, v_from, dy.d0)) as secs
      from days dy join sessions s
        on s.started_at < least(dy.d1, v_to) and coalesce(s.ended_at, s.last_seen_at) > greatest(dy.d0, v_from)
  )
  select coalesce(jsonb_agg(jsonb_build_object('day', p.day, 'label', a.label, 'kind', a.kind, 'hours', p.hours)
           order by p.day, a.label), '[]') into v_daily
    from (select day, account_id, round(sum(secs) / 3600.0, 2) as hours from parts where secs > 0 group by day, account_id) p
    join accounts a on a.id = p.account_id;

  return jsonb_build_object('tz', v_tz, 'from', v_from, 'to', v_to,
    'accounts', v_accounts, 'devices', v_devices, 'daily', v_daily);
end $$;

-- ---- PCs page ----
create or replace function public.pc_health() returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_latest text;
  v_out jsonb;
begin
  if not is_admin() then raise exception 'forbidden' using errcode = '42501'; end if;
  select version into v_latest from reporter_release where id = 1;
  select coalesce(jsonb_agg(jsonb_build_object(
      'id', d.id, 'name', d.name, 'reporter_version', d.reporter_version,
      'outdated', v_latest is not null and not version_at_least(d.reporter_version, v_latest),
      'last_seen_at', d.last_seen_at, 'last_poll_at', d.last_poll_at, 'created_at', d.created_at,
      'open_messages', (select count(*) from messages m where m.device_id = d.id and m.cancelled_at is null
                          and m.expired_at is null and m.done_at is null and m.replied_at is null),
      'signed_in', (select coalesce(jsonb_agg(a.label order by a.label), '[]') from device_logins l
                      join accounts a on a.id = l.account_id where l.device_id = d.id and l.signed_in),
      'problems', (select coalesce(jsonb_agg(jsonb_build_object('at', al.created_at, 'text', al.message)
                      order by al.created_at desc), '[]')
                     from (select * from alerts al
                            where (al.key like 'update:' || d.id || ':%:failed' or al.key like 'stalled:' || d.id || ':%')
                              and al.created_at > now() - interval '7 days'
                            order by al.created_at desc limit 5) al)
    ) order by d.name), '[]') into v_out
    from devices d where d.revoked_at is null;
  return jsonb_build_object('latest', v_latest, 'devices', v_out);
end $$;

revoke execute on function public.usage_summary(int, text), public.pc_health() from public, anon;
grant execute on function public.usage_summary(int, text), public.pc_health() to authenticated;

-- ---- Weekly summary: as in 20261208000007, plus hours per PC and "Needs attention" ----
create or replace function public.weekly_summary(p_from timestamptz, p_to timestamptz) returns text
language plpgsql security definer set search_path = public as $$
declare
  v_out text;
  v_tz text;
  v_dev text;
  v_k int;
  v_latest text;
  v_line text;
  r record;
begin
  select summary_tz into v_tz from settings where id = 1;
  v_tz := safe_tz(v_tz);
  v_out := E'\U0001F4CA Weekly Claude usage ' || to_char(p_from at time zone v_tz, 'YYYY-MM-DD')
    || E'–' || to_char(p_to at time zone v_tz, 'YYYY-MM-DD');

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

  -- Hours per PC (busiest first).
  select string_agg(x.name || ' ' || x.hours || 'h', ', ' order by x.hours desc, x.name) into v_line
    from (select d.name, round(sum(extract(epoch from
                   least(coalesce(s.ended_at, s.last_seen_at), p_to) - greatest(s.started_at, p_from))) / 3600.0, 1) as hours
            from sessions s join devices d on d.id = s.device_id
           where s.started_at < p_to and coalesce(s.ended_at, s.last_seen_at) > p_from
           group by d.name) x
   where x.hours > 0;
  if v_line is not null then
    v_out := v_out || E'\nBy PC: ' || v_line;
  end if;

  -- PCs that need attention now.
  select version into v_latest from reporter_release where id = 1;
  select string_agg(d.name || ' (' || concat_ws('; ',
           case when d.last_seen_at is null or d.last_seen_at < p_to - interval '7 days' then 'not seen for 7+ days' end,
           case when v_latest is not null and not version_at_least(d.reporter_version, v_latest)
                then 'reporter ' || coalesce(d.reporter_version, 'unknown') || ', latest ' || v_latest end,
           case when d.last_poll_at < p_to - interval '30 minutes' and d.last_seen_at > p_to - interval '1 day'
                then 'background check stopped' end) || ')', ', ' order by d.name) into v_line
    from devices d
   where d.revoked_at is null
     and (d.last_seen_at is null or d.last_seen_at < p_to - interval '7 days'
          or (v_latest is not null and not version_at_least(d.reporter_version, v_latest))
          or (d.last_poll_at < p_to - interval '30 minutes' and d.last_seen_at > p_to - interval '1 day'));
  v_out := v_out || E'\nNeeds attention: ' || coalesce(v_line, 'nothing');
  return v_out;
end $$;

-- ---- Telegram replies ----
create table if not exists public.telegram_updates (
  update_id bigint primary key,
  received_at timestamptz not null default now()
);
alter table public.telegram_updates enable row level security;

-- The PC a Telegram alert is about: the device whose name appears first in its first line
-- (longest name wins a tie, so "Joseph-Work" beats "Joseph").
create or replace function public.telegram_alert_device(p_text text) returns devices
language sql stable security definer set search_path = public as $$
  select d.* from devices d
   where d.revoked_at is null and strpos(split_part(coalesce(p_text, ''), E'\n', 1), d.name) > 0
   order by strpos(split_part(p_text, E'\n', 1), d.name), char_length(d.name) desc
   limit 1;
$$;

create or replace function public.telegram_reply(p_update bigint, p_text text) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform enqueue_alert('tg:' || p_update, p_text);
  perform send_pending_alerts();
end $$;

-- Telegram webhook (PostgREST maps the update's JSON keys to these parameters; the webhook only
-- asks for "message" updates). Always returns normally, so Telegram does not retry.
create or replace function public.telegram_update(update_id bigint, message jsonb default null) returns text
language plpgsql security definer set search_path = public, vault as $$
declare
  v_secret text;
  v_given text;
  v_chat text;
  v_text text;
  v_cmd text;
  v_rest text;
  v_name text;
  dev devices;
  v_ok text[] := '{}';
  v_bad text[] := '{}';
  v_inserted int;
  pc record;
  c_help constant text := E'To message a PC: reply to an alert about it, or write\n/msg <PC> <text>  (one PC)\n/all <text>  (every PC)\n/pcs  (list the PCs)\nNever send passwords or sign-in codes.';
begin
  select decrypted_secret into v_secret from vault.decrypted_secrets where name = 'telegram_webhook_secret';
  begin
    v_given := current_setting('request.headers', true)::json ->> 'x-telegram-bot-api-secret-token';
  exception when others then
    v_given := null;
  end;
  if nullif(v_secret, '') is null or v_given is null or v_given <> v_secret then return 'forbidden'; end if;

  select telegram_chat_id into v_chat from settings where id = 1;
  if message is null or nullif(v_chat, '') is null or (message -> 'chat' ->> 'id') is distinct from v_chat then
    return 'ignored';
  end if;

  insert into telegram_updates (update_id) values (telegram_update.update_id) on conflict do nothing;
  get diagnostics v_inserted = row_count;
  if v_inserted = 0 then return 'duplicate'; end if;
  delete from telegram_updates where received_at < now() - interval '7 days';

  v_text := btrim(coalesce(message ->> 'text', ''), E' \t\r\n');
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
                 else ' (cannot receive messages: reporter ' || coalesce(d.reporter_version, 'unknown') || ')' end,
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
    select * into dev from devices where lower(name) = lower(v_name) and revoked_at is null limit 1;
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

-- Points the bot's webhook at telegram_update. Run once by the owner (SQL editor or CLI): the bot
-- token and the secret stay in the vault. p_url is the PostgREST URL of telegram_update with the
-- public anon key as the apikey query parameter.
create or replace function public.telegram_set_webhook(p_url text) returns bigint
language plpgsql security definer set search_path = public, vault, net, extensions as $$
declare
  v_token text;
  v_secret text;
begin
  select decrypted_secret into v_token from vault.decrypted_secrets where name = 'telegram_bot_token';
  if nullif(v_token, '') is null then raise exception 'no telegram_bot_token in the vault' using errcode = '22023'; end if;
  select decrypted_secret into v_secret from vault.decrypted_secrets where name = 'telegram_webhook_secret';
  if v_secret is null then
    v_secret := encode(gen_random_bytes(32), 'hex');
    perform vault.create_secret(v_secret, 'telegram_webhook_secret', 'Telegram webhook secret_token');
  end if;
  -- The command menu shown when Joe types "/" in the chat.
  perform net.http_post('https://api.telegram.org/bot' || v_token || '/setMyCommands',
    jsonb_build_object('commands', jsonb_build_array(
      jsonb_build_object('command', 'msg', 'description', 'Message one PC: /msg <PC> <text>'),
      jsonb_build_object('command', 'all', 'description', 'Message every PC: /all <text>'),
      jsonb_build_object('command', 'pcs', 'description', 'List the PCs'),
      jsonb_build_object('command', 'help', 'description', 'How to message a PC'))));
  return net.http_post('https://api.telegram.org/bot' || v_token || '/setWebhook',
    jsonb_build_object('url', p_url, 'secret_token', v_secret, 'allowed_updates', jsonb_build_array('message'),
                       'drop_pending_updates', true));
end $$;

revoke execute on function public.telegram_alert_device(text), public.telegram_reply(bigint, text),
  public.telegram_set_webhook(text) from public, anon, authenticated;
revoke execute on function public.telegram_update(bigint, jsonb) from public;
grant execute on function public.telegram_update(bigint, jsonb) to anon;

-- notify(): as in 20261209000004, but the condition line says "Condition:" (the status says whether it was met).
create or replace function public.notify(p_token text, p_payload jsonb) returns text
language plpgsql security definer set search_path = public, extensions as $$  -- extensions: citext operators
declare
  dev devices;
  v_text text;
  v_cond text;
  v_project text;
  v_email text;
  acct accounts;
  v_id bigint;
  msg text;
begin
  dev := device_from_token(p_token);
  if dev.id is null then return 'bad_token'; end if;

  if jsonb_typeof(p_payload) is distinct from 'object' then return 'bad_payload'; end if;
  if jsonb_typeof(p_payload->'text') is distinct from 'string' then return 'bad_payload'; end if;
  if jsonb_typeof(p_payload->'condition') not in ('string', 'null') and p_payload ? 'condition' then return 'bad_payload'; end if;
  if jsonb_typeof(p_payload->'project') not in ('string', 'null') and p_payload ? 'project' then return 'bad_payload'; end if;
  if jsonb_typeof(p_payload->'account') not in ('object', 'null') and p_payload ? 'account' then return 'bad_payload'; end if;
  if jsonb_typeof(p_payload->'account') = 'object'
     and jsonb_typeof(p_payload->'account'->'email') not in ('string', 'null')
     and (p_payload->'account') ? 'email' then return 'bad_payload'; end if;

  -- Blank checks trim spaces, tabs and line breaks.
  v_text := left(btrim(p_payload->>'text', E' \t\r\n'), 500);
  if v_text = '' then return 'bad_payload'; end if;
  v_cond := left(nullif(btrim(p_payload->>'condition', E' \t\r\n'), ''), 200);
  v_project := left(nullif(btrim(p_payload->>'project', E' \t\r\n'), ''), 200);
  v_email := nullif(btrim(p_payload->'account'->>'email', E' \t\r\n'), '');

  -- Serialize concurrent calls from one device, then rate limit: 20 per rolling hour.
  perform 1 from devices where id = dev.id for update;
  if (select count(*) from notifications where device_id = dev.id and created_at > now() - interval '1 hour') >= 20 then
    return 'rate_limited';
  end if;

  if v_email is not null then
    select * into acct from accounts where email = v_email::citext;
  end if;

  insert into notifications (device_id, account_id, project, text, condition)
  values (dev.id, acct.id, v_project, v_text, v_cond)
  returning id into v_id;

  msg := E'\U0001F4E3 ' || dev.name || E' \u00b7 ' || coalesce(acct.label, 'unknown account')
    || ' (' || coalesce(v_project, 'no project') || '): ' || v_text
    || case when v_cond is not null then E'\nCondition: ' || v_cond else '' end;
  perform enqueue_alert('notify:' || v_id, msg);
  return 'ok';
end $$;
