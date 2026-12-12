-- LM-92 (3 of 3): RPCs that store ciphertext and check SIZES AND SHAPE ONLY.
--
--   commit_notebook      a new change kind, 'putEncrypted': a ciphertext store
--                        with the same lock, revision check and idempotency
--                        ledger as every other kind. An account flagged
--                        encrypted is refused the plaintext kinds
--                        (applyTurn, answerFollowUp) with code
--                        'plaintextRefused'.
--   save_session_card_enc, save_session_brief_enc
--                        ciphertext twins of save_session_card and
--                        save_session_brief. The plaintext functions are NOT
--                        edited: for an encrypted account their insert is
--                        refused by the guard from migration 2.
--   put_forget_entry     the encrypted suppression list (LM-105 part 2).
--   forgotten_marker     counts both the old hashes and the new entries.
--   delete_wrapped_key   crypto-shred a key nothing names any more.
--   mark_account_migrated  sets the account's "migration complete" flag, only
--                        when no plaintext row is left.
--
-- No function here decrypts, holds a key, or looks inside a payload. The
-- LM-46 caps apply to ciphertext length (see _enc_cap in migration 1).

-- ── helpers ────────────────────────────────────────────────────────────────

-- Is this one of the caller's own, un-retired keys, for this purpose (and, for
-- a notebook key, this notebook)? Existence and ownership only.
create or replace function public._enc_key_ok(
  p_uid uuid, p_key_id uuid, p_purpose text, p_notebook_id uuid default null
)
returns boolean
language sql
stable
set search_path = public, pg_temp
as $$
  select exists (
    select 1 from public.wrapped_keys wk
     where wk.key_id = p_key_id and wk.user_id = p_uid
       and wk.purpose = p_purpose and wk.retired_at is null
       and (p_purpose <> 'notebook' or wk.notebook_id = p_notebook_id));
$$;

-- Is the account flagged encrypted?
create or replace function public._account_encrypted(p_uid uuid)
returns boolean
language sql
stable
set search_path = public, pg_temp
as $$
  select exists (select 1 from public.key_bundles kb
                  where kb.user_id = p_uid and kb.encrypted_at is not null);
$$;

-- Shape of one ciphertext argument: a well-formed envelope under the cap,
-- naming the key the caller says it is. Raises 22023 otherwise (the message
-- carries sizes, never content).
create or replace function public._enc_check_payload(
  p_payload bytea, p_key_id uuid, p_kind text, p_what text
)
returns void
language plpgsql
set search_path = public, pg_temp
as $$
declare
  v_cap int := public._enc_cap(p_kind);
begin
  if p_payload is null or p_key_id is null then
    raise exception '% ciphertext and key id are required', p_what using errcode = '22023';
  end if;
  if octet_length(p_payload) > v_cap then
    raise exception '% is too large (max % bytes)', p_what, v_cap using errcode = '22023';
  end if;
  if not public._enc_envelope_ok(p_payload, v_cap)
     or public._enc_envelope_key(p_payload) is distinct from p_key_id then
    raise exception '% is not a well-formed envelope for the named key', p_what
      using errcode = '22023';
  end if;
end;
$$;

revoke all on function public._enc_key_ok(uuid, uuid, text, uuid) from public, anon, authenticated;
revoke all on function public._account_encrypted(uuid) from public, anon, authenticated;
revoke all on function public._enc_check_payload(bytea, uuid, text, text) from public, anon, authenticated;

-- ── commit_notebook: caps for the ciphertext kind ──────────────────────────
-- 'putEncrypted' change shape (every payload is base64 of one envelope):
--   { kind: 'putEncrypted',
--     entries:        [{ id uuid, keyId uuid, payload, createdAt? }],
--     entities:       [{ id text, keyId, payload, firstSeen?, lastSeen? }],
--     relations:      [{ id text, keyId, payload, createdAt? }],
--     followUps:      [{ id uuid, keyId, payload, createdAt? }],
--     askedQuestions: [{ id uuid, keyId, payload, askedAt? }],
--     deleteEntityIds, deleteRelationIds, deleteFollowUpIds,
--     deleteAskedQuestionIds: [ids] }
-- Caps: at most 50 rows per list (LM-46), 200 ids per delete list, 262,144
-- bytes of ciphertext in all (the old change cap, now on decoded bytes), and
-- each payload under its kind's cap.

