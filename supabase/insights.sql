-- INNERGIE AI insight: Supabase calculates the findings and their numbers, the AI only picks and words them.
-- Run in Supabase: SQL Editor -> New query -> Run. Safe to run more than once.

alter table settings add column if not exists insight_telegram boolean not null default true;

-- 1. Candidate findings with real numbers (last 7 days, your tariff) ----------------------
create or replace function insight_facts()
returns jsonb
language plpgsql
stable
set search_path = public
as $$
declare
  s       settings%rowtype;
  v_price numeric;
  v_since timestamptz := now() - interval '7 days';
  v_days  numeric;
  v_c     jsonb := '[]'::jsonb;
  r       record;
  p       jsonb;
  v_month_start timestamptz := date_trunc('month', now() at time zone 'Europe/Berlin') at time zone 'Europe/Berlin';
  v_total numeric;
  v_y     numeric;
  v_avg   numeric;
  v_n     int;
begin
  select * into s from settings where id = 1;
  select price_per_kwh_eur into v_price from tariffs where id = s.selected_tariff_id;
  v_price := coalesce(v_price, 0.37);
  select greatest(least(extract(epoch from (now() - min(hour))) / 86400.0, 7), 1) into v_days
  from hourly_usage where hour >= v_since;
  v_days := coalesce(v_days, 1);

  -- a) Standby: hours a plug idles far below its normal level (below a quarter of its 90th percentile)
  for r in
    with lvl as (
      select h.device_id, percentile_cont(0.9) within group (order by h.avg_power_w) as p90
      from hourly_usage h where h.hour >= v_since group by h.device_id
    )
    select d.id, d.name, count(*) as hours, sum(h.kwh) as kwh, avg(h.avg_power_w) as avg_w, max(h.avg_power_w) as max_w
    from hourly_usage h
    join devices d on d.id = h.device_id
    join lvl on lvl.device_id = h.device_id
    where h.hour >= v_since and d.source = 'shelly' and d.removed_at is null and d.part_of is null
      and h.avg_power_w > 0.3 and h.avg_power_w < greatest(1, lvl.p90 * 0.25) and h.avg_power_w < 40
      and not exists (select 1 from energy_plan_rules e
                      where e.device_id = d.id and e.rule_type = 'standby' and e.status = 'active')
    group by d.id, d.name
  loop
    continue when r.kwh / v_days * 30 * v_price < 0.3;
    v_c := v_c || jsonb_build_object(
      'id', 'standby_' || r.id, 'kind', 'standby', 'device', r.name,
      'facts', jsonb_build_object('standby_watts', round(r.avg_w, 1), 'standby_hours_per_day', round(r.hours / v_days, 1),
                                  'cost_eur_month', round(r.kwh / v_days * 30 * v_price, 2)),
      'saving_eur_month', round(r.kwh / v_days * 30 * v_price, 2),
      'action', jsonb_build_object('type', 'standby', 'device_id', r.id, 'below_w', ceil(r.max_w + 3), 'minutes', 30),
      'title', format('%s idles in standby', r.name),
      'text', format('%s draws about %s W while idle, %s hours a day. That costs about %s € a month. A standby killer switches it off automatically.',
                     r.name, round(r.avg_w, 1), round(r.hours / v_days, 1), to_char(r.kwh / v_days * 30 * v_price, 'FM990.00')));
  end loop;

  -- b) Night idle 00:00-06:00 per plug: on most nights, at a low (idle) level. Above 60 W it is real use, not waste.
  for r in
    with n as (
      select h.device_id, h.kwh, h.avg_power_w, (h.hour at time zone 'Europe/Berlin')::date as night
      from hourly_usage h
      where h.hour >= v_since and extract(hour from h.hour at time zone 'Europe/Berlin') < 6 and h.avg_power_w > 0.3
    ), tot as (
      select count(distinct (h.hour at time zone 'Europe/Berlin')::date) as nights from hourly_usage h
      where h.hour >= v_since and extract(hour from h.hour at time zone 'Europe/Berlin') < 6
    )
    select d.id, d.name, count(distinct n.night) as nights_on, max(tot.nights) as nights_total,
           sum(n.kwh) as kwh, avg(n.avg_power_w) as avg_w, max(n.avg_power_w) as max_w
    from n join devices d on d.id = n.device_id cross join tot
    where d.source = 'shelly' and d.removed_at is null and d.part_of is null and not coalesce(d.essential, false)
    group by d.id, d.name
    having count(*) >= count(distinct n.night) * 4                       -- on for most of each night
       and count(distinct n.night) >= greatest(2, ceil(max(tot.nights) * 0.6))   -- on most nights
       and avg(n.avg_power_w) <= 60
  loop
    continue when r.kwh / v_days * 30 * v_price < 0.3;
    v_c := v_c || jsonb_build_object(
      'id', 'night_' || r.id, 'kind', 'night', 'device', r.name,
      'facts', jsonb_build_object('night_watts', round(r.avg_w, 1), 'nights_on', r.nights_on, 'nights_total', r.nights_total,
                                  'night_cost_eur_month', round(r.kwh / v_days * 30 * v_price, 2)),
      'saving_eur_month', round(r.kwh / v_days * 30 * v_price, 2),
      'action', jsonb_build_object('type', 'schedule', 'device_id', r.id, 'switch', 'off', 'at', '00:30', 'only_if_below_w', ceil(r.avg_w * 1.2 + 2)),   -- just above the idle level: never cuts while in use
      'title', format('%s stays on at night', r.name),
      'text', format('On %s of the last %s nights %s stayed on between midnight and 6:00 at about %s W. That is about %s € a month. A switch-off at 00:30 (only if idle) stops it.',
                     r.nights_on, r.nights_total, r.name, round(r.avg_w, 1), to_char(r.kwh / v_days * 30 * v_price, 'FM990.00')));
  end loop;

  -- c) Biggest cost driver this month
  select sum(h.cost_eur) into v_total
  from hourly_usage h join devices d on d.id = h.device_id
  where h.hour >= v_month_start and d.part_of is null;
  if coalesce(v_total, 0) > 0 then
    select d.name, sum(h.cost_eur) as cost into r
    from hourly_usage h join devices d on d.id = h.device_id
    where h.hour >= v_month_start and d.part_of is null
    group by d.name order by 2 desc limit 1;
    v_c := v_c || jsonb_build_object(
      'id', 'top_device', 'kind', 'top_device', 'device', r.name,
      'facts', jsonb_build_object('cost_eur', round(r.cost, 2), 'share_percent', round(r.cost / v_total * 100)),
      'saving_eur_month', null, 'action', null,
      'title', format('%s is your biggest user', r.name),
      'text', format('%s caused %s %% of your monitored energy cost this month (%s €).',
                     r.name, round(r.cost / v_total * 100), to_char(r.cost, 'FM990.00')));
  end if;

  -- d) Budget
  p := get_month_projection();
  if coalesce(s.monthly_budget_eur, 0) > 0 and p is not null then
    v_c := v_c || jsonb_build_object(
      'id', 'budget', 'kind', 'budget', 'device', null,
      'facts', jsonb_build_object('projected_eur', (p ->> 'projected_month_eur')::numeric, 'budget_eur', s.monthly_budget_eur,
                                  'percent', round((p ->> 'projected_month_eur')::numeric / s.monthly_budget_eur * 100)),
      'saving_eur_month', null, 'action', null,
      'title', case when (p ->> 'projected_month_eur')::numeric > s.monthly_budget_eur then 'Over budget this month' else 'Within budget this month' end,
      'text', format('Your monitored devices are heading for %s € this month, %s %% of your %s € budget (incl. the base fee).',
                     to_char((p ->> 'projected_month_eur')::numeric, 'FM990.00'),
                     round((p ->> 'projected_month_eur')::numeric / s.monthly_budget_eur * 100), to_char(s.monthly_budget_eur, 'FM990.00')));
  end if;

  -- e) Yesterday vs. the days before: same devices on every day (fair comparison), at least 3 full days to compare with
  with days as (
    select (h.hour at time zone 'Europe/Berlin')::date as day, h.device_id, sum(h.kwh) as kwh, count(*) as hrs
    from hourly_usage h join devices d on d.id = h.device_id
    where d.part_of is null
      and h.hour >= (date_trunc('day', now() at time zone 'Europe/Berlin') - interval '8 days') at time zone 'Europe/Berlin'
      and h.hour <  date_trunc('day', now() at time zone 'Europe/Berlin') at time zone 'Europe/Berlin'
    group by 1, 2
  ), yday as (select (now() at time zone 'Europe/Berlin')::date - 1 as d),
  devs as (select device_id from days, yday where day = yday.d and hrs >= 20),
  full_days as (
    select day, sum(kwh) as kwh from days
    where device_id in (select device_id from devs) and hrs >= 20
    group by day having count(*) = (select count(*) from devs)
  )
  select (select kwh from full_days, yday where day = yday.d),
         (select avg(kwh) from full_days, yday where day < yday.d),
         (select count(*) from full_days, yday where day < yday.d)
  into v_y, v_avg, v_n;
  if v_n >= 3 and v_avg > 0 and v_y > 0 and abs(v_y - v_avg) / v_avg >= 0.10 then
    v_c := v_c || jsonb_build_object(
      'id', 'yesterday', 'kind', 'yesterday', 'device', null,
      'facts', jsonb_build_object('yesterday_kwh', round(v_y, 2), 'average_kwh', round(v_avg, 2), 'days_compared', v_n,
                                  'change_percent', abs(round((v_y - v_avg) / v_avg * 100))),
      'saving_eur_month', null, 'action', null,
      'title', case when v_y > v_avg then 'Yesterday was above average' else 'Yesterday was below average' end,
      'text', format('Yesterday your monitored devices used %s kWh, %s %% %s their average of %s kWh over the %s days before.',
                     round(v_y, 2), abs(round((v_y - v_avg) / v_avg * 100)), case when v_y > v_avg then 'above' else 'below' end, round(v_avg, 2), v_n));
  end if;

  return jsonb_build_object(
    'language', coalesce(s.language, 'auto'), 'user_name', s.user_name, 'chat_id', s.telegram_chat_id,
    'telegram', coalesce(s.insight_telegram, true), 'data_days', round(v_days, 1),
    'projection', p, 'candidates', v_c);
