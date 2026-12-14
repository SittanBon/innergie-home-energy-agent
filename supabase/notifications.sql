-- INNERGIE: important-only notifications (iPhone push via ntfy + bell on the dashboard).
-- Sources: budget 85 % / 100 % (budget guard), unusual power use, failed automations.
-- Run in Supabase: SQL Editor -> New query -> Run. Safe to run more than once.

alter table alerts add column if not exists level     text;          -- warn | critical
alter table alerts add column if not exists title     text;
alter table alerts add column if not exists read_at   timestamptz;   -- seen in the dashboard bell
alter table alerts add column if not exists pushed_at timestamptz;   -- sent as iPhone push
alter table settings add column if not exists push_enabled boolean not null default true;

-- 1. Unusual power use -----------------------------------------------------------------------
-- A device counts as unusual when, for 15 minutes in a row (every reading, not one spike):
--   a) it draws 30 % more than its highest reading of the last 14 days, or
--   b) at night (00-06) it draws far more than it ever does at night.
-- Needs at least 3 days of history per device. Max one notice per device every 6 hours.
create or replace function check_unusual()
returns jsonb
language plpgsql
set search_path = public
as $$
declare
  r       record;
  v_new   int := 0;
  v_night boolean := extract(hour from now() at time zone 'Europe/Berlin') < 6;
  v_title text;
  v_msg   text;
  v_rule  text;
begin
  for r in
    with now_w as (
      select rd.device_id, min(rd.power_w) as min_w, avg(rd.power_w) as avg_w, count(*) as n
      from readings rd
      where rd.ts > now() - interval '15 minutes' and rd.power_w is not null
      group by rd.device_id
    ), hist as (
      select rd.device_id,
             max(rd.power_w) as max_w,
             percentile_cont(0.95) within group (order by rd.power_w)
               filter (where extract(hour from rd.ts at time zone 'Europe/Berlin') < 6) as night_p95,
             count(*) filter (where extract(hour from rd.ts at time zone 'Europe/Berlin') < 6) as night_n,
             extract(epoch from max(rd.ts) - min(rd.ts)) / 86400 as days
      from readings rd
      where rd.ts > now() - interval '14 days' and rd.ts < now() - interval '1 hour' and rd.power_w is not null
      group by rd.device_id
    )
    select d.id, d.name, n.min_w, n.avg_w, h.max_w, h.night_p95, h.night_n
    from now_w n
    join hist h on h.device_id = n.device_id
    join devices d on d.id = n.device_id
    where n.n >= 3 and h.days >= 3 and d.removed_at is null and d.part_of is null
      and not exists (select 1 from alerts a where a.device_id = d.id and a.rule like 'unusual_%'
                      and a.ts > now() - interval '6 hours')
  loop
    v_rule := null;
    if r.min_w >= 40 and r.min_w > r.max_w * 1.3 then
      v_rule  := 'unusual_peak';
      v_title := format('Unusual power: %s', r.name);
      v_msg   := format('%s has been drawing about %s W for 15 minutes, more than it ever did in the last 14 days (highest so far: %s W). Check that nothing was left on or is faulty.',
                        r.name, round(r.avg_w), round(r.max_w));
    elsif v_night and r.night_n >= 20 and r.min_w >= 30 and r.min_w > greatest(coalesce(r.night_p95, 0) * 3, coalesce(r.night_p95, 0) + 50) then
      v_rule  := 'unusual_night';
      v_title := format('%s is running at night', r.name);
      v_msg   := format('%s has been drawing about %s W for 15 minutes at %s. At night it normally stays below %s W. Was it left on?',
                        r.name, round(r.avg_w), to_char(now() at time zone 'Europe/Berlin', 'HH24:MI'), ceil(coalesce(r.night_p95, 0)));
    end if;
    continue when v_rule is null;
    insert into alerts (ts, device_id, rule, level, title, message) values (now(), r.id, v_rule, 'warn', v_title, v_msg);
    v_new := v_new + 1;
  end loop;
  return jsonb_build_object('new_alerts', v_new);
end;
$$;

