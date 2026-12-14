-- INNERGIE learning from behaviour (energy saving first).
-- Code/SQL learns and calculates, the LLM only phrases. Nothing is switched or set up without the user's OK.
--   1. Habit profile per device: weekday/weekend x hour -> in use or idle (from hourly_usage)
--   2. Month plan per device, weekday-aware (instead of a flat average)
--   3. Habit suggestions: recurring idle windows -> off rule (+ optional on rule), with saving and confidence
--   4. Adapting: if you switch a device back on after an automation again and again -> rule paused + notice
--   5. Learning status "X of 14 days" + one read function for dashboard and agent: get_habits()
-- Run in Supabase: SQL Editor -> New query -> Run. Safe to run more than once.

-- 0. Columns, state table, safety guard ------------------------------------------------------------
alter table devices           add column if not exists never_auto_on boolean not null default false;  -- may be switched off automatically, never on
alter table energy_plan_rules add column if not exists adapt_from    timestamptz;                      -- overrides before this time no longer count

-- The heater: automations may switch it off, never on (until now this rule only lived in the prompt)
update devices set never_auto_on = true
where (name ~* '(heater|heiz)' or id ~* 'heater') and not never_auto_on;

create table if not exists habit_suggestion_state (
  key      text primary key,               -- device:HH:MM:days
  state    text not null check (state in ('accepted', 'dismissed')),
  rule_ids bigint[],
  ts       timestamptz not null default now()
);
alter table habit_suggestion_state enable row level security;   -- only reachable through the functions below

create or replace function guard_never_auto_on()
returns trigger
language plpgsql
set search_path = public
as $$
declare v_name text;
begin
  if new.action = 'on' then
    select name into v_name from devices where id = new.device_id and never_auto_on;
    if v_name is not null then
      raise exception '% may be switched off automatically, but never on.', v_name;
    end if;
  end if;
  return new;
end;
$$;
drop trigger if exists trg_guard_never_auto_on on energy_plan_rules;
create trigger trg_guard_never_auto_on
before insert or update of action on energy_plan_rules
for each row execute function guard_never_auto_on();

-- 1. Habit grid: device x weekday/weekend x hour ------------------------------------------------------
-- "In use" in an hour = average power at least 1.5 x the device's idle level + 3 W
-- (idle level = 20th percentile of its hourly averages). Only finished hours count.
create or replace function habit_grid(p_days int default 14)
returns table (
  device_id   text,
  day_type    text,      -- weekday | weekend
  hr          int,       -- 0-23, Berlin time
  days_seen   int,       -- days with data in this hour
  days_used   int,       -- of those, days the device was in use
  use_share   numeric,   -- days_used / days_seen
  avg_kwh     numeric,   -- average kWh in this hour (all days with data)
  idle_kwh    numeric,   -- average kWh in this hour on idle days
  idle_w      numeric,   -- average power on idle days
  use_w       numeric    -- threshold used for "in use"
)
language sql
stable
security definer
set search_path = public
as $$
  with h as (
    select u.device_id, u.kwh, coalesce(u.avg_power_w, u.kwh * 1000) as w,
           (u.hour at time zone 'Europe/Berlin') as lt
    from hourly_usage u
    join devices d on d.id = u.device_id
    where u.hour >= now() - make_interval(days => least(greatest(p_days, 1), 60))
      and u.hour <  date_trunc('hour', now())
      and d.removed_at is null
  ), lvl as (
    select device_id, percentile_cont(0.2) within group (order by w) as idle_level
    from h where w is not null group by device_id
  ), x as (
    select h.device_id,
           case when extract(isodow from h.lt) in (6, 7) then 'weekend' else 'weekday' end as day_type,
           extract(hour from h.lt)::int as hr,
           h.lt::date as day, h.kwh, h.w,
           greatest(lvl.idle_level * 1.5 + 3, 3) as use_w
    from h join lvl using (device_id)
  )
  select device_id, day_type, hr,
         count(distinct day)::int,
         (count(distinct day) filter (where w >= use_w))::int,
         round((count(distinct day) filter (where w >= use_w))::numeric / nullif(count(distinct day), 0), 2),
         avg(kwh),
         avg(kwh) filter (where w < use_w),
         avg(w)   filter (where w < use_w),
         max(use_w)
  from x
  group by device_id, day_type, hr;
