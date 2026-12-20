-- Links each journal entry to the conversation turn it was committed from, so
-- deleting one entry can erase that turn's Mem0 memories. Mem0 tags memories
-- with the turn id (extraction runs before the entry exists); without this
-- link the erasure queue only knew the entry id, which matches nothing in Mem0.
--
--   commit: the app sends entry.turnId; the commit stores it on the new entry.
--   delete: the 'entry' erasure targets turn_id (or the entry id for entries
--           committed before this column existed, which Mem0 never tagged).

alter table public.journal_entries
  add column turn_id text check (turn_id is null or char_length(turn_id) between 1 and 128);

-- Wraps the commit step once more (the same pattern as forget_scope and forget_everywhere): the
-- inner function inserts the entry; this sets its turn id. commit_notebook
-- calls _commit_apply_turn by name, so it reaches this wrapper.
alter function public._commit_apply_turn(uuid, uuid, jsonb) rename to _commit_apply_turn_unlinked;

create function public._commit_apply_turn(
  p_notebook_id uuid,
  p_uid uuid,
  p_change jsonb
) returns jsonb
language plpgsql
set search_path = public, pg_temp
as $$
declare
  v_turn_id text := p_change->'entry'->>'turnId';
  v_result jsonb;
begin
  if v_turn_id is not null and char_length(v_turn_id) not between 1 and 128 then
    raise exception 'invalidChange: entry.turnId must be 1 to 128 characters';
  end if;
  v_result := public._commit_apply_turn_unlinked(p_notebook_id, p_uid, p_change);
  if v_turn_id is not null and v_result->'ids'->>'entryId' is not null then
    update public.journal_entries
       set turn_id = v_turn_id
     where id = (v_result->'ids'->>'entryId')::uuid and user_id = p_uid;
  end if;
  return v_result;
end;
$$;

revoke all on function public._commit_apply_turn_unlinked(uuid, uuid, jsonb) from public, anon, authenticated;
revoke all on function public._commit_apply_turn(uuid, uuid, jsonb) from public, anon, authenticated;

create or replace function public._mem0_enqueue_entries()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
begin
  insert into public.mem0_erasures (user_id, kind, target)
  select o.user_id, 'entry', coalesce(o.turn_id, o.id::text)
    from old_rows o
   where exists (select 1 from public.notebooks n where n.id = o.notebook_id)
     and not exists (select 1 from public.mem0_erasures e where e.user_id = o.user_id and e.kind = 'user');
  return null;
end $$;
