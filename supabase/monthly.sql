-- innergie: month-by-month comparison (last 12 months, per device, same-period comparison, current month projection).
-- Run in Supabase: SQL Editor -> New query -> Run. Safe to run more than once. Needs learning.sql (month_plan).
-- Energy cost only, without the monthly base fee. Months without data stay null, never 0.
-- v2 (audit 9 Dec): the current month uses the PRIMARY forecast (same as the budget gauge); the habit plan is a labelled scenario.
create or replace function get_monthly_usage(p_months int default 12)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_now   timestamp := now() at time zone 'Europe/Berlin';
  v_cur   timestamp := date_trunc('month', now() at time zone 'Europe/Berlin');
  v_n     int := least(greatest(coalesce(p_months, 12), 2), 24);
  v_plan  jsonb;
  v_proj  jsonb;
  v_price numeric;
  v_fee   numeric;
  v_out   jsonb;
begin
  begin v_plan := month_plan(); exception when others then v_plan := null; end;
  begin v_proj := get_month_projection(); exception when others then v_proj := null; end;
  select coalesce((select t.price_per_kwh_eur from settings s join tariffs t on t.id = s.selected_tariff_id where s.id = 1), 0.37) into v_price;
  v_fee := coalesce((v_proj ->> 'base_fee_month_eur')::numeric, 0);

  with months as (
    select gs as m, gs at time zone 'Europe/Berlin' as m_start, (gs + interval '1 month') at time zone 'Europe/Berlin' as m_end
    from generate_series(v_cur - (v_n - 1) * interval '1 month', v_cur, interval '1 month') gs
  ), u as (
    select date_trunc('month', h.hour at time zone 'Europe/Berlin') as m, h.device_id, h.kwh, h.cost_eur,
           (h.hour at time zone 'Europe/Berlin')::date as day, d.part_of
    from hourly_usage h join devices d on d.id = h.device_id
    where h.hour >= (select min(m_start) from months)
  ), tot as (
    select m, sum(kwh) filter (where part_of is null) as kwh, sum(cost_eur) filter (where part_of is null) as cost,
           count(distinct day) as data_days
    from u group by m
  ), devs as (
    select distinct d.id, d.name, d.part_of from u join devices d on d.id = u.device_id
  ), dm as (
    select dv.id, mo.m, sum(u.kwh) as kwh, sum(u.cost_eur) as cost
    from devs dv cross join months mo
    left join u on u.device_id = dv.id and u.m = mo.m
    group by dv.id, mo.m
  ), same as (   -- this month so far vs the same days (and hour) of last month
    select
      sum(h.kwh)      filter (where h.hour >= v_cur at time zone 'Europe/Berlin') as this_kwh,
      sum(h.cost_eur) filter (where h.hour >= v_cur at time zone 'Europe/Berlin') as this_cost,
      sum(h.kwh)      filter (where h.hour >= (v_cur - interval '1 month') at time zone 'Europe/Berlin'
                                and h.hour <  (v_now - interval '1 month') at time zone 'Europe/Berlin') as last_kwh,
      sum(h.cost_eur) filter (where h.hour >= (v_cur - interval '1 month') at time zone 'Europe/Berlin'
                                and h.hour <  (v_now - interval '1 month') at time zone 'Europe/Berlin') as last_cost,
      count(distinct (h.hour at time zone 'Europe/Berlin')::date)
                      filter (where h.hour >= (v_cur - interval '1 month') at time zone 'Europe/Berlin'
                                and h.hour <  (v_now - interval '1 month') at time zone 'Europe/Berlin') as last_days
    from hourly_usage h join devices d on d.id = h.device_id
    where d.part_of is null and h.hour >= (v_cur - interval '1 month') at time zone 'Europe/Berlin'
  )
  select jsonb_build_object(
    'months', (select jsonb_agg(jsonb_build_object(
        'month', to_char(mo.m, 'YYYY-MM'), 'label', to_char(mo.m, 'Mon YYYY'),
        'kwh', round(t.kwh::numeric, 3), 'cost_eur', round(t.cost::numeric, 2),
        'data_days', coalesce(t.data_days, 0),
        'days_in_month', extract(day from (mo.m + interval '1 month' - interval '1 day'))::int,
        'running', mo.m = v_cur) order by mo.m)
      from months mo left join tot t on t.m = mo.m),
    'devices', coalesce((select jsonb_agg(jsonb_build_object('id', dv.id, 'name', dv.name, 'part_of', dv.part_of,
        'kwh', (select jsonb_agg(round(x.kwh::numeric, 3) order by x.m) from dm x where x.id = dv.id),
        'cost_eur', (select jsonb_agg(round(x.cost::numeric, 2) order by x.m) from dm x where x.id = dv.id)) order by dv.name)
      from devs dv), '[]'::jsonb),
    'current', jsonb_build_object(
        -- PRIMARY forecast = the budget gauge (get_month_projection). Bars are energy only, so the base fee is taken out here.
        'basis', 'primary',
        'projected_eur_incl_fee', round((v_proj ->> 'projected_month_eur')::numeric, 2),
        'base_fee_eur', round(v_fee, 2),
        'projected_eur', round(((v_proj ->> 'projected_month_eur')::numeric - v_fee), 2),
        'projected_kwh', round((((v_proj ->> 'projected_month_eur')::numeric - v_fee) / nullif(v_price, 0)), 2),
        'confidence', v_proj ->> 'confidence',
        -- habit-based SCENARIO (learning), same cost basis shown separately
        'scenario_eur', round((v_plan ->> 'total_eur_month')::numeric, 2),
        'scenario_kwh', round((v_plan ->> 'total_kwh_month')::numeric, 2),
        'scenario_eur_incl_fee', round((v_plan ->> 'total_eur_month')::numeric + v_fee, 2),
        'rough', coalesce(jsonb_array_length(v_plan -> 'low_data_devices'), 0) > 0
          or coalesce(v_proj ->> 'confidence', '') not like 'normal%'),
    'same_period', (select jsonb_build_object(
        'from', to_char(v_cur, 'DD.MM.'), 'to', to_char(v_now, 'DD.MM. HH24:00'),
        'this_kwh', round(this_kwh::numeric, 3), 'this_eur', round(this_cost::numeric, 2),
        'last_kwh', round(last_kwh::numeric, 3), 'last_eur', round(last_cost::numeric, 2),
        'last_days', last_days,
        'comparable', coalesce(last_days, 0) >= greatest(1, extract(day from v_now)::int * 0.8),
        'change_percent', case when coalesce(last_cost, 0) > 0 then round((this_cost - last_cost) / last_cost * 100) end) from same),
    'note', 'Energy cost only, without the monthly base fee. Projected = primary forecast (same as the budget gauge) minus the base fee. scenario_* = habit-based estimate, shown separately.')
  into v_out;
  return v_out;
end;
$$;

revoke execute on function get_monthly_usage(int) from public, anon;
grant  execute on function get_monthly_usage(int) to authenticated, service_role;

select jsonb_pretty(get_monthly_usage(6));
