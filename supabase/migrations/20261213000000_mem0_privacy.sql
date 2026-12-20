-- MP-04: Mem0 under forget, deletion and export.
--
-- Mem0 (a second memory) is stored and erased by the extraction Lambda, so
-- Postgres only records what must be erased. Every deletion path enqueues a
-- row in mem0_erasures in the SAME transaction as the deletion; pg_net wakes
-- the Lambda straight away and a pg_cron sweep re-wakes it every 5 minutes.
--
--   path                      -> enqueued row (kind, target)
--   delete from auth.users    -> ('user', null)       BEFORE DELETE row trigger
--   delete from notebooks     -> ('notebook', id)     statement trigger; skipped when a 'user' row exists
--   delete from journal_entries -> ('entry', id)      statement trigger; skipped when the notebook or user is gone
--   forget_entity (any path that makes an entity_suppressions row 'forgotten')
--                             -> ('person', null) + mem0_rebuild_requests upsert
-- "Forget a person" erases the user's whole Mem0 store; the device then
-- rebuilds it from its pseudonymized journal and calls complete_mem0_rebuild.
--
-- Wake-up config: Vault secrets mem0_erase_url / mem0_erase_secret (like the
-- embed pattern), falling back to the settings app.mem0_erase_url /
-- app.mem0_erase_secret. Unset -> skip quietly; the queue is the source of truth.

create extension if not exists pg_cron;

-- ── queue ───────────────────────────────────────────────────────────────────
create table public.mem0_erasures (
  id         bigint generated always as identity primary key,
  user_id    uuid not null,        -- NO foreign key: rows outlive a deleted account until drained
  kind       text not null check (kind in ('user', 'notebook', 'entry', 'person')),
  target     text,
  attempts   int not null default 0,
  last_error text,
  claimed_at timestamptz,
  created_at timestamptz not null default now(),
  done_at    timestamptz
);
alter table public.mem0_erasures enable row level security;
revoke all on table public.mem0_erasures from public, anon, authenticated;
create index mem0_erasures_pending_idx on public.mem0_erasures (id) where done_at is null;
comment on table public.mem0_erasures is
  'Mem0 erase requests, drained by the extraction Lambda (service role). Intentionally has no FK to auth.users: it must outlive a deleted account until drained; finished rows are purged after a day.';

-- ── rebuild flag ────────────────────────────────────────────────────────────
create table public.mem0_rebuild_requests (
  user_id      uuid primary key references auth.users on delete cascade,
  requested_at timestamptz not null,
  completed_at timestamptz
);
alter table public.mem0_rebuild_requests enable row level security;
revoke all on table public.mem0_rebuild_requests from public, anon, authenticated;
grant select on table public.mem0_rebuild_requests to authenticated;
create policy "owner select" on public.mem0_rebuild_requests
  for select to authenticated using (user_id = (select auth.uid()));
comment on table public.mem0_rebuild_requests is
  'Set when a person is forgotten: the device re-sends its journal to rebuild the user''s Mem0 store, then calls complete_mem0_rebuild.';

-- ── Lambda RPCs (service_role only) ─────────────────────────────────────────
create function public.claim_mem0_erasures(p_limit int)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v jsonb;
begin
  with c as (
    select e.id from public.mem0_erasures e
     where e.done_at is null
       and e.attempts < 10
       and (e.claimed_at is null or e.claimed_at < now() - interval '2 minutes')
     order by e.id
     limit greatest(1, least(coalesce(p_limit, 20), 200))
       for update skip locked
  ), u as (
    update public.mem0_erasures e set claimed_at = now()
      from c where e.id = c.id
    returning e.id, e.user_id, e.kind, e.target
  )
  select coalesce(jsonb_agg(jsonb_build_object('id', u.id, 'userId', u.user_id, 'kind', u.kind, 'target', u.target)
                            order by u.id), '[]'::jsonb)
    into v from u;
  return v;
end;
$$;

