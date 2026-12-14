-- get_hourly_usage v2: per hour for the last N hours (Berlin time), PLUS totals and kWh per device
-- for the whole window, so the agent never has to guess device numbers.
-- Run in Supabase: SQL Editor -> New query -> Run. Keeps the existing grants.
create or replace function get_hourly_usage(p_hours int default 6)
returns jsonb
language sql
stable
as $$
  with hours as (
    select generate_series(
      date_trunc('hour', now()) - (least(greatest(p_hours, 1), 48) - 1) * interval '1 hour',
      date_trunc('hour', now()),
      interval '1 hour'
    ) as hour
  ),
  win as (select min(hour) as start_hour from hours),
  usage_rows as (
    select h.hour, h.device_id, d.name, d.part_of, h.kwh, h.cost_eur
    from hourly_usage h
    join devices d on d.id = h.device_id
    where h.hour >= (select start_hour from win)
  ),
  per_device_hour as (
    select hour, name, kwh, cost_eur,
           row_number() over (partition by hour order by kwh desc) as rn
    from usage_rows
    where part_of is null
  ),
  per_hour as (
    select hour,
           sum(kwh)      as kwh,
           sum(cost_eur) as cost,
           max(case when rn = 1 and kwh > 0 then name end) as top_device
    from per_device_hour
    group by hour
  ),
  per_device as (
    select name, part_of, sum(kwh) as kwh, sum(cost_eur) as cost
    from usage_rows
    group by name, part_of
  )
  select jsonb_build_object(
    'note', 'Energy costs only, without the monthly base fee. The current hour is still running. Device numbers are for the whole window; devices with included_in are part of another device and are not added to the total.',
    'window_start_berlin', to_char((select start_hour from win) at time zone 'Europe/Berlin', 'YYYY-MM-DD HH24:00'),
    'total_kwh',      (select round(coalesce(sum(kwh), 0)::numeric, 3) from per_hour),
    'total_cost_eur', (select round(coalesce(sum(cost), 0)::numeric, 3) from per_hour),
    'devices', coalesce((select jsonb_agg(jsonb_build_object(
                  'device', pd.name,
                  'kwh', round(pd.kwh::numeric, 3),
                  'cost_eur', round(pd.cost::numeric, 3),
                  'included_in', (select name from devices where id = pd.part_of)
                ) order by pd.kwh desc) from per_device pd where pd.kwh > 0), '[]'::jsonb),
    'hours', jsonb_agg(jsonb_build_object(
      'hour_berlin', to_char(hours.hour at time zone 'Europe/Berlin', 'YYYY-MM-DD HH24:00'),
      'kwh',         round(coalesce(p.kwh, 0)::numeric, 3),
      'cost_eur',    round(coalesce(p.cost, 0)::numeric, 3),
      'top_device',  p.top_device,
      'has_data',    p.kwh is not null
    ) order by hours.hour)
  )
  from hours
  left join per_hour p on p.hour = hours.hour;
$$;

-- Test: the last 12 hours
select get_hourly_usage(12);