end;
$$;

-- 2. Store the chosen insight ---------------------------------------------------------------
create or replace function save_insight(p_summary text, p_tips jsonb)
returns jsonb
language plpgsql
set search_path = public
as $$
declare p jsonb := get_month_projection(); v_id bigint;
begin
  insert into insights (ts, period, summary, projected_month_eur, projected_low_eur, projected_high_eur, tips)
  values (now(), 'daily', left(p_summary, 600), (p ->> 'projected_month_eur')::numeric,
          (p ->> 'projected_low_eur')::numeric, (p ->> 'projected_high_eur')::numeric, p_tips)
  returning id into v_id;
  return jsonb_build_object('status', 'saved', 'id', v_id);
end;
$$;

-- 3. Dashboard: the latest insight (last 36 hours) ------------------------------------------
create or replace function latest_insight()
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select coalesce((
    select jsonb_build_object('id', i.id, 'time_berlin', to_char(i.ts at time zone 'Europe/Berlin', 'DD.MM. HH24:MI'),
                              'summary', i.summary, 'tips', i.tips)
    from insights i where i.ts > now() - interval '36 hours' order by i.ts desc limit 1), 'null'::jsonb);
$$;

revoke execute on function insight_facts()            from public, anon, authenticated;
grant  execute on function insight_facts()            to service_role;
revoke execute on function save_insight(text, jsonb)  from public, anon, authenticated;
grant  execute on function save_insight(text, jsonb)  to service_role;
revoke execute on function latest_insight()           from public, anon;
grant  execute on function latest_insight()           to authenticated, service_role;

select jsonb_pretty(insight_facts());
