-- Fix 2: switch answers are written here word for word (English and German),
-- so the agent only copies them. Run in Supabase: SQL Editor -> New query -> Run.

create or replace function request_switch(
  p_device       text,
  p_action       text,
  p_channel      text default 'unknown',
  p_session_id   text default null,
  p_user_message text default null,
  p_turn_id      text default null      -- n8n execution id: confirmation must come from a LATER turn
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
  v_recent     int;
  v_state      text;
  v_power      numeric;
  v_pending    audit_log%rowtype;
  v_is_yes     boolean;
  v_id         bigint;
  v_switchable jsonb;
begin
  select coalesce(jsonb_agg(name order by name), '[]'::jsonb) into v_switchable
  from devices
  where coalesce(controllable, false) and not essential and source = 'shelly' and part_of is null;

  if v_action not in ('on', 'off') then
    return jsonb_build_object('status', 'refused', 'reason', 'The action must be on or off.');
  end if;

  -- Find the device: id, exact name, then a unique partial name
  select * into v_dev from devices where id = v_name or lower(name) = lower(v_name) limit 1;
  if v_dev.id is null and length(v_name) >= 3 then
    select count(*) into v_matches from devices where name ilike '%' || v_name || '%';
    if v_matches = 1 then
      select * into v_dev from devices where name ilike '%' || v_name || '%';
    end if;
  end if;

  -- Safety checks, strictest first
  if v_dev.id is null then
    v_reason := 'Unknown device or the name matches more than one device.';
  elsif v_dev.essential then
    v_reason := 'This device is marked as essential and can never be switched.';
  elsif not coalesce(v_dev.controllable, false) then
    v_reason := 'This device is not allowed to be switched. It can be allowed on the dashboard.';
  elsif v_dev.source <> 'shelly' or v_dev.address is null then
    v_reason := 'Only smart plugs can be switched at the moment.';
  else
    select count(*) into v_recent
    from audit_log
    where device_id = v_dev.id and action like 'switch_%' and status = 'done'
      and ts > now() - interval '1 hour';
    if v_recent >= 4 then
      v_reason := 'This device was already switched 4 times in the last hour. Please try again later.';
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
                              'device', v_dev.name, 'address', v_dev.address, 'action', v_action);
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

create or replace function finish_switch(p_audit_id bigint, p_ok boolean, p_details jsonb default '{}'::jsonb)
returns jsonb
language plpgsql
set search_path = public
as $$
declare
  r      audit_log%rowtype;
  v_name text;
  v_back text;
  v_time text;
begin
  update audit_log
  set status  = case when p_ok then 'done' else 'failed' end,
      allowed = true,
      reason  = case when p_ok then 'Switched after the user confirmed' else 'The plug did not respond' end,
      details = coalesce(details, '{}'::jsonb) || jsonb_build_object('result', p_details, 'finished_at', now())
  where id = p_audit_id and status = 'confirmed'
  returning * into r;

  if r.id is null then
    return jsonb_build_object('status', 'failed', 'reason', 'No confirmed request found. Nothing was switched.');
  end if;

  select name into v_name from devices where id = r.device_id;
  v_back := case when r.action = 'switch_off' then 'on' else 'off' end;

  v_time := to_char(now() at time zone 'Europe/Berlin', 'HH24:MI');
  if p_ok then
    return jsonb_build_object(
      'status', 'done', 'device', v_name, 'action', replace(r.action, 'switch_', ''), 'time_berlin', v_time,
      'message_en', format(E'%s is now %s (%s).\n\n• To undo, write: switch %s %s',
                           v_name, replace(r.action, 'switch_', ''), v_time, v_name, v_back),
      'message_de', format(E'%s ist jetzt %s (%s Uhr).\n\n• Rückgängig machen: schreib „%s %sschalten“',
                           v_name, case when r.action = 'switch_off' then 'aus' else 'an' end, v_time,
                           v_name, case when v_back = 'off' then 'aus' else 'ein' end));
  end if;
  return jsonb_build_object('status', 'failed', 'device', v_name,
                            'message_en', format('%s did not respond. Nothing was switched.', v_name),
                            'message_de', format('%s hat nicht reagiert. Es wurde nichts geschaltet.', v_name));
end;
$$;