create function public.finish_mem0_erasure(p_id bigint, p_error text default null)
returns void
language sql
security definer
set search_path = public, pg_temp
as $$
  update public.mem0_erasures
     set done_at    = case when p_error is null then now() else done_at end,
         last_error = case when p_error is null then null else left(p_error, 500) end,
         attempts   = case when p_error is null then attempts else attempts + 1 end,
         claimed_at = case when p_error is null then claimed_at else null end
   where id = p_id and done_at is null;
$$;

revoke all on function public.claim_mem0_erasures(int) from public, anon, authenticated;
revoke all on function public.finish_mem0_erasure(bigint, text) from public, anon, authenticated;
grant execute on function public.claim_mem0_erasures(int) to service_role;
grant execute on function public.finish_mem0_erasure(bigint, text) to service_role;

-- ── device RPC ──────────────────────────────────────────────────────────────
-- Completes the rebuild only if no forget happened since it started: a forget
-- during the rebuild sets requested_at later than p_started_at and re-flags.
create function public.complete_mem0_rebuild(p_started_at timestamptz)
returns boolean
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_n int;
begin
  if auth.uid() is null then
    raise exception 'not authenticated' using errcode = '42501';
  end if;
  update public.mem0_rebuild_requests
     set completed_at = now()
   where user_id = auth.uid()
     and requested_at <= p_started_at;
  get diagnostics v_n = row_count;
  return v_n > 0;
end;
$$;
revoke all on function public.complete_mem0_rebuild(timestamptz) from public, anon;
grant execute on function public.complete_mem0_rebuild(timestamptz) to authenticated;

-- ── enqueue triggers ────────────────────────────────────────────────────────
-- A 'user' row covers everything of that user: later notebook/entry rows are skipped.
create function public._mem0_enqueue_user()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
begin
  insert into public.mem0_erasures (user_id, kind) values (old.id, 'user');
  return old;
end $$;

create trigger mem0_erase_user
  before delete on auth.users
  for each row execute function public._mem0_enqueue_user();

create function public._mem0_enqueue_notebooks()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
begin
  insert into public.mem0_erasures (user_id, kind, target)
  select o.user_id, 'notebook', o.id::text
    from old_rows o
   where not exists (select 1 from public.mem0_erasures e where e.user_id = o.user_id and e.kind = 'user');
  return null;
end $$;

create trigger mem0_erase_notebook
  after delete on public.notebooks
  referencing old table as old_rows
  for each statement execute function public._mem0_enqueue_notebooks();

-- Entries removed with their notebook (cascade) are covered by the notebook row:
-- only enqueue when the notebook still exists.
create function public._mem0_enqueue_entries()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
begin
  insert into public.mem0_erasures (user_id, kind, target)
  select o.user_id, 'entry', o.id::text
    from old_rows o
   where exists (select 1 from public.notebooks n where n.id = o.notebook_id)
     and not exists (select 1 from public.mem0_erasures e where e.user_id = o.user_id and e.kind = 'user');
  return null;
end $$;

create trigger mem0_erase_entry
  after delete on public.journal_entries
  referencing old table as old_rows
  for each statement execute function public._mem0_enqueue_entries();

-- Forgetting a person: every forget path writes entity_suppressions rows with
-- kind 'forgotten' (insert, or update of a removed row). One pending, unclaimed
-- 'person' row per user is enough; a claimed one may already have listed the store.
create function public._mem0_enqueue_person()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if new.kind = 'forgotten' and (tg_op = 'INSERT' or old.kind is distinct from 'forgotten') then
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

create trigger mem0_erase_person
  after insert or update on public.entity_suppressions
  for each row execute function public._mem0_enqueue_person();

-- ── wake-up ─────────────────────────────────────────────────────────────────
create function public._mem0_wake()
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_url text;
  v_secret text;
