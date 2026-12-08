create extension if not exists pg_net;
create extension if not exists pg_cron;

-- The bot token lives only in vault.decrypted_secrets (name 'telegram_bot_token').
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
  select telegram_chat_id into v_chat from settings where id = 1;
  if nullif(v_token, '') is null or nullif(v_chat, '') is null then
    return 0;
  end if;

  for a in
    select id, message from alerts where sent_at is null order by created_at, id limit 20
    for update skip locked
  loop
    v_req := net.http_post(
      'https://api.telegram.org/bot' || v_token || '/sendMessage',
      jsonb_build_object('chat_id', v_chat, 'text', a.message));
    update alerts set request_id = v_req, sent_at = now() where id = a.id;
    v_n := v_n + 1;
  end loop;
  return v_n;
end $$;

create or replace function public.send_test_alert() returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if not is_admin() then
    raise exception 'admin only' using errcode = '42501';
  end if;
  perform enqueue_alert('test:' || extract(epoch from clock_timestamp())::bigint::text,
    E'\u2705 Claude monitor test alert');
  perform send_pending_alerts();
end $$;

revoke execute on function public.send_pending_alerts() from public, anon, authenticated;
revoke execute on function public.send_test_alert() from public, anon;
grant execute on function public.send_test_alert() to authenticated;

select cron.schedule('send-alerts', '* * * * *', 'select send_pending_alerts()');
