-- A successful self-update now records the new reporter version on the device straight away, so the
-- dashboard (and send_message's version check) see it without waiting for the next Claude Code report.
-- Only moves forward: an "ok" for an older version never lowers the stored version.
create or replace function public.update_result(p_token text, p_version text, p_status text, p_reason text) returns text
language plpgsql security definer set search_path = public as $$
declare
  dev devices;
begin
  dev := device_from_token(p_token);
  if dev.id is null then return 'bad_token'; end if;
  if device_rpc_limited(dev.id) then return 'rate_limited'; end if;

  if p_version is null or p_version !~ '^[0-9]+\.[0-9]+\.[0-9]+$'
     or p_status is null or p_status not in ('ok', 'failed') then
    return 'bad_payload';
  end if;
  if p_status = 'ok' then
    if p_reason is not null then return 'bad_payload'; end if;
    update devices set reporter_version = p_version
     where id = dev.id and not version_at_least(reporter_version, p_version);
    perform enqueue_alert('update:' || dev.id || ':' || p_version || ':ok',
      E'⬆️ ' || dev.name || ' updated the reporter to ' || p_version);
  else
    if p_reason is null or p_reason not in ('hash_mismatch', 'version_mismatch', 'download_failed', 'install_failed') then
      return 'bad_payload';
    end if;
    perform enqueue_alert('update:' || dev.id || ':' || p_version || ':failed',
      E'⚠️ ' || dev.name || ': reporter update to ' || p_version || ' failed (' || p_reason || ')');
  end if;
  return 'ok';
end $$;

revoke execute on function public.update_result(text, text, text, text) from public;
grant execute on function public.update_result(text, text, text, text) to anon, authenticated;