-- 2. Failed automations become a notice automatically -------------------------------------------
create or replace function alert_failed_automation()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare v_name text;
begin
  if new.last_status in ('failed', 'refused') and new.last_status is distinct from old.last_status
     and not exists (select 1 from alerts a where a.rule = 'automation_failed' and a.device_id = new.device_id
                     and a.ts > now() - interval '6 hours') then
    select name into v_name from devices where id = new.device_id;
    insert into alerts (ts, device_id, rule, level, title, message)
    values (now(), new.device_id, 'automation_failed', 'warn',
            format('Automation failed: %s', coalesce(v_name, new.device_id)),
            left(format('Your automation "%s" for %s did not work. %s', automation_text(new), coalesce(v_name, new.device_id), coalesce(new.last_result, '')), 400));
  end if;
  return new;
end;
$$;

drop trigger if exists trg_alert_failed_automation on energy_plan_rules;
create trigger trg_alert_failed_automation
after update of last_status on energy_plan_rules
for each row execute function alert_failed_automation();

-- 3. Push: hand each new important notice to n8n exactly once -----------------------------------
create or replace function due_pushes()
returns jsonb
language sql
set search_path = public
as $$
  with due as (
    update alerts a set pushed_at = now()
    where a.pushed_at is null and a.ts > now() - interval '1 day'
      and (select coalesce(push_enabled, true) from settings where id = 1)
    returning a.*
  )
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', id,
           'title', coalesce(title, case when rule = 'budget_100' then 'Over budget this month' when rule = 'budget_85' then 'Budget almost used' else 'INNERGIE notice' end),
           'message', message,
           'priority', case when rule = 'budget_100' then 5 else 4 end,
           'tags', case when rule = 'budget_100' then '["rotating_light"]'::jsonb else '["warning"]'::jsonb end
         ) order by ts), '[]'::jsonb)
  from due;
$$;

-- Old budget alerts from before this feature should not be pushed now
update alerts set pushed_at = coalesce(pushed_at, ts) where ts < now() - interval '1 hour' and pushed_at is null;

-- 4. Dashboard bell --------------------------------------------------------------------------------
create or replace function list_notifications()
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select jsonb_build_object(
    'unread', (select count(*) from alerts where read_at is null and ts > now() - interval '30 days'),
    'items', coalesce((select jsonb_agg(x order by x->>'sort' desc) from (
      select jsonb_build_object(
        'id', a.id, 'rule', a.rule, 'sort', a.ts,
        'level', coalesce(a.level, case when a.rule = 'budget_100' then 'critical' else 'warn' end),
        'title', coalesce(a.title, case when a.rule = 'budget_100' then 'Over budget this month' when a.rule = 'budget_85' then 'Budget almost used' else 'Notice' end),
        'message', a.message, 'unread', a.read_at is null,
        'time_berlin', to_char(a.ts at time zone 'Europe/Berlin', 'DD.MM. HH24:MI')) as x
      from alerts a where a.ts > now() - interval '30 days' order by a.ts desc limit 30) t), '[]'::jsonb));
$$;

create or replace function mark_notifications_read()
returns jsonb
language sql
security definer
set search_path = public
as $$
  with u as (update alerts set read_at = now() where read_at is null returning 1)
  select jsonb_build_object('marked', count(*)) from u;
$$;

-- The banner at the top stays for the budget only; everything else lives in the bell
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
  where a.resolved_at is null and a.rule like 'budget_%'
    and a.ts >= date_trunc('month', now() at time zone 'Europe/Berlin') at time zone 'Europe/Berlin';
$$;

revoke execute on function check_unusual()            from public, anon, authenticated;
grant  execute on function check_unusual()            to service_role;
revoke execute on function due_pushes()               from public, anon, authenticated;
grant  execute on function due_pushes()               to service_role;
revoke execute on function alert_failed_automation()  from public, anon, authenticated;
revoke execute on function list_notifications()       from public, anon;
grant  execute on function list_notifications()       to authenticated, service_role;
revoke execute on function mark_notifications_read()  from public, anon;
grant  execute on function mark_notifications_read()  to authenticated, service_role;
revoke execute on function list_alerts()              from public, anon;
grant  execute on function list_alerts()              to authenticated, service_role;

-- Dashboard switch "iPhone push on/off"
grant update (push_enabled) on settings to authenticated;

select check_unusual() as unusual_check, list_notifications() as bell;
