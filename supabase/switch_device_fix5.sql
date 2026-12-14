-- Fix 5: smarter device names (light = lamp, Schlafzimmer = bedroom, Büro = office, ...).
-- Run in Supabase: SQL Editor -> New query -> Run.

-- 2b. Name matching helper: "bedroom light" / "Schlafzimmer Licht" -> "bedroom lamp"
create or replace function norm_device_name(t text)
returns text
language sql
immutable
set search_path = public
as $fn$
  select trim(regexp_replace(
           regexp_replace(
             regexp_replace(
               regexp_replace(
                 regexp_replace(lower(coalesce(t, '')), '[()]', ' ', 'g'),
                 '\m(lights?|licht|lampen?|leuchten?|bulbs?|birnen?|lamps)\M', 'lamp', 'g'),
               '\m(schlafzimmer)\M', 'bedroom', 'g'),
             '\m(wohnzimmer)\M', 'living room', 'g'),
           '\m(the|my|die|der|das|den|dem|mein|meine|meinen|im|in|on|off|an|aus|ein|switch|turn|schalte|mach)\M', ' ', 'g'));
$fn$;
create or replace function norm_device_name2(t text)
returns text
language sql
immutable
set search_path = public
as $fn$
  select trim(regexp_replace(regexp_replace(regexp_replace(norm_device_name(t),
           '\m(büro|buero)\M', 'office', 'g'), '\m(küche|kueche)\M', 'kitchen', 'g'), '\s+', ' ', 'g'));
$fn$;

create or replace function request_switch(
  p_device       text,
  p_action       text,
  p_channel      text default 'unknown',
  p_session_id   text default null,
  p_user_message text default null,
  p_turn_id      text default null,     -- n8n execution id: confirmation must come from a LATER turn
  p_ui_confirmed boolean default false  -- dashboard only: the user confirmed in the dialog
)
returns jsonb
language plpgsql
set search_path = public
as $$
declare
  v_action     text := lower(trim(coalesce(p_action, '')));
  v_name       text := trim(coalesce(p_device, ''));
  v_dev        devices%rowtype;
  v_matches    int;
  v_reason     text;
  v_today      int;
  v_day_start  timestamptz := date_trunc('day', now() at time zone 'Europe/Berlin') at time zone 'Europe/Berlin';
  v_state      text;
  v_power      numeric;
  v_pending    audit_log%rowtype;
  v_is_yes     boolean;
  v_id         bigint;
  v_switchable jsonb;
  v_candidates text;
