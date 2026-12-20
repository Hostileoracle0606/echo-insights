-- Mem0 (PR #58) under MVP conversation encryption (PR #62) and the removed /
-- forgotten rules (PR #60). After 20261218000200 (main's latest) and the Mem0
-- migrations 20261218100000..20261219000000.
--
-- 1. A sealed entry keeps its turn id. 20261218100300 sets journal_entries.
--    turn_id from entry.turnId in _commit_apply_turn, but a sealed turn
--    (applyTurnSealed) stores its entry through _commit_put_encrypted, so the
--    ciphertext row never got one and deleting it could not reach that turn's
--    Mem0 memories. _commit_apply_turn_sealed is wrapped (the repo's wrapper
--    pattern), not re-created: 20261218000200's body runs unchanged, then the
--    wrapper sets turn_id on the ciphertext row. Only turn_id changes, so
--    _enc_guard's "ciphertext unchanged" branch lets the update through (no
--    guard change). turn_id is an id, never text.
--
-- 2. The placeholder entry is not an erasure. The sealed path inserts and
--    deletes a plaintext placeholder entry in the same transaction; the Mem0
--    entry trigger (20261218100300) queued an 'entry' erasure, and woke the
--    Lambda, for every sealed turn. The wrapper marks its call with the
--    transaction-local setting lumen.sealed_commit, and the trigger skips
--    plaintext (enc_v 0) rows deleted under it. The only journal_entries row
--    the sealed path deletes is that placeholder (_commit_put_encrypted upserts
--    entries and deletes none). _enc_guard does not read the setting, so it
--    opens nothing.
--
-- 3. Every forget reaches Mem0, including a repeat. _mem0_enqueue_person fired
--    only when a suppression BECAME 'forgotten'. A repeated forget_entity (the
--    phone's unfinished-Forget marker re-run after a sealed rewrite failed, or
--    a second server forget) upserts rows that are already 'forgotten', so a
--    turn that reached Mem0 between the two calls kept the name. Now any write
--    that leaves a row 'forgotten' queues the 'person' erasure (still at most
--    one pending, unclaimed row per user) and re-flags the rebuild. Cost: a
--    repeat forget erases and rebuilds that user's Mem0 store again.
--
-- 4. mem0_recall_blocked(): true while the caller's Mem0 store has a 'person'
--    or 'user' erasure queued or running (or failed for good). The search
--    route answers nothing from Mem0 meanwhile: the notes may still hold the
--    person. Read-only (STABLE), the caller's own rows only, and on the Mem0
--    routes' function allowlist (infra/lambda/extract-graph/mem0-redact.mjs).

-- ── 1 + 2. the sealed commit ────────────────────────────────────────────────
alter function public._commit_apply_turn_sealed(uuid, uuid, jsonb)
  rename to _commit_apply_turn_sealed_unlinked;

create function public._commit_apply_turn_sealed(
  p_notebook_id uuid, p_uid uuid, p_change jsonb
) returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_turn_id text := p_change->'entry'->>'turnId';
  v_result jsonb;
begin
  if v_turn_id is not null and char_length(v_turn_id) not between 1 and 128 then
    raise exception 'invalidChange: entry.turnId must be 1 to 128 characters';
  end if;
  perform set_config('lumen.sealed_commit', 'on', true);
  v_result := public._commit_apply_turn_sealed_unlinked(p_notebook_id, p_uid, p_change);
  perform set_config('lumen.sealed_commit', 'off', true);
  if v_turn_id is not null then
    update public.journal_entries
       set turn_id = v_turn_id
     where id = (p_change->'entry'->>'id')::uuid
       and user_id = p_uid and notebook_id = p_notebook_id and enc_v = 1;
  end if;
  return v_result;
end;
$$;
revoke all on function public._commit_apply_turn_sealed_unlinked(uuid, uuid, jsonb) from public, anon, authenticated;
revoke all on function public._commit_apply_turn_sealed(uuid, uuid, jsonb) from public, anon, authenticated;

create or replace function public._mem0_enqueue_entries()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
begin
  insert into public.mem0_erasures (user_id, kind, target)
  select o.user_id, 'entry', coalesce(o.turn_id, o.id::text)
    from old_rows o
   where exists (select 1 from public.notebooks n where n.id = o.notebook_id)
     and not exists (select 1 from public.mem0_erasures e where e.user_id = o.user_id and e.kind = 'user')
     -- The sealed path's placeholder (see 2 above), never a real entry.
     and not (o.enc_v = 0 and coalesce(current_setting('lumen.sealed_commit', true), '') = 'on');
  return null;
end $$;
revoke all on function public._mem0_enqueue_entries() from public, anon, authenticated;

-- ── 3. every forget ─────────────────────────────────────────────────────────
create or replace function public._mem0_enqueue_person()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if new.kind = 'forgotten' then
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

-- ── 4. recall gate ──────────────────────────────────────────────────────────
create function public.mem0_recall_blocked()
returns boolean
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select auth.uid() is null
      or exists (select 1 from public.mem0_erasures e
                  where e.user_id = auth.uid()
                    and e.kind in ('person', 'user')
                    and e.done_at is null);
$$;
revoke all on function public.mem0_recall_blocked() from public, anon;
grant execute on function public.mem0_recall_blocked() to authenticated;
