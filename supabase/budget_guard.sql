-- INNERGIE budget guard: a Telegram warning when the month's projection nears or passes your budget.
-- Each level (85 %, 100 %) is sent at most once per month. Stored in the alerts table.
-- Run in Supabase: SQL Editor -> New query -> Run. Safe to run more than once.
create or replace function check_budget()
returns jsonb
language plpgsql
set search_path = public
as $$
declare
  s        settings%rowtype;
  p        jsonb;
  u        jsonb;
  v_pct    numeric;
  v_level  int;
  v_rule   text;
  v_start  timestamptz := date_trunc('month', now() at time zone 'Europe/Berlin') at time zone 'Europe/Berlin';
  v_top    text := '';
  v_en     text;
  v_de     text;
begin
  select * into s from settings where id = 1;
  if coalesce(s.monthly_budget_eur, 0) <= 0 then
    return jsonb_build_object('send', false, 'why', 'no budget set');
  end if;

  p := get_month_projection();
  if p is null or coalesce((p ->> 'data_days')::numeric, 0) < 2 then
    return jsonb_build_object('send', false, 'why', 'not enough data yet');
  end if;

  v_pct := round((p ->> 'projected_month_eur')::numeric / s.monthly_budget_eur * 100);
  v_level := case when v_pct > 100 then 100 when v_pct >= 85 then 85 else 0 end;
  if v_level = 0 then
    return jsonb_build_object('send', false, 'why', format('projection at %s%% of budget', v_pct));
  end if;

  v_rule := 'budget_' || v_level;
  if exists (select 1 from alerts where rule = v_rule and ts >= v_start) then
    return jsonb_build_object('send', false, 'why', format('%s %% warning already sent this month', v_level));
  end if;

  -- biggest user this month (device not counted inside another one)
  u := get_usage('this_month');
  select format('%s (%s €)', d ->> 'device', to_char((d ->> 'cost_eur')::numeric, 'FM990.00'))
    into v_top
  from jsonb_array_elements(coalesce(u -> 'devices', '[]'::jsonb)) d
  where d ->> 'included_in' is null
  order by (d ->> 'cost_eur')::numeric desc nulls last
  limit 1;

  v_en := format(E'💶 Budget %s: your monitored devices are heading for %s € this month (budget %s €, %s%%).%s\nAsk me "how can I save?" or set a standby killer in the dashboard.',
                 case when v_level = 100 then 'exceeded' else 'warning' end,
                 to_char((p ->> 'projected_month_eur')::numeric, 'FM990.00'),
                 to_char(s.monthly_budget_eur, 'FM990.00'), v_pct,
                 case when v_top <> '' then E'\nBiggest user so far: ' || v_top || '.' else '' end);
  v_de := format(E'💶 Budget %s: deine überwachten Geräte steuern diesen Monat auf %s € zu (Budget %s €, %s %%).%s\nFrag mich „Wie kann ich sparen?“ oder richte im Dashboard einen Standby-Killer ein.',
                 case when v_level = 100 then 'überschritten' else 'Warnung' end,
                 replace(to_char((p ->> 'projected_month_eur')::numeric, 'FM990.00'), '.', ','),
                 replace(to_char(s.monthly_budget_eur, 'FM990.00'), '.', ','), v_pct,
                 case when v_top <> '' then E'\nGrößter Verbraucher bisher: ' || replace(v_top, '.', ',') || '.' else '' end);

  insert into alerts (ts, device_id, rule, message) values (now(), null, v_rule, v_en);

  return jsonb_build_object('send', s.telegram_chat_id is not null, 'level', v_level, 'percent', v_pct,
                            'chat_id', s.telegram_chat_id,
                            'message', case when s.language = 'de' then v_de else v_en end);
end;
$$;

revoke execute on function check_budget() from public, anon, authenticated;
grant  execute on function check_budget() to service_role;

-- Test without sending: shows what would happen now (and writes the alert if a level is reached)
-- select check_budget();
