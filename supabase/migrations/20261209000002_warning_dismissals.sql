-- Dismissable device warnings. A dismissal stores the "fingerprint" of the problem
-- it was made for; the panel hides a warning only while the fingerprint still matches,
-- so a recurrence (new value) shows again.

alter table public.devices add column warn_no_limits_at timestamptz;
update public.devices set warn_no_limits_at = now() where warn_no_limits;

create function public.devices_stamp_no_limits() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if NEW.warn_no_limits and (TG_OP = 'INSERT' or not OLD.warn_no_limits) then
    NEW.warn_no_limits_at := now();
  elsif TG_OP = 'UPDATE' then
    NEW.warn_no_limits_at := OLD.warn_no_limits_at;
  end if;
  return NEW;
end $$;

create trigger devices_stamp_no_limits
  before insert or update on public.devices
  for each row execute function public.devices_stamp_no_limits();

create table public.warning_dismissals (
  device_id uuid not null references public.devices on delete cascade,
  kind text not null check (kind in ('unidentified', 'no_limits', 'outdated', 'quiet')),
  fingerprint text not null,
  dismissed_at timestamptz not null default now(),
  primary key (device_id, kind)
);

alter table public.warning_dismissals enable row level security;
create policy warning_dismissals_admin_select on public.warning_dismissals
  for select to authenticated using (public.is_admin());

create function public.dismiss_warning(p_device uuid, p_kind text, p_fingerprint text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'forbidden' using errcode = '42501'; end if;
  insert into warning_dismissals (device_id, kind, fingerprint)
  values (p_device, p_kind, p_fingerprint)
  on conflict (device_id, kind) do update
    set fingerprint = excluded.fingerprint, dismissed_at = now();
end $$;

revoke execute on function public.devices_stamp_no_limits() from public, anon, authenticated;
revoke execute on function public.dismiss_warning(uuid, text, text) from public, anon;
grant execute on function public.dismiss_warning(uuid, text, text) to authenticated;
