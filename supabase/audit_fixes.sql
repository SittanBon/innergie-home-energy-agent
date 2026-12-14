-- innergie audit fixes (9 Dec 2026). Run in Supabase: SQL Editor -> New query -> Run. Safe to run more than once.
--  RISK-01: night switch-off and standby-killer suggestions never for "ask first" / never-on devices, and a tighter, idle-based limit
--  BUG-05:  green hours return source, last update, forecast horizon and the fixed-tariff note

-- 1. Insight suggestions: safety filter in front of the existing insight_facts (renamed to insight_facts_core, unchanged)
do $$
begin
  if not exists (select 1 from pg_proc where proname = 'insight_facts_core') then
    alter function insight_facts() rename to insight_facts_core;
  end if;
end;
$$;

create or replace function insight_facts()
returns jsonb
language plpgsql
stable
set search_path = public
as $$
declare
  f   jsonb := insight_facts_core();
  c   jsonb;
  v   jsonb := '[]'::jsonb;
  dev devices%rowtype;
  w   numeric;
begin
  for c in select x from jsonb_array_elements(coalesce(f -> 'candidates', '[]'::jsonb)) x loop
    if c ->> 'kind' in ('night', 'standby') and c -> 'action' is not null and jsonb_typeof(c -> 'action') = 'object' then
      select * into dev from devices where id = c -> 'action' ->> 'device_id';
      -- a computer or other sensitive device: power alone cannot tell "idle" from "working" -> no automatic suggestion
      continue when dev.id is null or dev.confirm_switch or dev.never_auto_on or dev.essential;
      w := (c -> 'facts' ->> 'night_watts')::numeric;
      if c ->> 'kind' = 'night' and w is not null then
        c := jsonb_set(c, '{action,only_if_below_w}', to_jsonb(ceil(w * 1.15 + 2)));
      end if;
    end if;
    v := v || jsonb_build_array(c);
  end loop;
  return jsonb_set(f, '{candidates}', v);
end;
$$;
revoke execute on function insight_facts() from public, anon, authenticated;
grant  execute on function insight_facts() to service_role;

-- 2. Green hours with source and freshness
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
    'message_en', format('Greenest time in the next 24 hours: %s %s–%s (about %s %% renewable power, %s g CO2/kWh). Right now: %s. With your fixed price every hour costs the same, so shifting saves CO2, not money.',
       case when (v_best.hour at time zone 'Europe/Berlin')::date = (now() at time zone 'Europe/Berlin')::date then 'today' else 'tomorrow' end,
       to_char(v_best.hour at time zone 'Europe/Berlin', 'HH24:MI'), to_char(v_best.hour_end at time zone 'Europe/Berlin', 'HH24:MI'),
       round(v_best.gsi), round(v_best.co2_g), coalesce(v_now.level, 'unknown')),
    'message_de', format('Grünste Zeit in den nächsten 24 Stunden: %s %s–%s Uhr (ca. %s %% Ökostrom, %s g CO2/kWh). Gerade: %s. Mit deinem Festpreis kostet jede Stunde gleich viel: Verschieben spart CO2, kein Geld.',
       case when (v_best.hour at time zone 'Europe/Berlin')::date = (now() at time zone 'Europe/Berlin')::date then 'heute' else 'morgen' end,
       to_char(v_best.hour at time zone 'Europe/Berlin', 'HH24:MI'), to_char(v_best.hour_end at time zone 'Europe/Berlin', 'HH24:MI'),
       round(v_best.gsi), round(v_best.co2_g),
       case v_now.level when 'green' then 'grün' when 'red' then 'rot' when 'yellow' then 'gelb' else 'unbekannt' end),
    'source', 'GrünstromIndex (Corrently) for your postcode',
    'updated_berlin', (select to_char(max(fetched_at) at time zone 'Europe/Berlin', 'DD.MM.YYYY HH24:MI') from grid_forecast),
    'forecast_until_berlin', (select to_char(max(hour) at time zone 'Europe/Berlin', 'DD.MM. HH24:00') from grid_forecast),
    'kind', 'forecast',
    'tariff_note_en', 'With a fixed tariff every hour costs the same: green hours save CO2, not money.',
    'tariff_note_de', 'Mit einem Festpreis-Tarif kostet jede Stunde gleich viel: grüne Stunden sparen CO2, kein Geld.');
end;
$$;


revoke execute on function green_hours() from public, anon;
grant  execute on function green_hours() to authenticated, service_role;

-- Tests
select jsonb_pretty(green_hours() - 'hours');
select c ->> 'id' as id, c -> 'action' ->> 'only_if_below_w' as limit_w from jsonb_array_elements(insight_facts() -> 'candidates') c;