begin
  begin
    v_url := (select decrypted_secret from vault.decrypted_secrets where name = 'mem0_erase_url');
    v_secret := (select decrypted_secret from vault.decrypted_secrets where name = 'mem0_erase_secret');
  exception when others then
    v_url := null; v_secret := null;
  end;
  v_url := coalesce(nullif(v_url, ''), current_setting('app.mem0_erase_url', true));
  v_secret := coalesce(nullif(v_secret, ''), current_setting('app.mem0_erase_secret', true));
  -- Skip quietly until configured; the cron sweep covers it later.
  if v_url is null or v_url = '' or v_secret is null or v_secret = '' then return; end if;
  perform net.http_post(
    url     := v_url,
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-internal-secret', v_secret),
    body    := '{}'::jsonb);
exception when others then
  -- never break the deletion that enqueued the row
  raise warning 'mem0 wake skipped (%)', sqlstate;
end $$;

create function public._mem0_wake_trigger()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public._mem0_wake();
  return null;
end $$;

create trigger mem0_erasures_wake
  after insert on public.mem0_erasures
  for each statement execute function public._mem0_wake_trigger();

create function public.mem0_erase_sweep()
returns void language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if exists (select 1 from public.mem0_erasures e
              where e.done_at is null and e.attempts < 10
                and (e.claimed_at is null or e.claimed_at < now() - interval '2 minutes')) then
    perform public._mem0_wake();
  end if;
end $$;

-- Finished rows keep a user id: purge them after a day.
create function public.mem0_erase_purge()
returns void language sql security definer set search_path = public, pg_temp as $$
  delete from public.mem0_erasures where done_at is not null and done_at < now() - interval '1 day';
$$;

revoke all on function public._mem0_enqueue_user() from public, anon, authenticated;
revoke all on function public._mem0_enqueue_notebooks() from public, anon, authenticated;
revoke all on function public._mem0_enqueue_entries() from public, anon, authenticated;
revoke all on function public._mem0_enqueue_person() from public, anon, authenticated;
revoke all on function public._mem0_wake() from public, anon, authenticated;
revoke all on function public._mem0_wake_trigger() from public, anon, authenticated;
revoke all on function public.mem0_erase_sweep() from public, anon, authenticated;
revoke all on function public.mem0_erase_purge() from public, anon, authenticated;

do $$
begin
  perform cron.unschedule(jobid) from cron.job where jobname in ('mem0-erase-sweep', 'mem0-erase-purge');
  perform cron.schedule('mem0-erase-sweep', '*/5 * * * *', 'select public.mem0_erase_sweep()');
  perform cron.schedule('mem0-erase-purge', '17 3 * * *', 'select public.mem0_erase_purge()');
end $$;

