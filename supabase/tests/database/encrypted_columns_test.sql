-- pgTAP tests for LM-92 (migration 20261125000100): ciphertext columns, the
-- per-row enc_v flag, the shape CHECKs, the size caps on ciphertext, and the
-- guard that refuses a plaintext write to an encrypted account.
-- Run: supabase test db
--
-- The server never decrypts, so the "ciphertext" here is only an envelope of
-- the right shape: version byte 1, then the 16-byte key id, then filler.
create extension if not exists pgtap;

begin;
select plan(89);

-- ── fixtures ───────────────────────────────────────────────────────────────
insert into auth.users (id) values
  ('11111111-1111-1111-1111-111111111111'),   -- A: becomes an encrypted account
  ('22222222-2222-2222-2222-222222222222');   -- B: stays plaintext

insert into public.notebooks (id, user_id, title, started_at) values
  ('a1111111-0000-0000-0000-000000000001', '11111111-1111-1111-1111-111111111111', 'N1', now()),
  ('a1111111-0000-0000-0000-000000000002', '11111111-1111-1111-1111-111111111111', 'N2', now()),
  ('a1111111-0000-0000-0000-000000000004', '11111111-1111-1111-1111-111111111111', 'N4', now()),
  ('b2222222-0000-0000-0000-000000000003', '22222222-2222-2222-2222-222222222222', 'NB', now());

-- Keys (rows written directly: the RPCs are tested in key_tables_test.sql).
--   KN1 / KN2 / KN4: A's notebook keys; KRET: a retired key for N1;
--   KSK: suppression; KUD: user data; KB: B's notebook key for NB.
insert into public.wrapped_keys (key_id, user_id, purpose, notebook_id, wrapped, retired_at) values
  ('c1111111-0000-0000-0000-000000000001', '11111111-1111-1111-1111-111111111111', 'notebook', 'a1111111-0000-0000-0000-000000000001', '\x00', null),
  ('c1111111-0000-0000-0000-000000000002', '11111111-1111-1111-1111-111111111111', 'notebook', 'a1111111-0000-0000-0000-000000000002', '\x00', null),
  ('c1111111-0000-0000-0000-000000000004', '11111111-1111-1111-1111-111111111111', 'notebook', 'a1111111-0000-0000-0000-000000000004', '\x00', null),
  ('c1111111-0000-0000-0000-000000000005', '11111111-1111-1111-1111-111111111111', 'notebook', 'a1111111-0000-0000-0000-000000000001', '\x00', now()),
  ('c1111111-0000-0000-0000-000000000003', '11111111-1111-1111-1111-111111111111', 'suppression', null, '\x00', null),
  ('c1111111-0000-0000-0000-0000000000a4', '11111111-1111-1111-1111-111111111111', 'user_data', null, '\x00', null),
  ('c2222222-0000-0000-0000-000000000001', '22222222-2222-2222-2222-222222222222', 'notebook', 'b2222222-0000-0000-0000-000000000003', '\x00', null);

-- An envelope of n bytes (n >= 45) naming a key: version 1, key id, 12-byte
-- nonce, n - 45 bytes of ciphertext, 16-byte tag (n < 45 truncates, to test a short one).
create function public._t_env(p_key uuid, p_n int) returns bytea language sql immutable as $$
  select substring(('\x01'::bytea || decode(replace(p_key::text, '-', ''), 'hex')
         || decode(repeat('cd', 12), 'hex')            -- nonce, bytes 17-28
         || decode(repeat('ab', greatest(p_n - 45, 0)), 'hex')      -- ciphertext (any length)
         || decode(repeat('ef', 16), 'hex')           -- GCM tag, last 16 bytes
         ) from 1 for p_n)
$$;

-- Run one statement; the SQLSTATE if it fails, else 'ok'.
create function public._t_try(p_sql text) returns text language plpgsql as $$
begin
  execute p_sql;
  return 'ok';
exception when others then
  return sqlstate;
end $$;

