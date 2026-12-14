-- innergie planner (agentic, human-in-the-loop): goal -> plan -> approve -> execute -> check.
-- Code plans and checks, the LLM only proposes and explains. Nothing runs without approval.
-- Run in Supabase: SQL Editor -> New query -> Run. Safe to run more than once. Needs learning.sql (habit_grid) and smart_energy.sql (grid_forecast).

-- 0. Settings and device fields ---------------------------------------------------------------
alter table devices  add column if not exists shiftable boolean not null default false;  -- timing does not matter (charger, washing machine ...)
alter table devices  add column if not exists planned_w numeric;                           -- typical power while running (optional)
alter table settings add column if not exists max_home_w numeric not null default 3000;    -- kW limit for planned runs (watts)
grant update (shiftable, planned_w) on devices to authenticated;
grant update (max_home_w) on settings to authenticated;

-- 1. Planned runs -------------------------------------------------------------------------------
create table if not exists planned_runs (
  id           bigserial primary key,
  device_id    text not null references devices(id),
  duration_min int  not null check (duration_min between 10 and 720),
  deadline     timestamptz not null,
  start_at     timestamptz not null,
  end_at       timestamptz not null,
  expected_w   numeric,
  expected_kwh numeric,
  green_pct    numeric,        -- average renewable share in the planned window
  co2_g_kwh    numeric,        -- average CO2 intensity in the planned window
  now_green_pct numeric,       -- if started right away
  now_co2_g_kwh numeric,
  co2_saved_g  numeric,        -- expected
  status       text not null default 'proposed'
               check (status in ('proposed','approved','running','done','rejected','cancelled','expired','failed')),
  channel      text,
  created_at   timestamptz not null default now(),
  approved_at  timestamptz,
  started_at   timestamptz,
  finished_at  timestamptz,
  result       jsonb,
  note         text
);
create index if not exists planned_runs_status on planned_runs (status, start_at);
alter table planned_runs enable row level security;
drop policy if exists "auth read planned_runs" on planned_runs;
create policy "auth read planned_runs" on planned_runs for select to authenticated using (true);

-- helper: typical running power of a device
create or replace function device_running_w(p_id text)
returns numeric
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(
    (select planned_w from devices where id = p_id),
    (select percentile_cont(0.9) within group (order by coalesce(avg_power_w, kwh * 1000))
       from hourly_usage where device_id = p_id and hour > now() - interval '14 days' and coalesce(avg_power_w, kwh * 1000) > 3),
    60);
$$;

