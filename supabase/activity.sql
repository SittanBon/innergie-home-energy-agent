-- INNERGIE activity list: what was switched, by whom, when, with "undo" for the latest switch of a device.
-- Run in Supabase: SQL Editor -> New query -> Run. Safe to run more than once.
create or replace function list_activity(p_limit int default 30)
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  with a as (
    select l.*, d.name as dev_name, d.controllable, d.essential, d.removed_at,
           case when l.action like 'switch_%' and l.status = 'done'
                then row_number() over (partition by l.device_id, (l.action like 'switch_%' and l.status = 'done')
                                        order by l.ts desc) end as rn_done
    from audit_log l
    left join devices d on d.id = l.device_id
    where l.status not in ('pending', 'expired', 'confirmed', 'running', 'done_test')
    order by l.ts desc
    limit least(greatest(p_limit, 1), 100)
  )
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', a.id,
    'time_berlin', to_char(a.ts at time zone 'Europe/Berlin', 'DD.MM. HH24:MI'),
    'by', case a.triggered_by when 'telegram' then 'Telegram' when 'dashboard' then 'Dashboard'
                              when 'automation' then 'Automation' when 'siri' then 'Siri' else initcap(coalesce(a.triggered_by, 'System')) end,
    'status', a.status,
    'text', case
      when a.action like 'switch_%' and a.status = 'done'
        then format('%s switched %s', coalesce(a.dev_name, a.device_id), replace(a.action, 'switch_', ''))
      when a.action like 'switch_%' and a.status = 'skipped'
        then format('%s not switched %s: %s', coalesce(a.dev_name, a.device_id), replace(a.action, 'switch_', ''), a.reason)
      when a.action like 'switch_%' and a.status = 'refused'
        then format('Refused: %s %s. %s', coalesce(a.dev_name, a.details ->> 'requested_device', 'device'), replace(a.action, 'switch_', ''), a.reason)
      when a.action like 'switch_%' and a.status = 'failed'
        then format('%s did not respond (switch %s)', coalesce(a.dev_name, a.device_id), replace(a.action, 'switch_', ''))
      when a.action = 'device_added'   then format('Device added: %s', coalesce(a.dev_name, a.device_id))
      when a.action = 'device_removed' then format('Device removed: %s (%s)', coalesce(a.details ->> 'name', a.device_id), lower(a.reason))
      when a.action = 'rule_added'     then format('Automation added for %s: %s', coalesce(a.dev_name, a.device_id), a.reason)
      when a.action = 'rule_deleted'   then format('Automation deleted for %s: %s', coalesce(a.dev_name, a.device_id), a.reason)
      else coalesce(a.reason, a.action) end,
    -- undo: only the latest successful switch of a device, within 24 h, if it can still be switched
    'undo_device_id', case when a.rn_done = 1 and a.ts > now() - interval '24 hours'
                            and a.removed_at is null and coalesce(a.controllable, false) and not coalesce(a.essential, false)
                           then a.device_id end,
    'undo_action', case when a.action = 'switch_off' then 'on' else 'off' end
  ) order by a.ts desc), '[]'::jsonb)
  from a;
$$;

revoke execute on function list_activity(int) from public, anon;
grant  execute on function list_activity(int) to authenticated, service_role;

select list_activity(5);