$$;

-- helper: {18,19,20,21,22} -> "18–23"; wraps around midnight: {22,23,0,1} -> "22–02"
create or replace function hours_to_ranges(p_hours int[])
returns text
language sql
immutable
as $$
  with h as (select distinct x as hr from unnest(p_hours) x where x between 0 and 23),
  full_day as (select count(*) = 24 as yes from h),
  start_at as (   -- start counting right after an hour that is NOT in the set, so ranges across midnight stay whole
    select coalesce(min(g), 0) as s from generate_series(0, 23) g where g not in (select hr from h)
  ),
  ord as (select hr, (hr - (select s from start_at) + 24) % 24 as pos from h),
  grp as (select hr, pos, pos - row_number() over (order by pos) as g from ord),
  rng as (
    select g, min(pos) as p0, count(*) as n,
           (array_agg(hr order by pos))[1] as first_hr
    from grp group by g
  )
  select case when (select yes from full_day) then 'all day'
              else string_agg(lpad(first_hr::text, 2, '0') || '–' || lpad(((first_hr + n) % 24)::text, 2, '0'), ', ' order by p0) end
  from rng;
$$;

-- 2. Learning status ------------------------------------------------------------------------------------
-- A day counts once at least 12 hours of it have data. Target: 14 days.
create or replace function learning_status()
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  with d as (
    select (hour at time zone 'Europe/Berlin')::date as day, count(distinct hour) as hrs
    from hourly_usage
    where hour >= now() - interval '14 days' and hour < date_trunc('hour', now())
    group by 1
  ), c as (
    select count(*) filter (where hrs >= 12) as days,
           count(*) filter (where hrs >= 12 and extract(isodow from day) <= 5) as weekdays,
           count(*) filter (where hrs >= 12 and extract(isodow from day) >= 6) as weekend_days,
           min(day) as since
    from d
  )
  select jsonb_build_object(
    'days', days, 'target_days', 14,
    'weekdays', weekdays, 'weekend_days', weekend_days,
    'since', to_char(since, 'DD.MM.YYYY'),
    'percent', least(100, round(days * 100.0 / 14)),
    'stage', case when days >= 14 then 'learned' when days >= 7 then 'learning' else 'early' end,
    'suggestions_ready', weekdays >= 3 or weekend_days >= 2,
    'text_en', format('Learning: %s of 14 days (%s weekdays, %s weekend days).', days, weekdays, weekend_days)
               || case when days < 7 then ' Early patterns only: suggestions have low or medium confidence.' else '' end,
    'text_de', format('Lernphase: %s von 14 Tagen (%s Werktage, %s Wochenendtage).', days, weekdays, weekend_days)
               || case when days < 7 then ' Erst frühe Muster: Vorschläge haben niedrige oder mittlere Sicherheit.' else '' end)
  from c;
$$;

