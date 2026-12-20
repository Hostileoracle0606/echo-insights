-- Mem0: Remove erases, and the recall/backfill gate covers every erasure.
-- After 20261219100000.
--
-- 1. Remove erases like Forget. Hiding a removed person when Mem0 notes are
--    read (the phone's blocked ids) was lost after a relaunch and missed first
--    names, and the notes stayed stored. Any write that leaves an
--    entity_suppressions row 'removed' or 'forgotten' now queues the 'person'
--    erasure (the user's whole Mem0 store) and flags the rebuild. The rebuild
--    re-sends the phone's journal through redact_suppressed_text (removed and
--    forgotten, including first names and aliases from brief_name_hashes), so
--    the person does not come back. Cost: a Remove, like a Forget, erases and
--    rebuilds that user's Mem0 store (extra Gemini calls).
--
-- 2. mem0_recall_blocked() is true while ANY erasure of the caller's store is
--    open (entry and notebook too, not only person/user): search answers
--    nothing and the backfill route adds nothing ('erasureOpen', retryable)
--    until the queue has drained for that user.
--
-- 3. Finishing a person erasure re-flags the rebuild (requested_at = now()).
--    The trigger already flags it when the erasure is queued; flagging it again
--    when the store has actually been wiped makes a rebuild that ran in between
--    (its entries erased with the rest) start from the first entry again.

create or replace function public._mem0_enqueue_person()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if new.kind in ('forgotten', 'removed') then
    if not exists (select 1 from public.mem0_erasures e
                    where e.user_id = new.user_id and e.kind = 'person'
                      and e.done_at is null and e.claimed_at is null) then
      insert into public.mem0_erasures (user_id, kind) values (new.user_id, 'person');
    end if;
    insert into public.mem0_rebuild_requests (user_id, requested_at, completed_at)
      values (new.user_id, now(), null)
      on conflict (user_id) do update set requested_at = now(), completed_at = null;
  end if;
  return new;
end $$;
revoke all on function public._mem0_enqueue_person() from public, anon, authenticated;

create or replace function public.mem0_recall_blocked()
returns boolean
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select auth.uid() is null
      or exists (select 1 from public.mem0_erasures e
                  where e.user_id = auth.uid() and e.done_at is null);
$$;
revoke all on function public.mem0_recall_blocked() from public, anon;
grant execute on function public.mem0_recall_blocked() to authenticated;

create or replace function public.finish_mem0_erasure(p_id bigint, p_error text default null)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_row public.mem0_erasures;
begin
  update public.mem0_erasures
     set done_at    = case when p_error is null then now() else done_at end,
         last_error = case when p_error is null then null else left(p_error, 500) end,
         attempts   = case when p_error is null then attempts else attempts + 1 end,
         claimed_at = case when p_error is null then claimed_at else null end
   where id = p_id and done_at is null
  returning * into v_row;
  if p_error is null and v_row.kind = 'person' then
    update public.mem0_rebuild_requests
       set requested_at = now(), completed_at = null
     where user_id = v_row.user_id;
  end if;
end;
$$;
revoke all on function public.finish_mem0_erasure(bigint, text) from public, anon, authenticated;
grant execute on function public.finish_mem0_erasure(bigint, text) to service_role;