-- An insert (or upsert) of one ciphertext row of the given kind, whose
-- envelope is p_n bytes. `payload` (and, for 'brief_audio', the audio) is the
-- only content; every plaintext column is at its neutral value.
create function public._t_ct_sql(p_kind text, p_n int) returns text language sql as $$
  select case p_kind
    when 'turn' then format($f$ insert into public.conversation_turns
        (notebook_id, turn_id, user_id, speaker, text, spoken_at, enc_v, key_id, payload)
      values ('a1111111-0000-0000-0000-000000000001', md5(random()::text), '11111111-1111-1111-1111-111111111111',
              'user', '', now(), 1, 'c1111111-0000-0000-0000-000000000001', %L) $f$,
      public._t_env('c1111111-0000-0000-0000-000000000001', p_n))
    when 'entry' then format($f$ insert into public.journal_entries
        (user_id, notebook_id, text, created_at, enc_v, key_id, payload)
      values ('11111111-1111-1111-1111-111111111111', 'a1111111-0000-0000-0000-000000000001', '', now(),
              1, 'c1111111-0000-0000-0000-000000000001', %L) $f$,
      public._t_env('c1111111-0000-0000-0000-000000000001', p_n))
    when 'entity' then format($f$ insert into public.entities
        (id, user_id, notebook_id, name, type, first_seen, last_seen, enc_v, key_id, payload)
      values (md5(random()::text), '11111111-1111-1111-1111-111111111111', 'a1111111-0000-0000-0000-000000000001',
              '', '', now(), now(), 1, 'c1111111-0000-0000-0000-000000000001', %L) $f$,
      public._t_env('c1111111-0000-0000-0000-000000000001', p_n))
    when 'relation' then format($f$ insert into public.relations
        (id, user_id, notebook_id, source_id, target_id, label, enc_v, key_id, payload)
      values (md5(random()::text), '11111111-1111-1111-1111-111111111111', 'a1111111-0000-0000-0000-000000000001',
              '', '', '', 1, 'c1111111-0000-0000-0000-000000000001', %L) $f$,
      public._t_env('c1111111-0000-0000-0000-000000000001', p_n))
    when 'follow_up' then format($f$ insert into public.follow_ups
        (user_id, notebook_id, question, reason, enc_v, key_id, payload)
      values ('11111111-1111-1111-1111-111111111111', 'a1111111-0000-0000-0000-000000000001', '', '',
              1, 'c1111111-0000-0000-0000-000000000001', %L) $f$,
      public._t_env('c1111111-0000-0000-0000-000000000001', p_n))
    when 'asked_question' then format($f$ insert into public.asked_questions
        (user_id, notebook_id, question, enc_v, key_id, payload)
      values ('11111111-1111-1111-1111-111111111111', 'a1111111-0000-0000-0000-000000000001', '',
              1, 'c1111111-0000-0000-0000-000000000001', %L) $f$,
      public._t_env('c1111111-0000-0000-0000-000000000001', p_n))
    when 'embedding' then format($f$ insert into public.entity_embeddings
        (notebook_id, entity_id, user_id, embedding, embedding_model, content_hash, enc_v, key_id, payload)
      values ('a1111111-0000-0000-0000-000000000001', md5(random()::text), '11111111-1111-1111-1111-111111111111',
              null, 'm', '', 1, 'c1111111-0000-0000-0000-000000000001', %L) $f$,
      public._t_env('c1111111-0000-0000-0000-000000000001', p_n))
    when 'card' then format($f$ delete from public.session_cards where notebook_id = 'a1111111-0000-0000-0000-000000000001';
      insert into public.session_cards
        (notebook_id, user_id, conversation_mode, source_revision, card, enc_v, key_id, payload)
      values ('a1111111-0000-0000-0000-000000000001', '11111111-1111-1111-1111-111111111111', 'just_talk', 0,
              '{}', 1, 'c1111111-0000-0000-0000-000000000001', %L) $f$,
      public._t_env('c1111111-0000-0000-0000-000000000001', p_n))
    when 'notebook' then format($f$ update public.notebooks
        set title = '', summary = null, title_source = 'auto', mode_context = '{}', ended_at = null,
            duration_seconds = null, enc_v = 1, key_id = 'c1111111-0000-0000-0000-000000000002', payload = %L
      where id = 'a1111111-0000-0000-0000-000000000002' $f$,
      public._t_env('c1111111-0000-0000-0000-000000000002', p_n))
    when 'brief' then format($f$ delete from public.session_briefs where user_id = '11111111-1111-1111-1111-111111111111';
      insert into public.session_briefs
        (user_id, source_notebook_id, source_revision, brief, audio, sample_rate, enc_v, key_id, payload)
      values ('11111111-1111-1111-1111-111111111111', 'a1111111-0000-0000-0000-000000000001', 0, '{}', '',
              24000, 1, 'c1111111-0000-0000-0000-0000000000a4', %L) $f$,
      public._t_env('c1111111-0000-0000-0000-0000000000a4', p_n))
    when 'brief_audio' then format($f$ delete from public.session_briefs where user_id = '11111111-1111-1111-1111-111111111111';
      insert into public.session_briefs
        (user_id, source_notebook_id, source_revision, brief, audio, sample_rate, enc_v, key_id, payload)
      values ('11111111-1111-1111-1111-111111111111', 'a1111111-0000-0000-0000-000000000001', 0, '{}', %L,
              24000, 1, 'c1111111-0000-0000-0000-0000000000a4', %L) $f$,
      public._t_env('c1111111-0000-0000-0000-0000000000a4', p_n),
      public._t_env('c1111111-0000-0000-0000-0000000000a4', 100))
    when 'forget_entry' then format($f$ insert into public.forget_entries (user_id, key_id, payload)
      values ('11111111-1111-1111-1111-111111111111', 'c1111111-0000-0000-0000-000000000003', %L) $f$,
      public._t_env('c1111111-0000-0000-0000-000000000003', p_n))
  end
