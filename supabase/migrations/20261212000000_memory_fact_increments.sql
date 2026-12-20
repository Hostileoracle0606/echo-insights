-- Increments as an event log, computed when read.
--
-- "I picked up another coin" is a change, not a new total. It used to be stored as a total (1) or
-- dropped as a repeat, so memory kept answering with the old count. Now each fact says whether it is
-- a total ('set', every fact so far) or a change ('increment'). Increments are events: stored as
-- said, never merged or superseded. The value at any time is the last total plus the increments
-- after it, computed by whoever reads (get_current_facts here; retrieve-memory's fact-answers.ts).
-- A total the user states always starts over: increments before it no longer count.

alter table public.memory_facts
  add column change text not null default 'set' check (change in ('set', 'increment'));

create or replace function public._memory_fact_json(f public.memory_facts)
returns jsonb
language sql
immutable
set search_path = public, pg_temp
as $$
  select jsonb_build_object(
    'id', f.id,
    'entityId', f.entity_id,
    'attribute', f.attribute,
    'valueNum', f.value_num,
    'valueText', f.value_text,
    'unit', f.unit,
    'status', f.status,
    'eventAt', f.event_at,
    'statedAt', f.stated_at,
    'supersedesFactId', f.supersedes_fact_id,
    'provenance', f.provenance,
    'sourceNotebookId', f.source_notebook_id,
    'sourceEntryId', f.source_entry_id,
    'change', f.change
  );
$$;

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
      select f.id into v_id
        from public.memory_facts f
       where f.user_id = v_uid and f.source_entry_id = p_entry_id and f.entity_id = v_entity
         and f.attribute = v_attribute and f.change = 'increment' and f.retracted_at is null
         and f.value_num = v_num and (f.unit is not distinct from v_unit)
       limit 1;
      if v_id is not null then
        v_outcome := 'repeat';
      else
        insert into public.memory_facts (
          user_id, entity_id, attribute, value_num, unit, status, change,
          event_at, stated_at, source_notebook_id, source_entry_id
        ) values (
          v_uid, v_entity, v_attribute, v_num, v_unit, 'confirmed', 'increment',
          v_event, v_said, p_notebook_id, p_entry_id
        ) returning id into v_id;
        v_outcome := 'event';
      end if;
      v_recorded := v_recorded || jsonb_build_object(
        'factId', v_id, 'entityId', v_entity, 'attribute', v_attribute, 'outcome', v_outcome
      );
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

create or replace function public.get_current_facts(p_entity_ids text[])
returns jsonb
language plpgsql
stable
security definer
set search_path = public, pg_temp
as $$
declare
  v_uid uuid := public._memory_fact_uid();
  v_ids text[] := (coalesce(p_entity_ids, '{}'::text[]))[1:60];
begin
  return coalesce((
    with live as (
      select f.*
        from public.memory_facts f
       where f.user_id = v_uid and f.retracted_at is null and f.entity_id = any (v_ids)
    ),
    last_total as (
      select distinct on (l.entity_id, l.attribute) l.*
        from live l
       where l.status = 'confirmed' and l.change = 'set'
       order by l.entity_id, l.attribute,
                coalesce(l.event_at, l.stated_at) desc, l.stated_at desc, l.created_at desc
    ),
    -- The value now: the last total plus every increment said after it (the event log, computed
    -- when read). Increments with no total before them are returned as one increment: a change
    -- whose starting point was never said.
    current_value as (
      select t.id, t.user_id, t.entity_id, t.attribute,
             t.value_num + coalesce((
               select sum(i.value_num) from live i
                where i.entity_id = t.entity_id and i.attribute = t.attribute
                  and i.status = 'confirmed' and i.change = 'increment'
                  and (i.unit is null or t.unit is null or lower(i.unit) = lower(t.unit))
                  and coalesce(i.event_at, i.stated_at) > coalesce(t.event_at, t.stated_at)
             ), 0) as value_num,
             t.value_text, t.unit, t.status, t.event_at, t.stated_at, t.supersedes_fact_id,
             t.retracted_at, t.retraction_reason, t.provenance, t.source_notebook_id,
             t.source_entry_id, t.created_at, t.change
        from last_total t
      union all
      select (array_agg(i.id order by i.stated_at desc))[1], v_uid, i.entity_id, i.attribute,
             sum(i.value_num), null, max(i.unit), 'confirmed', max(i.event_at), max(i.stated_at), null,
             null, null, 'extracted', null, null, max(i.created_at), 'increment'
        from live i
       where i.status = 'confirmed' and i.change = 'increment'
         and not exists (select 1 from last_total t where t.entity_id = i.entity_id and t.attribute = i.attribute)
       group by i.entity_id, i.attribute
    ),
    later_plans as (
      select distinct on (l.entity_id, l.attribute, l.status) l.*
        from live l
        left join current_value c on c.entity_id = l.entity_id and c.attribute = l.attribute
       where l.status <> 'confirmed' and (c.id is null or l.stated_at > c.stated_at)
       order by l.entity_id, l.attribute, l.status, l.stated_at desc
    )
    select jsonb_agg(public._memory_fact_json(x::public.memory_facts) order by x.entity_id, x.attribute, x.status, x.id)
      from (select * from current_value union all select * from later_plans) x
  ), '[]'::jsonb);
end;
$$;
