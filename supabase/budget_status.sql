-- innergie: forecast + budget in one answer for the agent (10 Dec 2026)
-- The agent's tool "get_month_projection" now calls this function instead.
create or replace function get_budget_status()
returns jsonb
language plpgsql
stable
set search_path = public
as $$
declare
  p jsonb := get_month_projection();
  s record;
  v_proj numeric;
begin
  select * into s from settings where id = 1;
  v_proj := (p ->> 'projected_month_eur')::numeric;
  return p || jsonb_build_object(
    'budget_eur', s.monthly_budget_eur,
    'budget_set', coalesce(s.monthly_budget_eur, 0) > 0,
    'budget_percent', case when coalesce(s.monthly_budget_eur, 0) > 0 and v_proj is not null
                           then round(v_proj / s.monthly_budget_eur * 100) end,
    'over_budget', case when coalesce(s.monthly_budget_eur, 0) > 0 and v_proj is not null
                        then v_proj > s.monthly_budget_eur end,
    'note_budget', 'projected_month_eur is the primary forecast incl. base fee; compare it with budget_eur.');
end;
$$;
grant execute on function get_budget_status() to authenticated, service_role;

-- test
select get_budget_status();
