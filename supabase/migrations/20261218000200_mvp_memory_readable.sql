-- MVP conversation encryption (2026-12-18). Conversations (transcripts, journal
-- entries, cards, briefs, follow-ups, asked questions) stay ciphertext; memory
-- (entities, relations, facts, embeddings) stays readable by the server so
-- retrieve-memory, embed-entities and get_user_graph keep working.
-- Forward migration over LM-92: nothing is dropped. The plaintext entity,
-- relation and embedding columns, the user_entities/user_relations views and
-- the embedding tables are untouched; only the guard on those three tables
-- changes direction.

-- 1. Memory tables are not guarded: an encrypted account may write them in
--    the clear (the guard only ever refused plaintext).
drop trigger enc_guard on public.entities;
drop trigger enc_guard on public.relations;
drop trigger enc_guard on public.entity_embeddings;

-- No replacement trigger: LM-92's ciphertext RPCs and CHECKs stay as they are
-- (and keep their tests), but nothing on the phone sends a ciphertext memory
-- row any more, and an encrypted account's plaintext memory writes pass.

-- 2. The guard on the conversation tables, plus the placeholder-entry switch.
create or replace function public._enc_guard()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_scope text := tg_argv[0];
  v_encrypted timestamptz;
  v_migrated timestamptz;
  v_key public.wrapped_keys;
  v_notebook uuid;
begin
  if new.enc_v = 0 then
    if tg_op = 'UPDATE' and old.enc_v = 1 then
      raise exception 'a ciphertext row cannot be rewritten as plaintext'
        using errcode = '23514', detail = tg_table_name;
    end if;
    select kb.encrypted_at, kb.migrated_at into v_encrypted, v_migrated
      from public.key_bundles kb where kb.user_id = new.user_id;
    -- MVP: the plaintext-turn wrapper inserts a placeholder entry and swaps it
    -- for ciphertext in the same transaction (_commit_apply_turn_sealed).
    if tg_table_name = 'journal_entries' and tg_op = 'INSERT'
       and current_setting('lumen.placeholder_entry', true) = 'on' then
      return new;
    end if;
    -- MVP: the app creates a notebook row before the first conversation and
    -- sets ended_at after it. That row is structure (ids, times, mode), not
    -- conversation text, so an encrypted account may keep it readable as long
    -- as the title is the placeholder and there is no summary or mode text.
    -- Titles and summaries live in the sealed card instead.
    if tg_table_name = 'notebooks' and v_encrypted is not null
       and (tg_op = 'INSERT'
            or new.title is distinct from old.title
            or new.summary is distinct from old.summary
            or new.mode_context is distinct from old.mode_context) then
      if new.title <> 'Untitled' or new.summary is not null
         or new.mode_context <> '{}'::jsonb then
        raise exception 'plaintext write refused: this account is encrypted'
          using errcode = '23514', detail = tg_table_name;
      end if;
      return new;
    end if;
    if v_encrypted is not null and (tg_op = 'INSERT' or v_migrated is not null) then
      raise exception 'plaintext write refused: this account is encrypted'
        using errcode = '23514', detail = tg_table_name;
    end if;
    return new;
  end if;

  -- Ciphertext. Nothing to re-check when only other columns changed.
  if tg_op = 'UPDATE' and old.enc_v = 1
     and new.key_id is not distinct from old.key_id
     and new.payload is not distinct from old.payload then
    return new;
  end if;

  select * into v_key from public.wrapped_keys wk
    where wk.key_id = new.key_id and wk.user_id = new.user_id;
  if not found or v_key.retired_at is not null then
    raise exception 'ciphertext write refused: unknown or retired key'
      using errcode = '23514', detail = tg_table_name;
  end if;

  if v_scope = 'notebook' then
    v_notebook := new.notebook_id;
  elsif v_scope = 'notebooks' then
    v_notebook := new.id;
  end if;

  if (v_scope in ('notebook', 'notebooks')
        and (v_key.purpose <> 'notebook' or v_key.notebook_id is distinct from v_notebook))
     or (v_scope = 'user_data' and v_key.purpose <> 'user_data')
     or (v_scope = 'suppression' and v_key.purpose <> 'suppression') then
    raise exception 'ciphertext write refused: key does not fit this row'
      using errcode = '23514', detail = tg_table_name;
  end if;
  return new;