begin
  select coalesce(jsonb_agg(name order by name), '[]'::jsonb) into v_switchable
  from devices
  where coalesce(controllable, false) and not essential and source in ('shelly', 'wiz', 'govee') and address is not null;

  if v_action not in ('on', 'off') then
    return jsonb_build_object('status', 'refused', 'reason', 'The action must be on or off.');
  end if;

  -- Find the device: id or exact name, then a unique partial name,
  -- then every word of the request in the name (light = lamp, Schlafzimmer = bedroom, ...)
  select * into v_dev from devices where id = v_name or lower(name) = lower(v_name) limit 1;
  if v_dev.id is null and length(v_name) >= 3 then
    select count(*) into v_matches from devices where name ilike '%' || v_name || '%';
    if v_matches = 1 then
      select * into v_dev from devices where name ilike '%' || v_name || '%';
    end if;
  end if;
  if v_dev.id is null and norm_device_name2(v_name) <> '' then
    select count(*) into v_matches
    from devices d
    where not exists (
      select 1 from unnest(string_to_array(norm_device_name2(v_name), ' ')) w
      where w <> '' and position(w in norm_device_name2(d.name)) = 0);
    if v_matches = 1 then
      select d.* into v_dev
      from devices d
      where not exists (
        select 1 from unnest(string_to_array(norm_device_name2(v_name), ' ')) w
        where w <> '' and position(w in norm_device_name2(d.name)) = 0);
    elsif v_matches > 1 then
      select string_agg(d.name, ', ' order by d.name) into v_candidates
      from devices d
      where not exists (
        select 1 from unnest(string_to_array(norm_device_name2(v_name), ' ')) w
        where w <> '' and position(w in norm_device_name2(d.name)) = 0);
    end if;
  end if;

  -- Safety checks, strictest first
  if v_dev.id is null and v_candidates is not null then
    v_reason := format('"%s" fits more than one device: %s. Ask the user which one they mean.', p_device, v_candidates);
  elsif v_dev.id is null then
    v_reason := format('There is no device called "%s".', p_device);
  elsif v_dev.essential then
    v_reason := 'This device is marked as essential and can never be switched.';
  elsif not coalesce(v_dev.controllable, false) then
    v_reason := 'This device is not allowed to be switched. It can be allowed on the dashboard.';
  elsif v_dev.source not in ('shelly', 'wiz', 'govee') or v_dev.address is null then
    v_reason := 'This type of device can''t be switched yet.';
  else
    select count(*) into v_today
    from audit_log
    where device_id = v_dev.id and action like 'switch_%' and status = 'done'
      and ts >= v_day_start;
    if v_today >= v_dev.max_switches_per_day then
      v_reason := format('%s has reached its limit of %s switches today. It can be switched again from midnight, or the limit can be raised in the dashboard (Setup, Devices).',
                         v_dev.name, v_dev.max_switches_per_day);
    end if;
  end if;

  if v_reason is not null then
    insert into audit_log (device_id, action, triggered_by, reason, allowed, status, session_id, details)
    values (v_dev.id, 'switch_' || v_action, p_channel, v_reason, false, 'refused', p_session_id,
            jsonb_build_object('requested_device', p_device, 'turn_id', p_turn_id));
    return jsonb_build_object('status', 'refused', 'device', coalesce(v_dev.name, p_device),
                              'reason', v_reason, 'switchable_devices', v_switchable);
    -- the agent explains the reason in the user's language and names the switchable devices
  end if;

  -- Already in the requested state? (latest reading, last 10 minutes)
  -- Only readings taken AFTER the last switch count (the collector reads once a minute)
  select r.state, r.power_w into v_state, v_power
  from readings r
  where r.device_id = v_dev.id
    and r.ts > now() - interval '10 minutes'
    and r.ts > coalesce((select max(coalesce((a.details ->> 'finished_at')::timestamptz, a.ts))
                         from audit_log a
                         where a.device_id = v_dev.id and a.status = 'done'), '-infinity'::timestamptz)
  order by r.ts desc limit 1;
  if v_state = v_action then
    return jsonb_build_object('status', 'no_change', 'device', v_dev.name,
                              'message_en', format('%s is already %s. Nothing was switched.', v_dev.name, v_action),
                              'message_de', format('%s ist schon %s. Es wurde nichts geschaltet.', v_dev.name, case when v_action = 'off' then 'aus' else 'an' end));
  end if;

  -- No confirmation needed (device setting), or confirmed in the dashboard dialog: execute now
  if not v_dev.confirm_switch or coalesce(p_ui_confirmed, false) then
    insert into audit_log (device_id, action, triggered_by, reason, allowed, status, session_id, details)
    values (v_dev.id, 'switch_' || v_action, p_channel,
            case when coalesce(p_ui_confirmed, false) then 'Confirmed in the dashboard'
                 else 'Device does not need a confirmation' end,
            true, 'confirmed', p_session_id,
            jsonb_build_object('requested_device', p_device, 'turn_id', p_turn_id, 'request', p_user_message))
    returning id into v_id;
    return jsonb_build_object('status', 'execute', 'audit_id', v_id, 'device_id', v_dev.id,
                              'device', v_dev.name, 'address', v_dev.address, 'action', v_action,
                              'source', v_dev.source, 'model', v_dev.model);
  end if;

  -- Confirmation: a pending request from an EARLIER turn + the user's current message is a short "yes"
  v_is_yes := length(trim(coalesce(p_user_message, ''))) between 1 and 40
              and trim(p_user_message) ~* '^(yes|y|yeah|yep|ok|okay|sure|confirm|confirmed|do it|go ahead|ja|jo|jep|jawohl|klar|mach das|mach es|bestätigt|bestätige)([[:space:][:punct:]]|$)';

  select * into v_pending
  from audit_log
  where status = 'pending'
    and device_id = v_dev.id
    and action = 'switch_' || v_action
    and session_id is not distinct from p_session_id
    and coalesce(details ->> 'turn_id', '') is distinct from coalesce(p_turn_id, '')
    and ts > now() - interval '5 minutes'
  order by ts desc
  limit 1;

  if v_pending.id is not null and v_is_yes then
    update audit_log
    set status = 'confirmed', allowed = true, reason = 'Confirmed by the user',
        details = coalesce(details, '{}'::jsonb)
                  || jsonb_build_object('confirmed_at', now(), 'confirmation', p_user_message, 'confirm_turn_id', p_turn_id)
    where id = v_pending.id;
    return jsonb_build_object('status', 'execute', 'audit_id', v_pending.id, 'device_id', v_dev.id,
                              'device', v_dev.name, 'address', v_dev.address, 'action', v_action,
                              'source', v_dev.source, 'model', v_dev.model);
  end if;

  -- Otherwise: create a new pending request (older ones of this session expire)
  update audit_log set status = 'expired'
  where status = 'pending' and session_id is not distinct from p_session_id;

  insert into audit_log (device_id, action, triggered_by, reason, allowed, status, session_id, details)
  values (v_dev.id, 'switch_' || v_action, p_channel, 'Waiting for the user to confirm', null, 'pending', p_session_id,
          jsonb_build_object('requested_device', p_device, 'turn_id', p_turn_id, 'request', p_user_message))
  returning id into v_id;

  return jsonb_build_object(
    'status', 'needs_confirmation',
    'device', v_dev.name,
    'action', v_action,
    'current_power_w', v_power,
    'message_en', format('Switch %s %s? Reply yes to confirm.', v_dev.name, v_action),
    'message_de', format('%s %sschalten? Antworte mit ja zum Bestätigen.', v_dev.name, case when v_action = 'off' then 'aus' else 'ein' end)
  );
end;
$$;
