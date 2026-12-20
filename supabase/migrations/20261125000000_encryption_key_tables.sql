-- LM-92 (1 of 3): the server side of the key hierarchy, and the envelope
-- helpers every encrypted column uses.
-- Spec: docs/superpowers/specs/2026-11-16-zero-access-journal-design.md
-- sections 2.3 (envelope), 3 (key tables), 5 (per-user scoping).
--
-- The server never holds a key and never decrypts. It stores:
--   * key_bundles: the master key sealed under a key from the user's recovery
--     phrase, the KDF settings, and the account's "encrypted" flag;
--   * wrapped_keys: notebook / suppression / user-data keys sealed under the
--     master key, so a new phone can fetch them;
-- and it checks envelope SHAPE (version byte, length, key id) only.
-- Everything here is additive: an account with no key_bundles row is
-- plaintext and behaves exactly as before.

-- ── envelope helpers ───────────────────────────────────────────────────────
-- Envelope: byte 0 version (1), bytes 1-16 key_id, bytes 17-28 nonce (12
-- random bytes), then the ciphertext (exactly the plaintext length), then a
-- 16-byte GCM tag. Records are sealed directly under their notebook /
-- suppression / user-data key: there is no per-record subkey and no padding,
-- so the server sees exact record sizes. The header is 29 bytes and every
-- record carries 45 bytes of overhead; the smallest possible envelope (empty
-- plaintext) is 1 + 16 + 12 + 16 = 45 bytes.

create or replace function public._enc_envelope_ok(p_env bytea, p_cap int)
returns boolean
language sql
immutable
parallel safe
set search_path = pg_catalog, pg_temp
as $$
  select p_env is not null
     and octet_length(p_env) between 45 and p_cap
     and get_byte(p_env, 0) = 1;
$$;

-- The key id named inside an envelope, or null when the bytes are too short
-- to carry one. Never raises, so a CHECK that calls it fails cleanly.
create or replace function public._enc_envelope_key(p_env bytea)
returns uuid
language sql
immutable
parallel safe
set search_path = pg_catalog, pg_temp
as $$
  select case when p_env is not null and octet_length(p_env) >= 17
              then encode(substring(p_env from 2 for 16), 'hex')::uuid
         end;
$$;

-- Size caps on ciphertext (LM-46's caps, carried over). The spec's rule is
-- cap_bytes = old_cap_in_characters * 4 + 45 (UTF-8 worst case plus the
-- 45-byte envelope overhead; no padding). Kinds whose old cap was already in
-- bytes (a card, audio, a vector) use bytes + 45.
--   turn           20,000 chars  (the old conversation_turns CHECK)
--   entry          8,000 chars of text + 100 provenance ids of 64
--   entity         200 name + 2,000 description + 20 questions of 500
--                  + 8,192 metadata (the old code bounds metadata only by the
--                  262,144-byte change)
--   relation       200 label + 2 endpoints of 200 + 4,096 metadata
--   follow_up      1,000 question + 1,000 reason + 50 target ids of 200
--   asked_question 1,000 question + 50 target ids of 200
--   notebook       1,000 title + 1,000 summary + 4,096 mode context + 64
--   brief          10 focus items of 500 + 1,000 thread + 160 line
--   forget_entry   4,096 chars (assumed: the slug, variants, flags)
--   card           65,536 bytes (the old card cap)
--   brief_audio    2,097,152 bytes (the old audio cap)
--   embedding      2,048 bytes (384 float32 = 1,536, plus the staleness hash)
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
  end;
$$;

-- ── key_bundles: one row per user ──────────────────────────────────────────
create table public.key_bundles (
  user_id        uuid primary key references auth.users(id) on delete cascade,
  -- MK sealed under the key derived from the recovery phrase.
  wrapped_master bytea not null check (octet_length(wrapped_master) between 1 and 1024),
  -- Argon2id settings, salt and version, so they can be raised later.
  kdf            jsonb not null check (jsonb_typeof(kdf) = 'object' and octet_length(kdf::text) <= 1024),
  mk_version     integer not null default 1 check (mk_version >= 1),
  -- A known constant sealed under a key derived from MK: a device can tell
  -- it holds the right MK. The server cannot check it.
  check_ct       bytea not null check (octet_length(check_ct) between 1 and 256),
  -- The account-level flag. Set once by enable_account_encryption(); from then
  -- on a plaintext INSERT for this user is refused. No function clears it.
  encrypted_at   timestamptz,
  -- Set by mark_account_migrated() once no plaintext row is left (LM-106).
  -- From then on a plaintext UPDATE is refused too.
  migrated_at    timestamptz,
  created_at     timestamptz not null default now(),
  updated_at     timestamptz not null default now(),
  check (migrated_at is null or encrypted_at is not null)
);

alter table public.key_bundles enable row level security;
create policy "owner select" on public.key_bundles
  for select using (auth.uid() = user_id);

revoke all on table public.key_bundles from public, anon;
revoke insert, update, delete on table public.key_bundles from authenticated;
grant select on table public.key_bundles to authenticated;

-- ── wrapped_keys: notebook, suppression and user-data keys ─────────────────
create table public.wrapped_keys (
  key_id      uuid primary key,
  user_id     uuid not null references auth.users(id) on delete cascade,
  purpose     text not null check (purpose in ('notebook', 'suppression', 'user_data')),
  -- The notebook this key seals. No foreign key on purpose: the device
  -- registers a notebook's key before the notebook row exists (a ciphertext
  -- notebook row must name a key). Deleting the notebook deletes its keys
  -- (a trigger, migration 2): that is the crypto-shred.
  notebook_id uuid,
  wrapped     bytea not null check (octet_length(wrapped) between 1 and 1024),
  mk_version  integer not null default 1 check (mk_version >= 1),
  created_at  timestamptz not null default now(),
  -- A retired key still opens its old rows but takes no new write.
  retired_at  timestamptz,
  check ((purpose = 'notebook') = (notebook_id is not null))
);
create index wrapped_keys_user_idx on public.wrapped_keys (user_id, notebook_id);