-- 2. Make a plan (proposal only) -------------------------------------------------------------------
-- Greenest window before the deadline, in 15-minute steps, using the GrünstromIndex forecast.
-- Respects: switchable, not essential, never-on devices excluded, shiftable only, kW limit with the
-- expected load of all other devices (habit profile). Fixed tariff: saves CO2, not money.
create or replace function plan_run(
  p_device       text,
  p_duration_min int,
  p_deadline     timestamptz default null,
  p_channel      text default 'dashboard'
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_id     text := match_device(coalesce(p_device, '')) ->> 'id';
  d        devices%rowtype;
  s        settings%rowtype;
  v_dur    int := round(coalesce(p_duration_min, 0));
  v_from   timestamptz := date_trunc('minute', now()) + interval '5 minutes';
  v_to     timestamptz;
  v_w      numeric;
  v_best   record;
  v_now    record;
  v_plan   planned_runs%rowtype;
  v_reason text;
  v_skipped int := 0;
begin
  select * into s from settings where id = 1;
  if v_id is null then
    return jsonb_build_object('status', 'refused', 'reason', format('There is no single device called "%s".', p_device));
  end if;
  select * into d from devices where id = v_id;

  if d.essential then v_reason := format('%s is essential and is never switched.', d.name);
  elsif not coalesce(d.controllable, false) or d.source not in ('shelly', 'wiz', 'govee') then v_reason := format('%s is not switchable.', d.name);
  elsif d.never_auto_on then v_reason := format('%s may never be switched on automatically, so it cannot be planned.', d.name);
  elsif not d.shiftable then v_reason := format('%s is not marked as shiftable. Only devices whose timing does not matter (charger, washing machine, dishwasher) can be planned. Mark it in Setup -> Devices.', d.name);
  elsif v_dur not between 10 and 720 then v_reason := 'The duration must be between 10 minutes and 12 hours.';
  end if;
  if v_reason is not null then
    return jsonb_build_object('status', 'refused', 'device', d.name, 'reason', v_reason);
  end if;

  v_to := least(coalesce(p_deadline, now() + interval '24 hours'),
                (select max(hour) + interval '1 hour' from grid_forecast));
  if v_to is null or v_to < v_from + make_interval(mins => v_dur) then
    return jsonb_build_object('status', 'refused', 'device', d.name,
      'reason', case when v_to is null then 'No green-power forecast is available right now.'
                     else 'The deadline is too close (or beyond the green-power forecast) for this duration.' end);
  end if;
  v_w := device_running_w(d.id);

  -- candidates every 15 minutes; minute-weighted average of the hourly forecast; kW limit per touched hour
  with starts as (
    select gs as st from generate_series(
      date_trunc('hour', v_from) + ceil(extract(minute from v_from) / 15) * interval '15 minutes',
      v_to - make_interval(mins => v_dur), interval '15 minutes') gs
  ), other_load as (   -- expected watts of all other devices per weekday/weekend x hour (habit profile)
    select g.day_type, g.hr, sum(g.avg_kwh) * 1000 as w
    from habit_grid(14) g join devices dv on dv.id = g.device_id
    where dv.part_of is null and dv.id <> d.id
    group by g.day_type, g.hr
  ), cand as (
    select st, st + make_interval(mins => v_dur) as en,
      (select sum(f.gsi * extract(epoch from least(f.hour + interval '1 hour', st + make_interval(mins => v_dur)) - greatest(f.hour, st)))
              / nullif(sum(extract(epoch from least(f.hour + interval '1 hour', st + make_interval(mins => v_dur)) - greatest(f.hour, st))), 0)
         from grid_forecast f where f.hour < st + make_interval(mins => v_dur) and f.hour + interval '1 hour' > st) as gsi,
      (select sum(f.co2_g * extract(epoch from least(f.hour + interval '1 hour', st + make_interval(mins => v_dur)) - greatest(f.hour, st)))
              / nullif(sum(extract(epoch from least(f.hour + interval '1 hour', st + make_interval(mins => v_dur)) - greatest(f.hour, st))), 0)
         from grid_forecast f where f.hour < st + make_interval(mins => v_dur) and f.hour + interval '1 hour' > st and f.co2_g is not null) as co2,
      (select max(coalesce(o.w, 0))
         from generate_series(date_trunc('hour', st), st + make_interval(mins => v_dur) - interval '1 second', interval '1 hour') h
         left join other_load o on o.hr = extract(hour from h at time zone 'Europe/Berlin')::int
                               and o.day_type = case when extract(isodow from h at time zone 'Europe/Berlin') in (6, 7) then 'weekend' else 'weekday' end) as peak_other_w
    from starts
  )
  select * into v_best from cand
  where gsi is not null and coalesce(peak_other_w, 0) + v_w <= coalesce(s.max_home_w, 3000)
    and not exists (select 1 from planned_runs o            -- never overlap an approved or running plan of the same device
                    where o.device_id = d.id and o.status in ('approved', 'running')
                      and o.start_at < cand.en and o.end_at > cand.st)
  order by gsi desc, st
  limit 1;

  select count(*) into v_skipped from (select 1) x where v_best.st is null;
  if v_best.st is null then
    return jsonb_build_object('status', 'refused', 'device', d.name,
      'reason', format('No free time slot before the deadline: it must stay under your %s W limit with the usual load of your other devices and must not overlap a plan that is already approved for this device.', round(coalesce(s.max_home_w, 3000))));
  end if;

  -- "start right away" for comparison
  select (select sum(f.gsi * extract(epoch from least(f.hour + interval '1 hour', v_from + make_interval(mins => v_dur)) - greatest(f.hour, v_from)))
               / nullif(sum(extract(epoch from least(f.hour + interval '1 hour', v_from + make_interval(mins => v_dur)) - greatest(f.hour, v_from))), 0)
          from grid_forecast f where f.hour < v_from + make_interval(mins => v_dur) and f.hour + interval '1 hour' > v_from) as gsi,
         (select sum(f.co2_g * extract(epoch from least(f.hour + interval '1 hour', v_from + make_interval(mins => v_dur)) - greatest(f.hour, v_from)))
               / nullif(sum(extract(epoch from least(f.hour + interval '1 hour', v_from + make_interval(mins => v_dur)) - greatest(f.hour, v_from))), 0)
          from grid_forecast f where f.hour < v_from + make_interval(mins => v_dur) and f.hour + interval '1 hour' > v_from and f.co2_g is not null) as co2
    into v_now;

  -- one open proposal per device: older proposals expire
  update planned_runs set status = 'expired', note = 'replaced by a newer plan' where device_id = d.id and status = 'proposed';

  insert into planned_runs (device_id, duration_min, deadline, start_at, end_at, expected_w, expected_kwh, green_pct, co2_g_kwh,
                            now_green_pct, now_co2_g_kwh, co2_saved_g, status, channel)
  values (d.id, v_dur, v_to, v_best.st, v_best.en, round(v_w, 1), round(v_w * v_dur / 60 / 1000, 3), round(v_best.gsi), round(v_best.co2),
          round(v_now.gsi), round(v_now.co2),
          round(greatest(0, coalesce(v_now.co2, 0) - coalesce(v_best.co2, 0)) * v_w * v_dur / 60 / 1000),
          'proposed', p_channel)
  returning * into v_plan;

  return jsonb_build_object(
    'status', 'proposed', 'plan_id', v_plan.id, 'device', d.name, 'device_id', d.id,
    'start_berlin', to_char(v_plan.start_at at time zone 'Europe/Berlin', 'DD.MM. HH24:MI'),
    'end_berlin',   to_char(v_plan.end_at   at time zone 'Europe/Berlin', 'DD.MM. HH24:MI'),
    'green_pct', v_plan.green_pct, 'co2_g_kwh', v_plan.co2_g_kwh,
    'now_green_pct', v_plan.now_green_pct, 'now_co2_g_kwh', v_plan.now_co2_g_kwh,
    'expected_kwh', v_plan.expected_kwh, 'co2_saved_g', v_plan.co2_saved_g, 'max_home_w', s.max_home_w,
    'already_green', coalesce(v_plan.green_pct - v_plan.now_green_pct, 0) < 3,
    'message_en', format('Plan for %s: %s–%s (about %s %% green power, %s g CO2/kWh). ',
       d.name, to_char(v_plan.start_at at time zone 'Europe/Berlin', 'HH24:MI'), to_char(v_plan.end_at at time zone 'Europe/Berlin', 'HH24:MI'),
       v_plan.green_pct, v_plan.co2_g_kwh)
       || case when coalesce(v_plan.green_pct - v_plan.now_green_pct, 0) < 3
               then 'Right now is already one of the greenest times, so starting now is fine. '
               else format('Starting now would be about %s %%. That saves about %s g CO2. ', v_plan.now_green_pct, v_plan.co2_saved_g) end
       || 'With your fixed price it costs the same. Nothing runs until you approve it on the dashboard.',
    'message_de', format('Plan für %s: %s–%s Uhr (ca. %s %% Ökostrom, %s g CO2/kWh). ',
       d.name, to_char(v_plan.start_at at time zone 'Europe/Berlin', 'HH24:MI'), to_char(v_plan.end_at at time zone 'Europe/Berlin', 'HH24:MI'),
       v_plan.green_pct, v_plan.co2_g_kwh)
       || case when coalesce(v_plan.green_pct - v_plan.now_green_pct, 0) < 3
               then 'Gerade ist schon eine der grünsten Zeiten, sofort starten passt also. '
               else format('Sofort starten wären ca. %s %%. Das spart etwa %s g CO2. ', v_plan.now_green_pct, v_plan.co2_saved_g) end
       || 'Mit deinem Festpreis kostet es gleich viel. Es läuft erst, wenn du den Plan im Dashboard freigibst.');
end;
$$;

-- 3. Human in the loop: approve / reject / cancel ---------------------------------------------------
create or replace function approve_plan(p_id bigint, p_channel text default 'dashboard')
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare p planned_runs%rowtype; v_name text;
begin
  select * into p from planned_runs where id = p_id for update;
  if p.id is null then return jsonb_build_object('status', 'error', 'message', 'Plan not found.'); end if;
  if p.status <> 'proposed' then return jsonb_build_object('status', 'error', 'message', format('This plan is already %s.', p.status)); end if;
  if exists (select 1 from planned_runs o where o.device_id = p.device_id and o.id <> p.id and o.status in ('approved', 'running')
             and o.start_at < p.end_at and o.end_at > p.start_at) then
    update planned_runs set status = 'expired', note = 'overlaps an approved plan' where id = p.id;
    return jsonb_build_object('status', 'error', 'message', 'This time overlaps a plan that is already approved for this device. Make a new plan.');
  end if;
  if p.start_at < now() - interval '2 minutes' then
    update planned_runs set status = 'expired', note = 'start time passed before approval' where id = p.id;
    return jsonb_build_object('status', 'error', 'message', 'The planned start time has passed. Make a new plan.');
  end if;
  update planned_runs set status = 'approved', approved_at = now() where id = p.id returning * into p;
  select name into v_name from devices where id = p.device_id;
  insert into audit_log (device_id, action, triggered_by, reason, allowed, status, details)
  values (p.device_id, 'plan_approved', p_channel,
          format('Plan approved for %s: %s–%s, about %s %% green power', v_name,
                 to_char(p.start_at at time zone 'Europe/Berlin', 'DD.MM. HH24:MI'), to_char(p.end_at at time zone 'Europe/Berlin', 'HH24:MI'), p.green_pct),
          true, 'done', jsonb_build_object('plan_id', p.id));
  return jsonb_build_object('status', 'approved', 'plan_id', p.id, 'device_id', p.device_id, 'device', v_name,
                            'start_at', p.start_at, 'end_at', p.end_at,
                            'message', format('Approved: %s runs %s–%s.', v_name,
                              to_char(p.start_at at time zone 'Europe/Berlin', 'HH24:MI'), to_char(p.end_at at time zone 'Europe/Berlin', 'HH24:MI')));
end;
$$;

create or replace function reject_plan(p_id bigint)
returns jsonb
language sql
security definer
set search_path = public
as $$
  update planned_runs set status = case when status = 'proposed' then 'rejected' else 'cancelled' end,
         note = case when status = 'proposed' then 'rejected by the user' else 'cancelled by the user' end
  where id = p_id and status in ('proposed', 'approved');
  select jsonb_build_object('status', 'ok');
$$;

-- 4. Executor steps (n8n, event-based with Wait nodes) -------------------------------------------------
-- at the start time: still approved? -> running (the executor then switches ON through request_switch)
create or replace function plan_start(p_id bigint)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare p planned_runs%rowtype; d devices%rowtype;
begin
  select * into p from planned_runs where id = p_id for update;
  if p.id is null or p.status <> 'approved' then
    return jsonb_build_object('go', false, 'reason', coalesce('Plan is ' || p.status, 'Plan not found'));
  end if;
  select * into d from devices where id = p.device_id;
  update planned_runs set status = 'running', started_at = now() where id = p.id;
  return jsonb_build_object('go', true, 'plan_id', p.id, 'device_id', d.id, 'device', d.name, 'end_at', p.end_at);
end;
$$;

-- after the end time (switched OFF): measure and compare
create or replace function plan_finish(p_id bigint, p_ok boolean default true, p_message text default null)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare p planned_runs%rowtype; d devices%rowtype; v_kwh numeric; v_gsi numeric; v_co2 numeric; v_saved numeric; v_msg text;
begin
  select * into p from planned_runs where id = p_id for update;
  if p.id is null then return jsonb_build_object('status', 'error'); end if;
  select * into d from devices where id = p.device_id;
  -- measured energy from readings during the run (watts x minutes)
  select sum(power_w) / 60.0 / 1000 * (extract(epoch from (coalesce(max(ts), now()) - min(ts))) / 60 / greatest(count(*) - 1, 1)) into v_kwh
  from readings where device_id = p.device_id and ts between coalesce(p.started_at, p.start_at) and now() and power_w is not null;
  v_kwh := coalesce(v_kwh, p.expected_kwh);
  select avg(gsi), avg(co2_g) into v_gsi, v_co2 from grid_forecast
  where hour >= date_trunc('hour', coalesce(p.started_at, p.start_at)) and hour < now();
  v_saved := round(greatest(0, coalesce(p.now_co2_g_kwh, 0) - coalesce(v_co2, p.co2_g_kwh, 0)) * v_kwh);
  v_msg := case when p_ok then format('%s ran %s–%s: %s at about %s %% green power. %s',
                                       d.name, to_char(coalesce(p.started_at, p.start_at) at time zone 'Europe/Berlin', 'HH24:MI'),
                                       to_char(now() at time zone 'Europe/Berlin', 'HH24:MI'),
                                       case when v_kwh < 1 then round(v_kwh * 1000)::text || ' Wh' else round(v_kwh, 2)::text || ' kWh' end,
                                       round(coalesce(v_gsi, p.green_pct)),
                                       case when v_saved >= 1 then format('About %s g CO2 less than starting right away.', v_saved)
                                            else 'It already started at one of the greenest times, so there was no extra CO2 to save.' end)
                else format('Planned run of %s did not complete: %s', d.name, coalesce(p_message, 'unknown error')) end;
  update planned_runs set status = case when p_ok then 'done' else 'failed' end, finished_at = now(),
         result = jsonb_build_object('kwh', round(v_kwh, 3), 'green_pct', round(coalesce(v_gsi, p.green_pct)), 'co2_g_kwh', round(coalesce(v_co2, p.co2_g_kwh)),
                                     'co2_saved_g', v_saved, 'message', v_msg, 'error', p_message)
  where id = p.id;
  insert into audit_log (device_id, action, triggered_by, reason, allowed, status, details)
  values (p.device_id, 'plan_result', 'planner', v_msg, p_ok, case when p_ok then 'done' else 'failed' end, jsonb_build_object('plan_id', p.id));
  insert into alerts (ts, device_id, rule, level, title, message)
  values (now(), p.device_id, case when p_ok then 'plan_done' else 'plan_failed' end, case when p_ok then 'info' else 'warn' end,
          case when p_ok then format('Plan done: %s', d.name) else format('Plan failed: %s', d.name) end, left(v_msg, 400));
  return jsonb_build_object('status', case when p_ok then 'done' else 'failed' end, 'message', v_msg);
end;
$$;

-- 5. Read for dashboard and agent ------------------------------------------------------------------------
create or replace function list_plans(p_limit int default 10)
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(jsonb_agg(x order by x ->> 'sort' desc), '[]'::jsonb) from (
    select jsonb_build_object('sort', p.id, 'id', p.id, 'device', d.name, 'device_id', d.id, 'status', p.status,
      'start_berlin', to_char(p.start_at at time zone 'Europe/Berlin', 'DD.MM. HH24:MI'),
      'end_berlin', to_char(p.end_at at time zone 'Europe/Berlin', 'HH24:MI'),
      'duration_min', p.duration_min, 'green_pct', p.green_pct, 'now_green_pct', p.now_green_pct,
      'co2_saved_g', p.co2_saved_g, 'expected_kwh', p.expected_kwh, 'result', p.result, 'note', p.note,
      'created_berlin', to_char(p.created_at at time zone 'Europe/Berlin', 'DD.MM. HH24:MI')) as x
    from planned_runs p join devices d on d.id = p.device_id
    order by p.id desc limit least(greatest(p_limit, 1), 50)) t;
$$;

-- 6. Who may call what -----------------------------------------------------------------------------------
revoke execute on function device_running_w(text)                    from public, anon, authenticated;
grant  execute on function device_running_w(text)                    to service_role;
revoke execute on function plan_run(text, int, timestamptz, text)    from public, anon;
grant  execute on function plan_run(text, int, timestamptz, text)    to authenticated, service_role;   -- proposing is safe
revoke execute on function approve_plan(bigint, text)                from public, anon, authenticated;
grant  execute on function approve_plan(bigint, text)                to service_role;                  -- only via the n8n approval webhook (login checked)
revoke execute on function reject_plan(bigint)                       from public, anon;
grant  execute on function reject_plan(bigint)                       to authenticated, service_role;
revoke execute on function plan_start(bigint)                        from public, anon, authenticated;
grant  execute on function plan_start(bigint)                        to service_role;
revoke execute on function plan_finish(bigint, boolean, text)        from public, anon, authenticated;
grant  execute on function plan_finish(bigint, boolean, text)        to service_role;
revoke execute on function list_plans(int)                           from public, anon;
grant  execute on function list_plans(int)                           to authenticated, service_role;

-- Mark your shiftable device (change the id), then test a proposal:
-- update devices set shiftable = true where id = 'living_room';
-- select plan_run('Living Room Lamp', 60, now() + interval '12 hours', 'test');
select 'planner ready' as status;


-- one-off: rewrite the message of plans finished before this fix (Wh instead of 0.00 kWh)
update planned_runs pr
set result = jsonb_set(pr.result, '{message}', to_jsonb(format('%s ran %s–%s: %s Wh at about %s %% green power. %s',
       d.name, to_char(coalesce(pr.started_at, pr.start_at) at time zone 'Europe/Berlin', 'HH24:MI'),
       to_char(pr.finished_at at time zone 'Europe/Berlin', 'HH24:MI'), round((pr.result->>'kwh')::numeric * 1000),
       pr.result->>'green_pct',
       case when coalesce((pr.result->>'co2_saved_g')::numeric, 0) >= 1 then format('About %s g CO2 less than starting right away.', pr.result->>'co2_saved_g')
            else 'It already started at one of the greenest times, so there was no extra CO2 to save.' end)))
from devices d
where d.id = pr.device_id and pr.status = 'done' and (pr.result->>'kwh')::numeric < 1;

-- same fix for the Activity list and the bell (they keep their own copy of the text)
update audit_log a set reason = pr.result->>'message'
from planned_runs pr
where a.action = 'plan_result' and (a.details->>'plan_id')::text = pr.id::text and pr.status = 'done' and (pr.result->>'kwh')::numeric < 1;
update alerts al set message = left(pr.result->>'message', 400)
from planned_runs pr
where al.rule = 'plan_done' and al.device_id = pr.device_id and pr.status = 'done' and (pr.result->>'kwh')::numeric < 1
  and al.ts between pr.finished_at - interval '1 minute' and pr.finished_at + interval '1 minute';
