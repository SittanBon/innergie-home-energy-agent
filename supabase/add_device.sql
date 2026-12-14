-- INNERGIE: add and remove devices from the dashboard
-- add_device:    only n8n may call it, and n8n only does so after a successful test reading.
-- remove_device: the logged-in dashboard user; keeps the history by default.
-- Run in Supabase: SQL Editor -> New query -> Run. Safe to run more than once.

-- 1. A removed device stays in the table so its history keeps its name ----------
alter table devices add column if not exists removed_at timestamptz;
comment on column devices.removed_at is 'Set when removed in the dashboard; source becomes ''removed'' so collectors skip it';

-- 2. Home-network address check ---------------------------------------------------
create or replace function is_private_ipv4(t text)
returns boolean
language sql
immutable
set search_path = public
as $$
  select coalesce(trim(t) ~ '^(10\.[0-9]{1,3}|192\.168|172\.(1[6-9]|2[0-9]|3[01]))\.[0-9]{1,3}\.[0-9]{1,3}$', false)
     and coalesce((select bool_and(p::int between 0 and 255)
                    from unnest(string_to_array(trim(t), '.')) p), false);
$$;

-- 3. add_device ---------------------------------------------------------------------
create or replace function add_device(
  p_type        text,
  p_name        text,
  p_address     text,
  p_model       text    default null,
  p_rated_watts numeric default null,
  p_part_of     text    default null,
  p_aliases     text[]  default '{}'
)
returns jsonb
language plpgsql
set search_path = public
as $$
declare
  v_type text := lower(trim(coalesce(p_type, '')));
  v_name text := trim(coalesce(p_name, ''));
  v_addr text := trim(coalesce(p_address, ''));
  v_base text;
  v_id   text;
  v_n    int := 1;
  v_dup  text;
begin
  if v_type not in ('shelly', 'wiz', 'govee') then
    return jsonb_build_object('status', 'error', 'message', 'Choose a Shelly plug, a WiZ bulb or a Govee lamp.');
  end if;
  if length(v_name) not between 1 and 40 then
    return jsonb_build_object('status', 'error', 'message', 'The name needs 1 to 40 characters.');
  end if;
  select name into v_dup from devices where lower(name) = lower(v_name) limit 1;
  if v_dup is not null then
    return jsonb_build_object('status', 'error', 'message', format('"%s" is already used by another device.', v_name));
  end if;
  if v_type in ('shelly', 'wiz') and not is_private_ipv4(v_addr) then
    return jsonb_build_object('status', 'error', 'message', 'Use the device''s address in your home network, e.g. 192.168.1.155.');
  end if;
  if v_type = 'govee' and v_addr !~ '^([0-9A-Fa-f]{2}:){5,7}[0-9A-Fa-f]{2}$' then
    return jsonb_build_object('status', 'error', 'message', 'Pick the Govee lamp from the list.');
  end if;
  if v_type = 'govee' and coalesce(trim(p_model), '') = '' then
    return jsonb_build_object('status', 'error', 'message', 'The Govee model is missing. Pick the lamp from the list.');
  end if;
  select name into v_dup from devices where address = v_addr and removed_at is null limit 1;
  if v_dup is not null then
    return jsonb_build_object('status', 'error', 'message', format('This device is already added as "%s".', v_dup));
  end if;
  if v_type in ('wiz', 'govee') and (p_rated_watts is null or p_rated_watts not between 1 and 200) then
    return jsonb_build_object('status', 'error', 'message', 'Enter the bulb''s watts (1 to 200), printed on the bulb or its box.');
  end if;
  if p_part_of is not null and not exists (
       select 1 from devices where id = p_part_of and source = 'shelly' and removed_at is null) then
    return jsonb_build_object('status', 'error', 'message', '"Part of" must be one of your plugs.');
  end if;

  -- id from the name: "TV plug" -> tv_plug, tv_plug_2, ...
  v_base := left(trim(both '_' from regexp_replace(
              replace(replace(replace(replace(lower(v_name), 'ä', 'ae'), 'ö', 'oe'), 'ü', 'ue'), 'ß', 'ss'),
              '[^a-z0-9]+', '_', 'g')), 30);
  if v_base = '' then v_base := 'device'; end if;
  v_id := v_base;
  while exists (select 1 from devices where id = v_id) loop
    v_n := v_n + 1;
    v_id := v_base || '_' || v_n;
  end loop;

  insert into devices (id, name, type, source, address, model, rated_watts,
                       controllable, essential, confirm_switch, max_switches_per_day, part_of, aliases)
  values (v_id, v_name, case when v_type = 'shelly' then 'plug' else 'bulb' end, v_type, v_addr,
          nullif(trim(coalesce(p_model, '')), ''),
          case when v_type = 'shelly' then null else p_rated_watts end,
          false, false, false, 20, p_part_of,
          coalesce((select array_agg(distinct trim(a)) from unnest(p_aliases) a where trim(a) <> ''), '{}'));

  insert into audit_log (device_id, action, triggered_by, reason, allowed, status, details)
  values (v_id, 'device_added', 'dashboard', 'Added from the dashboard after a successful test reading', true, 'done',
          jsonb_build_object('type', v_type, 'address', v_addr));

  return jsonb_build_object('status', 'added', 'id', v_id, 'name', v_name,
    'message', format('%s was added. It starts as not switchable: turn on "Switchable" in the list if you want to switch it.', v_name));