create or replace function public._commit_check_caps_enc(p_change jsonb)
returns void
language plpgsql
set search_path = public, pg_temp
as $$
declare
  c_max_rows        constant int := 50;
  c_max_deletes     constant int := 200;
  c_max_total_bytes constant int := 262144;
  c_max_text_bytes  constant int := 393216;  -- the change as JSON text (base64 inflates by 4/3)
  v_list record;
  v_row jsonb;
  v_payload bytea;
  v_total bigint := 0;
begin
  if octet_length(p_change::text) > c_max_text_bytes then
    raise exception 'change is too large (max % bytes)', c_max_text_bytes using errcode = '22023';
  end if;

  for v_list in
    select * from (values
      ('entries', 'entry', 'uuid'), ('entities', 'entity', 'text'),
      ('relations', 'relation', 'text'), ('followUps', 'follow_up', 'uuid'),
      ('askedQuestions', 'asked_question', 'uuid')) t(field, kind, id_type)
  loop
    if p_change->v_list.field is null or jsonb_typeof(p_change->v_list.field) = 'null' then
      continue;
    end if;
    if jsonb_typeof(p_change->v_list.field) <> 'array' then
      raise exception '% must be an array', v_list.field using errcode = '22023';
    end if;
    if jsonb_array_length(p_change->v_list.field) > c_max_rows then
      raise exception '% has more than % rows', v_list.field, c_max_rows using errcode = '22023';
    end if;
    for v_row in select value from jsonb_array_elements(p_change->v_list.field) loop
      if jsonb_typeof(v_row) <> 'object'
         or jsonb_typeof(v_row->'id') is distinct from 'string'
         or jsonb_typeof(v_row->'keyId') is distinct from 'string'
         or jsonb_typeof(v_row->'payload') is distinct from 'string' then
        raise exception 'each % row needs a string id, keyId and payload', v_list.field
          using errcode = '22023';
      end if;
      if v_list.id_type = 'uuid' then
        perform (v_row->>'id')::uuid;
      elsif char_length(v_row->>'id') not between 1 and 200 then
        raise exception 'a % id must be 1 to 200 characters', v_list.field using errcode = '22023';
      end if;
      begin
        v_payload := decode(v_row->>'payload', 'base64');
      exception when others then
        raise exception 'a % payload is not valid base64', v_list.field using errcode = '22023';
      end;
      perform public._enc_check_payload(v_payload, (v_row->>'keyId')::uuid, v_list.kind, v_list.field);
      v_total := v_total + octet_length(v_payload);
    end loop;
  end loop;

  if v_total > c_max_total_bytes then
    raise exception 'ciphertext is too large (max % bytes in one change)', c_max_total_bytes
      using errcode = '22023';
  end if;

  for v_list in
    select * from (values ('deleteEntityIds'), ('deleteRelationIds'),
                          ('deleteFollowUpIds'), ('deleteAskedQuestionIds')) t(field)
  loop
    if p_change->v_list.field is null or jsonb_typeof(p_change->v_list.field) = 'null' then
      continue;
    end if;
    if jsonb_typeof(p_change->v_list.field) <> 'array'
       or jsonb_array_length(p_change->v_list.field) > c_max_deletes
       or exists (select 1 from jsonb_array_elements(p_change->v_list.field) e
                   where jsonb_typeof(e) is distinct from 'string'
                      or char_length(e #>> '{}') not between 1 and 200) then
      raise exception '% must be at most % ids of 1 to 200 characters', v_list.field, c_max_deletes
        using errcode = '22023';
    end if;
  end loop;
end;
$$;

-- _commit_check_caps: unchanged except that the ciphertext kind takes its own
-- caps (ciphertext length, not characters) before the plaintext size check.
create or replace function public._commit_check_caps(p_change jsonb)
returns void
language plpgsql
set search_path = public, pg_temp
as $$
declare
  c_max_change_bytes constant int := 262144;
  c_max_name         constant int := 200;
  c_max_description  constant int := 2000;
  c_max_questions    constant int := 20;
  c_max_question     constant int := 500;
  c_max_label        constant int := 200;
  c_max_follow_up    constant int := 1000;
  v_part jsonb;
  v_field text;
begin
  if jsonb_typeof(p_change) is distinct from 'object' then
    raise exception 'change must be an object' using errcode = '22023';
  end if;
  if p_change->>'kind' = 'putEncrypted' then
    perform public._commit_check_caps_enc(p_change);
    return;
  end if;
  if octet_length(p_change::text) > c_max_change_bytes then
    raise exception 'change is too large (max % bytes)', c_max_change_bytes using errcode = '22023';
  end if;

  -- The remaining shapes only matter to applyTurn.
  if p_change->>'kind' is distinct from 'applyTurn' then
    return;
  end if;

  foreach v_field in array array['entities', 'relations'] loop
    if p_change->v_field is not null and jsonb_typeof(p_change->v_field) not in ('array', 'null') then
      raise exception '% must be an array', v_field using errcode = '22023';
    end if;
  end loop;

  if jsonb_typeof(p_change->'entities') = 'array' then
    if exists (select 1 from jsonb_array_elements(p_change->'entities') e
               where jsonb_typeof(e) is distinct from 'object') then
      raise exception 'entities must be objects' using errcode = '22023';
    end if;
    if exists (
      select 1 from jsonb_array_elements(p_change->'entities') e
      where char_length(coalesce(e->>'name', '')) > c_max_name
         or char_length(coalesce(e->>'description', '')) > c_max_description
         or (jsonb_typeof(e->'questions') not in ('array', 'null'))
         or (jsonb_typeof(e->'questions') = 'array'
             and (jsonb_array_length(e->'questions') > c_max_questions
                  or exists (select 1 from jsonb_array_elements(e->'questions') q
                             where jsonb_typeof(q) is distinct from 'string'
                                or char_length(q #>> '{}') > c_max_question)))
    ) then
      raise exception 'an entity exceeds its field limits' using errcode = '22023';
    end if;
  end if;

  if jsonb_typeof(p_change->'relations') = 'array' then
    if exists (select 1 from jsonb_array_elements(p_change->'relations') r
               where jsonb_typeof(r) is distinct from 'object') then
      raise exception 'relations must be objects' using errcode = '22023';
    end if;
    if exists (select 1 from jsonb_array_elements(p_change->'relations') r
               where char_length(coalesce(r->>'label', '')) > c_max_label) then
      raise exception 'a relation label is too long' using errcode = '22023';
    end if;
  end if;

  foreach v_field in array array['followUp', 'askedQuestion'] loop
    v_part := p_change->v_field;
    if v_part is null or jsonb_typeof(v_part) = 'null' then
      continue;
    end if;
    if jsonb_typeof(v_part) <> 'object' then
      raise exception '% must be an object', v_field using errcode = '22023';
    end if;
    if char_length(coalesce(v_part->>'question', '')) > c_max_follow_up
       or char_length(coalesce(v_part->>'reason', '')) > c_max_follow_up then
      raise exception '% text is too long', v_field using errcode = '22023';
    end if;
  end loop;
end;
$$;

-- ── commit_notebook: the ciphertext store ──────────────────────────────────
-- Applies a putEncrypted change: deletes the named rows, then upserts every
-- row as ciphertext (a legacy plaintext row with the same id is converted in
-- place, which is how the device migrates a notebook). Every key must be the
-- caller's own, un-retired key for THIS notebook. Raises 'invalidChange: ...'
-- (commit_notebook turns it into a rejected result).
create or replace function public._commit_put_encrypted(
  p_notebook_id uuid, p_uid uuid, p_change jsonb
)
returns jsonb
language plpgsql
set search_path = public, pg_temp
as $$
declare
  v_key uuid;
  v_field text;
  v_entries jsonb := coalesce(nullif(p_change->'entries', 'null'::jsonb), '[]'::jsonb);
  v_entities jsonb := coalesce(nullif(p_change->'entities', 'null'::jsonb), '[]'::jsonb);
  v_relations jsonb := coalesce(nullif(p_change->'relations', 'null'::jsonb), '[]'::jsonb);
  v_follow_ups jsonb := coalesce(nullif(p_change->'followUps', 'null'::jsonb), '[]'::jsonb);
  v_asked jsonb := coalesce(nullif(p_change->'askedQuestions', 'null'::jsonb), '[]'::jsonb);
begin
  -- Every key named anywhere in the change is one of this notebook's.
  for v_key in
    select distinct (r.value->>'keyId')::uuid
      from (select value from jsonb_array_elements(v_entries)
            union all select value from jsonb_array_elements(v_entities)
            union all select value from jsonb_array_elements(v_relations)
            union all select value from jsonb_array_elements(v_follow_ups)
            union all select value from jsonb_array_elements(v_asked)) r
  loop
    if not public._enc_key_ok(p_uid, v_key, 'notebook', p_notebook_id) then
      raise exception 'invalidChange: unknown or retired notebook key';
    end if;
  end loop;

  -- A uuid-keyed row id already used by another notebook (or user) is refused,
  -- never silently skipped.
  if exists (select 1 from public.journal_entries x
              where x.id in (select (value->>'id')::uuid from jsonb_array_elements(v_entries))
                and (x.user_id <> p_uid or x.notebook_id <> p_notebook_id))
     or exists (select 1 from public.follow_ups x
              where x.id in (select (value->>'id')::uuid from jsonb_array_elements(v_follow_ups))
                and (x.user_id <> p_uid or x.notebook_id <> p_notebook_id))
     or exists (select 1 from public.asked_questions x
              where x.id in (select (value->>'id')::uuid from jsonb_array_elements(v_asked))
                and (x.user_id <> p_uid or x.notebook_id <> p_notebook_id)) then
    raise exception 'invalidChange: row id belongs to another notebook';
  end if;

  -- Deletes first, so a merge that replaces a row can reuse its id.
  delete from public.entities
    where notebook_id = p_notebook_id and user_id = p_uid
      and id in (select jsonb_array_elements_text(coalesce(nullif(p_change->'deleteEntityIds', 'null'::jsonb), '[]'::jsonb)));
  delete from public.relations
    where notebook_id = p_notebook_id and user_id = p_uid
      and id in (select jsonb_array_elements_text(coalesce(nullif(p_change->'deleteRelationIds', 'null'::jsonb), '[]'::jsonb)));
  delete from public.follow_ups
    where notebook_id = p_notebook_id and user_id = p_uid
      and id::text in (select jsonb_array_elements_text(coalesce(nullif(p_change->'deleteFollowUpIds', 'null'::jsonb), '[]'::jsonb)));
  delete from public.asked_questions
    where notebook_id = p_notebook_id and user_id = p_uid
      and id::text in (select jsonb_array_elements_text(coalesce(nullif(p_change->'deleteAskedQuestionIds', 'null'::jsonb), '[]'::jsonb)));

  insert into public.journal_entries
    (id, user_id, notebook_id, text, created_at, entity_ids, relation_ids, context_text,
     enc_v, key_id, payload)
  select (value->>'id')::uuid, p_uid, p_notebook_id, '',
         coalesce((value->>'createdAt')::timestamptz, now()), '{}', '{}', null,
         1, (value->>'keyId')::uuid, decode(value->>'payload', 'base64')
    from jsonb_array_elements(v_entries)
  on conflict (id) do update
    set text = '', entity_ids = '{}', relation_ids = '{}', context_text = null,
        enc_v = 1, key_id = excluded.key_id, payload = excluded.payload;

  insert into public.entities
    (id, user_id, notebook_id, name, type, description, description_source, metadata, mentions,
     first_seen, last_seen, questions, enc_v, key_id, payload)
  select value->>'id', p_uid, p_notebook_id, '', '', null, 'extracted', '{}'::jsonb, 1,
         coalesce((value->>'firstSeen')::timestamptz, now()),
         coalesce((value->>'lastSeen')::timestamptz, now()), null,
         1, (value->>'keyId')::uuid, decode(value->>'payload', 'base64')
    from jsonb_array_elements(v_entities)
  on conflict (notebook_id, id) do update
    set name = '', type = '', description = null, description_source = 'extracted',
        metadata = '{}'::jsonb, mentions = 1, questions = null,
        first_seen = excluded.first_seen, last_seen = excluded.last_seen,
        enc_v = 1, key_id = excluded.key_id, payload = excluded.payload;

  insert into public.relations
    (id, user_id, notebook_id, source_id, target_id, label, metadata, created_at, superseded_at,
     enc_v, key_id, payload)
  select value->>'id', p_uid, p_notebook_id, '', '', '', '{}'::jsonb,
         coalesce((value->>'createdAt')::timestamptz, now()), null,
         1, (value->>'keyId')::uuid, decode(value->>'payload', 'base64')
    from jsonb_array_elements(v_relations)
  on conflict (notebook_id, id) do update
    set source_id = '', target_id = '', label = '', metadata = '{}'::jsonb, superseded_at = null,
        enc_v = 1, key_id = excluded.key_id, payload = excluded.payload;

  insert into public.follow_ups
    (id, user_id, notebook_id, question, reason, target_entity_ids, answered, created_at,
     enc_v, key_id, payload)
  select (value->>'id')::uuid, p_uid, p_notebook_id, '', '', '{}', false,
         coalesce((value->>'createdAt')::timestamptz, now()),
         1, (value->>'keyId')::uuid, decode(value->>'payload', 'base64')
    from jsonb_array_elements(v_follow_ups)
  on conflict (id) do update
    set question = '', reason = '', target_entity_ids = '{}', answered = false,
        enc_v = 1, key_id = excluded.key_id, payload = excluded.payload;

  insert into public.asked_questions
    (id, user_id, notebook_id, question, target_entity_ids, asked_at, enc_v, key_id, payload)
  select (value->>'id')::uuid, p_uid, p_notebook_id, '', '{}',
         coalesce((value->>'askedAt')::timestamptz, now()),
         1, (value->>'keyId')::uuid, decode(value->>'payload', 'base64')
    from jsonb_array_elements(v_asked)
  on conflict (id) do update
    set question = '', target_entity_ids = '{}',
        enc_v = 1, key_id = excluded.key_id, payload = excluded.payload;

  return jsonb_build_object('kind', 'putEncrypted');
end;
$$;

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
  if v_kind = 'putEncrypted' then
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

revoke all on function public._commit_check_caps_enc(jsonb) from public, anon, authenticated;
revoke all on function public._commit_put_encrypted(uuid, uuid, jsonb) from public, anon, authenticated;
revoke all on function public.commit_notebook(uuid, bigint, uuid, jsonb) from public, anon;
grant execute on function public.commit_notebook(uuid, bigint, uuid, jsonb) to authenticated;

-- ── save_session_card_enc ──────────────────────────────────────────────────
-- Twin of save_session_card for a sealed card. The server cannot look inside,
-- so the checks that read the card (it names this notebook, this revision,
-- this mode; redaction; title and summary copied onto the notebook) move to
-- the device: its associated data binds the card to the notebook, and the
-- title and summary go to the notebook row as its own ciphertext. What stays
-- here: ownership, the key, the size cap, the stale check on source_revision,
-- draft-versus-final precedence, and the idempotency ledger (a SHA-256 of the
-- ciphertext bytes; the device replays the same bytes on a retry).
create or replace function public.save_session_card_enc(
  p_notebook_id uuid,
  p_source_revision bigint,
  p_key_id uuid,
  p_payload bytea,
  p_draft boolean default false
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_uid uuid := auth.uid();
  v_notebook record;
  v_hash text;
  v_existing record;
  v_saved bigint;
begin
  if v_uid is null then
    return jsonb_build_object('status', 'rejected', 'code', 'notFound');
  end if;
  if p_source_revision is null then
    raise exception 'source revision is required' using errcode = '22023';
  end if;
  perform public._enc_check_payload(p_payload, p_key_id, 'card', 'card');

  select * into v_notebook
    from public.notebooks
    where id = p_notebook_id and user_id = v_uid
    for update;
  if not found then
    return jsonb_build_object('status', 'rejected', 'code', 'notFound');
  end if;

  if not public._enc_key_ok(v_uid, p_key_id, 'notebook', p_notebook_id) then
    return jsonb_build_object('status', 'rejected', 'code', 'unknownKey');
  end if;

  if p_draft then
    if p_source_revision > v_notebook.revision then
      raise exception 'draft revision % is ahead of the notebook (%)',
        p_source_revision, v_notebook.revision using errcode = '22023';
    end if;
  elsif p_source_revision is distinct from v_notebook.revision then
    return jsonb_build_object('status', 'stale', 'currentRevision', v_notebook.revision);
  end if;

  v_hash := encode(sha256(p_payload), 'hex');

  select sc.source_revision, sc.payload_hash, sc.is_draft into v_existing
    from public.session_cards sc
    where sc.notebook_id = p_notebook_id and sc.user_id = v_uid;
  if not p_draft and found and v_existing.source_revision = p_source_revision
     and not v_existing.is_draft then
    if v_existing.payload_hash is null then
      update public.session_cards
        set payload_hash = v_hash
        where notebook_id = p_notebook_id and user_id = v_uid;
    elsif v_existing.payload_hash <> v_hash then
      return jsonb_build_object('status', 'rejected', 'code', 'keyReused');
    end if;
  end if;

  insert into public.session_cards as sc
      (notebook_id, user_id, conversation_mode, source_revision, card, payload_hash, is_draft,
       enc_v, key_id, payload)
    values
      (p_notebook_id, v_uid, v_notebook.conversation_mode, p_source_revision, '{}'::jsonb,
       case when p_draft then null else v_hash end, p_draft, 1, p_key_id, p_payload)
  on conflict (notebook_id) do update
    set conversation_mode = excluded.conversation_mode,
        source_revision = excluded.source_revision,
        card = '{}'::jsonb,
        payload_hash = excluded.payload_hash,
        is_draft = excluded.is_draft,
        enc_v = 1,
        key_id = excluded.key_id,
        payload = excluded.payload,
        updated_at = now()
    where sc.user_id = v_uid
      and (sc.source_revision < excluded.source_revision
           or (sc.is_draft and not excluded.is_draft
               and sc.source_revision = excluded.source_revision))
  returning sc.source_revision into v_saved;

  if v_saved is null then
    -- A card for this revision (or a newer one) is already stored.
    select sc.source_revision into v_saved
      from public.session_cards sc
      where sc.notebook_id = p_notebook_id and sc.user_id = v_uid;
    return jsonb_build_object('status', 'saved', 'stored', false, 'sourceRevision', v_saved);
  end if;
  return jsonb_build_object('status', 'saved', 'stored', true, 'sourceRevision', v_saved);
end;
$$;

-- ── save_session_brief_enc ─────────────────────────────────────────────────
-- Twin of save_session_brief. The brief's text is one envelope; the audio (PCM
-- of the opening line) is another, sealed under the same user-data key, or
-- empty/null for a brief saved without audio. The server cannot check the
-- line, thread or focus lengths any more: the byte cap on the envelope
-- replaces them. Same ledger, keyed (user, notebook, source revision).
create or replace function public.save_session_brief_enc(
  p_notebook_id uuid,
  p_source_revision bigint,
  p_key_id uuid,
  p_payload bytea,
  p_audio bytea,
  p_sample_rate integer
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  c_max_sample_rate constant int := 192000;
  v_uid uuid := auth.uid();
  v_audio bytea := coalesce(p_audio, ''::bytea);
  v_saved uuid;
  v_hash text;
  v_existing record;
begin
  if v_uid is null then
    return jsonb_build_object('status', 'rejected', 'code', 'notFound');
  end if;
  if p_source_revision is null then
    raise exception 'source revision is required' using errcode = '22023';
  end if;
  perform public._enc_check_payload(p_payload, p_key_id, 'brief', 'brief');
  if octet_length(v_audio) > 0 then
    perform public._enc_check_payload(v_audio, p_key_id, 'brief_audio', 'audio');
  end if;
  if p_sample_rate is null or p_sample_rate <= 0 or p_sample_rate > c_max_sample_rate then
    raise exception 'sample rate must be between 1 and %', c_max_sample_rate using errcode = '22023';
  end if;

  perform 1
    from public.notebooks
    where id = p_notebook_id and user_id = v_uid
    for update;
  if not found then
    return jsonb_build_object('status', 'rejected', 'code', 'notFound');
  end if;

  if not public._enc_key_ok(v_uid, p_key_id, 'user_data') then
    return jsonb_build_object('status', 'rejected', 'code', 'unknownKey');
  end if;

  v_hash := encode(sha256(p_payload), 'hex');

  select sb.source_notebook_id, sb.source_revision, sb.payload_hash into v_existing
    from public.session_briefs sb
    where sb.user_id = v_uid;
  if found
     and v_existing.source_notebook_id is not distinct from p_notebook_id
     and v_existing.source_revision = p_source_revision then
    if v_existing.payload_hash is null then
      update public.session_briefs set payload_hash = v_hash where user_id = v_uid;
    elsif v_existing.payload_hash <> v_hash then
      return jsonb_build_object('status', 'rejected', 'code', 'keyReused');
    end if;
    return jsonb_build_object('status', 'unchanged');
  end if;

  insert into public.session_briefs as sb
      (user_id, source_notebook_id, source_revision, brief, audio, sample_rate,
       created_at, played_at, payload_hash, enc_v, key_id, payload)
    values
      (v_uid, p_notebook_id, p_source_revision, '{}'::jsonb, v_audio, p_sample_rate,
       now(), null, v_hash, 1, p_key_id, p_payload)
  on conflict (user_id) do update
    set source_notebook_id = excluded.source_notebook_id,
        source_revision = excluded.source_revision,
        brief = '{}'::jsonb,
        audio = excluded.audio,
        sample_rate = excluded.sample_rate,
        created_at = now(),
        played_at = null,
        payload_hash = excluded.payload_hash,
        enc_v = 1,
        key_id = excluded.key_id,
        payload = excluded.payload
    where sb.user_id = v_uid
      and (sb.source_notebook_id is distinct from excluded.source_notebook_id
           or sb.source_revision < excluded.source_revision)
  returning sb.user_id into v_saved;

  if v_saved is null then
    return jsonb_build_object('status', 'unchanged');
  end if;
  return jsonb_build_object('status', 'saved');
end;
$$;

-- ── put_forget_entry (LM-105 part 2) ───────────────────────────────────────
-- One encrypted entry per forgotten name, idempotent by the device's random
-- id (a retry, or a re-seal under a new key, replaces the payload). There is
-- deliberately no delete: a forgotten name stays blocked.
create or replace function public.put_forget_entry(
  p_id uuid,
  p_key_id uuid,
  p_payload bytea
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_uid uuid := public._enc_uid();
  v_saved uuid;
begin
  if p_id is null then
    raise exception 'entry id is required' using errcode = '22023';
  end if;
  perform public._enc_check_payload(p_payload, p_key_id, 'forget_entry', 'forget entry');
  if not public._enc_key_ok(v_uid, p_key_id, 'suppression') then
    return jsonb_build_object('status', 'rejected', 'code', 'unknownKey');
  end if;

  insert into public.forget_entries as fe (id, user_id, key_id, payload)
    values (p_id, v_uid, p_key_id, p_payload)
  on conflict (id) do update
    set key_id = excluded.key_id, payload = excluded.payload
    where fe.user_id = v_uid
  returning fe.id into v_saved;

  if v_saved is null then
    return jsonb_build_object('status', 'rejected', 'code', 'idTaken');
  end if;
  return jsonb_build_object('status', 'saved');
end;
$$;

-- forgotten_marker: same signature and result. The count and newest date now
-- cover the old keyed hashes and the new encrypted entries, so a second phone
-- sees a change in either.
create or replace function public.forgotten_marker()
returns table (forgotten_count bigint, latest_at timestamptz)
language plpgsql
stable
security definer
set search_path = public, pg_temp
as $$
begin
  if auth.uid() is null then
    raise exception 'not signed in' using errcode = '42501';
  end if;
  return query
    select count(*)::bigint, max(u.created_at)
      from (select s.created_at from public.entity_suppressions s
             where s.user_id = auth.uid() and s.kind = 'forgotten'
            union all
            select fe.created_at from public.forget_entries fe
             where fe.user_id = auth.uid()) u;
end;
$$;

-- ── delete_wrapped_key: the crypto-shred ───────────────────────────────────
-- Only a key no row names. (Deleting a notebook deletes its keys by trigger;
-- this is for a rotated-out key once every row is re-sealed.)
create or replace function public.delete_wrapped_key(p_key_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_uid uuid := public._enc_uid();
begin
  if not exists (select 1 from public.wrapped_keys where key_id = p_key_id and user_id = v_uid) then
    return jsonb_build_object('status', 'rejected', 'code', 'notFound');
  end if;
  if exists (select 1 from public.notebooks where key_id = p_key_id)
     or exists (select 1 from public.journal_entries where key_id = p_key_id)
     or exists (select 1 from public.conversation_turns where key_id = p_key_id)
     or exists (select 1 from public.entities where key_id = p_key_id)
     or exists (select 1 from public.relations where key_id = p_key_id)
     or exists (select 1 from public.follow_ups where key_id = p_key_id)
     or exists (select 1 from public.asked_questions where key_id = p_key_id)
     or exists (select 1 from public.session_cards where key_id = p_key_id)
     or exists (select 1 from public.session_briefs where key_id = p_key_id)
     or exists (select 1 from public.entity_embeddings where key_id = p_key_id)
     or exists (select 1 from public.forget_entries where key_id = p_key_id) then
    return jsonb_build_object('status', 'rejected', 'code', 'keyInUse');
  end if;
  delete from public.wrapped_keys where key_id = p_key_id and user_id = v_uid;
  return jsonb_build_object('status', 'deleted');
end;
$$;

-- ── mark_account_migrated (LM-106) ─────────────────────────────────────────
-- The "migration complete" flag. Set only when the account is encrypted and
-- no plaintext row is left in any table the migration covers; otherwise the
-- answer lists how many are left per table (counts only). From then on the
-- guard refuses plaintext updates as well as inserts.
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
      select 'notebooks' as name, count(*) as n from public.notebooks where user_id = v_uid and enc_v = 0
      union all select 'journal_entries', count(*) from public.journal_entries where user_id = v_uid and enc_v = 0
      union all select 'conversation_turns', count(*) from public.conversation_turns where user_id = v_uid and enc_v = 0
      union all select 'entities', count(*) from public.entities where user_id = v_uid and enc_v = 0
      union all select 'relations', count(*) from public.relations where user_id = v_uid and enc_v = 0
      union all select 'follow_ups', count(*) from public.follow_ups where user_id = v_uid and enc_v = 0
      union all select 'asked_questions', count(*) from public.asked_questions where user_id = v_uid and enc_v = 0
      union all select 'session_cards', count(*) from public.session_cards where user_id = v_uid and enc_v = 0
      union all select 'session_briefs', count(*) from public.session_briefs where user_id = v_uid and enc_v = 0
      union all select 'entity_embeddings', count(*) from public.entity_embeddings where user_id = v_uid and enc_v = 0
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

revoke all on function public.save_session_card_enc(uuid, bigint, uuid, bytea, boolean) from public, anon;
revoke all on function public.save_session_brief_enc(uuid, bigint, uuid, bytea, bytea, integer) from public, anon;
revoke all on function public.put_forget_entry(uuid, uuid, bytea) from public, anon;
revoke all on function public.forgotten_marker() from public, anon;
revoke all on function public.delete_wrapped_key(uuid) from public, anon;
revoke all on function public.mark_account_migrated() from public, anon;
grant execute on function public.save_session_card_enc(uuid, bigint, uuid, bytea, boolean) to authenticated;
grant execute on function public.save_session_brief_enc(uuid, bigint, uuid, bytea, bytea, integer) to authenticated;
grant execute on function public.put_forget_entry(uuid, uuid, bytea) to authenticated;
grant execute on function public.forgotten_marker() to authenticated;
grant execute on function public.delete_wrapped_key(uuid) to authenticated;
grant execute on function public.mark_account_migrated() to authenticated;