end;
$$;

revoke all on function public._enc_guard() from public, anon, authenticated;

-- 3. mark_account_migrated no longer waits for memory rows to be ciphertext.
create or replace function public.mark_account_migrated()
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_uid uuid := public._enc_uid();
  v_left jsonb;
  v_at timestamptz;
begin
  if not public._account_encrypted(v_uid) then
    raise exception 'the account is not encrypted' using errcode = '55000';
  end if;

  select coalesce(jsonb_object_agg(t.name, t.n) filter (where t.n > 0), '{}'::jsonb) into v_left
    from (
      select 'notebooks' as name, count(*) as n from public.notebooks
         where user_id = v_uid and enc_v = 0
           and (title <> 'Untitled' or summary is not null or mode_context <> '{}'::jsonb)
      union all select 'journal_entries', count(*) from public.journal_entries where user_id = v_uid and enc_v = 0
      union all select 'conversation_turns', count(*) from public.conversation_turns where user_id = v_uid and enc_v = 0
      union all select 'follow_ups', count(*) from public.follow_ups where user_id = v_uid and enc_v = 0
      union all select 'asked_questions', count(*) from public.asked_questions where user_id = v_uid and enc_v = 0
      union all select 'session_cards', count(*) from public.session_cards where user_id = v_uid and enc_v = 0
      union all select 'session_briefs', count(*) from public.session_briefs where user_id = v_uid and enc_v = 0
    ) t;

  if v_left <> '{}'::jsonb then
    return jsonb_build_object('status', 'rejected', 'code', 'plaintextRemains', 'remaining', v_left);
  end if;

  update public.key_bundles
     set migrated_at = coalesce(migrated_at, now()), updated_at = now()
   where user_id = v_uid
  returning migrated_at into v_at;
  return jsonb_build_object('status', 'migrated', 'migratedAt', v_at);
end;
$$;
revoke all on function public.mark_account_migrated() from public, anon;
grant execute on function public.mark_account_migrated() to authenticated;

-- 4. applyTurnSealed: one commit that carries the readable graph and the
--    sealed conversation text.
--    { kind: 'applyTurnSealed',
--      entry:          { id uuid, keyId, payload, createdAt? }       ciphertext
--      followUps / askedQuestions / deleteAskedQuestionIds           ciphertext
--      entities / relations                                          readable, as applyTurn }
--    The readable part goes through the existing _commit_apply_turn chain, so
--    suppression, forgotten-name redaction and the LM-46 caps still apply. That
--    chain wants an entry; it gets a placeholder that is deleted before the
--    commit ends and replaced by the phone's ciphertext entry.
alter function public._commit_check_caps(jsonb) rename to _commit_check_caps_base;