end;
$$;

-- 4. remove_device --------------------------------------------------------------------
create or replace function remove_device(p_id text, p_keep_history boolean default true)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  d       devices%rowtype;
  v_rules int := 0;
begin
  select * into d from devices where id = p_id and removed_at is null;
  if d.id is null then
    return jsonb_build_object('status', 'error', 'message', 'This device was not found or is already removed.');
  end if;

  update devices set part_of = null where part_of = p_id;                     -- lamps on this plug become standalone
  update energy_plan_rules set status = 'paused'
  where device_id = p_id and status in ('active', 'proposed');
  get diagnostics v_rules = row_count;

  if not coalesce(p_keep_history, true) then
    delete from hourly_usage where device_id = p_id;
    delete from readings     where device_id = p_id;
  end if;

  update devices
  set removed_at = now(), source = 'removed', controllable = false, aliases = '{}',
      name = d.name || to_char(now() at time zone 'Europe/Berlin', ' "(removed" DD.MM. HH24:MI")"')
  where id = p_id;

  insert into audit_log (device_id, action, triggered_by, reason, allowed, status, details)
  values (p_id, 'device_removed', 'dashboard',
          case when coalesce(p_keep_history, true) then 'Removed, history kept' else 'Removed, readings deleted' end,
          true, 'done', jsonb_build_object('name', d.name, 'source', d.source, 'rules_paused', v_rules));

  return jsonb_build_object('status', 'removed', 'name', d.name, 'rules_paused', v_rules,
    'message', format('%s was removed%s.', d.name,
                      case when coalesce(p_keep_history, true) then '; its history stays in your numbers' else ' with its readings' end));
end;
$$;

-- 5. Who may call what ----------------------------------------------------------------
revoke execute on function add_device(text, text, text, text, numeric, text, text[]) from public, anon, authenticated;
grant  execute on function add_device(text, text, text, text, numeric, text, text[]) to service_role;
revoke execute on function remove_device(text, boolean) from public, anon;
grant  execute on function remove_device(text, boolean) to authenticated, service_role;
grant  select on audit_log to authenticated;   -- the dashboard's activity list (Tuesday) reads it
drop policy if exists "auth read audit_log" on audit_log;
create policy "auth read audit_log" on audit_log for select to authenticated using (true);

select id, name, source, removed_at from devices order by name;