-- ── export: Mem0 is exported through the Lambda, not from SQL ───────────────
create or replace function public.export_my_data(
  p_notebook_ids uuid[] default null
) returns jsonb
language plpgsql
stable
security definer
set search_path = public, pg_temp
as $$
begin
  if cardinality(p_notebook_ids) > 50 then
    raise exception 'too many notebook ids' using errcode = '22023';
  end if;

  return (select jsonb_build_object(
    'version', 1,
    'exportedAt', now(),
    -- MP-04: Mem0 memories live in the extraction Lambda, not in Postgres.
    'mem0', jsonb_build_object(
      'included', false,
      'note', 'Mem0 memories are not part of this SQL export; they are exported through the Lambda route (GET /v1/memory/export).'),
    'notebooks', coalesce(jsonb_agg(
      jsonb_build_object(
        'id', nb.id,
        'title', nb.title,
        'titleSource', nb.title_source,
        'startedAt', nb.started_at,
        'endedAt', nb.ended_at,
        'durationSeconds', nb.duration_seconds,
        'entityCount', nb.entity_count,
        'summary', nb.summary,
        'archivedAt', nb.archived_at,
        'createdAt', nb.created_at,
        'updatedAt', nb.updated_at,
        'conversationMode', nb.conversation_mode,
        'modeContext', nb.mode_context,
        'turns', coalesce((
          select jsonb_agg(jsonb_build_object(
            'id', t.turn_id, 'speaker', t.speaker, 'text', t.text,
            'spokenAt', t.spoken_at, 'input', t.input
          ) order by t.spoken_at, t.turn_id)
          from public.conversation_turns t where t.notebook_id = nb.id
        ), '[]'::jsonb),
        'journalEntries', coalesce((
          select jsonb_agg(jsonb_build_object(
            'id', e.id, 'text', e.text, 'createdAt', e.created_at,
            'entityIds', to_jsonb(e.entity_ids), 'relationIds', to_jsonb(e.relation_ids)
          ) order by e.created_at, e.id)
          from public.journal_entries e where e.notebook_id = nb.id
        ), '[]'::jsonb),
        'card', (select c.card from public.session_cards c where c.notebook_id = nb.id),
        'entities', coalesce((
          select jsonb_agg(jsonb_build_object(
            'id', en.id, 'name', en.name, 'type', en.type, 'description', en.description,
            'descriptionSource', en.description_source,
            'metadata', en.metadata, 'mentions', en.mentions,
            'firstSeen', en.first_seen, 'lastSeen', en.last_seen,
            'questions', case when en.questions is null then null else to_jsonb(en.questions) end
          ) order by en.id)
          from public.entities en where en.notebook_id = nb.id
        ), '[]'::jsonb),
        'relations', coalesce((
          select jsonb_agg(jsonb_build_object(
            'id', r.id, 'source', r.source_id, 'target', r.target_id, 'label', r.label,
            'metadata', r.metadata, 'createdAt', r.created_at, 'supersededAt', r.superseded_at
          ) order by r.id)
          from public.relations r where r.notebook_id = nb.id
        ), '[]'::jsonb),
        'followUps', coalesce((
          select jsonb_agg(jsonb_build_object(
            'id', f.id, 'question', f.question, 'reason', f.reason,
            'targetEntityIds', to_jsonb(f.target_entity_ids),
            'createdAt', f.created_at, 'answered', f.answered
          ) order by f.created_at, f.id)
          from public.follow_ups f where f.notebook_id = nb.id
        ), '[]'::jsonb),
        'askedQuestions', coalesce((
          select jsonb_agg(jsonb_build_object(
            'question', a.question, 'targetEntityIds', to_jsonb(a.target_entity_ids),
            'askedAt', a.asked_at
          ) order by a.asked_at, a.id)
          from public.asked_questions a where a.notebook_id = nb.id
        ), '[]'::jsonb),
        -- EC-08: what the fact layer, the session state and the correction
        -- flow derived from this notebook. Retracted facts are not exported:
        -- a correction removed them from the user's memory.
        'facts', coalesce((
          select jsonb_agg(public._memory_fact_json(f)
                   order by f.entity_id, f.attribute, coalesce(f.event_at, f.stated_at), f.id)
          from public.memory_facts f
          where f.source_notebook_id = nb.id and f.user_id = auth.uid() and f.retracted_at is null
        ), '[]'::jsonb),
        'sessionState', (
          select s.state from public.conversation_state s
          where s.notebook_id = nb.id and s.user_id = auth.uid()
        ),
        'corrections', coalesce((
          select jsonb_agg(jsonb_build_object(
            'id', c.id, 'factId', c.fact_id, 'change', c.change, 'readBack', c.read_back,
            'status', c.status, 'createdAt', c.created_at, 'resolvedAt', c.resolved_at
          ) order by c.created_at, c.id)
          from public.memory_fact_corrections c
          join public.memory_facts f on f.id = c.fact_id
          where f.source_notebook_id = nb.id and c.user_id = auth.uid()
        ), '[]'::jsonb)
      ) order by nb.started_at, nb.id
    ), '[]'::jsonb)
  )
  from public.notebooks nb
  where nb.user_id = auth.uid()
    and (p_notebook_ids is null or nb.id = any (p_notebook_ids)));
end;
$$;

revoke all on function public.export_my_data(uuid[]) from public, anon;
grant execute on function public.export_my_data(uuid[]) to authenticated;
