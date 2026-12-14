-- INNERGIE smart energy: green hours (GrünstromIndex), "saved so far" and coverage of the household.
-- Run in Supabase: SQL Editor -> New query -> Run. Safe to run more than once.

alter table settings add column if not exists annual_kwh numeric;   -- yearly consumption from the electricity bill

-- 1. Green hours: hourly forecast of renewable share + CO2 for your postcode ------------------------
create table if not exists grid_forecast (
  hour       timestamptz primary key,
  gsi        numeric not null,          -- GrünstromIndex 0-100: share of renewable power in the region
  co2_g      numeric,                   -- g CO2 per kWh (standard electricity mix)
  fetched_at timestamptz not null default now()
);
alter table grid_forecast enable row level security;
drop policy if exists "auth read grid_forecast" on grid_forecast;
create policy "auth read grid_forecast" on grid_forecast for select to authenticated using (true);

-- n8n stores the forecast here (rows: [{hour, gsi, co2_g}, ...])
create or replace function save_grid_forecast(p_rows jsonb)
returns jsonb
language sql
set search_path = public
as $$
  with ins as (
    insert into grid_forecast (hour, gsi, co2_g, fetched_at)
    select (r ->> 'hour')::timestamptz, (r ->> 'gsi')::numeric, nullif(r ->> 'co2_g', '')::numeric, now()
    from jsonb_array_elements(p_rows) r
    where (r ->> 'hour') is not null and (r ->> 'gsi') is not null
    on conflict (hour) do update set gsi = excluded.gsi, co2_g = excluded.co2_g, fetched_at = now()
    returning 1
  ), del as (delete from grid_forecast where hour < now() - interval '3 days' returning 1)
  select jsonb_build_object('saved', (select count(*) from ins));
$$;

-- Next 24 hours, each hour green / yellow / red compared with the rest of the day, plus the greenest stretch
create or replace function green_hours()
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_lo numeric; v_hi numeric; v_rows jsonb; v_best record; v_now record; v_n int;
begin
  select count(*), min(gsi) + (max(gsi) - min(gsi)) * 0.33, min(gsi) + (max(gsi) - min(gsi)) * 0.66
    into v_n, v_lo, v_hi
  from grid_forecast where hour >= date_trunc('hour', now()) and hour < date_trunc('hour', now()) + interval '24 hours';
  if v_n < 6 then
    return jsonb_build_object('status', 'no_data', 'message_en', 'No green-power forecast available right now.',
                              'message_de', 'Gerade ist keine Grünstrom-Prognose verfügbar.');
  end if;

  select jsonb_agg(jsonb_build_object(
           'hour', to_char(hour at time zone 'Europe/Berlin', 'HH24:MI'),
           'gsi', round(gsi), 'co2_g', round(co2_g),
           'level', case when gsi >= v_hi then 'green' when gsi <= v_lo then 'red' else 'yellow' end) order by hour)
    into v_rows
  from grid_forecast where hour >= date_trunc('hour', now()) and hour < date_trunc('hour', now()) + interval '24 hours';

  with f as (
    select hour, gsi, co2_g from grid_forecast
    where hour >= date_trunc('hour', now()) and hour < date_trunc('hour', now()) + interval '24 hours'
  ), peak as (select hour, gsi from f order by gsi desc, hour limit 1),
  near as (select f.*, (f.gsi >= (select gsi from peak) - 5) as ok from f),
  grp as (select n.*, sum(case when ok then 0 else 1 end) over (order by hour) as g from near n)
  select min(hour) as hour, max(hour) + interval '1 hour' as hour_end, avg(gsi) as gsi, avg(co2_g) as co2_g into v_best
  from grp where ok and g = (select g from grp where hour = (select hour from peak));

  select gsi, co2_g, case when gsi >= v_hi then 'green' when gsi <= v_lo then 'red' else 'yellow' end as level into v_now
  from grid_forecast where hour = date_trunc('hour', now());

  return jsonb_build_object(
    'status', 'ok',
    'now', jsonb_build_object('gsi', round(v_now.gsi), 'co2_g', round(v_now.co2_g), 'level', v_now.level),
    'best_window', jsonb_build_object(
       'from', to_char(v_best.hour at time zone 'Europe/Berlin', 'HH24:MI'),
       'to',   to_char(v_best.hour_end at time zone 'Europe/Berlin', 'HH24:MI'),
       'day',  case when (v_best.hour at time zone 'Europe/Berlin')::date = (now() at time zone 'Europe/Berlin')::date then 'today' else 'tomorrow' end,
       'gsi', round(v_best.gsi), 'co2_g', round(v_best.co2_g)),
    'hours', v_rows,
    'message_en', format('Greenest time in the next 24 hours: %s %s–%s (about %s %% renewable power, %s g CO2/kWh). Right now: %s.',
       case when (v_best.hour at time zone 'Europe/Berlin')::date = (now() at time zone 'Europe/Berlin')::date then 'today' else 'tomorrow' end,
       to_char(v_best.hour at time zone 'Europe/Berlin', 'HH24:MI'), to_char(v_best.hour_end at time zone 'Europe/Berlin', 'HH24:MI'),
       round(v_best.gsi), round(v_best.co2_g), coalesce(v_now.level, 'unknown')),
    'message_de', format('Grünste Zeit in den nächsten 24 Stunden: %s %s–%s Uhr (ca. %s %% Ökostrom, %s g CO2/kWh). Gerade: %s.',
       case when (v_best.hour at time zone 'Europe/Berlin')::date = (now() at time zone 'Europe/Berlin')::date then 'heute' else 'morgen' end,
       to_char(v_best.hour at time zone 'Europe/Berlin', 'HH24:MI'), to_char(v_best.hour_end at time zone 'Europe/Berlin', 'HH24:MI'),
       round(v_best.gsi), round(v_best.co2_g),
       case v_now.level when 'green' then 'grün' when 'red' then 'rot' when 'yellow' then 'gelb' else 'unbekannt' end),
    'source', 'GrünstromIndex (Corrently) for your postcode');