$$;

-- ── 1. every table that holds journal text has the three columns ───────────
select columns_are('public', 'forget_entries',
  array['id', 'user_id', 'enc_v', 'key_id', 'payload', 'created_at'], 'forget_entries has the expected columns');

select is(
  (select count(*)::int from information_schema.columns
    where table_schema = 'public' and column_name = 'enc_v' and column_default = '0'
      and table_name in ('notebooks', 'journal_entries', 'conversation_turns', 'entities', 'relations',
                         'follow_ups', 'asked_questions', 'session_cards', 'session_briefs', 'entity_embeddings')),
  10, 'ten tables carry enc_v, and it defaults to 0 (plaintext), so existing behaviour is unchanged');

select is(
  (select count(*)::int from information_schema.columns
    where table_schema = 'public' and column_name in ('key_id', 'payload')
      and table_name in ('notebooks', 'journal_entries', 'conversation_turns', 'entities', 'relations',
                         'follow_ups', 'asked_questions', 'session_cards', 'session_briefs', 'entity_embeddings')),
  20, 'the same ten tables carry key_id and payload');

select is(
  (select count(*)::int from pg_trigger t
    where t.tgname = 'enc_guard' and not t.tgisinternal),
  9, 'the plaintext-refusal guard is on the nine conversation tables (notebooks, entries, turns, follow-ups, questions, cards, briefs, forget entries, session state), not on entities, relations or entity_embeddings: MVP memory stays readable');

-- ── 2. a plaintext account behaves exactly as before ───────────────────────
select is(public._t_try($$ insert into public.journal_entries (user_id, notebook_id, text, created_at)
    values ('11111111-1111-1111-1111-111111111111', 'a1111111-0000-0000-0000-000000000001', 'plain', now()) $$),
  'ok', 'a plaintext entry is accepted while the account is not flagged encrypted');
select is(public._t_try($$ insert into public.conversation_turns (notebook_id, turn_id, user_id, speaker, text, spoken_at)
    values ('a1111111-0000-0000-0000-000000000001', 't-plain', '11111111-1111-1111-1111-111111111111', 'user', 'hi', now()) $$),
  'ok', 'a plaintext turn is accepted');
select is(public._t_try($$ insert into public.conversation_turns (notebook_id, turn_id, user_id, speaker, text, spoken_at)
    values ('a1111111-0000-0000-0000-000000000001', 't-empty', '11111111-1111-1111-1111-111111111111', 'user', '', now()) $$),
  '23514', 'the old rule holds: a plaintext turn must have 1 to 20,000 characters');
select is(public._t_try(format($$ insert into public.conversation_turns (notebook_id, turn_id, user_id, speaker, text, spoken_at)
    values ('a1111111-0000-0000-0000-000000000001', 't-long', '11111111-1111-1111-1111-111111111111', 'user', %L, now()) $$, repeat('x', 20001))),
  '23514', 'a plaintext turn of 20,001 characters is still refused');
select is(
  (select count(*)::int from public.journal_entries where enc_v = 0 and payload is null and key_id is null),
  1, 'the plaintext row is flagged enc_v = 0 with no payload');

-- ── 3. what makes a ciphertext row valid ───────────────────────────────────
select is(public._t_try(public._t_ct_sql('entry', 400)), 'ok', 'a well-formed ciphertext entry is accepted');
select is((select count(*)::int from public.journal_entries where enc_v = 1), 1, 'and it is flagged enc_v = 1');

select is(public._t_try($$ insert into public.journal_entries (user_id, notebook_id, text, created_at, enc_v, key_id, payload)
    values ('11111111-1111-1111-1111-111111111111', 'a1111111-0000-0000-0000-000000000001', 'leaked', now(), 1,
            'c1111111-0000-0000-0000-000000000001', public._t_env('c1111111-0000-0000-0000-000000000001', 400)) $$),
  '23514', 'a ciphertext row may not also carry plaintext text');
