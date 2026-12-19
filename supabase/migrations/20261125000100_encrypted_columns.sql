-- LM-92 (2 of 3): ciphertext columns for every table that holds journal text
-- (spec section 6), a per-row flag recording plaintext or ciphertext, and a
-- guard that refuses a plaintext write once the account is encrypted.
--
-- The design rule (spec 6): each row that holds text gets ONE `payload`
-- envelope holding every text field of that row. The server keeps only what
-- it needs to find, order, delete and cap a row: ids, owner, timestamps,
-- revisions. Per row:
--   enc_v    0 = legacy plaintext (the default), 1 = ciphertext
--   key_id   the key that sealed `payload` (must equal the id inside it)
--   payload  the envelope
-- A ciphertext row keeps its old text columns at a neutral value ('' / null /
-- '{}'), so the column types and NOT NULLs the existing code relies on do not
-- change, and so the CHECKs below can prove no plaintext rides along.
-- Nothing is converted or deleted here: every existing row is enc_v = 0.

-- ── per-table columns and shape CHECKs ─────────────────────────────────────
-- Shape of a ciphertext row = payload present and a well-formed envelope under
-- its size cap, key_id equal to the key id inside the envelope, and every
-- plaintext column at its neutral value.

alter table public.journal_entries
  add column enc_v smallint not null default 0,
  add column key_id uuid,
  add column payload bytea;
alter table public.journal_entries add constraint journal_entries_enc_shape check (
  (enc_v = 0 and key_id is null and payload is null)
  or (enc_v = 1 and key_id is not null and payload is not null
      and public._enc_envelope_ok(payload, public._enc_cap('entry'))
      and key_id = public._enc_envelope_key(payload)
      and text = '' and entity_ids = '{}' and relation_ids = '{}' and context_text is null));

alter table public.conversation_turns
  add column enc_v smallint not null default 0,
  add column key_id uuid,
  add column payload bytea;
-- The old 1..20,000 character CHECK applies to plaintext rows only.
alter table public.conversation_turns drop constraint conversation_turns_text_check;
alter table public.conversation_turns add constraint conversation_turns_text_check check (
  (enc_v = 0 and char_length(text) between 1 and 20000) or enc_v = 1);
alter table public.conversation_turns add constraint conversation_turns_enc_shape check (
  (enc_v = 0 and key_id is null and payload is null)
  or (enc_v = 1 and key_id is not null and payload is not null
      and public._enc_envelope_ok(payload, public._enc_cap('turn'))
      and key_id = public._enc_envelope_key(payload)
      and text = '' and context_text is null));

alter table public.entities
  add column enc_v smallint not null default 0,
  add column key_id uuid,
  add column payload bytea;
alter table public.entities add constraint entities_enc_shape check (
  (enc_v = 0 and key_id is null and payload is null)
  or (enc_v = 1 and key_id is not null and payload is not null
      and public._enc_envelope_ok(payload, public._enc_cap('entity'))
      and key_id = public._enc_envelope_key(payload)
      and name = '' and type = '' and description is null and metadata = '{}'::jsonb
      and questions is null and description_source = 'extracted' and mentions = 1));

alter table public.relations
  add column enc_v smallint not null default 0,
  add column key_id uuid,
  add column payload bytea;
alter table public.relations add constraint relations_enc_shape check (
  (enc_v = 0 and key_id is null and payload is null)
  or (enc_v = 1 and key_id is not null and payload is not null
      and public._enc_envelope_ok(payload, public._enc_cap('relation'))
      and key_id = public._enc_envelope_key(payload)
      and source_id = '' and target_id = '' and label = '' and metadata = '{}'::jsonb
      and superseded_at is null));

alter table public.follow_ups
  add column enc_v smallint not null default 0,
  add column key_id uuid,
  add column payload bytea;