-- 3. Month plan per device, weekday-aware ---------------------------------------------------------------
-- Rest of the month = for every remaining hour, the device's average kWh in that hour on that kind of day
-- (weekday or weekend; if one kind has no data yet, the other kind is used). Plus what was used so far.
-- Energy cost only, without the monthly base fee.
create or replace function month_plan()
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  with price as (
    select coalesce((select t.price_per_kwh_eur from settings s join tariffs t on t.id = s.selected_tariff_id where s.id = 1), 0.37) as p
  ), bounds as (
    select date_trunc('month', now() at time zone 'Europe/Berlin') at time zone 'Europe/Berlin' as m_start,
           (date_trunc('month', now() at time zone 'Europe/Berlin') + interval '1 month') at time zone 'Europe/Berlin' as m_end
  ), g as (select * from habit_grid(14)),
  fut as (
    select case when extract(isodow from gs at time zone 'Europe/Berlin') in (6, 7) then 'weekend' else 'weekday' end as day_type,
           extract(hour from gs at time zone 'Europe/Berlin')::int as hr
    from bounds, generate_series(date_trunc('hour', now()) + interval '1 hour', bounds.m_end - interval '1 hour', interval '1 hour') gs
  ), devs as (
    select d.id, d.name, d.part_of from devices d
    where d.removed_at is null and exists (select 1 from g where g.device_id = d.id)
  ), rest as (
    select dv.id,
           sum(coalesce(gs.avg_kwh, go.avg_kwh, 0)) as kwh,
           sum(coalesce(gs.avg_kwh, go.avg_kwh, 0)) filter (where f.day_type = 'weekday') as kwh_weekdays,
           sum(coalesce(gs.avg_kwh, go.avg_kwh, 0)) filter (where f.day_type = 'weekend') as kwh_weekend
    from devs dv
    cross join fut f
    left join g gs on gs.device_id = dv.id and gs.day_type = f.day_type and gs.hr = f.hr
    left join g go on go.device_id = dv.id and go.day_type <> f.day_type and go.hr = f.hr
    group by dv.id
  ), so_far as (
    select u.device_id as id, sum(u.kwh) as kwh
    from hourly_usage u, bounds where u.hour >= bounds.m_start
    group by u.device_id
  ), flat as (   -- old way, for comparison: average per day of the last 14 days x remaining days
    select u.device_id as id,
           sum(u.kwh) / greatest(least(extract(epoch from now() - min(u.hour)) / 86400, 14), 1) as kwh_day
    from hourly_usage u where u.hour >= now() - interval '14 days' group by u.device_id
  ), cover as (
    select u.device_id as id, count(distinct (u.hour at time zone 'Europe/Berlin')::date) as days, count(*) as hours
    from hourly_usage u where u.hour >= now() - interval '14 days' and u.hour < date_trunc('hour', now())
    group by u.device_id
  ), per_dev as (
    select dv.id, dv.name, dv.part_of,
           coalesce(cv.days, 0) as data_days, coalesce(cv.hours, 0) as data_hours,
           (coalesce(cv.days, 0) < 3 or coalesce(cv.hours, 0) < 48) as low_data,
           coalesce(sf.kwh, 0) as kwh_so_far,
           coalesce(r.kwh, 0) as kwh_rest,
           coalesce(r.kwh_weekdays, 0) as kwh_rest_weekdays,
           coalesce(r.kwh_weekend, 0) as kwh_rest_weekend,
           coalesce(sf.kwh, 0) + coalesce(r.kwh, 0) as kwh_month,
           coalesce(sf.kwh, 0) + coalesce(fl.kwh_day, 0) * (select count(*) from fut) / 24.0 as kwh_month_flat
    from devs dv
    left join rest r on r.id = dv.id
    left join so_far sf on sf.id = dv.id
    left join flat fl on fl.id = dv.id
    left join cover cv on cv.id = dv.id
  )
  select jsonb_build_object(
    'month', to_char(now() at time zone 'Europe/Berlin', 'YYYY-MM'),
    'remaining_days', round((select count(*) from fut) / 24.0, 1),
    'total_kwh_so_far', round(coalesce(sum(kwh_so_far) filter (where part_of is null), 0)::numeric, 2),
    'total_kwh_month', round(coalesce(sum(kwh_month) filter (where part_of is null), 0)::numeric, 2),
    'total_eur_month', round((coalesce(sum(kwh_month) filter (where part_of is null), 0) * (select p from price))::numeric, 2),
    'low_data_devices', coalesce(jsonb_agg(name order by name) filter (where low_data), '[]'::jsonb),
    'low_data_share_percent', round(100 * coalesce(sum(kwh_month) filter (where low_data and part_of is null), 0)
                                    / nullif(sum(kwh_month) filter (where part_of is null), 0)),
    'total_eur_month_flat_average', round((coalesce(sum(kwh_month_flat) filter (where part_of is null), 0) * (select p from price))::numeric, 2),
    'devices', coalesce(jsonb_agg(jsonb_build_object(
        'device', name,
        'kwh_so_far', round(kwh_so_far::numeric, 2),
        'kwh_rest_weekdays', round(kwh_rest_weekdays::numeric, 2),
        'kwh_rest_weekend', round(kwh_rest_weekend::numeric, 2),
        'kwh_month', round(kwh_month::numeric, 2),
        'eur_month', round((kwh_month * (select p from price))::numeric, 2),
        'included_in', (select name from devices where id = per_dev.part_of),
        'data_days', data_days, 'data_hours', data_hours,
        'low_data', low_data
      ) order by kwh_month desc) filter (where kwh_month > 0.005), '[]'::jsonb),
    'note', 'Energy cost only, without the base fee. Each remaining hour uses the device''s own average for that hour on weekdays or weekends (last 14 days). Devices with included_in are not added to the total. low_data = fewer than 3 days or 48 hours of data: that device''s number is a rough guess, say so.')
  from per_dev;