select is(public._t_try($$ insert into public.entities (id, user_id, notebook_id, name, type, first_seen, last_seen, enc_v, key_id, payload)
    values ('e-leak', '11111111-1111-1111-1111-111111111111', 'a1111111-0000-0000-0000-000000000001', 'Maya', '', now(), now(), 1,
            'c1111111-0000-0000-0000-000000000001', public._t_env('c1111111-0000-0000-0000-000000000001', 400)) $$),
  '23514', 'a ciphertext entity may not carry a readable name');
select is(public._t_try($$ insert into public.relations (id, user_id, notebook_id, source_id, target_id, label, enc_v, key_id, payload)
    values ('r-leak', '11111111-1111-1111-1111-111111111111', 'a1111111-0000-0000-0000-000000000001', 'maya', 'sam', 'knows', 1,
            'c1111111-0000-0000-0000-000000000001', public._t_env('c1111111-0000-0000-0000-000000000001', 400)) $$),
  '23514', 'a ciphertext relation may not carry endpoints or a label (the graph shape stays hidden)');
select is(public._t_try($$ insert into public.follow_ups (user_id, notebook_id, question, enc_v, key_id, payload)
    values ('11111111-1111-1111-1111-111111111111', 'a1111111-0000-0000-0000-000000000001', 'Why?', 1,
            'c1111111-0000-0000-0000-000000000001', public._t_env('c1111111-0000-0000-0000-000000000001', 400)) $$),
  '23514', 'a ciphertext follow-up may not carry its question');
select is(public._t_try($$ insert into public.conversation_turns (notebook_id, turn_id, user_id, speaker, text, spoken_at, enc_v, key_id, payload)
    values ('a1111111-0000-0000-0000-000000000001', 't-leak', '11111111-1111-1111-1111-111111111111', 'user', 'hi', now(), 1,
            'c1111111-0000-0000-0000-000000000001', public._t_env('c1111111-0000-0000-0000-000000000001', 400)) $$),
  '23514', 'a ciphertext turn may not carry its text');

select is(public._t_try($$ insert into public.journal_entries (user_id, notebook_id, text, created_at, enc_v)
    values ('11111111-1111-1111-1111-111111111111', 'a1111111-0000-0000-0000-000000000001', '', now(), 1) $$),
  '23514', 'enc_v = 1 without a payload is refused');
select is(public._t_try($$ insert into public.journal_entries (user_id, notebook_id, text, created_at, payload)
    values ('11111111-1111-1111-1111-111111111111', 'a1111111-0000-0000-0000-000000000001', 'x', now(),
            public._t_env('c1111111-0000-0000-0000-000000000001', 400)) $$),
  '23514', 'a payload on a plaintext row is refused');
select is(public._t_try($$ insert into public.journal_entries (user_id, notebook_id, text, created_at, enc_v, key_id, payload)
    values ('11111111-1111-1111-1111-111111111111', 'a1111111-0000-0000-0000-000000000001', '', now(), 2,
            'c1111111-0000-0000-0000-000000000001', public._t_env('c1111111-0000-0000-0000-000000000001', 400)) $$),
  '23514', 'an unknown enc_v is refused');
select is(public._t_try($$ insert into public.journal_entries (user_id, notebook_id, text, created_at, enc_v, key_id, payload)
    values ('11111111-1111-1111-1111-111111111111', 'a1111111-0000-0000-0000-000000000001', '', now(), 1,
            'c1111111-0000-0000-0000-000000000001', public._t_env('c1111111-0000-0000-0000-000000000001', 44)) $$),
  '23514', 'an envelope shorter than 45 bytes is refused');
select is(public._t_try($$ insert into public.journal_entries (user_id, notebook_id, text, created_at, enc_v, key_id, payload)
    values ('11111111-1111-1111-1111-111111111111', 'a1111111-0000-0000-0000-000000000001', '', now(), 1,
            'c1111111-0000-0000-0000-000000000001', public._t_env('c1111111-0000-0000-0000-000000000001', 45)) $$),
  'ok', 'a 45-byte envelope (empty plaintext) is accepted');
select is(public._t_try($$ insert into public.journal_entries (user_id, notebook_id, text, created_at, enc_v, key_id, payload)
    values ('11111111-1111-1111-1111-111111111111', 'a1111111-0000-0000-0000-000000000001', '', now(), 1,
            'c1111111-0000-0000-0000-000000000001',
            set_byte(public._t_env('c1111111-0000-0000-0000-000000000001', 400), 0, 2)) $$),
  '23514', 'an envelope with an unknown version byte is refused');
select is(public._t_try($$ insert into public.journal_entries (user_id, notebook_id, text, created_at, enc_v, key_id, payload)
    values ('11111111-1111-1111-1111-111111111111', 'a1111111-0000-0000-0000-000000000001', '', now(), 1,
            'c1111111-0000-0000-0000-000000000002', public._t_env('c1111111-0000-0000-0000-000000000001', 400)) $$),
  '23514', 'key_id must equal the key id inside the envelope');

