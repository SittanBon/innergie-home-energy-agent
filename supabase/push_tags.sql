-- innergie: friendlier pushes for planner results (10 Dec 2026)
-- plan_done -> ✅ and normal priority; plan_failed stays ⚠️; budget alerts unchanged.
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
           'title', coalesce(title, case when rule = 'budget_100' then 'Over budget this month' when rule = 'budget_85' then 'Budget almost used' else 'innergie notice' end),
           'message', message,
           'priority', case when rule = 'budget_100' then 5 when rule = 'plan_done' then 3 else 4 end,
           'tags', case when rule = 'budget_100' then '["rotating_light"]'::jsonb
                        when rule = 'plan_done' then '["white_check_mark","seedling"]'::jsonb
                        else '["warning"]'::jsonb end
         ) order by ts), '[]'::jsonb)
  from due;
$$;
