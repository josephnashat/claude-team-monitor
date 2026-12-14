-- One-paste install: a one-time install code (XXX-XXX-XXX, 30 minutes, single use) that the
-- bootstrap script trades for a fresh device token. The code is never the token; only its SHA-256
-- is stored.

create table if not exists public.install_codes (
  device_id uuid primary key references public.devices on delete cascade,
  code_hash text not null unique,
  expires_at timestamptz not null
);
alter table public.install_codes enable row level security;

create table if not exists public.install_code_failures (
  at timestamptz not null default now()
);
create index if not exists install_code_failures_at_idx on public.install_code_failures (at);
alter table public.install_code_failures enable row level security;

-- Letters and digits that cannot be mixed up (no 0/O, 1/I/L); 9 of them is about 44 bits.
create or replace function public.install_code_normal(p_code text) returns text
language sql immutable set search_path = public as $$
  select upper(regexp_replace(coalesce(p_code, ''), '[^A-Za-z0-9]', '', 'g'));
$$;

create or replace function public.create_install_code(p_device uuid) returns text
language plpgsql security definer set search_path = public, extensions as $$
declare
  c_alpha constant text := 'ABCDEFGHJKMNPQRSTUVWXYZ23456789';
  v text := '';
  b bytea := gen_random_bytes(9);
  i int;
begin
  if not is_admin() then raise exception 'admin only' using errcode = 'insufficient_privilege'; end if;
  if not exists (select 1 from devices where id = p_device and revoked_at is null) then
    raise exception 'PC not found' using errcode = '22023';
  end if;
  for i in 0..8 loop
    v := v || substr(c_alpha, (get_byte(b, i) % char_length(c_alpha)) + 1, 1);
  end loop;
  delete from install_codes where device_id = p_device or expires_at < now();
  insert into install_codes (device_id, code_hash, expires_at)
  values (p_device, encode(digest(v, 'sha256'), 'hex'), now() + interval '30 minutes');
  return substr(v, 1, 3) || '-' || substr(v, 4, 3) || '-' || substr(v, 7, 3);
end $$;

create or replace function public.cancel_install_code(p_device uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'admin only' using errcode = 'insufficient_privilege'; end if;
  delete from install_codes where device_id = p_device;
end $$;

-- Called by the bootstrap script (anon). On success the PC gets a new token (any older one stops
-- working) plus the published reporter version and SHA-256. 20 failed tries per hour in total, then
-- redeeming pauses for the rest of the hour.
create or replace function public.redeem_install_code(p_code text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  v_norm text := install_code_normal(p_code);
  ic install_codes;
  dev devices;
  tok text;
  rel reporter_release;
begin
  -- One redeem at a time, so the failure count cannot be raced past.
  perform pg_advisory_xact_lock(hashtext('redeem_install_code'));
  if (select count(*) from install_code_failures where at > now() - interval '1 hour') >= 20 then
    return jsonb_build_object('error', 'paused');
  end if;
  delete from install_code_failures where at < now() - interval '1 day';

  if char_length(v_norm) = 9 then
    select * into ic from install_codes
     where code_hash = encode(digest(v_norm, 'sha256'), 'hex') and expires_at > now()
     for update;
  end if;
  if ic.device_id is not null then
    select * into dev from devices where id = ic.device_id and revoked_at is null for update;
  end if;
  if dev.id is null then
    insert into install_code_failures default values;
    return jsonb_build_object('error', 'bad_code');
  end if;

  tok := 'cam_' || translate(rtrim(encode(gen_random_bytes(32), 'base64'), '='), '+/', '-_');
  update devices set token_hash = encode(digest(tok, 'sha256'), 'hex') where id = dev.id;
  delete from install_codes where device_id = dev.id;
  select * into rel from reporter_release where id = 1;
  return jsonb_build_object('token', tok, 'name', dev.name, 'version', rel.version, 'sha256', rel.sha256);
end $$;

revoke execute on function public.install_code_normal(text) from public, anon;
revoke execute on function public.create_install_code(uuid), public.cancel_install_code(uuid) from public, anon;
grant execute on function public.create_install_code(uuid), public.cancel_install_code(uuid) to authenticated;
revoke execute on function public.redeem_install_code(text) from public;
grant execute on function public.redeem_install_code(text) to anon;