-- the key must be a usable key of this user for this row
select is(public._t_try($$ insert into public.journal_entries (user_id, notebook_id, text, created_at, enc_v, key_id, payload)
    values ('11111111-1111-1111-1111-111111111111', 'a1111111-0000-0000-0000-000000000001', '', now(), 1,
            'c9999999-0000-0000-0000-000000000009', public._t_env('c9999999-0000-0000-0000-000000000009', 400)) $$),
  '23514', 'a key id that is not registered is refused');
select is(public._t_try($$ insert into public.journal_entries (user_id, notebook_id, text, created_at, enc_v, key_id, payload)
    values ('11111111-1111-1111-1111-111111111111', 'a1111111-0000-0000-0000-000000000001', '', now(), 1,
            'c2222222-0000-0000-0000-000000000001', public._t_env('c2222222-0000-0000-0000-000000000001', 400)) $$),
  '23514', 'another user''s key is refused (rows cannot be sealed under someone else''s key)');
select is(public._t_try($$ insert into public.journal_entries (user_id, notebook_id, text, created_at, enc_v, key_id, payload)
    values ('11111111-1111-1111-1111-111111111111', 'a1111111-0000-0000-0000-000000000001', '', now(), 1,
            'c1111111-0000-0000-0000-000000000002', public._t_env('c1111111-0000-0000-0000-000000000002', 400)) $$),
  '23514', 'a key for a different notebook is refused');
select is(public._t_try($$ insert into public.journal_entries (user_id, notebook_id, text, created_at, enc_v, key_id, payload)
    values ('11111111-1111-1111-1111-111111111111', 'a1111111-0000-0000-0000-000000000001', '', now(), 1,
            'c1111111-0000-0000-0000-000000000005', public._t_env('c1111111-0000-0000-0000-000000000005', 400)) $$),
  '23514', 'a retired key takes no new write');
select is(public._t_try($$ insert into public.journal_entries (user_id, notebook_id, text, created_at, enc_v, key_id, payload)
    values ('11111111-1111-1111-1111-111111111111', 'a1111111-0000-0000-0000-000000000001', '', now(), 1,
            'c1111111-0000-0000-0000-000000000003', public._t_env('c1111111-0000-0000-0000-000000000003', 400)) $$),
  '23514', 'a suppression key does not open a notebook row');
select is(public._t_try($$ insert into public.forget_entries (user_id, key_id, payload)
    values ('11111111-1111-1111-1111-111111111111', 'c1111111-0000-0000-0000-000000000001',
            public._t_env('c1111111-0000-0000-0000-000000000001', 400)) $$),
  '23514', 'a notebook key does not open a forget entry');

-- ── 4. size caps on ciphertext: at the cap passes, one byte over fails ─────
-- cap = old cap in characters * 4 + 45 (the envelope overhead; see _enc_cap)
select is(public._enc_cap('turn'), 20000 * 4 + 45, 'the turn cap is the old 20,000 characters, as ciphertext bytes');
select is(public._enc_cap('card'), 65536 + 45, 'the card cap is the old 65,536 bytes plus the envelope');

