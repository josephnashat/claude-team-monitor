-- Delete a revoked device. History rows keep their data with device_id set to null
-- (sessions, notifications, assignment_log); per-device rows (switch requests, logins,
-- warning dismissals) go with it. An account still marked in use on it becomes free.
create or replace function public.delete_device(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
declare
  dev devices;
begin
  if not is_admin() then raise exception 'forbidden' using errcode = '42501'; end if;
  select * into dev from devices where id = p_id for update;
  if dev.id is null then raise exception 'device not found' using errcode = '22023'; end if;
  if dev.revoked_at is null then
    raise exception 'only revoked devices can be deleted' using errcode = '22023';
  end if;
  update accounts set state = 'free', current_device_id = null, state_since = now()
  where current_device_id = p_id;
  delete from devices where id = p_id;
end $$;

revoke execute on function public.delete_device(uuid) from public, anon;
grant execute on function public.delete_device(uuid) to authenticated;