end;
$$;

-- 2. Saved so far: energy your automations avoided ------------------------------------------------
-- For every switch-off done by an automation: the power right before (measured), times the time until the
-- device drew power again (or now), at most 24 hours per switch-off. Priced with your tariff.
create or replace function savings_summary()
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  with price as (
    select coalesce((select t.price_per_kwh_eur from settings s join tariffs t on t.id = s.selected_tariff_id where s.id = 1), 0.37) as p
  ), offs as (
    select a.id, a.ts, a.device_id, d.name,
      (select avg(r.power_w) from readings r where r.device_id = a.device_id
         and r.ts between a.ts - interval '20 minutes' and a.ts and r.power_w is not null) as w_before,
      (select min(r.ts) from readings r where r.device_id = a.device_id and r.ts > a.ts + interval '2 minutes' and r.power_w > 1) as back_on
    from audit_log a join devices d on d.id = a.device_id
    where a.triggered_by = 'automation' and a.action = 'switch_off' and a.status = 'done'
  ), calc as (
    select o.*, coalesce(o.w_before, 0) *
           extract(epoch from least(coalesce(o.back_on, now()), o.ts + interval '24 hours') - o.ts) / 3600 / 1000 as kwh
    from offs o
  )
  select jsonb_build_object(
    'switch_offs', count(*),
    'kwh', round(coalesce(sum(kwh), 0)::numeric, 3),
    'eur', round((coalesce(sum(kwh), 0) * (select p from price))::numeric, 2),
    'kwh_month', round(coalesce(sum(kwh) filter (where ts >= date_trunc('month', now() at time zone 'Europe/Berlin') at time zone 'Europe/Berlin'), 0)::numeric, 3),
    'eur_month', round((coalesce(sum(kwh) filter (where ts >= date_trunc('month', now() at time zone 'Europe/Berlin') at time zone 'Europe/Berlin'), 0) * (select p from price))::numeric, 2),
    'since', to_char(min(ts) at time zone 'Europe/Berlin', 'DD.MM.YYYY'),
    'by_device', coalesce((select jsonb_agg(jsonb_build_object('device', name, 'switch_offs', n, 'kwh', round(k::numeric, 3),
                                   'eur', round((k * (select p from price))::numeric, 2)) order by k desc)
                           from (select name, count(*) n, sum(kwh) k from calc group by name) x), '[]'::jsonb),
    'how', 'Measured power right before each automatic switch-off, times the hours until the device drew power again (max 24 h each), at your tariff.')
  from calc;
$$;

-- 3. Coverage: how much of the household do the monitored devices see? -----------------------------
create or replace function energy_coverage()
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  with m as (
    select sum(h.kwh) as kwh, greatest(least(extract(epoch from now() - min(h.hour)) / 86400, 14), 1) as days
    from hourly_usage h join devices d on d.id = h.device_id
    where h.hour >= now() - interval '14 days' and d.part_of is null
  )
  select jsonb_build_object(
    'annual_kwh_bill', s.annual_kwh,
    'monitored_kwh_per_year', round(m.kwh / m.days * 365),
    'percent', case when coalesce(s.annual_kwh, 0) > 0 then least(100, round(m.kwh / m.days * 365 / s.annual_kwh * 100)) end,
    'data_days', round(m.days::numeric, 1))
  from settings s, m where s.id = 1;
$$;

revoke execute on function save_grid_forecast(jsonb) from public, anon, authenticated;
grant  execute on function save_grid_forecast(jsonb) to service_role;
revoke execute on function green_hours()     from public, anon;
grant  execute on function green_hours()     to authenticated, service_role;
revoke execute on function savings_summary() from public, anon;
grant  execute on function savings_summary() to authenticated, service_role;
revoke execute on function energy_coverage() from public, anon;
grant  execute on function energy_coverage() to authenticated, service_role;

select savings_summary() as saved, energy_coverage() as coverage, green_hours() as green;