select is(public._t_try(public._t_ct_sql('turn', public._enc_cap('turn'))), 'ok', 'a turn at its cap is accepted');
select is(public._t_try(public._t_ct_sql('turn', public._enc_cap('turn') + 1)), '23514', 'a turn one byte over its cap is refused');
select is(public._t_try(public._t_ct_sql('entry', public._enc_cap('entry'))), 'ok', 'an entry at its cap is accepted');
select is(public._t_try(public._t_ct_sql('entry', public._enc_cap('entry') + 1)), '23514', 'an entry one byte over is refused');
select is(public._t_try(public._t_ct_sql('entity', public._enc_cap('entity'))), 'ok', 'an entity at its cap is accepted');
select is(public._t_try(public._t_ct_sql('entity', public._enc_cap('entity') + 1)), '23514', 'an entity one byte over is refused');
select is(public._t_try(public._t_ct_sql('relation', public._enc_cap('relation'))), 'ok', 'a relation at its cap is accepted');
select is(public._t_try(public._t_ct_sql('relation', public._enc_cap('relation') + 1)), '23514', 'a relation one byte over is refused');
select is(public._t_try(public._t_ct_sql('follow_up', public._enc_cap('follow_up'))), 'ok', 'a follow-up at its cap is accepted');
select is(public._t_try(public._t_ct_sql('follow_up', public._enc_cap('follow_up') + 1)), '23514', 'a follow-up one byte over is refused');
select is(public._t_try(public._t_ct_sql('asked_question', public._enc_cap('asked_question'))), 'ok', 'an asked question at its cap is accepted');
select is(public._t_try(public._t_ct_sql('asked_question', public._enc_cap('asked_question') + 1)), '23514', 'an asked question one byte over is refused');
select is(public._t_try(public._t_ct_sql('embedding', public._enc_cap('embedding'))), 'ok', 'an encrypted vector at its cap is accepted');
select is(public._t_try(public._t_ct_sql('embedding', public._enc_cap('embedding') + 1)), '23514', 'an encrypted vector one byte over is refused');
select is(public._t_try(public._t_ct_sql('card', public._enc_cap('card'))), 'ok', 'a card at its cap is accepted');
select is(public._t_try(public._t_ct_sql('card', public._enc_cap('card') + 1)), '23514', 'a card one byte over is refused');
select is(public._t_try(public._t_ct_sql('notebook', public._enc_cap('notebook'))), 'ok', 'a notebook title/summary payload at its cap is accepted');
select is(public._t_try(public._t_ct_sql('notebook', public._enc_cap('notebook') + 1)), '23514', 'a notebook payload one byte over is refused');
select is(public._t_try(public._t_ct_sql('brief', public._enc_cap('brief'))), 'ok', 'a brief at its cap is accepted');
select is(public._t_try(public._t_ct_sql('brief', public._enc_cap('brief') + 1)), '23514', 'a brief one byte over is refused');
select is(public._t_try(public._t_ct_sql('brief_audio', public._enc_cap('brief_audio'))), 'ok', 'sealed audio at its cap is accepted');
select is(public._t_try(public._t_ct_sql('brief_audio', public._enc_cap('brief_audio') + 1)), '23514', 'sealed audio one byte over is refused');
select is(public._t_try(public._t_ct_sql('forget_entry', public._enc_cap('forget_entry'))), 'ok', 'a forget entry at its cap is accepted');
select is(public._t_try(public._t_ct_sql('forget_entry', public._enc_cap('forget_entry') + 1)), '23514', 'a forget entry one byte over is refused');

select is(public._t_try($$ delete from public.session_briefs where user_id = '11111111-1111-1111-1111-111111111111';
    insert into public.session_briefs (user_id, source_notebook_id, source_revision, brief, audio, sample_rate, enc_v, key_id, payload)
    values ('11111111-1111-1111-1111-111111111111', 'a1111111-0000-0000-0000-000000000001', 0, '{}',
            public._t_env('c1111111-0000-0000-0000-000000000001', 100), 24000, 1,
            'c1111111-0000-0000-0000-0000000000a4', public._t_env('c1111111-0000-0000-0000-0000000000a4', 100)) $$),
  '23514', 'sealed audio must name the same key as the brief');

-- ── 5. the account flag: a plaintext write to an encrypted account ─────────
-- (the flag is set here directly; enable_account_encryption is in key_tables_test.sql)
insert into public.key_bundles (user_id, wrapped_master, kdf, mk_version, check_ct, encrypted_at)
  values ('11111111-1111-1111-1111-111111111111', '\x00', '{}', 1, '\x00', now());

select is(public._t_try($$ insert into public.journal_entries (user_id, notebook_id, text, created_at)
    values ('11111111-1111-1111-1111-111111111111', 'a1111111-0000-0000-0000-000000000001', 'plain', now()) $$),
  '23514', 'a plaintext entry for an encrypted account is refused');
select is(public._t_try($$ insert into public.conversation_turns (notebook_id, turn_id, user_id, speaker, text, spoken_at)
    values ('a1111111-0000-0000-0000-000000000001', 't-p2', '11111111-1111-1111-1111-111111111111', 'user', 'hi', now()) $$),
  '23514', 'a plaintext turn for an encrypted account is refused');
select is(public._t_try($$ insert into public.entities (id, user_id, notebook_id, name, type, first_seen, last_seen)
    values ('maya', '11111111-1111-1111-1111-111111111111', 'a1111111-0000-0000-0000-000000000001', 'Maya', 'person', now(), now()) $$),
  'ok', 'MVP: a plaintext entity for an encrypted account is accepted (memory stays server-readable)');
select is(public._t_try($$ insert into public.relations (id, user_id, notebook_id, source_id, target_id, label)
    values ('r', '11111111-1111-1111-1111-111111111111', 'a1111111-0000-0000-0000-000000000001', 'a', 'b', 'knows') $$),
  'ok', 'MVP: a plaintext relation for an encrypted account is accepted');
select is(public._t_try($$ insert into public.follow_ups (user_id, notebook_id, question)
    values ('11111111-1111-1111-1111-111111111111', 'a1111111-0000-0000-0000-000000000001', 'q?') $$),
  '23514', 'a plaintext follow-up for an encrypted account is refused');