$$;

-- 4. Habit suggestions ------------------------------------------------------------------------------------
-- For every switchable, measured plug: the longest stretch of hours (at least 3) in which it is idle on
-- at least 85 % of the observed days of that kind (weekday/weekend), but still draws standby power.
-- Suggests: OFF at the start of the stretch, only if idle (never cuts while in use), and - if the device is
-- reliably used right after the stretch and may be switched on automatically - ON at the end.
-- Needs at least 3 weekdays / 2 weekend days of data for that kind of day.
create or replace function habit_suggestions()
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_price numeric;
  v_out   jsonb;
begin
  select coalesce((select t.price_per_kwh_eur from settings s join tariffs t on t.id = s.selected_tariff_id where s.id = 1), 0.37)
    into v_price;

  with g as (select * from habit_grid(14)),
  devs as (
    select d.* from devices d
    where d.removed_at is null and coalesce(d.controllable, false) and not d.essential
      and d.source = 'shelly' and d.address is not null
      and not d.never_auto_on   -- e.g. the heater: an off rule would break its own timer, and INNERGIE may not switch it back on
      -- clear gap between idle and use: in-use level (95th percentile of hourly averages) at least 2x the switch-off limit,
      -- otherwise "only if idle" could cut it while in use (e.g. a TV that draws 13-20 W both idle and on)
      and (select percentile_cont(0.95) within group (order by coalesce(u.avg_power_w, u.kwh * 1000))
           from hourly_usage u where u.device_id = d.id and u.hour >= now() - interval '14 days')
          >= 2 * coalesce((select max(g2.use_w) from g g2 where g2.device_id = d.id), 1e9)
  ),
  cells as (   -- every device x kind of day x hour, also hours without data (they are never "idle")
    select dv.id as device_id, dt.day_type, hh.hr,
           coalesce(g.days_seen, 0) as days_seen, coalesce(g.use_share, 1) as use_share,
           g.idle_kwh, g.idle_w, g.use_w,
           (coalesce(g.days_seen, 0) >= case dt.day_type when 'weekday' then 3 else 2 end
            and coalesce(g.use_share, 1) <= 0.15 and coalesce(g.idle_w, 0) >= 0.3) as idle
    from devs dv
    cross join (values ('weekday'), ('weekend')) dt(day_type)
    cross join generate_series(0, 23) hh(hr)
    left join g on g.device_id = dv.id and g.day_type = dt.day_type and g.hr = hh.hr
  ),
  doubled as (select c.*, c.hr + k * 24 as t from cells c cross join (values (0), (1)) v(k)),
  isl as (
    select d.*, t - row_number() over (partition by device_id, day_type, idle order by t) as grp
    from doubled d
  ),
  runs as (
    select device_id, day_type, min(t) as s, max(t) as e, count(*) as len,
           min(days_seen) as min_days, avg(use_share) as avg_share,
           sum(idle_kwh) as kwh_per_day, avg(idle_w) as idle_w, max(use_w) as use_w
    from isl where idle
    group by device_id, day_type, grp
    having min(t) < 24 and count(*) between 3 and 23
  ),
  best as (
    select r.*, row_number() over (partition by device_id, day_type order by len desc, s) as rn from runs r
  ),
  pick as (
    select b.*, b.s % 24 as off_hr, (b.e + 1) % 24 as on_hr,
           (select c.use_share from cells c where c.device_id = b.device_id and c.day_type = b.day_type and c.hr = (b.e + 1) % 24) as next_share,
           (case b.day_type when 'weekday' then 21.7 else 8.7 end) as days_month,
           least(b.min_days / (case b.day_type when 'weekday' then 10.0 else 4.0 end), 1) * (1 - b.avg_share) as conf
    from best b where rn = 1
  ),
  merged as (   -- same times on weekdays and weekends -> one rule for every day
    select device_id, off_hr, on_hr,
           case when count(*) = 2 then array[1,2,3,4,5,6,7]
                when max(day_type) = 'weekday' then array[1,2,3,4,5] else array[6,7] end as weekdays,
           string_agg(day_type, '+' order by day_type) as kinds,
           sum(kwh_per_day * days_month) as kwh_month,
           avg(idle_w) as idle_w, max(use_w) as use_w, min(len) as hours,
           min(next_share) as next_share, min(conf) as conf,
           min(min_days) as min_days, max(avg_share) as max_share,
           sum(case day_type when 'weekday' then min_days else 0 end) as wd_days,
           sum(case day_type when 'weekend' then min_days else 0 end) as we_days
    from pick
    group by device_id, off_hr, on_hr
  ),
  scored as (
    select m.*, dv.name, dv.confirm_switch, dv.never_auto_on,
           make_time(m.off_hr, 0, 0) as off_time, make_time(m.on_hr, 0, 0) as on_time,
           ceil(m.use_w) as only_if_below_w,
           m.kwh_month * v_price as eur_month,
           dv.id || ':' || lpad(m.off_hr::text, 2, '0') || ':00:' || array_to_string(m.weekdays, '') as key,
           (m.next_share >= 0.5 and not dv.never_auto_on and not dv.confirm_switch) as with_on
    from merged m join devs dv on dv.id = m.device_id
  )
  select coalesce(jsonb_agg(jsonb_build_object(
           'key', key, 'device_id', device_id, 'device', name,
           'off_at', to_char(off_time, 'HH24:MI'),
           'on_at', case when with_on then to_char(on_time, 'HH24:MI') end,
           'weekdays', weekdays,
           'days_text', case when kinds = 'weekday+weekend' then 'every day' when kinds = 'weekday' then 'Mon–Fri' else 'Sat–Sun' end,
           'only_if_below_w', only_if_below_w,
           'idle_w', round(idle_w::numeric, 1), 'idle_hours', hours,
           'saving_kwh_month', round(kwh_month::numeric, 2),
           'saving_eur_month', round(eur_month::numeric, 2),
           'confidence', case when conf >= 0.7 then 'high' when conf >= 0.4 then 'medium' else 'low' end,
           'based_on_days', min_days,
           'title', format('%s: off %s%s', name, to_char(off_time, 'HH24:MI'),
                           case when with_on then ' – on ' || to_char(on_time, 'HH24:MI') else '' end),
           'text_en', format('%s was idle from %s to %s (about %s W) on almost every one of the observed %s. Switching it off then, only if idle, saves about %s € a month.%s',
                             name, to_char(off_time, 'HH24:MI'), to_char(on_time, 'HH24:MI'), round(idle_w::numeric, 1),
                             case when kinds = 'weekday+weekend' then format('%s weekdays and %s weekend days', wd_days, we_days)
                                  when kinds = 'weekday' then format('%s weekdays', wd_days) else format('%s weekend days', we_days) end,
                             to_char(eur_month, 'FM990.00'),
                             case when not with_on and next_share >= 0.5 then format(' You switch it on yourself when you need it (usually from %s).', to_char(on_time, 'HH24:MI')) else '' end),
           'text_de', format('%s war an fast allen der %s beobachteten %s von %s bis %s Uhr im Leerlauf (ca. %s W). Dann ausschalten, nur im Leerlauf, spart etwa %s € im Monat.%s',
                             name,
                             case when kinds = 'weekday+weekend' then (wd_days + we_days)::text when kinds = 'weekday' then wd_days::text else we_days::text end,
                             case when kinds = 'weekday+weekend' then 'Tage' when kinds = 'weekday' then 'Werktage' else 'Wochenendtage' end,
                             to_char(off_time, 'HH24:MI'), to_char(on_time, 'HH24:MI'), round(idle_w::numeric, 1),
                             to_char(eur_month, 'FM990.00'),
                             case when not with_on and next_share >= 0.5 then format(' Einschalten machst du selbst, wenn du es brauchst (meist ab %s Uhr).', to_char(on_time, 'HH24:MI')) else '' end)
         ) order by eur_month desc), '[]'::jsonb)
    into v_out
  from scored s
  where eur_month >= 0.05
    and not exists (select 1 from habit_suggestion_state st where st.key = s.key)
    and not exists (   -- an off rule in (or near) this window already exists
      select 1 from energy_plan_rules p
      where p.device_id = s.device_id and p.status in ('active', 'paused') and p.action = 'off'
        and (p.rule_type = 'standby'
             or (p.rule_type = 'schedule' and p.weekdays && s.weekdays
                 and ((extract(hour from p.at_time)::int - s.off_hr + 24) % 24 < s.hours
                      or (s.off_hr - extract(hour from p.at_time)::int + 24) % 24 <= 1))));

  return v_out;
