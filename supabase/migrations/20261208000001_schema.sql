create extension if not exists citext with schema extensions;
create extension if not exists pgcrypto with schema extensions;

create table public.admins (
  user_id uuid primary key references auth.users on delete cascade
);

create table public.accounts (
  id uuid primary key default gen_random_uuid(),
  label text unique not null,
  email extensions.citext unique not null,
  account_uuid text,
  kind text not null check (kind in ('main','backup')),
  owner text,
  state text not null default 'free' check (state in ('free','in_use','possibly_free')),
  current_device_id uuid,
  current_project text,
  state_since timestamptz not null default now()
);

create table public.devices (
  id uuid primary key default gen_random_uuid(),
  name text unique not null,
  token_hash text unique not null,
  reporter_version text,
  created_at timestamptz not null default now(),
  last_seen_at timestamptz,
  revoked_at timestamptz,
  current_account_id uuid references public.accounts on delete set null,
  warn_unidentified_at timestamptz,
  warn_no_limits boolean not null default false,
  rl_window_start timestamptz,
  rl_count int not null default 0
);

alter table public.accounts
  add constraint accounts_current_device_fk
  foreign key (current_device_id) references public.devices on delete set null;

create table public.sessions (
  id bigserial primary key,
  session_id text not null,
  account_id uuid not null references public.accounts on delete cascade,
  device_id uuid references public.devices on delete set null,
  title text,
  cwd text,
  project text,
  branch text,
  computer text,
  win_user text,
  local_ip text,
  public_ip text,
  model text,
  cc_version text,
  state text not null default 'idle' check (state in ('idle','working','limited','ended')),
  started_at timestamptz not null default now(),
  last_seen_at timestamptz not null default now(),
  last_working_at timestamptz,
  ended_at timestamptz,
  end_reason text,
  input_tokens bigint not null default 0,
  output_tokens bigint not null default 0,
  cost_usd numeric(12,4) not null default 0,
  unique (session_id, account_id)
);

create table public.account_status (
  account_id uuid primary key references public.accounts on delete cascade,
  five_hour_pct numeric,
  five_hour_resets_at timestamptz,
  seven_day_pct numeric,
  seven_day_resets_at timestamptz,
  device_id uuid references public.devices on delete set null,
  reported_at timestamptz
);

create table public.limit_samples (
  account_id uuid not null references public.accounts on delete cascade,
  at timestamptz not null,
  five_hour_pct numeric,
  seven_day_pct numeric,
  primary key (account_id, at)
);

create table public.limit_events (
  id bigserial primary key,
  account_id uuid not null references public.accounts on delete cascade,
  device_id uuid references public.devices on delete set null,
  win text not null check (win in ('five_hour','seven_day','unknown')),
  at timestamptz not null default now(),
  resets_at timestamptz,
  unique (account_id, win, resets_at)
);

create table public.assignment_log (
  id bigserial primary key,
  account_id uuid not null references public.accounts on delete cascade,
  device_id uuid references public.devices on delete set null,
  project text,
  event text not null check (event in ('assigned','unassigned','project_changed')),
  reason text check (reason in ('sign_in','logout','other_account','timeout')),
  at timestamptz not null default now()
);

create table public.alerts (
  id bigserial primary key,
  key text unique not null,
  message text,
  created_at timestamptz not null default now(),
  sent_at timestamptz,
  request_id bigint
);

create table public.settings (
  id int primary key check (id = 1),
  weekly_alert_pct numeric not null default 80,
  idle_alert_hours numeric not null default 3,
  timeout_hours numeric not null default 24,
  retention_days int not null default 90,
  quiet_device_days int not null default 7,
  min_reporter_version text not null default '1.0.0',
  summary_dow int not null default 0,
  summary_hour int not null default 20,
  summary_tz text not null default 'UTC',
  telegram_chat_id text,
  last_summary_at timestamptz
);
insert into public.settings (id) values (1);

create function public.is_admin() returns boolean
language sql stable security definer set search_path = public, auth as $$
  select exists (select 1 from public.admins where user_id = auth.uid())
     and coalesce(auth.jwt() ->> 'aal', '') = 'aal2'
$$;
revoke all on function public.is_admin() from public;
grant execute on function public.is_admin() to authenticated;

do $$
declare t text;
begin
  foreach t in array array['accounts','devices','sessions','account_status','limit_samples',
                           'limit_events','assignment_log','alerts','admins','settings'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('create policy admin_all on public.%I for all to authenticated using (public.is_admin()) with check (public.is_admin())', t);
    execute format('grant select, insert, update, delete on public.%I to authenticated', t);
  end loop;
end $$;
grant usage on all sequences in schema public to authenticated;

alter publication supabase_realtime add table public.accounts, public.devices, public.sessions, public.account_status;
