-- INNERGIE: show this month's open alerts (budget guard) on the dashboard, with "Dismiss".
-- Run in Supabase: SQL Editor -> New query -> Run. Safe to run more than once.
create or replace function list_alerts()
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', a.id, 'rule', a.rule, 'message', a.message,
           'level', case when a.rule = 'budget_100' then 'critical' else 'warn' end,
           'time_berlin', to_char(a.ts at time zone 'Europe/Berlin', 'DD.MM. HH24:MI')
         ) order by a.ts desc), '[]'::jsonb)
  from alerts a
  where a.resolved_at is null
    and a.ts >= date_trunc('month', now() at time zone 'Europe/Berlin') at time zone 'Europe/Berlin';
$$;

create or replace function dismiss_alert(p_id bigint)
returns jsonb
language sql
security definer
set search_path = public
as $$
  update alerts set resolved_at = now() where id = p_id and resolved_at is null
  returning jsonb_build_object('status', 'dismissed');
$$;

revoke execute on function list_alerts()        from public, anon;
grant  execute on function list_alerts()        to authenticated, service_role;
revoke execute on function dismiss_alert(bigint) from public, anon;
grant  execute on function dismiss_alert(bigint) to authenticated, service_role;

select list_alerts();