select is(public._t_try($$ insert into public.asked_questions (user_id, notebook_id, question)
    values ('11111111-1111-1111-1111-111111111111', 'a1111111-0000-0000-0000-000000000001', 'q?') $$),
  '23514', 'a plaintext asked question for an encrypted account is refused');
select is(public._t_try($$ insert into public.notebooks (id, user_id, title, started_at)
    values (gen_random_uuid(), '11111111-1111-1111-1111-111111111111', 'Plain title', now()) $$),
  '23514', 'a plaintext notebook for an encrypted account is refused');
select is(public._t_try($$ delete from public.session_cards where notebook_id = 'a1111111-0000-0000-0000-000000000001';
    insert into public.session_cards (notebook_id, user_id, conversation_mode, source_revision, card)
    values ('a1111111-0000-0000-0000-000000000001', '11111111-1111-1111-1111-111111111111', 'just_talk', 0, '{"notes":["x"]}') $$),
  '23514', 'a plaintext card for an encrypted account is refused');
select is(public._t_try($$ delete from public.session_briefs where user_id = '11111111-1111-1111-1111-111111111111';
    insert into public.session_briefs (user_id, source_notebook_id, source_revision, brief, audio, sample_rate)
    values ('11111111-1111-1111-1111-111111111111', 'a1111111-0000-0000-0000-000000000001', 0, '{"openingLine":"hi"}', '\x00', 24000) $$),
  '23514', 'a plaintext brief for an encrypted account is refused');
select is(public._t_try($$ insert into public.entity_embeddings (notebook_id, entity_id, user_id, embedding, embedding_model, content_hash)
    values ('a1111111-0000-0000-0000-000000000001', 'maya', '11111111-1111-1111-1111-111111111111',
            array_fill(0.0::real, array[384])::vector, 'm', 'h') $$),
  'ok', 'MVP: a plaintext vector for an encrypted account is accepted (embed-entities keeps working)');

select is(public._t_try($$ update public.journal_entries set text = 'edited'
    where user_id = '11111111-1111-1111-1111-111111111111' and enc_v = 0 $$),
  'ok', 'until migration is marked complete, a legacy plaintext row can still be edited (forget and redaction keep working)');
select is(public._t_try(public._t_ct_sql('entry', 400)), 'ok', 'ciphertext is still accepted');

select is(public._t_try($$ insert into public.journal_entries (user_id, notebook_id, text, created_at)
    values ('22222222-2222-2222-2222-222222222222', 'b2222222-0000-0000-0000-000000000003', 'plain', now()) $$),
  'ok', 'another account that is not flagged encrypted still writes plaintext (the flag is per account)');

-- no downgrade, ever
select is(public._t_try($$ update public.journal_entries set enc_v = 0, key_id = null, payload = null, text = 'now plain'
    where enc_v = 1 $$),
  '23514', 'a ciphertext row is never rewritten as plaintext');

-- migration complete: from then on a plaintext update is refused too
update public.key_bundles set migrated_at = now() where user_id = '11111111-1111-1111-1111-111111111111';
select is(public._t_try($$ update public.journal_entries set text = 'edited again'
    where user_id = '11111111-1111-1111-1111-111111111111' and enc_v = 0 $$),
  '23514', 'once the account is flagged migrated, a plaintext update is refused as well');
select is(public._t_try($$ update public.journal_entries set created_at = created_at
    where user_id = '11111111-1111-1111-1111-111111111111' and enc_v = 1 $$),
  'ok', 'touching a ciphertext row without changing its payload is fine');

-- ── 6. the direct client path (notebooks and turns are written by the app) ─
set local role authenticated;
set local request.jwt.claim.sub = '11111111-1111-1111-1111-111111111111';

select throws_ok($$ insert into public.notebooks (id, user_id, title, started_at)
    values (gen_random_uuid(), '11111111-1111-1111-1111-111111111111', 'Plain', now()) $$,
  '23514', null, 'the app cannot create a plaintext notebook on an encrypted account');
select lives_ok($$ insert into public.notebooks (id, user_id, title, started_at, enc_v, key_id, payload)
    values ('a1111111-0000-0000-0000-000000000004', '11111111-1111-1111-1111-111111111111', '', now(), 1,
            'c1111111-0000-0000-0000-000000000004', public._t_env('c1111111-0000-0000-0000-000000000004', 300))
    on conflict (id) do update set title = '', enc_v = 1, key_id = excluded.key_id, payload = excluded.payload $$,
  'a ciphertext notebook whose key is registered is accepted');

-- ── 7. RLS is unchanged ────────────────────────────────────────────────────
select is((select count(*)::int from public.journal_entries where user_id = '22222222-2222-2222-2222-222222222222'),
  0, 'A cannot read B''s entries');