alter table public.follow_ups add constraint follow_ups_enc_shape check (
  (enc_v = 0 and key_id is null and payload is null)
  or (enc_v = 1 and key_id is not null and payload is not null
      and public._enc_envelope_ok(payload, public._enc_cap('follow_up'))
      and key_id = public._enc_envelope_key(payload)
      and question = '' and reason = '' and target_entity_ids = '{}' and answered = false));

alter table public.asked_questions
  add column enc_v smallint not null default 0,
  add column key_id uuid,
  add column payload bytea;
alter table public.asked_questions add constraint asked_questions_enc_shape check (
  (enc_v = 0 and key_id is null and payload is null)
  or (enc_v = 1 and key_id is not null and payload is not null
      and public._enc_envelope_ok(payload, public._enc_cap('asked_question'))
      and key_id = public._enc_envelope_key(payload)
      and question = '' and target_entity_ids = '{}'));

-- Title, summary, title source, mode context, ended_at and duration go inside
-- the payload (spec 6.1). The client writes this table directly, so the shape
-- CHECK is what keeps plaintext out of a ciphertext notebook row.
alter table public.notebooks
  add column enc_v smallint not null default 0,
  add column key_id uuid,
  add column payload bytea;
alter table public.notebooks add constraint notebooks_enc_shape check (
  (enc_v = 0 and key_id is null and payload is null)
  or (enc_v = 1 and key_id is not null and payload is not null
      and public._enc_envelope_ok(payload, public._enc_cap('notebook'))
      and key_id = public._enc_envelope_key(payload)
      and title = '' and summary is null and title_source = 'auto'
      and mode_context = '{}'::jsonb and ended_at is null and duration_seconds is null));

alter table public.session_cards
  add column enc_v smallint not null default 0,
  add column key_id uuid,
  add column payload bytea;
alter table public.session_cards add constraint session_cards_enc_shape check (
  (enc_v = 0 and key_id is null and payload is null)
  or (enc_v = 1 and key_id is not null and payload is not null
      and public._enc_envelope_ok(payload, public._enc_cap('card'))
      and key_id = public._enc_envelope_key(payload)
      and card = '{}'::jsonb));

-- The brief's text goes in `payload`; its audio (PCM of the opening line) is
-- sealed under the same user-data key and kept in the existing `audio`
-- column. An empty audio stays empty (a brief saved without audio).
alter table public.session_briefs
  add column enc_v smallint not null default 0,
  add column key_id uuid,
  add column payload bytea;
alter table public.session_briefs add constraint session_briefs_enc_shape check (
  (enc_v = 0 and key_id is null and payload is null)
  or (enc_v = 1 and key_id is not null and payload is not null
      and public._enc_envelope_ok(payload, public._enc_cap('brief'))
      and key_id = public._enc_envelope_key(payload)
      and brief = '{}'::jsonb
      and (audio = ''::bytea
           or (public._enc_envelope_ok(audio, public._enc_cap('brief_audio'))
               and public._enc_envelope_key(audio) = key_id))));

-- Encrypted vectors (spec 6.1, section 10 recommendation). A ciphertext row
-- has no readable vector and no content hash (the staleness check moves inside
-- the ciphertext).
alter table public.entity_embeddings
  add column enc_v smallint not null default 0,
  add column key_id uuid,
  add column payload bytea;
alter table public.entity_embeddings alter column embedding drop not null;
alter table public.entity_embeddings add constraint entity_embeddings_enc_shape check (
  (enc_v = 0 and key_id is null and payload is null and embedding is not null)
  or (enc_v = 1 and key_id is not null and payload is not null
      and public._enc_envelope_ok(payload, public._enc_cap('embedding'))
      and key_id = public._enc_envelope_key(payload)
      and embedding is null and content_hash = ''));

