create or replace function create_device(p_name text) returns text
language plpgsql security definer set search_path = public, extensions as $$
declare tok text;
begin
  if not is_admin() then
    raise exception 'admin only' using errcode = 'insufficient_privilege';
  end if;
  tok := 'cam_' || translate(rtrim(encode(gen_random_bytes(32), 'base64'), '='), '+/', '-_');
  insert into devices (name, token_hash)
    values (p_name, encode(digest(tok, 'sha256'), 'hex'));
  return tok;
end $$;

create or replace function revoke_device(p_id uuid) returns void
language plpgsql security definer set search_path = public, extensions as $$
begin
  if not is_admin() then
    raise exception 'admin only' using errcode = 'insufficient_privilege';
  end if;
  update devices set revoked_at = now() where id = p_id and revoked_at is null;
end $$;

create or replace function device_from_token(p_token text) returns devices
language sql security definer stable set search_path = public, extensions as $$
  select d.* from devices d
  where d.token_hash = encode(digest(p_token, 'sha256'), 'hex') and d.revoked_at is null;
$$;

revoke execute on function create_device(text), revoke_device(uuid), device_from_token(text) from public, anon;
revoke execute on function device_from_token(text) from authenticated;
grant execute on function create_device(text), revoke_device(uuid) to authenticated;