create function public._commit_check_caps(p_change jsonb)
returns void
language plpgsql
set search_path = public, pg_temp
as $$
begin
  if jsonb_typeof(p_change) = 'object' and p_change->>'kind' = 'applyTurnSealed' then
    if jsonb_typeof(p_change->'entry') is distinct from 'object' then
      raise exception 'entry must be an object' using errcode = '22023';
    end if;
    if jsonb_typeof(coalesce(p_change->'entry'->'entityIds', '[]'::jsonb)) <> 'array'
       or jsonb_typeof(coalesce(p_change->'entry'->'relationIds', '[]'::jsonb)) <> 'array'
       or jsonb_array_length(coalesce(p_change->'entry'->'entityIds', '[]'::jsonb)) > 100
       or jsonb_array_length(coalesce(p_change->'entry'->'relationIds', '[]'::jsonb)) > 100
       or exists (select 1 from jsonb_array_elements(
              coalesce(p_change->'entry'->'entityIds', '[]'::jsonb)
              || coalesce(p_change->'entry'->'relationIds', '[]'::jsonb)) e
            where jsonb_typeof(e) is distinct from 'string'
               or char_length(e #>> '{}') not between 1 and 200) then
      raise exception 'entry ids must be at most 100 ids of 1 to 200 characters each'
        using errcode = '22023';
    end if;
    perform public._commit_check_caps_enc(jsonb_build_object(
      'kind', 'putEncrypted',
      'entries', jsonb_build_array(p_change->'entry'),
      'followUps', coalesce(nullif(p_change->'followUps', 'null'::jsonb), '[]'::jsonb),
      'askedQuestions', coalesce(nullif(p_change->'askedQuestions', 'null'::jsonb), '[]'::jsonb),
      'deleteAskedQuestionIds', coalesce(nullif(p_change->'deleteAskedQuestionIds', 'null'::jsonb), '[]'::jsonb)));
    perform public._commit_check_caps_base(jsonb_build_object(
      'kind', 'applyTurn',
      'entities', coalesce(nullif(p_change->'entities', 'null'::jsonb), '[]'::jsonb),
      'relations', coalesce(nullif(p_change->'relations', 'null'::jsonb), '[]'::jsonb)));
    return;
  end if;
  perform public._commit_check_caps_base(p_change);
end;
$$;
revoke all on function public._commit_check_caps_base(jsonb) from public, anon, authenticated;
revoke all on function public._commit_check_caps(jsonb) from public, anon, authenticated;

create function public._commit_apply_turn_sealed(
  p_notebook_id uuid, p_uid uuid, p_change jsonb
) returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_enc jsonb := jsonb_build_object(
    'kind', 'putEncrypted',
    'entries', jsonb_build_array(p_change->'entry'),
    'followUps', coalesce(nullif(p_change->'followUps', 'null'::jsonb), '[]'::jsonb),
    'askedQuestions', coalesce(nullif(p_change->'askedQuestions', 'null'::jsonb), '[]'::jsonb),
    'deleteAskedQuestionIds', coalesce(nullif(p_change->'deleteAskedQuestionIds', 'null'::jsonb), '[]'::jsonb));
  v_plain jsonb := jsonb_build_object(
    'kind', 'applyTurn',
    'entry', jsonb_build_object('text', '.', 'entityIds', '[]'::jsonb, 'relationIds', '[]'::jsonb),
    'entities', coalesce(nullif(p_change->'entities', 'null'::jsonb), '[]'::jsonb),
    'relations', coalesce(nullif(p_change->'relations', 'null'::jsonb), '[]'::jsonb));
  v_result jsonb;
  v_placeholder uuid;
begin
  perform set_config('lumen.placeholder_entry', 'on', true);
  v_result := public._commit_apply_turn(p_notebook_id, p_uid, v_plain);
  perform set_config('lumen.placeholder_entry', 'off', true);
  v_placeholder := (v_result->'ids'->>'entryId')::uuid;
  delete from public.journal_entries where id = v_placeholder and enc_v = 0;
  perform public._commit_put_encrypted(p_notebook_id, p_uid, v_enc);
  -- The entry's readable links (4b): only ids that exist in this notebook now
  -- (suppressed ones are gone), so a dangling id never reaches the row.
  update public.journal_entries je
     set entity_ids = coalesce((
           select array_agg(distinct x) from jsonb_array_elements_text(
             coalesce(p_change->'entry'->'entityIds', '[]'::jsonb)) x
            where exists (select 1 from public.entities e
                           where e.notebook_id = p_notebook_id and e.user_id = p_uid and e.id = x)), '{}'),
         relation_ids = coalesce((
           select array_agg(distinct x) from jsonb_array_elements_text(
             coalesce(p_change->'entry'->'relationIds', '[]'::jsonb)) x
            where exists (select 1 from public.relations r
                           where r.notebook_id = p_notebook_id and r.user_id = p_uid and r.id = x)), '{}')
   where je.id = (p_change->'entry'->>'id')::uuid and je.user_id = p_uid
     and je.notebook_id = p_notebook_id;
  return jsonb_set(v_result, '{ids,entryId}', to_jsonb(p_change->'entry'->>'id'));
end;
$$;
revoke all on function public._commit_apply_turn_sealed(uuid, uuid, jsonb) from public, anon, authenticated;

-- 4b. Mentions: a sealed journal entry keeps readable entity_ids and
--     relation_ids (the graph is readable by design), so get_entity_mentions
--     and retrieve-memory can still say WHEN and in which session an entity
--     came up. Only the words are sealed: text stays '' (the excerpt of a
--     sealed entry is empty, and quotes skip it).
alter table public.journal_entries drop constraint journal_entries_enc_shape;
alter table public.journal_entries add constraint journal_entries_enc_shape check (
  (enc_v = 0 and key_id is null and payload is null)
  or (enc_v = 1 and key_id is not null and payload is not null
      and public._enc_envelope_ok(payload, public._enc_cap('entry'))
      and key_id = public._enc_envelope_key(payload)
      and text = '' and context_text is null));

-- 5. commit_notebook with the new kind.
-- commit_notebook: same signature, lock, revision check and ledger as before.
-- Differences: an encrypted account is refused the plaintext kinds; the
-- ciphertext kind is dispatched; its ledger hash is SHA-256 (over the change
-- text, so over the exact ciphertext bytes) instead of the plaintext md5.
create or replace function public.commit_notebook(
  p_notebook_id uuid,
  p_expected_revision bigint,
  p_request_id uuid,
  p_change jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_uid uuid := auth.uid();
  v_notebook record;
  v_request_hash text;
  v_existing record;
  v_kind text;
  v_result jsonb;
  v_new_revision bigint;
  v_entity_count integer;
  v_hash_input text;
begin
  if v_uid is null then
    return jsonb_build_object('status', 'rejected', 'code', 'notFound');
  end if;

  -- Lock first: every other check below reads a value that could otherwise
  -- change out from under a concurrent commit to the same notebook.
  select * into v_notebook
    from public.notebooks
    where id = p_notebook_id and user_id = v_uid
    for update;

  if not found then
    return jsonb_build_object('status', 'rejected', 'code', 'notFound');
  end if;

  v_kind := p_change->>'kind';

  -- LM-92: an encrypted account never takes a plaintext change. Returned as
  -- data, like every other refusal, so the client does not retry it.
  if v_kind in ('applyTurn', 'answerFollowUp') and public._account_encrypted(v_uid) then
    return jsonb_build_object('status', 'rejected', 'code', 'plaintextRefused');
  end if;

  -- LM-46: size and type caps, before anything is hashed or stored. A
  -- violation is returned as data (invalidChange), like any other invalid
  -- change: the client treats a thrown error as an unknown outcome and
  -- resends the same commit forever.
  begin
    perform public._commit_check_caps(p_change);
  exception when others then
    return jsonb_build_object('status', 'rejected', 'code', 'invalidChange');
  end;

  v_hash_input := jsonb_build_object('change', p_change, 'expectedRevision', p_expected_revision)::text;
  if v_kind in ('putEncrypted', 'applyTurnSealed') then
    v_request_hash := encode(sha256(convert_to(v_hash_input, 'UTF8')), 'hex');
  else
    v_request_hash := md5(v_hash_input);
  end if;

  select * into v_existing
    from public.notebook_commit_requests
    where notebook_id = p_notebook_id and request_id = p_request_id;

  if found then
    if v_existing.request_hash = v_request_hash then
      return v_existing.result; -- exact retry: hand back the prior outcome verbatim
    else
      return jsonb_build_object('status', 'rejected', 'code', 'requestIdReused');
    end if;
  end if;

  if p_expected_revision is distinct from v_notebook.revision then
    return jsonb_build_object('status', 'conflict', 'currentRevision', v_notebook.revision);
  end if;

  begin
    if v_kind = 'applyTurn' then
      v_result := public._commit_apply_turn(p_notebook_id, v_uid, p_change);
    elsif v_kind = 'putEncrypted' then
      v_result := public._commit_put_encrypted(p_notebook_id, v_uid, p_change);
    elsif v_kind = 'applyTurnSealed' then
      v_result := public._commit_apply_turn_sealed(p_notebook_id, v_uid, p_change);
    elsif v_kind = 'answerFollowUp' then
      v_result := public._commit_answer_follow_up(p_notebook_id, p_change);
    elsif v_kind = 'clearNotebook' then
      v_result := public._commit_clear_notebook(p_notebook_id);
    else
      raise exception 'invalidChange: unknown kind %', coalesce(v_kind, '<null>');
    end if;
  exception
    when others then
      if sqlerrm like 'invalidChange:%' then
        return jsonb_build_object('status', 'rejected', 'code', 'invalidChange');
      end if;
      return jsonb_build_object('status', 'rejected', 'code', 'commitFailed');
  end;

  select count(*) into v_entity_count from public.entities where notebook_id = p_notebook_id;

  update public.notebooks
    set revision = revision + 1,
        updated_at = now(),
        entity_count = v_entity_count
    where id = p_notebook_id
    returning revision into v_new_revision;

  v_result := v_result
    || jsonb_build_object('status', 'committed', 'requestId', p_request_id, 'revision', v_new_revision);

  insert into public.notebook_commit_requests (notebook_id, request_id, request_hash, result)
    values (p_notebook_id, p_request_id, v_request_hash, v_result - 'suppressedIds');

  return v_result;
end;
$$;

revoke all on function public.commit_notebook(uuid, bigint, uuid, jsonb) from public, anon;
grant execute on function public.commit_notebook(uuid, bigint, uuid, jsonb) to authenticated;

-- 6. Which of this account's conversation rows are still plaintext (counts
--    only). The app keeps the privacy claim off until every count is zero and
--    the account is flagged encrypted (accounts that wrote conversations
--    before the MVP have old plaintext rows; LM-106, the in-place migration, is
--    not built). Read-only: unlike mark_account_migrated it changes nothing.
--    conversation_state is counted from section 9 on.
create or replace function public.conversation_plaintext_counts()
returns jsonb
language plpgsql
stable
security definer
set search_path = public, pg_temp
as $$
declare
  v_uid uuid := auth.uid();
begin
  if v_uid is null then
    raise exception 'sign in required' using errcode = '28000';
  end if;
  return jsonb_build_object(
    'notebooks', (select count(*) from public.notebooks
                   where user_id = v_uid and enc_v = 0
                     and (title <> 'Untitled' or summary is not null or mode_context <> '{}'::jsonb)),
    'journal_entries', (select count(*) from public.journal_entries where user_id = v_uid and enc_v = 0),
    'conversation_turns', (select count(*) from public.conversation_turns where user_id = v_uid and enc_v = 0),
    'follow_ups', (select count(*) from public.follow_ups where user_id = v_uid and enc_v = 0),
    'asked_questions', (select count(*) from public.asked_questions where user_id = v_uid and enc_v = 0),
    'session_cards', (select count(*) from public.session_cards where user_id = v_uid and enc_v = 0),
    'session_briefs', (select count(*) from public.session_briefs where user_id = v_uid and enc_v = 0));
end;
$$;
revoke all on function public.conversation_plaintext_counts() from public, anon;
grant execute on function public.conversation_plaintext_counts() to authenticated;

-- 9. conversation_state (EC-04 session state) is sealed on the phone.
--    The state record holds what Lumen carries between turns of one
--    conversation (topics, open threads), so it is conversation text. A
--    ciphertext row keeps state = '{}' and carries key_id and payload.
--    _enc_cap gains two kinds: 'conversation_state' (8 KB of JSON, as the old
--    cap) and 'forget_rewrite' (a rewritten entry or turn, section 10).
create or replace function public._enc_cap(p_kind text)
returns int
language sql
immutable
parallel safe
set search_path = pg_catalog, pg_temp
as $$
  select case p_kind
    when 'turn'           then 20000 * 4 + 45
    when 'entry'          then (8000 + 100 * 64) * 4 + 45
    when 'entity'         then (200 + 2000 + 20 * 500 + 8192) * 4 + 45
    when 'relation'       then (200 + 2 * 200 + 4096) * 4 + 45
    when 'follow_up'      then (1000 + 1000 + 50 * 200) * 4 + 45
    when 'asked_question' then (1000 + 50 * 200) * 4 + 45
    when 'notebook'       then (1000 + 1000 + 4096 + 64) * 4 + 45
    when 'brief'          then (10 * 500 + 1000 + 160) * 4 + 45
    when 'forget_entry'   then 4096 * 4 + 45
    when 'card'           then 65536 + 45
    when 'brief_audio'    then 2097152 + 45
    when 'embedding'      then 2048 + 45
    when 'conversation_state' then 8192 * 4 + 45
    when 'forget_rewrite' then 8000 * 4 + 45
  end;
$$;

alter table public.conversation_state
  add column enc_v smallint not null default 0,
  add column key_id uuid,
  add column payload bytea;
alter table public.conversation_state add constraint conversation_state_enc_shape check (
  (enc_v = 0 and key_id is null and payload is null)
  or (enc_v = 1 and key_id is not null and payload is not null
      and public._enc_envelope_ok(payload, public._enc_cap('conversation_state'))
      and key_id = public._enc_envelope_key(payload)
      and state = '{}'::jsonb));
create trigger enc_guard before insert or update on public.conversation_state
  for each row execute function public._enc_guard('notebook');

create or replace function public.save_conversation_state_enc(
  p_notebook_id uuid, p_key_id uuid, p_payload bytea
) returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_uid uuid := public._memory_fact_uid();
begin
  perform public._enc_check_payload(p_payload, p_key_id, 'conversation_state', 'state');
  if not exists (select 1 from public.notebooks n where n.id = p_notebook_id and n.user_id = v_uid) then
    raise exception 'unknown notebook' using errcode = '22023';
  end if;
  if not public._enc_key_ok(v_uid, p_key_id, 'notebook', p_notebook_id) then
    raise exception 'unknown key' using errcode = '22023';
  end if;
  insert into public.conversation_state (notebook_id, user_id, state, updated_at, enc_v, key_id, payload)
  values (p_notebook_id, v_uid, '{}'::jsonb, now(), 1, p_key_id, p_payload)
  on conflict (notebook_id) do update
    set state = '{}'::jsonb, updated_at = excluded.updated_at,
        enc_v = 1, key_id = excluded.key_id, payload = excluded.payload
    where public.conversation_state.user_id = v_uid;
end;
$$;
revoke all on function public.save_conversation_state_enc(uuid, uuid, bytea) from public, anon;
grant execute on function public.save_conversation_state_enc(uuid, uuid, bytea) to authenticated;

-- The plaintext save is refused for an encrypted account (the guard covers a
-- new row; this covers overwriting an old plaintext row).
create or replace function public.save_conversation_state(p_notebook_id uuid, p_state jsonb)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_uid uuid := public._memory_fact_uid();
begin
  if public._account_encrypted(v_uid) then
    raise exception 'plaintext write refused: this account is encrypted'
      using errcode = '23514', detail = 'conversation_state';
  end if;
  if jsonb_typeof(p_state) is distinct from 'object' or pg_column_size(p_state) > 8192 then
    raise exception 'state must be an object of at most 8 KB' using errcode = '22023';
  end if;
  if not exists (select 1 from public.notebooks n where n.id = p_notebook_id and n.user_id = v_uid) then
    raise exception 'unknown notebook' using errcode = '22023';
  end if;
  insert into public.conversation_state (notebook_id, user_id, state, updated_at)
  values (p_notebook_id, v_uid, p_state, now())
  on conflict (notebook_id) do update
    set state = excluded.state, updated_at = excluded.updated_at
    where public.conversation_state.user_id = v_uid;
end;
$$;

-- conversation_plaintext_counts also counts the state rows.
create or replace function public.conversation_plaintext_counts()
returns jsonb
language plpgsql
stable
security definer
set search_path = public, pg_temp
as $$
declare
  v_uid uuid := auth.uid();
begin
  if v_uid is null then
    raise exception 'sign in required' using errcode = '28000';
  end if;
  return jsonb_build_object(
    'notebooks', (select count(*) from public.notebooks
                   where user_id = v_uid and enc_v = 0
                     and (title <> 'Untitled' or summary is not null or mode_context <> '{}'::jsonb)),
    'journal_entries', (select count(*) from public.journal_entries where user_id = v_uid and enc_v = 0),
    'conversation_turns', (select count(*) from public.conversation_turns where user_id = v_uid and enc_v = 0),
    'follow_ups', (select count(*) from public.follow_ups where user_id = v_uid and enc_v = 0),
    'asked_questions', (select count(*) from public.asked_questions where user_id = v_uid and enc_v = 0),
    'session_cards', (select count(*) from public.session_cards where user_id = v_uid and enc_v = 0),
    'session_briefs', (select count(*) from public.session_briefs where user_id = v_uid and enc_v = 0),
    'conversation_state', (select count(*) from public.conversation_state where user_id = v_uid and enc_v = 0));
end;
$$;
