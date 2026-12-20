-- record_memory_facts: a retried increment is matched by its original key, value, unit AND event
-- time, and its join target is resolved once, only when a new row is stored. After 20261219400000.
--
-- 20261218100200 resolved the join target first and then looked for a repeat under the joined key,
-- with no event time: a retry after the target changed (a second close total made the join ambiguous,
-- or a total appeared on the increment's own key) stored a second row, and two increments of the same
-- size said for different days in one entry counted once. The rest of the body is 20261218100200's,
-- unchanged (sets, corrections, plans).

create or replace function public.record_memory_facts(
  p_notebook_id uuid,
  p_entry_id uuid,
  p_facts jsonb,
  p_replace boolean default false
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_uid uuid := public._memory_fact_uid();
  v_said timestamptz;
  v_item jsonb;
  v_entity text;
  v_attribute text;
  v_num numeric;
  v_text text;
  v_unit text;
  v_status text;
  v_event timestamptz;
  v_prev_num numeric;
  v_prev_text text;
  v_change text;
  v_key timestamptz;
  v_in_effect public.memory_facts;
  v_later boolean;
  v_id uuid;
  v_target record;
  v_target_entity text;
  v_target_attribute text;
  v_joined_from text;
  v_outcome text;
  v_recorded jsonb := '[]'::jsonb;
  v_skipped int := 0;
begin
  if jsonb_typeof(p_facts) is distinct from 'array' then
    raise exception 'facts must be an array' using errcode = '22023';
  end if;
  select j.created_at into v_said
    from public.journal_entries j
   where j.id = p_entry_id and j.user_id = v_uid and j.notebook_id = p_notebook_id;
  if v_said is null then
    raise exception 'unknown entry' using errcode = '22023';
  end if;

  if p_replace then
    delete from public.memory_facts
     where user_id = v_uid and source_entry_id = p_entry_id and provenance = 'extracted';
  end if;

  for v_item in select value from jsonb_array_elements(p_facts) limit 20 loop
    v_entity := btrim(coalesce(v_item ->> 'entityId', ''));
    v_attribute := regexp_replace(lower(btrim(coalesce(v_item ->> 'attribute', ''))), '\s+', ' ', 'g');
    v_num := case when jsonb_typeof(v_item -> 'valueNum') = 'number' then (v_item ->> 'valueNum')::numeric end;
    v_text := left(nullif(btrim(coalesce(v_item ->> 'valueText', '')), ''), 500);
    v_unit := left(nullif(btrim(coalesce(v_item ->> 'unit', '')), ''), 40);
    v_status := coalesce(v_item ->> 'status', 'confirmed');
    v_prev_num := case when jsonb_typeof(v_item -> 'previousValueNum') = 'number'
                       then (v_item ->> 'previousValueNum')::numeric end;
    v_prev_text := left(nullif(btrim(coalesce(v_item ->> 'previousValueText', '')), ''), 500);
    -- An increment is a numeric change ("one more coin"), never a new total.
    v_change := case when v_item ->> 'change' = 'increment' and v_num is not null then 'increment' else 'set' end;
    begin
      v_event := (v_item ->> 'eventAt')::timestamptz;
    exception when others then
      v_event := null;
    end;

    if v_entity = '' or v_attribute = '' or length(v_attribute) > 80
       or (v_num is null and v_text is null)
       or v_status not in ('confirmed', 'proposed', 'cancelled')
       or not exists (select 1 from public.entities e where e.user_id = v_uid and e.id = v_entity) then
      v_skipped := v_skipped + 1;
      continue;
    end if;

    v_key := coalesce(v_event, v_said);
    v_id := null;

    -- An increment is an event in the log: stored as said, never merged or superseded. The current
    -- value is computed when read (last total + the increments after it). A retry of the same entry
    -- finds its row instead of adding it twice.
    if v_change = 'increment' and v_status = 'confirmed' then
      -- A retry of this entry finds its row by the ORIGINAL key (as said, or as kept in joined_from),
      -- value, unit and event time, before any join target is resolved: the target can change between
      -- the first try and the retry (a new close total, a total on its own key), and an increment of
      -- the same size said for another day in the same entry is a second event, not a repeat.
      select f.id, f.entity_id, f.attribute, f.joined_from
        into v_id, v_target_entity, v_target_attribute, v_joined_from
        from public.memory_facts f
       where f.user_id = v_uid and f.source_entry_id = p_entry_id and f.change = 'increment'
         and f.retracted_at is null and f.value_num = v_num and (f.unit is not distinct from v_unit)
         and (f.event_at is not distinct from v_event)
         and ((f.joined_from is null and f.entity_id = v_entity and f.attribute = v_attribute)
              or f.joined_from = v_entity || ' / ' || v_attribute)
       order by f.created_at
       limit 1;
      if v_id is not null then
        v_entity := v_target_entity;
        v_attribute := v_target_attribute;
        v_outcome := 'repeat';
      else
        -- No total under this key: attach to the user's one close key, if there is exactly one.
        -- Resolved once, here, for the new row only.
        v_joined_from := null;
        select t.entity_id, t.attribute into v_target
          from public._increment_join_target(v_uid, v_entity, v_attribute, v_unit) t;
        if v_target.entity_id is not null then
          v_joined_from := v_entity || ' / ' || v_attribute;
          v_entity := v_target.entity_id;
          v_attribute := v_target.attribute;
        end if;
        insert into public.memory_facts (
          user_id, entity_id, attribute, value_num, unit, status, change, joined_from,
          event_at, stated_at, source_notebook_id, source_entry_id
        ) values (
          v_uid, v_entity, v_attribute, v_num, v_unit, 'confirmed', 'increment', v_joined_from,
          v_event, v_said, p_notebook_id, p_entry_id
        ) returning id into v_id;
        v_outcome := 'event';
      end if;
      v_recorded := v_recorded || (jsonb_build_object(
        'factId', v_id, 'entityId', v_entity, 'attribute', v_attribute, 'outcome', v_outcome
      ) || case when v_joined_from is null then '{}'::jsonb
                else jsonb_build_object('joinedFrom', v_joined_from) end);
      continue;
    end if;

    -- A correction made after this was said wins.
    if exists (
      select 1 from public.memory_facts f
       where f.user_id = v_uid and f.entity_id = v_entity and f.attribute = v_attribute
         and f.retracted_at is null and f.provenance = 'user_corrected' and f.stated_at >= v_said
    ) then
      v_outcome := 'pinned';
    elsif v_status = 'confirmed' then
      select f.* into v_in_effect
        from public.memory_facts f
       where f.user_id = v_uid and f.entity_id = v_entity and f.attribute = v_attribute
         and f.retracted_at is null and f.status = 'confirmed' and f.change = 'set'
         and coalesce(f.event_at, f.stated_at) <= v_key
       order by coalesce(f.event_at, f.stated_at) desc, f.stated_at desc, f.created_at desc
       limit 1;

      if v_in_effect.id is not null and public._memory_fact_matches(v_in_effect, v_num, v_text, v_unit) then
        v_outcome := 'repeat';
        v_id := v_in_effect.id;
      else
        -- "From X to Y": X is the version Y replaced.
        if (v_prev_num is not null or v_prev_text is not null)
           and (v_in_effect.id is null
                or not public._memory_fact_matches(v_in_effect, v_prev_num, v_prev_text, v_unit)) then
          insert into public.memory_facts (
            user_id, entity_id, attribute, value_num, value_text, unit, status,
            event_at, stated_at, supersedes_fact_id, source_notebook_id, source_entry_id
          ) values (
            v_uid, v_entity, v_attribute, v_prev_num, v_prev_text, v_unit, 'confirmed',
            v_event - interval '1 second', v_said - interval '1 second', v_in_effect.id,
            p_notebook_id, p_entry_id
          ) returning * into v_in_effect;
        end if;

        v_later := exists (
          select 1 from public.memory_facts f
           where f.user_id = v_uid and f.entity_id = v_entity and f.attribute = v_attribute
             and f.retracted_at is null and f.status = 'confirmed' and f.change = 'set'
             and coalesce(f.event_at, f.stated_at) > v_key
        );
        insert into public.memory_facts (
          user_id, entity_id, attribute, value_num, value_text, unit, status,
          event_at, stated_at, supersedes_fact_id, source_notebook_id, source_entry_id
        ) values (
          v_uid, v_entity, v_attribute, v_num, v_text, v_unit, 'confirmed',
          v_event, v_said, v_in_effect.id, p_notebook_id, p_entry_id
        ) returning id into v_id;
        v_outcome := case when v_later then 'history'
                          when v_in_effect.id is not null then 'superseded'
                          else 'inserted' end;
      end if;
    else
      select f.id into v_id
        from public.memory_facts f
       where f.user_id = v_uid and f.entity_id = v_entity and f.attribute = v_attribute
         and f.retracted_at is null and f.status = v_status
         and public._memory_fact_matches(f, v_num, v_text, v_unit)
       limit 1;
      if v_id is not null then
        v_outcome := 'repeat';
      else
        insert into public.memory_facts (
          user_id, entity_id, attribute, value_num, value_text, unit, status,
          event_at, stated_at, source_notebook_id, source_entry_id
        ) values (
          v_uid, v_entity, v_attribute, v_num, v_text, v_unit, v_status,
          v_event, v_said, p_notebook_id, p_entry_id
        ) returning id into v_id;
        v_outcome := 'inserted';
      end if;
    end if;

    v_in_effect := null;
    v_recorded := v_recorded || jsonb_build_object(
      'factId', v_id, 'entityId', v_entity, 'attribute', v_attribute, 'outcome', v_outcome
    );
  end loop;

  return jsonb_build_object('recorded', v_recorded, 'skipped', v_skipped);
end;
$$;


