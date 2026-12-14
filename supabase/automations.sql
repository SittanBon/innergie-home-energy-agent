-- INNERGIE automations: switch devices on/off at set times, and a standby killer.
-- Every automatic switch still goes through the same checks as Telegram and the dashboard
-- (switchable, never essential, daily limit) and is written to the activity log.
-- Run in Supabase: SQL Editor -> New query -> Run. Safe to run more than once.

-- 1. Rules table: extend the existing energy_plan_rules ---------------------------------
alter table energy_plan_rules add column if not exists rule_type       text not null default 'schedule';
alter table energy_plan_rules add column if not exists at_time         time;          -- schedule: when
alter table energy_plan_rules add column if not exists weekdays        int[] not null default '{1,2,3,4,5,6,7}';  -- 1 = Monday
alter table energy_plan_rules add column if not exists only_if_below_w numeric;       -- schedule "off": skip if using more
alter table energy_plan_rules add column if not exists standby_below_w numeric;       -- standby: below this ...
alter table energy_plan_rules add column if not exists standby_minutes int;           -- ... for this long
alter table energy_plan_rules add column if not exists last_run_at     timestamptz;
alter table energy_plan_rules add column if not exists last_status     text;          -- running | done | skipped | failed | refused | no_change
alter table energy_plan_rules add column if not exists last_result     text;
alter table energy_plan_rules add column if not exists created_by      text not null default 'user';
-- from_time / to_time (already there) = optional time window of a standby rule
alter table energy_plan_rules drop constraint if exists energy_plan_rules_rule_type_check;
alter table energy_plan_rules add  constraint energy_plan_rules_rule_type_check check (rule_type in ('schedule', 'standby'));

alter table settings add column if not exists automations_paused boolean not null default false;
alter table settings add column if not exists automation_notify  boolean not null default true;

-- 2. Text for a rule, e.g. "Off at 23:00 · Mon–Fri · only if below 15 W" ---------------
create or replace function automation_text(r energy_plan_rules)
returns text
language sql
stable
set search_path = public
as $$
  select case
    when r.rule_type = 'standby' then
      format('Off after %s min below %s W', r.standby_minutes, r.standby_below_w)
      || case when r.from_time is not null and r.to_time is not null
              then format(' · only %s–%s', to_char(r.from_time, 'HH24:MI'), to_char(r.to_time, 'HH24:MI')) else '' end
    else
      format('%s at %s', initcap(r.action), to_char(r.at_time, 'HH24:MI'))
      || ' · ' || case
           when r.weekdays @> '{1,2,3,4,5,6,7}' then 'every day'
           when r.weekdays @> '{1,2,3,4,5}' and not (r.weekdays && '{6,7}') then 'Mon–Fri'
           when r.weekdays @> '{6,7}' and not (r.weekdays && '{1,2,3,4,5}') then 'Sat–Sun'
           else (select string_agg((array['Mon','Tue','Wed','Thu','Fri','Sat','Sun'])[d], ', ' order by d)
                 from unnest(r.weekdays) d) end
      || case when r.only_if_below_w is not null then format(' · only if below %s W', r.only_if_below_w) else '' end
  end;
$$;