end;
$$;

-- Accept with one click: creates the rule(s) through add_automation (same checks as every rule)
create or replace function accept_habit_suggestion(p_key text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  s    jsonb;
  r1   jsonb;
  r2   jsonb;
  v_ids bigint[] := '{}';
  v_wd int[];
begin
  select x into s from jsonb_array_elements(habit_suggestions()) x where x ->> 'key' = p_key;
  if s is null then
    return jsonb_build_object('status', 'error', 'message', 'This suggestion is no longer available.');
  end if;
  select array_agg(v::int) into v_wd from jsonb_array_elements_text(s -> 'weekdays') v;

  r1 := add_automation(s ->> 'device_id', 'schedule', 'off', (s ->> 'off_at')::time, v_wd,
                       (s ->> 'only_if_below_w')::numeric);
  if r1 ->> 'status' <> 'added' then return r1; end if;
  v_ids := v_ids || (r1 ->> 'id')::bigint;

  if s ->> 'on_at' is not null then
    r2 := add_automation(s ->> 'device_id', 'schedule', 'on', (s ->> 'on_at')::time, v_wd);
    if r2 ->> 'status' = 'added' then v_ids := v_ids || (r2 ->> 'id')::bigint; end if;
  end if;

  update energy_plan_rules set created_by = 'habit' where id = any (v_ids);
  insert into habit_suggestion_state (key, state, rule_ids) values (p_key, 'accepted', v_ids)
  on conflict (key) do update set state = 'accepted', rule_ids = excluded.rule_ids, ts = now();

  return jsonb_build_object('status', 'added', 'rule_ids', v_ids,
    'message', format('Set up for %s: off at %s%s, %s (only if idle). Expected saving about %s € a month.',
                      s ->> 'device', s ->> 'off_at',
                      case when r2 ->> 'status' = 'added' then ', on at ' || (s ->> 'on_at') else '' end,
                      s ->> 'days_text', s ->> 'saving_eur_month'));
end;
$$;

create or replace function dismiss_habit_suggestion(p_key text)
returns jsonb
language sql
security definer
set search_path = public
as $$
  insert into habit_suggestion_state (key, state) values (p_key, 'dismissed')
  on conflict (key) do update set state = 'dismissed', ts = now();
  select jsonb_build_object('status', 'dismissed');
$$;

-- 5. Adapting: rules you keep overriding get paused ------------------------------------------------------
-- An override = after an automatic switch-off, the device is on again within 90 minutes (any way: app,
-- Telegram, Siri or the button on the plug) without an automation switching it on.
-- 2 overrides in 7 days, and at least half of the rule's switch-offs -> rule paused + notice (bell + push).
-- Turning the rule back on starts counting from zero. Called by n8n "Notifications" every 5 minutes.
create or replace function check_overrides()
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  r      record;
  v_runs int;
  v_back int;
  v_out  jsonb := '[]'::jsonb;
  v_msg  text;
begin
  for r in
    select p.*, d.name as dev_name
    from energy_plan_rules p join devices d on d.id = p.device_id
    where p.status = 'active' and p.action = 'off' and p.rule_type in ('schedule', 'standby') and d.removed_at is null
  loop
    with offs as (
      select a.ts from audit_log a
      where a.device_id = r.device_id and a.triggered_by = 'automation' and a.action = 'switch_off'
        and a.status = 'done' and a.session_id = 'rule-' || r.id
        and a.ts > greatest(now() - interval '7 days', coalesce(r.adapt_from, '-infinity'::timestamptz))
        and a.ts < now() - interval '5 minutes'
    )
    select count(*),
           count(*) filter (where exists (
             select 1 from readings rd
             where rd.device_id = r.device_id and rd.state = 'on'
               and rd.ts > o.ts + interval '2 minutes' and rd.ts < o.ts + interval '90 minutes'
               and not exists (select 1 from audit_log b
                               where b.device_id = r.device_id and b.triggered_by = 'automation'
                                 and b.action = 'switch_on' and b.status = 'done' and b.ts between o.ts and rd.ts)))
      into v_runs, v_back
    from offs o;

    continue when v_back < 2 or v_back * 2 < v_runs;

    v_msg := format('You switched %s back on %s times after the automation "%s" in the last days. INNERGIE paused it so it stops getting in your way. Turn it back on in Automations, or change the time.',
                    r.dev_name, v_back, (select automation_text(p) from energy_plan_rules p where p.id = r.id));
    update energy_plan_rules
    set status = 'paused', adapt_from = now(),
        last_result = format('Paused by INNERGIE: switched back on %s times', v_back)
    where id = r.id;
    insert into audit_log (device_id, action, triggered_by, reason, allowed, status, details)
    values (r.device_id, 'rule_paused', 'innergie',
            format('Automation paused for %s: you switched it back on %s times', r.dev_name, v_back),
            true, 'done', jsonb_build_object('rule_id', r.id, 'overrides', v_back, 'runs', v_runs));
    insert into alerts (ts, device_id, rule, level, title, message)
    values (now(), r.device_id, 'automation_adapted', 'warn', format('Automation paused: %s', r.dev_name), left(v_msg, 400));
    v_out := v_out || jsonb_build_object('rule_id', r.id, 'device', r.dev_name, 'overrides', v_back, 'runs', v_runs);
  end loop;

  return jsonb_build_object('paused', v_out);
end;
$$;

-- Rules turned back on by hand: count overrides from now on (wraps the existing set_automation_active)
create or replace function reset_adapt_on_reactivate()
returns trigger
language plpgsql
set search_path = public
as $$
begin
  if new.status = 'active' and old.status = 'paused' then
    new.adapt_from := now();
  end if;
  return new;
end;
$$;
drop trigger if exists trg_reset_adapt on energy_plan_rules;
create trigger trg_reset_adapt
before update of status on energy_plan_rules
for each row execute function reset_adapt_on_reactivate();

-- 6. One read function for dashboard and agent ---------------------------------------------------------
-- p_device: optional device name (same matching as switching). Habits per device as hour ranges.
create or replace function get_habits(p_device text default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_id   text;
  v_hab  jsonb;
  v_plan jsonb := month_plan();
  v_sugg jsonb := habit_suggestions();
begin
  if nullif(trim(coalesce(p_device, '')), '') is not null then
    v_id := match_device(p_device) ->> 'id';
    if v_id is null then
      return jsonb_build_object('status', 'error', 'message', format('There is no single device called "%s".', p_device));
    end if;
  end if;

  select coalesce(jsonb_agg(jsonb_build_object(
           'device', d.name,
           'in_use_weekdays', (select hours_to_ranges(array_agg(hr)) from habit_grid(14) g
                               where g.device_id = d.id and g.day_type = 'weekday' and g.use_share >= 0.5),
           'in_use_weekend',  (select hours_to_ranges(array_agg(hr)) from habit_grid(14) g
                               where g.device_id = d.id and g.day_type = 'weekend' and g.use_share >= 0.5),
           'idle_level_w',    (select round(avg(idle_w)::numeric, 1) from habit_grid(14) g where g.device_id = d.id)
         ) order by d.name), '[]'::jsonb)
    into v_hab
  from devices d
  where d.removed_at is null and (v_id is null or d.id = v_id)
    and exists (select 1 from hourly_usage u where u.device_id = d.id and u.hour > now() - interval '14 days');

  return jsonb_build_object(
    'learning', learning_status(),
    'habits', v_hab,
    'month_plan', case when v_id is null then v_plan
                       else jsonb_build_object('device', (select x from jsonb_array_elements(v_plan -> 'devices') x
                                                         where x ->> 'device' = (select name from devices where id = v_id)),
                                               'note', v_plan -> 'note') end,
    'suggestions', case when v_id is null then v_sugg
                        else coalesce((select jsonb_agg(x) from jsonb_array_elements(v_sugg) x where x ->> 'device_id' = v_id), '[]'::jsonb) end,
    'how', 'Habits: hours in which the device was in use on at least half of the observed days (last 14 days). Suggestions are only set up after the user clicks "Set it up" on the dashboard.');
end;
$$;

-- 7. Who may call what ----------------------------------------------------------------------------------
revoke execute on function habit_grid(int)                  from public, anon, authenticated;
grant  execute on function habit_grid(int)                  to service_role;
revoke execute on function learning_status()                from public, anon;
grant  execute on function learning_status()                to authenticated, service_role;
revoke execute on function month_plan()                     from public, anon;
grant  execute on function month_plan()                     to authenticated, service_role;
revoke execute on function habit_suggestions()              from public, anon;
grant  execute on function habit_suggestions()              to authenticated, service_role;
revoke execute on function accept_habit_suggestion(text)    from public, anon;
grant  execute on function accept_habit_suggestion(text)    to authenticated;              -- only a logged-in click, not the agent
revoke execute on function dismiss_habit_suggestion(text)   from public, anon;
grant  execute on function dismiss_habit_suggestion(text)   to authenticated, service_role;
revoke execute on function check_overrides()                from public, anon, authenticated;
grant  execute on function check_overrides()                to service_role;
revoke execute on function get_habits(text)                 from public, anon;
grant  execute on function get_habits(text)                 to authenticated, service_role;

-- Test
select jsonb_pretty(get_habits());
