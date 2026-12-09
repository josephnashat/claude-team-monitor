-- Developer notifications: /notify-joe sends a message from a device; stored and queued to Telegram.
create table public.notifications (
  id bigserial primary key,
  device_id uuid references public.devices(id) on delete set null,
  account_id uuid references public.accounts(id) on delete set null,
  project text,
  text text not null,
  condition text,
  created_at timestamptz not null default now(),
  dismissed_at timestamptz
);
create index notifications_created_idx on public.notifications (created_at desc);
create index notifications_device_created_idx on public.notifications (device_id, created_at);

alter table public.notifications enable row level security;
create policy notifications_admin_select on public.notifications for select to authenticated using (is_admin());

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
    || case when v_cond is not null then E'\nCondition met: ' || v_cond else '' end;
  perform enqueue_alert('notify:' || v_id, msg);
  return 'ok';
end $$;

create or replace function public.dismiss_notification(p_id bigint) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'forbidden' using errcode = '42501'; end if;
  update notifications set dismissed_at = now() where id = p_id and dismissed_at is null;
end $$;

revoke execute on function public.notify(text, jsonb) from public;
grant execute on function public.notify(text, jsonb) to anon, authenticated;
revoke execute on function public.dismiss_notification(bigint) from public, anon;
grant execute on function public.dismiss_notification(bigint) to authenticated;