alter table public.wrapped_keys enable row level security;
create policy "owner select" on public.wrapped_keys
  for select using (auth.uid() = user_id);

revoke all on table public.wrapped_keys from public, anon;
revoke insert, update, delete on table public.wrapped_keys from authenticated;
grant select on table public.wrapped_keys to authenticated;

-- ── RPCs ───────────────────────────────────────────────────────────────────
-- Shape and size checks only. No function here reads a key or decrypts.

create or replace function public._enc_uid()
returns uuid
language plpgsql
stable
set search_path = public, pg_temp
as $$
begin
  if auth.uid() is null then
    raise exception 'not signed in' using errcode = '42501';
  end if;
  return auth.uid();
end;
$$;

-- Create or replace the caller's bundle (first setup, phrase change, master
-- key rotation). A lower mk_version than the stored one is refused so a stale
-- phone cannot roll the master key back. The flags are never touched here.
create or replace function public.put_key_bundle(
  p_wrapped_master bytea,
  p_kdf jsonb,
  p_mk_version integer,
  p_check_ct bytea
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_uid uuid := public._enc_uid();
  v_current integer;
begin
  if p_wrapped_master is null or octet_length(p_wrapped_master) not between 1 and 1024 then
    raise exception 'wrapped master key must be 1 to 1024 bytes' using errcode = '22023';
  end if;
  if jsonb_typeof(p_kdf) is distinct from 'object' or octet_length(p_kdf::text) > 1024 then
    raise exception 'kdf must be an object of at most 1024 bytes' using errcode = '22023';
  end if;
  if p_mk_version is null or p_mk_version < 1 then
    raise exception 'mk_version must be at least 1' using errcode = '22023';
  end if;
  if p_check_ct is null or octet_length(p_check_ct) not between 1 and 256 then
    raise exception 'check value must be 1 to 256 bytes' using errcode = '22023';
  end if;

  select mk_version into v_current from public.key_bundles where user_id = v_uid for update;
  if found and p_mk_version < v_current then
    return jsonb_build_object('status', 'stale', 'currentVersion', v_current);
  end if;

  insert into public.key_bundles as kb (user_id, wrapped_master, kdf, mk_version, check_ct)
    values (v_uid, p_wrapped_master, p_kdf, p_mk_version, p_check_ct)
  on conflict (user_id) do update
    set wrapped_master = excluded.wrapped_master,
        kdf = excluded.kdf,
        mk_version = excluded.mk_version,
        check_ct = excluded.check_ct,
        updated_at = now();
  return jsonb_build_object('status', 'saved', 'mkVersion', p_mk_version);
end;
$$;

-- Register a key (or re-seal an existing one under a new master key). The
-- purpose and notebook of a key never change. A key id that belongs to
-- someone else is refused without saying whose.
create or replace function public.put_wrapped_key(
  p_key_id uuid,
  p_purpose text,
  p_notebook_id uuid,
  p_wrapped bytea,
  p_mk_version integer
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
  if p_key_id is null then
    raise exception 'key id is required' using errcode = '22023';
  end if;
  if p_purpose is null or p_purpose not in ('notebook', 'suppression', 'user_data') then
    raise exception 'unknown key purpose' using errcode = '22023';
  end if;
  if (p_purpose = 'notebook') <> (p_notebook_id is not null) then
    raise exception 'only a notebook key names a notebook' using errcode = '22023';
  end if;
  if p_wrapped is null or octet_length(p_wrapped) not between 1 and 1024 then
    raise exception 'wrapped key must be 1 to 1024 bytes' using errcode = '22023';
  end if;
  if p_mk_version is null or p_mk_version < 1 then
    raise exception 'mk_version must be at least 1' using errcode = '22023';
  end if;

  insert into public.wrapped_keys as wk (key_id, user_id, purpose, notebook_id, wrapped, mk_version)
    values (p_key_id, v_uid, p_purpose, p_notebook_id, p_wrapped, p_mk_version)
  on conflict (key_id) do update
    set wrapped = excluded.wrapped,
        mk_version = excluded.mk_version
    where wk.user_id = v_uid
      and wk.purpose = excluded.purpose
      and wk.notebook_id is not distinct from excluded.notebook_id
  returning wk.key_id into v_saved;

  if v_saved is null then
    return jsonb_build_object('status', 'rejected', 'code', 'keyIdTaken');
  end if;
  return jsonb_build_object('status', 'saved');
end;
$$;

-- Stop new writes under a key (rotation). Old rows stay readable.
create or replace function public.retire_wrapped_key(p_key_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_uid uuid := public._enc_uid();
  v_found uuid;
begin
  update public.wrapped_keys
     set retired_at = coalesce(retired_at, now())
   where key_id = p_key_id and user_id = v_uid
  returning key_id into v_found;
  if v_found is null then
    return jsonb_build_object('status', 'rejected', 'code', 'notFound');
  end if;
  return jsonb_build_object('status', 'retired');
end;
$$;

-- Flag the account encrypted. One way: nothing clears it. From now on a
-- plaintext INSERT for this user is refused (migration 2's guard), and
-- commit_notebook refuses the plaintext change kinds. Needs a key bundle, so
-- an account cannot be flagged before the phrase exists (LM-91).
create or replace function public.enable_account_encryption()
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_uid uuid := public._enc_uid();
  v_at timestamptz;
begin
  update public.key_bundles
     set encrypted_at = coalesce(encrypted_at, now()), updated_at = now()
   where user_id = v_uid
  returning encrypted_at into v_at;
  if v_at is null then
    raise exception 'no key bundle: set up keys first' using errcode = '55000';
  end if;
  return jsonb_build_object('status', 'encrypted', 'encryptedAt', v_at);
end;
$$;

revoke all on function public._enc_uid() from public, anon, authenticated;
revoke all on function public.put_key_bundle(bytea, jsonb, integer, bytea) from public, anon;
revoke all on function public.put_wrapped_key(uuid, text, uuid, bytea, integer) from public, anon;
revoke all on function public.retire_wrapped_key(uuid) from public, anon;
revoke all on function public.enable_account_encryption() from public, anon;
grant execute on function public.put_key_bundle(bytea, jsonb, integer, bytea) to authenticated;
grant execute on function public.put_wrapped_key(uuid, text, uuid, bytea, integer) to authenticated;
grant execute on function public.retire_wrapped_key(uuid) to authenticated;
grant execute on function public.enable_account_encryption() to authenticated;