-- 3. Dashboard: add, list, turn on/off, delete ---------------------------------------------
create or replace function add_automation(
  p_device          text,
  p_type            text,
  p_action          text    default 'off',
  p_at_time         time    default null,
  p_weekdays        int[]   default '{1,2,3,4,5,6,7}',
  p_only_if_below_w numeric default null,
  p_standby_below_w numeric default null,
  p_standby_minutes int     default null,
  p_from_time       time    default null,
  p_to_time         time    default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  d    devices%rowtype;
  v_id bigint;
  r    energy_plan_rules%rowtype;
begin
  select * into d from devices where id = p_device and removed_at is null;
  if d.id is null then return jsonb_build_object('status', 'error', 'message', 'Device not found.'); end if;
  if d.essential then return jsonb_build_object('status', 'error', 'message', format('%s is essential and is never switched.', d.name)); end if;
  if not coalesce(d.controllable, false) then
    return jsonb_build_object('status', 'error', 'message', format('Turn on "Switchable" for %s first.', d.name));
  end if;
  if d.source not in ('shelly', 'wiz', 'govee') then
    return jsonb_build_object('status', 'error', 'message', 'This device type can''t be switched.');
  end if;

  if p_type = 'schedule' then
    if p_action not in ('on', 'off') then return jsonb_build_object('status', 'error', 'message', 'Choose on or off.'); end if;
    if p_at_time is null then return jsonb_build_object('status', 'error', 'message', 'Choose a time.'); end if;
    if coalesce(cardinality(p_weekdays), 0) = 0 or not (p_weekdays <@ '{1,2,3,4,5,6,7}'::int[]) then
      return jsonb_build_object('status', 'error', 'message', 'Choose at least one day.');
    end if;
    if p_only_if_below_w is not null and (p_action <> 'off' or d.source <> 'shelly' or p_only_if_below_w not between 1 and 3000) then
      return jsonb_build_object('status', 'error', 'message', '"Only if in standby" works for switching off a plug, with 1 to 3000 W.');
    end if;
    if exists (select 1 from energy_plan_rules where device_id = d.id and rule_type = 'schedule'
               and action = p_action and at_time = date_trunc('minute', p_at_time)::time and status in ('active', 'paused')) then
      return jsonb_build_object('status', 'error', 'message', 'This rule already exists.');
    end if;
    insert into energy_plan_rules (device_id, rule_type, action, at_time, weekdays, only_if_below_w,
                                   status, approved_at, created_by)
    values (d.id, 'schedule', p_action, date_trunc('minute', p_at_time)::time, (select array_agg(distinct x order by x) from unnest(p_weekdays) x),
            p_only_if_below_w, 'active', now(), 'user')
    returning id into v_id;

  elsif p_type = 'standby' then
    if d.source <> 'shelly' then
      return jsonb_build_object('status', 'error', 'message', 'The standby killer needs a measured plug (Shelly). Lamps only have estimated values.');
    end if;
    if p_standby_below_w is null or p_standby_below_w not between 0.5 and 200 then
      return jsonb_build_object('status', 'error', 'message', 'Standby level: 0.5 to 200 W.');
    end if;
    if p_standby_minutes is null or p_standby_minutes not between 2 and 240 then
      return jsonb_build_object('status', 'error', 'message', 'Minutes: 2 to 240.');
    end if;
    if (p_from_time is null) <> (p_to_time is null) then
      return jsonb_build_object('status', 'error', 'message', 'Give both times of the window, or none.');
    end if;
    if exists (select 1 from energy_plan_rules where device_id = d.id and rule_type = 'standby' and status in ('active', 'paused')) then
      return jsonb_build_object('status', 'error', 'message', format('%s already has a standby rule.', d.name));
    end if;
    insert into energy_plan_rules (device_id, rule_type, action, standby_below_w, standby_minutes,
                                   from_time, to_time, status, approved_at, created_by)
    values (d.id, 'standby', 'off', p_standby_below_w, p_standby_minutes, p_from_time, p_to_time, 'active', now(), 'user')
    returning id into v_id;
  else
    return jsonb_build_object('status', 'error', 'message', 'Unknown rule type.');
  end if;

  select * into r from energy_plan_rules where id = v_id;
  insert into audit_log (device_id, action, triggered_by, reason, allowed, status, details)
  values (d.id, 'rule_added', 'dashboard', automation_text(r), true, 'done', jsonb_build_object('rule_id', v_id));
  return jsonb_build_object('status', 'added', 'id', v_id,
                            'message', format('Automation for %s added: %s.', d.name, automation_text(r)));
end;
$$;

create or replace function list_automations()
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select jsonb_build_object(
    'paused', s.automations_paused,
    'notify', s.automation_notify,
    'rules', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', r.id, 'device_id', r.device_id, 'device', d.name, 'type', r.rule_type, 'action', r.action,
               'text', automation_text(r), 'active', r.status = 'active',
               'last_run_berlin', to_char(r.last_run_at at time zone 'Europe/Berlin', 'DD.MM. HH24:MI'),
               'last_status', r.last_status, 'last_result', r.last_result,
               'saving_up_to_eur_month', case when r.rule_type = 'standby'
                 then round((r.standby_below_w * 24 * 30 / 1000 * coalesce(t.price_per_kwh_eur, 0))::numeric, 2) end
             ) order by d.name, r.rule_type, r.at_time)
      from energy_plan_rules r
      join devices d on d.id = r.device_id
      where r.status in ('active', 'paused') and d.removed_at is null and r.rule_type in ('schedule', 'standby')
    ), '[]'::jsonb)
  )
  from settings s
  left join tariffs t on t.id = s.selected_tariff_id
  where s.id = 1;
