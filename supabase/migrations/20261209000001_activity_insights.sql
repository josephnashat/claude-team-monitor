-- Activity buckets (15 minutes) fed by a trigger on sessions, and the overview_insights() RPC.

create table public.activity (
  account_id uuid not null references public.accounts on delete cascade,
  bucket timestamptz not null,
  project text not null default '',
  working boolean not null default false,
  tokens bigint not null default 0,
  cost_usd numeric(12,4) not null default 0,
  primary key (account_id, bucket, project)
);
create index activity_bucket_idx on public.activity (bucket);

alter table public.activity enable row level security;
create policy activity_admin_select on public.activity for select to authenticated using (public.is_admin());

create function public.record_activity() returns trigger
language plpgsql security definer set search_path = public as $$
-- Bookkeeping only: a failure here must never break report(), so every error becomes a warning.
--
-- Token and cost deltas are NEW - OLD of the session's cumulative totals, floored at 0.
-- Known double count: Claude Code's totals can drop (e.g. after /login or a restart that resets
-- the counters) and then rise again; the drop adds nothing, but the rise after it is counted again
-- because we cannot tell "new work after a reset" from "the same work re-reported". We prefer an
-- occasional over-count to missing real usage after a reset.
--
-- Deltas are clamped (tokens 1e11, cost 100000 USD per report) and computed in numeric, and the
-- bucket additions saturate at the column limits, so absurd totals cannot overflow.
declare
  v_idle numeric;
  v_working boolean;
  v_tokens bigint;
  v_cost numeric;
begin
  begin
    v_idle := coalesce((select idle_alert_hours from settings where id = 1), 3);
    v_working := NEW.state = 'working'
      and NEW.last_working_at is not null
      and NEW.last_working_at > now() - make_interval(secs => 2 * v_idle * 3600);
    v_tokens := least(greatest(0,
                  (NEW.input_tokens::numeric + NEW.output_tokens::numeric)
                  - coalesce(OLD.input_tokens::numeric + OLD.output_tokens::numeric, 0)),
                100000000000)::bigint;
    v_cost := least(greatest(0, NEW.cost_usd - coalesce(OLD.cost_usd, 0)), 100000);
    if v_working or v_tokens > 0 or v_cost > 0 then
      insert into activity as a (account_id, bucket, project, working, tokens, cost_usd)
      values (NEW.account_id,
              date_bin('15 minutes', now(), timestamptz '2000-01-01 00:00:00+00'),
              coalesce(NEW.project, ''), v_working, v_tokens, v_cost)
      on conflict (account_id, bucket, project) do update
        set working = a.working or excluded.working,
            tokens = least(a.tokens::numeric + excluded.tokens, 9223372036854775807)::bigint,
            cost_usd = least(a.cost_usd + excluded.cost_usd, 99999999.9999);
    end if;
  exception when others then
    raise warning 'record_activity: %', sqlerrm;
  end;
  return NEW;
end $$;

create trigger sessions_activity after insert or update on public.sessions
  for each row execute function public.record_activity();

create function public.prune_activity(p_now timestamptz default now()) returns void
language sql security definer set search_path = public as $$
  delete from activity where bucket < p_now - interval '90 days'
$$;

create function public.overview_insights() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  v_tz text;
  v_today date;
  v_week_start timestamptz;
  v_last_week_start timestamptz;
  v_res jsonb;
begin
  if not is_admin() then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  v_tz := safe_tz((select summary_tz from settings where id = 1));
  v_today := (now() at time zone v_tz)::date;
  v_week_start := date_trunc('week', now() at time zone v_tz) at time zone v_tz;
  v_last_week_start := date_trunc('week', (v_week_start at time zone v_tz) - interval '1 day') at time zone v_tz;

  select jsonb_build_object(
    'tz', v_tz,
    'limits_week', (select count(*)::int from limit_events where at >= v_week_start),
    'limits_last_week', (select count(*)::int from limit_events where at >= v_last_week_start and at < v_week_start),
    'tokens_week', (select least(coalesce(sum(tokens), 0), 9223372036854775807)::bigint from activity where bucket >= v_week_start),
    'cost_week', (select coalesce(sum(cost_usd), 0) from activity where bucket >= v_week_start),
    'today', (
      select coalesce(jsonb_agg(jsonb_build_object(
               'account_id', t.account_id, 'label', t.label, 'kind', t.kind, 'slots', t.slots)
               order by t.label), '[]'::jsonb)
        from (
          select a.id as account_id, a.label, a.kind,
                 jsonb_agg(s.slot order by s.slot) as slots
            from accounts a
            join (
              select distinct x.account_id,
                     (extract(hour from x.bucket at time zone v_tz)::int * 4
                      + (extract(minute from x.bucket at time zone v_tz)::int / 15)) as slot
                from activity x
               where x.working and x.bucket >= (v_today::timestamp at time zone v_tz)
                 and (x.bucket at time zone v_tz)::date = v_today
            ) s on s.account_id = a.id
           group by a.id, a.label, a.kind
        ) t
    ),
    'tokens_daily', (
      select jsonb_agg(jsonb_build_object('day', to_char(d.day, 'YYYY-MM-DD'), 'main', d.main, 'backup', d.backup)
                       order by d.day)
        from (
          select g.day::date as day,
                 least(coalesce(sum(x.tokens) filter (where a.kind = 'main'), 0), 9223372036854775807)::bigint as main,
                 least(coalesce(sum(x.tokens) filter (where a.kind = 'backup'), 0), 9223372036854775807)::bigint as backup
            from generate_series(v_today - 13, v_today, interval '1 day') g(day)
            left join activity x on x.bucket >= ((v_today - 13)::timestamp at time zone v_tz)
                              and (x.bucket at time zone v_tz)::date = g.day::date
            left join accounts a on a.id = x.account_id
           group by g.day
        ) d
    ),
    'projects', (
      select coalesce(jsonb_agg(jsonb_build_object('project', p.project, 'hours', p.hours, 'tokens', p.tokens)
                                order by p.hours desc, p.tokens desc, p.project), '[]'::jsonb)
        from (
          select case when project = '' then '(no project)' else project end as project,
                 count(*) filter (where working) / 4.0 as hours,
                 least(sum(tokens), 9223372036854775807)::bigint as tokens
            from activity
           where bucket >= v_week_start
           group by project
           order by 2 desc, 3 desc, 1
           limit 8
        ) p
    ),
    'backups', (
      select coalesce(jsonb_agg(jsonb_build_object('account_id', b.id, 'label', b.label, 'hours', b.hours)
                                order by b.label), '[]'::jsonb)
        from (
          select a.id, a.label,
                 (select count(distinct x.bucket) from activity x
                   where x.account_id = a.id and x.working and x.bucket >= v_week_start) / 4.0 as hours
            from accounts a
           where a.kind = 'backup'
        ) b
    )
  ) into v_res;
  return v_res;
end $$;

revoke execute on function public.record_activity(), public.prune_activity(timestamptz)
  from public, anon, authenticated;
revoke execute on function public.overview_insights() from public, anon;
grant execute on function public.overview_insights() to authenticated;