-- ── forget_entries: the encrypted suppression list (LM-105 part 2) ─────────
-- One row per forgotten name, replacing entity_suppressions' keyed hashes for
-- new forgets. `payload` (under the suppression key) holds the normalised
-- slug, its variants, kind, match_inside and name_words. The server keeps a
-- random id and created_at, so it can count entries and see the newest date
-- (forgotten_marker) but not test a name. entity_suppressions and
-- suppression_keys stay until the device has migrated the old hashes (spec 12).
create table public.forget_entries (
  id         uuid primary key default gen_random_uuid(),
  user_id    uuid not null references auth.users(id) on delete cascade,
  enc_v      smallint not null default 1 check (enc_v = 1),
  key_id     uuid not null,
  payload    bytea not null,
  created_at timestamptz not null default now(),
  check (public._enc_envelope_ok(payload, public._enc_cap('forget_entry'))
         and key_id = public._enc_envelope_key(payload))
);
create index forget_entries_user_idx on public.forget_entries (user_id, created_at desc);

alter table public.forget_entries enable row level security;
create policy "owner select" on public.forget_entries
  for select using (auth.uid() = user_id);

revoke all on table public.forget_entries from public, anon;
revoke insert, update, delete on table public.forget_entries from authenticated;
grant select on table public.forget_entries to authenticated;

-- ── the guard ──────────────────────────────────────────────────────────────
-- Runs on every insert and update of the tables above, for every role and
-- every code path (a direct client write, an RPC, a service-role job).
--   * A plaintext row (enc_v = 0):
--       - once the account is flagged encrypted, an INSERT is refused;
--       - once the account is flagged migrated, an UPDATE is refused too
--         (before that, legacy plaintext rows can still be edited so the
--         existing forget and redaction functions keep working while the
--         device migrates);
--       - a ciphertext row never goes back to plaintext.
--   * A ciphertext row (enc_v = 1): whenever the payload or key changes, the
--     key must be the caller's own, not retired, and fit this table: a
--     notebook key whose notebook is this row's notebook, the suppression key
--     for forget entries, the user-data key for the brief.
-- It never reads the payload beyond what the CHECKs already do.
-- p_scope (trigger argument): 'notebook' (rows with notebook_id), 'notebooks'
-- (the notebooks table, keyed by id), 'user_data', 'suppression'.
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

create trigger enc_guard before insert or update on public.journal_entries
  for each row execute function public._enc_guard('notebook');
create trigger enc_guard before insert or update on public.conversation_turns
  for each row execute function public._enc_guard('notebook');
create trigger enc_guard before insert or update on public.entities
  for each row execute function public._enc_guard('notebook');
create trigger enc_guard before insert or update on public.relations
  for each row execute function public._enc_guard('notebook');
create trigger enc_guard before insert or update on public.follow_ups
  for each row execute function public._enc_guard('notebook');
create trigger enc_guard before insert or update on public.asked_questions
  for each row execute function public._enc_guard('notebook');
create trigger enc_guard before insert or update on public.session_cards
  for each row execute function public._enc_guard('notebook');
create trigger enc_guard before insert or update on public.entity_embeddings
  for each row execute function public._enc_guard('notebook');
create trigger enc_guard before insert or update on public.notebooks
  for each row execute function public._enc_guard('notebooks');
create trigger enc_guard before insert or update on public.session_briefs
  for each row execute function public._enc_guard('user_data');
create trigger enc_guard before insert or update on public.forget_entries
  for each row execute function public._enc_guard('suppression');

revoke all on function public._enc_guard() from public, anon, authenticated;

-- ── crypto-shred a notebook's keys with the notebook ───────────────────────
-- Deleting a notebook (the user's delete, or the account's) deletes the keys
-- that sealed it, so nothing that survives in a backup of its rows can be
-- opened from the server's side either.
create or replace function public._shred_notebook_keys()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  delete from public.wrapped_keys
   where notebook_id = old.id and user_id = old.user_id;
  return old;
end;
$$;

create trigger shred_notebook_keys after delete on public.notebooks
  for each row execute function public._shred_notebook_keys();

revoke all on function public._shred_notebook_keys() from public, anon, authenticated;