$$;

create or replace function set_automation_active(p_id bigint, p_active boolean)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
begin
  update energy_plan_rules set status = case when p_active then 'active' else 'paused' end
  where id = p_id and status in ('active', 'paused');
  if not found then return jsonb_build_object('status', 'error', 'message', 'Rule not found.'); end if;
  return jsonb_build_object('status', 'ok');
end;
$$;

create or replace function delete_automation(p_id bigint)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare r energy_plan_rules%rowtype;
begin
  delete from energy_plan_rules where id = p_id returning * into r;
  if r.id is null then return jsonb_build_object('status', 'error', 'message', 'Rule not found.'); end if;
  insert into audit_log (device_id, action, triggered_by, reason, allowed, status, details)
  values (r.device_id, 'rule_deleted', 'dashboard', automation_text(r), true, 'done', jsonb_build_object('rule_id', r.id));
  return jsonb_build_object('status', 'deleted');
end;
$$;

-- 4. n8n runner: which rules are due right now? -------------------------------------------
-- Claims each due rule (last_run_at = now) so it fires once, and records skipped ones itself.
-- Returns {"paused", "notify", "chat_id", "language", "actions": [{kind: switch|skip, ...}]}
create or replace function due_automations()
returns jsonb
language plpgsql
set search_path = public
as $$
declare
  s        settings%rowtype;
  v_now    timestamp := now() at time zone 'Europe/Berlin';   -- Berlin wall clock
  v_dow    int := extract(isodow from (now() at time zone 'Europe/Berlin'));
  r        record;
  v_due    timestamptz;
  v_out    jsonb := '[]'::jsonb;
  v_state  text;
  v_power  numeric;
  v_avg    numeric;
  v_cnt    int;
  v_max    numeric;
  v_first  timestamptz;
  v_in_win boolean;
