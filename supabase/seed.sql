-- Local development seed only (`npx supabase db reset`). Fake data; no admins or auth users.
insert into public.accounts (id, label, email, kind, owner, state, current_project, state_since) values
  ('00000000-0000-4000-a000-000000000001', 'main-1',   'main-1@example.com',   'main',   'Alex',  'in_use', 'billing-api', now() - interval '3 hours'),
  ('00000000-0000-4000-a000-000000000002', 'main-2',   'main-2@example.com',   'main',   'Sam',   'in_use', 'web-shop',    now() - interval '1 hour'),
  ('00000000-0000-4000-a000-000000000003', 'backup-1', 'backup-1@example.com', 'backup', null,    'free',   null,          now() - interval '2 days'),
  ('00000000-0000-4000-a000-000000000004', 'backup-2', 'backup-2@example.com', 'backup', null,    'free',   null,          now() - interval '5 days');

insert into public.devices (id, name, token_hash, reporter_version, last_seen_at, current_account_id) values
  ('00000000-0000-4000-b000-000000000001', 'pc-alex', encode(extensions.digest('cam_seed_throwaway_token_1', 'sha256'), 'hex'), '1.0.0', now(), '00000000-0000-4000-a000-000000000001'),
  ('00000000-0000-4000-b000-000000000002', 'pc-sam',  encode(extensions.digest('cam_seed_throwaway_token_2', 'sha256'), 'hex'), '1.0.0', now() - interval '2 hours', '00000000-0000-4000-a000-000000000002');

update public.accounts set current_device_id = '00000000-0000-4000-b000-000000000001' where label = 'main-1';
update public.accounts set current_device_id = '00000000-0000-4000-b000-000000000002' where label = 'main-2';

insert into public.sessions (session_id, account_id, device_id, title, cwd, project, branch, computer, win_user, state, started_at, last_seen_at, last_working_at, input_tokens, output_tokens, cost_usd) values
  ('seed-s1', '00000000-0000-4000-a000-000000000001', '00000000-0000-4000-b000-000000000001', 'Fix invoice rounding', 'C:\work\billing-api', 'billing-api', 'main', 'PC-ALEX', 'alex', 'working', now() - interval '2 hours', now() - interval '20 seconds', now() - interval '20 seconds', 120000, 45000, 3.2100),
  ('seed-s2', '00000000-0000-4000-a000-000000000001', '00000000-0000-4000-b000-000000000001', 'Review migration', 'C:\work\billing-api', 'billing-api', 'db-fix', 'PC-ALEX', 'alex', 'idle', now() - interval '3 hours', now() - interval '4 minutes', now() - interval '30 minutes', 40000, 12000, 0.9000),
  ('seed-s3', '00000000-0000-4000-a000-000000000002', '00000000-0000-4000-b000-000000000002', 'Checkout page', 'C:\work\web-shop', 'web-shop', 'main', 'PC-SAM', 'sam', 'idle', now() - interval '5 hours', now() - interval '2 hours', now() - interval '2 hours', 80000, 30000, 2.1000);

insert into public.account_status (account_id, five_hour_pct, five_hour_resets_at, seven_day_pct, seven_day_resets_at, device_id, reported_at) values
  ('00000000-0000-4000-a000-000000000001', 62, now() + interval '2 hours', 71, now() + interval '3 days', '00000000-0000-4000-b000-000000000001', now() - interval '20 seconds'),
  ('00000000-0000-4000-a000-000000000002', 20, now() + interval '4 hours', 35, now() + interval '5 days', '00000000-0000-4000-b000-000000000002', now() - interval '2 hours'),
  ('00000000-0000-4000-a000-000000000003', 0,  now() + interval '5 hours', 12, now() + interval '6 days', null, now() - interval '1 day'),
  ('00000000-0000-4000-a000-000000000004', 0,  now() + interval '5 hours', 55, now() + interval '2 days', null, now() - interval '1 day');

-- About 6 hours of samples every 15 minutes; main-1 climbs steadily.
insert into public.limit_samples (account_id, at, five_hour_pct, seven_day_pct)
select '00000000-0000-4000-a000-000000000001', now() - make_interval(mins => i * 15),
       greatest(0, 62 - i * 2), greatest(0, 71 - i * 0.75)
from generate_series(0, 23) i;
insert into public.limit_samples (account_id, at, five_hour_pct, seven_day_pct)
select '00000000-0000-4000-a000-000000000002', now() - make_interval(mins => i * 15),
       20, greatest(0, 35 - i * 0.1)
from generate_series(8, 23) i;

insert into public.limit_events (account_id, device_id, win, at, resets_at) values
  ('00000000-0000-4000-a000-000000000004', null, 'five_hour', now() - interval '1 day', now() - interval '19 hours');
