-- Fix 6: smarter device names - nicknames (aliases), German compound words, typo tolerance.
-- Includes fix 4 and 5. Run in Supabase: SQL Editor -> New query -> Run.

-- 2b. Device names: nicknames, German compounds, typo tolerance -------------------
alter table devices add column if not exists aliases text[] not null default '{}';
comment on column devices.aliases is 'Nicknames the user may use for this device, e.g. {couch light, Sofalampe}';
create schema if not exists extensions;
create extension if not exists pg_trgm with schema extensions;

-- "Schlafzimmerlampe" / "the bedroom light" / "Büro Licht" -> "bedroom lamp" / "office lamp"
create or replace function norm_device_name2(t text)
returns text
language sql
immutable
set search_path = public
as $fn$
  select trim(regexp_replace(
    regexp_replace(regexp_replace(regexp_replace(regexp_replace(regexp_replace(regexp_replace(regexp_replace(
      lower(coalesce(t, '')),
      '[()/,.!?-]', ' ', 'g'),
      '([[:alpha:]]{3,})(lampen?|licht|leuchten?)\M', '\1 \2', 'g'),                    -- split compounds
      '\m(lights?|lite|licht|lampen?|leuchten?|bulbs?|birnen?|lamps)\M', 'lamp', 'g'),
      '\m(schlafzimmer)\M', 'bedroom', 'g'),
      '\m(wohnzimmer)\M', 'living room', 'g'),
      '\m(büro|buero|arbeitszimmer)\M', 'office', 'g'),
      '\m(küche|kueche)\M', 'kitchen', 'g'),
    '\m(the|my|die|der|das|den|dem|mein|meine|meinen|im|in|on|off|an|aus|ein|switch|turn|schalte|mach|please|bitte)\M', ' ', 'g'))
$fn$;

drop function if exists norm_device_name(text);  -- replaced by norm_device_name2

-- Finds one device for what the user said. Returns {"id": ...} or {"candidates": "A, B"} or {}.
-- Order: exact id / name / nickname -> same words in a name or nickname -> clear best typo match.
create or replace function match_device(p_name text)
returns jsonb
language plpgsql
stable
set search_path = public, extensions
as $fn$
declare
  v      text := trim(coalesce(p_name, ''));
  n      text := norm_device_name2(p_name);
  v_id   text;
  v_cnt  int;
  v_cand text;
  t1_id  text; t1_sim real;
  t2_sim real;
begin
  if v = '' then return '{}'::jsonb; end if;

  -- 1. exact id, name or nickname (case-insensitive)
  select d.id into v_id from devices d
  where d.id = v or lower(d.name) = lower(v)
     or exists (select 1 from unnest(d.aliases) a where lower(a) = lower(v))
  limit 1;
  if v_id is not null then return jsonb_build_object('id', v_id); end if;

  if n = '' then return '{}'::jsonb; end if;

  -- 2. every word of the request appears in the name or in one nickname
  select count(*), min(d.id), string_agg(d.name, ', ' order by d.name) into v_cnt, v_id, v_cand
  from devices d
  where exists (
    select 1 from unnest(array[d.name] || d.aliases) s
    where not exists (
      select 1 from unnest(string_to_array(n, ' ')) w
      where w <> '' and position(w in norm_device_name2(s)) = 0));
  if v_cnt = 1 then return jsonb_build_object('id', v_id); end if;
  if v_cnt > 1 then return jsonb_build_object('candidates', v_cand); end if;

  -- 3. typos: only a clear winner (similarity >= 0.45 and well ahead of the next device)
  select x.id, x.sim into t1_id, t1_sim
  from (select d.id, max(greatest(similarity(n, norm_device_name2(s)), word_similarity(n, norm_device_name2(s)))) as sim
        from devices d, unnest(array[d.name] || d.aliases) s group by d.id) x
  order by x.sim desc limit 1;
  select x.sim into t2_sim
  from (select d.id, max(greatest(similarity(n, norm_device_name2(s)), word_similarity(n, norm_device_name2(s)))) as sim
        from devices d, unnest(array[d.name] || d.aliases) s group by d.id) x
  where x.id <> t1_id
  order by x.sim desc limit 1;
  if t1_sim >= 0.45 and t1_sim - coalesce(t2_sim, 0) >= 0.15 then
    return jsonb_build_object('id', t1_id, 'fuzzy', true);
  end if;
  return '{}'::jsonb;
end;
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
  v_match      jsonb;
begin
  select coalesce(jsonb_agg(name order by name), '[]'::jsonb) into v_switchable
  from devices
  where coalesce(controllable, false) and not essential and source in ('shelly', 'wiz', 'govee') and address is not null;

  if v_action not in ('on', 'off') then
    return jsonb_build_object('status', 'refused', 'reason', 'The action must be on or off.');
  end if;

  -- Find the device (exact, nickname, same words, clear typo match)
  v_match := match_device(v_name);
  if v_match ? 'id' then
    select * into v_dev from devices where id = v_match ->> 'id';
  end if;
  v_candidates := v_match ->> 'candidates';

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
  -- (a guessed name from a typo always asks first)
  if (not v_dev.confirm_switch and not (v_match ? 'fuzzy')) or coalesce(p_ui_confirmed, false) then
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
    'message_en', case when v_match ? 'fuzzy'
                       then format('Did you mean %s? Switch it %s? Reply yes to confirm.', v_dev.name, v_action)
                       else format('Switch %s %s? Reply yes to confirm.', v_dev.name, v_action) end,
    'message_de', case when v_match ? 'fuzzy'
                       then format('Meinst du %s? %sschalten? Antworte mit ja zum Bestätigen.', v_dev.name, case when v_action = 'off' then 'Aus' else 'Ein' end)
                       else format('%s %sschalten? Antworte mit ja zum Bestätigen.', v_dev.name, case when v_action = 'off' then 'aus' else 'ein' end) end
  );
end;
$$;

-- 6. Dashboard may edit only the switching settings of a device -------------------
grant update (controllable, confirm_switch, max_switches_per_day, essential, name, aliases) on devices to authenticated;
drop policy if exists "auth update device switch settings" on devices;
create policy "auth update device switch settings" on devices for update to authenticated using (true) with check (true);

-- Names must stay unique (case-insensitive), otherwise "switch X" would be ambiguous
create unique index if not exists devices_name_unique on devices (lower(name));

-- Example nicknames (change them later in the dashboard, Setup -> Devices)
update devices set aliases = '{couch light, Sofalampe, Couchlampe}' where id = 'govee_living' and aliases = '{}';
update devices set aliases = '{Nachttischlampe, bed light}'        where id = 'govee_bed'    and aliases = '{}';
update devices set aliases = '{desk lamp, Schreibtischlampe}'       where id = 'wiz_office'   and aliases = '{}';
update devices set aliases = '{TV, Fernseher}'                      where id = 'tv_desk'      and aliases = '{}';

select id, name, aliases from devices order by name;