begin
  select * into s from settings where id = 1;
  if coalesce(s.automations_paused, false) then
    return jsonb_build_object('paused', true, 'actions', '[]'::jsonb);
  end if;

  for r in
    select p.*, d.name as dev_name
    from energy_plan_rules p
    join devices d on d.id = p.device_id
    where p.status = 'active' and p.rule_type in ('schedule', 'standby')
      and d.removed_at is null and coalesce(d.controllable, false) and not d.essential
    order by p.id
  loop
    if r.rule_type = 'schedule' then
      -- due: today's (or, just after midnight, yesterday's) time has passed less than 15 min ago, on a chosen day
      v_due := null;
      if v_dow = any (r.weekdays) and v_now >= v_now::date + r.at_time and v_now < v_now::date + r.at_time + interval '15 minutes' then
        v_due := (v_now::date + r.at_time) at time zone 'Europe/Berlin';
      elsif (extract(isodow from v_now - interval '1 day'))::int = any (r.weekdays)
            and v_now >= (v_now::date - 1) + r.at_time and v_now < (v_now::date - 1) + r.at_time + interval '15 minutes' then
        v_due := ((v_now::date - 1) + r.at_time) at time zone 'Europe/Berlin';
      end if;
      continue when v_due is null;
      continue when r.last_run_at is not null and r.last_run_at >= v_due;   -- already handled

      if r.action = 'off' and r.only_if_below_w is not null then
        select avg(power_w), count(*) into v_avg, v_cnt
        from readings where device_id = r.device_id and ts > now() - interval '10 minutes';
        if v_cnt = 0 or v_avg >= r.only_if_below_w then
          update energy_plan_rules
          set last_run_at = now(), last_status = 'skipped',
              last_result = case when v_cnt = 0 then 'Skipped: no current reading'
                                 else format('Skipped: in use (%s W)', round(v_avg, 1)) end
          where id = r.id;
          insert into audit_log (device_id, action, triggered_by, reason, allowed, status, details)
          values (r.device_id, 'switch_off', 'automation',
                  case when v_cnt = 0 then 'No current reading' else format('In use (%s W), above %s W', round(v_avg, 1), r.only_if_below_w) end,
                  false, 'skipped', jsonb_build_object('rule_id', r.id));
          v_out := v_out || jsonb_build_object('kind', 'skip', 'rule_id', r.id, 'device', r.dev_name, 'action', 'off',
                     'reason', case when v_cnt = 0 then 'no current reading' else format('in use (%s W)', round(v_avg, 1)) end);
          continue;
        end if;
      end if;

      update energy_plan_rules set last_run_at = now(), last_status = 'running', last_result = null where id = r.id;
      v_out := v_out || jsonb_build_object('kind', 'switch', 'rule_id', r.id, 'device_id', r.device_id, 'device', r.dev_name,
                 'action', r.action, 'reason', format('scheduled %s at %s', r.action, to_char(r.at_time, 'HH24:MI')));

    else  -- standby killer
      v_in_win := r.from_time is null or r.to_time is null
                  or (r.from_time <  r.to_time and v_now::time >= r.from_time and v_now::time < r.to_time)
                  or (r.from_time >= r.to_time and (v_now::time >= r.from_time or v_now::time < r.to_time));
      continue when not v_in_win;
      continue when r.last_run_at is not null and r.last_run_at > now() - make_interval(mins => r.standby_minutes);

      select state, power_w into v_state, v_power
      from readings where device_id = r.device_id and ts > now() - interval '3 minutes'
      order by ts desc limit 1;
      continue when v_state is distinct from 'on';

      select count(*), max(power_w), min(ts) into v_cnt, v_max, v_first
      from readings where device_id = r.device_id and ts > now() - make_interval(mins => r.standby_minutes);
      continue when v_cnt < greatest(2, floor(r.standby_minutes * 0.6))                 -- enough readings
                 or v_first > now() - make_interval(mins => r.standby_minutes) + interval '2 minutes'  -- covers the span
                 or v_max >= r.standby_below_w;                                        -- really in standby the whole time

      update energy_plan_rules set last_run_at = now(), last_status = 'running', last_result = null where id = r.id;
      v_out := v_out || jsonb_build_object('kind', 'switch', 'rule_id', r.id, 'device_id', r.device_id, 'device', r.dev_name,
                 'action', 'off', 'reason', format('in standby (below %s W) for %s min', r.standby_below_w, r.standby_minutes));
    end if;
  end loop;

  return jsonb_build_object('paused', false, 'notify', coalesce(s.automation_notify, true),
                            'chat_id', s.telegram_chat_id, 'language', coalesce(s.language, 'auto'), 'actions', v_out);
end;
$$;

create or replace function finish_automation(p_rule_id bigint, p_status text, p_message text)
returns void
language sql
set search_path = public
as $$
  update energy_plan_rules set last_status = p_status, last_result = left(p_message, 300) where id = p_rule_id;
$$;

-- 5. Who may call what ------------------------------------------------------------------------
revoke execute on function add_automation(text, text, text, time, int[], numeric, numeric, int, time, time) from public, anon;
grant  execute on function add_automation(text, text, text, time, int[], numeric, numeric, int, time, time) to authenticated, service_role;
revoke execute on function list_automations()                  from public, anon;
grant  execute on function list_automations()                  to authenticated, service_role;
revoke execute on function set_automation_active(bigint, boolean) from public, anon;
grant  execute on function set_automation_active(bigint, boolean) to authenticated, service_role;
revoke execute on function delete_automation(bigint)            from public, anon;
grant  execute on function delete_automation(bigint)            to authenticated, service_role;
revoke execute on function due_automations()                    from public, anon, authenticated;
grant  execute on function due_automations()                    to service_role;
revoke execute on function finish_automation(bigint, text, text) from public, anon, authenticated;
grant  execute on function finish_automation(bigint, text, text) to service_role;

-- Dashboard "Pause all" and "Telegram notices" write these two settings
grant update (automations_paused, automation_notify) on settings to authenticated;

select list_automations();
