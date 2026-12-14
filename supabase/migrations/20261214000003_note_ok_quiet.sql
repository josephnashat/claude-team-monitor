-- message_reply(): as in 20261214000001, but pressing OK on a reply that came back from another PC
-- (a note) does not send a "marked done" Telegram message to that PC's chat.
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
    elsif m.kind <> 'note' and nullif(sender.telegram_chat_id, '') is not null then
      perform enqueue_alert_to('message:' || m.id, E'✅ ' || dev.name || ' marked done: message from ' || sender.name
        || ' at ' || v_time, sender.telegram_chat_id);
    end if;
  end if;
  return 'ok';
end $$;
