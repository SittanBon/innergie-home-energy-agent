-- innergie: hourly kWh and cost PER DEVICE for the last N hours (for the device filter on the 24-hour chart).
-- Run in Supabase: SQL Editor -> New query -> Run. Safe to run more than once.
-- Hours without a reading stay null (shown as "–"), never 0.
create or replace function get_hourly_by_device(p_hours int default 24)
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  with hours as (
    select generate_series(
      date_trunc('hour', now()) - (least(greatest(p_hours, 1), 48) - 1) * interval '1 hour',
      date_trunc('hour', now()), interval '1 hour') as hour
  ), devs as (
    select d.id, d.name, d.part_of from devices d
    where d.removed_at is null
      and exists (select 1 from hourly_usage u where u.device_id = d.id and u.hour >= (select min(hour) from hours))
  ), cells as (
    select h.hour, dv.id, sum(u.kwh) as kwh, sum(u.cost_eur) as cost_eur
    from hours h cross join devs dv
    left join hourly_usage u on u.device_id = dv.id and u.hour = h.hour
    group by h.hour, dv.id
  )
  select jsonb_build_object(
    'hours', (select jsonb_agg(to_char(hour at time zone 'Europe/Berlin', 'YYYY-MM-DD HH24:00') order by hour) from hours),
    'devices', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', dv.id, 'name', dv.name, 'part_of', dv.part_of,
        'kwh',      (select jsonb_agg(round(c.kwh::numeric, 4) order by c.hour) from cells c where c.id = dv.id),
        'cost_eur', (select jsonb_agg(round(c.cost_eur::numeric, 4) order by c.hour) from cells c where c.id = dv.id)
      ) order by dv.name) from devs dv), '[]'::jsonb));
$$;

revoke execute on function get_hourly_by_device(int) from public, anon;
grant  execute on function get_hourly_by_device(int) to authenticated, service_role;

select jsonb_pretty(get_hourly_by_device(6));
