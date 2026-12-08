-- Automatic assignment: marks an account in use on a device, frees it on logout or
-- when another account appears on that device, and logs every change.
create or replace function public.apply_assignment(p_account uuid, p_device uuid, p_session sessions, p_event text, p_reason text)
returns void language plpgsql security definer set search_path = public as $$
declare
  prev_id uuid;
  acct accounts;
  other_name text;
begin
  -- 1. Another account was current on this device: free it if it is still held here.
  select current_account_id into prev_id from devices where id = p_device;
  if prev_id is not null and prev_id <> p_account then
    update accounts set state = 'free', current_device_id = null, state_since = now()
    where id = prev_id and current_device_id = p_device;
    if found then
      insert into assignment_log (account_id, device_id, project, event, reason)
      select id, p_device, current_project, 'unassigned', 'other_account' from accounts where id = prev_id;
    end if;
  end if;

  -- 2.
  update devices set current_account_id = p_account where id = p_device;

  select * into acct from accounts where id = p_account;

  -- 3. Logout frees the account and the device.
  if p_event = 'session_end' and p_reason = 'logout' then
    update accounts set state = 'free', current_device_id = null, state_since = now() where id = p_account;
    insert into assignment_log (account_id, device_id, project, event, reason)
    values (p_account, p_device, acct.current_project, 'unassigned', 'logout');
    update devices set current_account_id = null where id = p_device;
    return;
  end if;

  if acct.state is distinct from 'in_use' or acct.current_device_id is distinct from p_device then
    -- 4. Newly in use on this device.
    update accounts set state = 'in_use', current_device_id = p_device,
      current_project = p_session.project, state_since = now() where id = p_account;
    insert into assignment_log (account_id, device_id, project, event, reason)
    values (p_account, p_device, p_session.project, 'assigned', 'sign_in');
  elsif acct.current_project is distinct from p_session.project then
    -- 5. Same device, different project.
    update accounts set current_project = p_session.project where id = p_account;
    insert into assignment_log (account_id, device_id, project, event)
    values (p_account, p_device, p_session.project, 'project_changed');
  end if;

  -- 6. Live session of the same account on another device.
  select d.name into other_name
  from sessions s join devices d on d.id = s.device_id
  where s.account_id = p_account and s.device_id <> p_device
    and s.state <> 'ended' and s.last_seen_at > now() - interval '10 minutes'
  order by s.last_seen_at desc limit 1;
  if other_name is not null then
    perform enqueue_alert('two_devices:' || p_account || ':' || current_date,
      acct.label || ' is open on two devices: ' || (select name from devices where id = p_device) || ' and ' || other_name || '.');
  end if;
end $$;

revoke execute on function public.apply_assignment(uuid, uuid, sessions, text, text) from public, anon, authenticated;
