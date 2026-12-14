-- INNERGIE heater guard: the agent (chat, Telegram, Siri) may switch a never_auto_on device OFF, never ON.
-- Your own click on the dashboard toggle (or "undo") stays allowed. Automation "on" rules are already blocked (learning.sql).
-- How: your existing request_switch is renamed to request_switch_core (unchanged), and a small guard function
-- with the same name and arguments checks first, then calls it. No n8n change needed.
-- Run in Supabase: SQL Editor -> New query -> Run. Safe to run more than once.

-- 1. Rename the existing function once (only if the guard is not installed yet)
do $$
begin
  if not exists (select 1 from pg_proc where proname = 'request_switch_core') then
    alter function request_switch(text, text, text, text, text, text, boolean) rename to request_switch_core;
  end if;
end;
$$;

-- 2. The guard, same name and arguments as before
create or replace function request_switch(
  p_device       text,
  p_action       text,
  p_channel      text default 'unknown',
  p_session_id   text default null,
  p_user_message text default null,
  p_turn_id      text default null,
  p_ui_confirmed boolean default false
)
returns jsonb
language plpgsql
set search_path = public
as $$
declare
  v_dev devices%rowtype;
  v_reason text;
begin
  if lower(trim(coalesce(p_action, ''))) = 'on' then
    select * into v_dev from devices where id = match_device(coalesce(p_device, '')) ->> 'id';
    -- a conversation (chat, Telegram, Siri) or anything that is not your own dashboard click
    if v_dev.id is not null and v_dev.never_auto_on
       and (coalesce(p_channel, 'unknown') <> 'dashboard' or coalesce(trim(p_user_message), '') <> '') then
      v_reason := format('INNERGIE may switch %s off, but never on. Switch it on at the device or with its toggle on the dashboard.', v_dev.name);
      insert into audit_log (device_id, action, triggered_by, reason, allowed, status, session_id, details)
      values (v_dev.id, 'switch_on', p_channel, v_reason, false, 'refused', p_session_id,
              jsonb_build_object('requested_device', p_device, 'turn_id', p_turn_id, 'guard', 'never_auto_on'));
      return jsonb_build_object(
        'status', 'refused', 'device', v_dev.name, 'reason', v_reason,
        'message_en', v_reason,
        'message_de', format('INNERGIE darf %s ausschalten, aber nie einschalten. Schalte es am Gerät oder mit seinem Schalter im Dashboard ein.', v_dev.name));
    end if;
  end if;

  return request_switch_core(p_device, p_action, p_channel, p_session_id, p_user_message, p_turn_id, p_ui_confirmed);
end;
$$;

-- 3. Same callers as before: n8n (service_role)
revoke execute on function request_switch(text, text, text, text, text, text, boolean) from public, anon, authenticated;
grant  execute on function request_switch(text, text, text, text, text, text, boolean) to service_role;

-- Test (nothing is switched, it only checks and logs a refusal):
select request_switch('Heater', 'on', 'telegram', 'guard-test', 'switch the heater on', 'guard-test-1', false);