select throws_ok($$ insert into public.journal_entries (user_id, notebook_id, text, created_at)
    values ('22222222-2222-2222-2222-222222222222', 'b2222222-0000-0000-0000-000000000003', 'x', now()) $$,
  '42501', null, 'A cannot insert a row for B''s user id');
select is((select count(*)::int from public.wrapped_keys where user_id = '22222222-2222-2222-2222-222222222222'),
  0, 'A cannot read B''s keys');
select isnt((select count(*)::int from public.wrapped_keys where user_id = '11111111-1111-1111-1111-111111111111'),
  0, 'A reads A''s own keys');
select throws_ok($$ insert into public.key_bundles (user_id, wrapped_master, kdf, check_ct)
    values ('11111111-1111-1111-1111-111111111111', '\x00', '{}', '\x00') $$,
  '42501', null, 'an owner cannot write a key bundle directly (only the RPCs do)');
select throws_ok($$ update public.key_bundles set encrypted_at = null $$,
  '42501', null, 'an owner cannot clear the encrypted flag');
select throws_ok($$ insert into public.forget_entries (user_id, key_id, payload)
    values ('11111111-1111-1111-1111-111111111111', 'c1111111-0000-0000-0000-000000000003',
            public._t_env('c1111111-0000-0000-0000-000000000003', 300)) $$,
  '42501', null, 'an owner cannot write a forget entry directly');
reset role;

set local role anon;
select throws_ok($$ select * from public.key_bundles $$, '42501', null, 'anon cannot read key bundles');
select throws_ok($$ select * from public.wrapped_keys $$, '42501', null, 'anon cannot read wrapped keys');
select throws_ok($$ select * from public.forget_entries $$, '42501', null, 'anon cannot read forget entries');
reset role;

-- the policy set on every pre-existing table is exactly what it was
select set_eq(
  $$ select tablename || '|' || policyname || '|' || cmd from pg_policies
      where schemaname = 'public'
        and tablename in ('notebooks', 'journal_entries', 'conversation_turns', 'entities', 'relations',
                          'follow_ups', 'asked_questions', 'session_cards', 'session_briefs') $$,
  $$ values ('asked_questions|owner delete|DELETE'), ('asked_questions|owner insert|INSERT'),
            ('asked_questions|owner select|SELECT'), ('asked_questions|owner update|UPDATE'),
            ('conversation_turns|owner delete|DELETE'), ('conversation_turns|owner insert|INSERT'),
            ('conversation_turns|owner select|SELECT'),
            ('entities|owner delete|DELETE'), ('entities|owner insert|INSERT'),
            ('entities|owner select|SELECT'), ('entities|owner update|UPDATE'),
            ('follow_ups|owner delete|DELETE'), ('follow_ups|owner insert|INSERT'),
            ('follow_ups|owner select|SELECT'), ('follow_ups|owner update|UPDATE'),
            ('journal_entries|owner delete|DELETE'), ('journal_entries|owner insert|INSERT'),
            ('journal_entries|owner select|SELECT'), ('journal_entries|owner update|UPDATE'),
            ('notebooks|guests hold no notebooks|INSERT'),  -- restrictive (20261223000000)
            ('notebooks|owner delete|DELETE'), ('notebooks|owner insert|INSERT'),
            ('notebooks|owner select|SELECT'), ('notebooks|owner update|UPDATE'),
            ('relations|owner delete|DELETE'), ('relations|owner insert|INSERT'),
            ('relations|owner select|SELECT'), ('relations|owner update|UPDATE'),
            ('session_briefs|owner select|SELECT'), ('session_cards|owner select|SELECT') $$,
  'RLS policies on the existing tables are unchanged');
select is(
  (select count(*)::int from pg_class c join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'public' and c.relname in ('key_bundles', 'wrapped_keys', 'forget_entries') and c.relrowsecurity),
  3, 'RLS is on for the three new tables');

-- ── 8. crypto-shred: deleting a notebook deletes its keys ──────────────────
select is((select count(*)::int from public.wrapped_keys where notebook_id = 'a1111111-0000-0000-0000-000000000002'),
  1, 'N2 has its key');
delete from public.notebooks where id = 'a1111111-0000-0000-0000-000000000002';
select is((select count(*)::int from public.wrapped_keys where notebook_id = 'a1111111-0000-0000-0000-000000000002'),
  0, 'deleting the notebook deletes its key (crypto-shred)');
select is((select count(*)::int from public.wrapped_keys where user_id = '22222222-2222-2222-2222-222222222222'),
  1, 'and another user''s key is untouched');

select * from finish();
rollback;
