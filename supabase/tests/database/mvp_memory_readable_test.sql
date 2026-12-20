-- pgTAP tests for the MVP conversation-encryption split (migration
-- 20261218000200). Conversation text is ciphertext; memory stays readable.
--   * applyTurnSealed: one commit stores the entry and follow-up as ciphertext
--     (no plaintext copy, no placeholder left), the graph readable, the
--     entry's entity and relation ids readable; a failure anywhere rolls the
--     whole commit back; a retry returns the first answer; a stale revision
--     conflicts; the placeholder switch does not outlive the commit;
--   * a plaintext applyTurn or a plaintext conversation row is still refused,
--     the placeholder notebook row is allowed, nothing with a title or text is;
--   * get_user_graph and get_entity_mentions read the committed graph;
--   * conversation_state is sealed; conversation_plaintext_counts counts only
--     old plaintext rows;
--   * rewrite_sealed_rows (Forget) is all-or-nothing and checks what it read;
--     the server's erase and preview report the sealed rows they cannot read;
--     auto-forget deletes sealed rows by date.
-- Run: supabase test db (or in a rolled-back transaction, as the harness does)
create extension if not exists pgtap;

begin;
select plan(80);

insert into auth.users (id) values ('11111111-1111-1111-1111-111111111111');
insert into public.notebooks (id, user_id, title, started_at, revision) values
  ('a1111111-0000-0000-0000-000000000001', '11111111-1111-1111-1111-111111111111', 'Untitled', now(), 0);
insert into public.key_bundles (user_id, wrapped_master, kdf, mk_version, check_ct, encrypted_at)
  values ('11111111-1111-1111-1111-111111111111', '\x00', '{}', 1, '\x00', now());
insert into public.wrapped_keys (key_id, user_id, purpose, notebook_id, wrapped) values
  ('c1111111-0000-0000-0000-000000000001', '11111111-1111-1111-1111-111111111111', 'notebook',
   'a1111111-0000-0000-0000-000000000001', '\x00');

create function public._t_b64(p_key uuid, p_n int) returns text language sql immutable as $$
  select translate(encode(substring(('\x01'::bytea || decode(replace(p_key::text, '-', ''), 'hex')
         || decode(repeat('cd', 12), 'hex') || decode(repeat('ab', greatest(p_n - 45, 0)), 'hex')
         || decode(repeat('ef', 16), 'hex')) from 1 for p_n), 'base64'), E'\n', '');
$$;
create function public._t_try(p_sql text) returns text language plpgsql as $$
begin execute p_sql; return 'ok';
exception when others then return sqlstate; end $$;
grant execute on function public._t_b64(uuid, int), public._t_try(text) to authenticated;

set local role authenticated;
set local request.jwt.claim.sub = '11111111-1111-1111-1111-111111111111';

select is(
  (public.commit_notebook('a1111111-0000-0000-0000-000000000001', 0, gen_random_uuid(),
    jsonb_build_object('kind', 'applyTurn', 'entry', jsonb_build_object('text', 'secret words'),
                       'entities', '[]'::jsonb, 'relations', '[]'::jsonb))),
  '{"status": "rejected", "code": "plaintextRefused"}'::jsonb,
  'a plaintext applyTurn (it carries the entry text) is still refused');

select is(
  public.commit_notebook('a1111111-0000-0000-0000-000000000001', 0, gen_random_uuid(),
    jsonb_build_object(
      'kind', 'applyTurnSealed',
      'entry', jsonb_build_object('id', 'd1111111-0000-0000-0000-000000000001',
        'keyId', 'c1111111-0000-0000-0000-000000000001',
        'payload', public._t_b64('c1111111-0000-0000-0000-000000000001', 300),
        'entityIds', jsonb_build_array('maya', 'lisbon', 'ghost'),
        'relationIds', jsonb_build_array('maya__lives_in__lisbon')),
      'entities', jsonb_build_array(
        jsonb_build_object('id', 'maya', 'name', 'Maya', 'type', 'person', 'description', 'sister',
          'mentions', 1, 'firstSeen', now(), 'lastSeen', now()),
        jsonb_build_object('id', 'lisbon', 'name', 'Lisbon', 'type', 'place',
          'mentions', 1, 'firstSeen', now(), 'lastSeen', now())),
      'relations', jsonb_build_array(
        jsonb_build_object('id', 'maya__lives_in__lisbon', 'source', 'maya', 'target', 'lisbon',
          'label', 'lives_in', 'createdAt', now())),
      'followUps', jsonb_build_array(jsonb_build_object('id', 'f1111111-0000-0000-0000-000000000001',
        'keyId', 'c1111111-0000-0000-0000-000000000001',
        'payload', public._t_b64('c1111111-0000-0000-0000-000000000001', 200))))
  )->>'status', 'committed', 'a sealed turn commits for an encrypted account');

select is((select count(*)::int from public.journal_entries), 1, 'exactly one journal entry row, not the placeholder as well');
select is((select enc_v from public.journal_entries), 1::smallint, 'the journal entry is ciphertext');
select is((select id from public.journal_entries), 'd1111111-0000-0000-0000-000000000001'::uuid, 'under the id the phone chose');
select is((select text from public.journal_entries), '', 'and no text is stored beside it');
select is((select count(*)::int from public.journal_entries where text <> ''), 0, 'no plaintext conversation text anywhere in journal_entries');
select is((select enc_v from public.follow_ups), 1::smallint, 'the follow-up is ciphertext');
select is((select question from public.follow_ups), '', 'with no question text beside it');

select is((select count(*)::int from public.entities where enc_v = 0 and name in ('Maya', 'Lisbon')), 2,
  'the entities are stored readable');
select is(public.get_user_graph()->>'entityCount', '2', 'get_user_graph reads the committed entities');
select is((select array_agg(e->>'name' order by e->>'name') from jsonb_array_elements(public.get_user_graph()->'entities') e),
  array['Lisbon', 'Maya'], 'with their names');
select is(public.get_user_graph()->>'relationCount', '1', 'and the committed relation');

reset role;
-- the table guards fire for any writer, so these run as the table owner
select is(public._t_try($$ insert into public.entities (id, user_id, notebook_id, name, type, first_seen, last_seen)
    values ('direct', '11111111-1111-1111-1111-111111111111', 'a1111111-0000-0000-0000-000000000001', 'Direct', 'person', now(), now()) $$),
  'ok', 'a plaintext entity is accepted for an encrypted account (remove_entity, forget and edits keep working)');
select is(public._t_try($$ insert into public.journal_entries (user_id, notebook_id, text, created_at)
    values ('11111111-1111-1111-1111-111111111111', 'a1111111-0000-0000-0000-000000000001', 'plain', now()) $$),
  '23514', 'a plaintext journal entry is still refused outside a sealed commit');
select is(public._t_try($$ insert into public.entity_embeddings (notebook_id, entity_id, user_id, embedding, embedding_model, content_hash)
    values ('a1111111-0000-0000-0000-000000000001', 'maya', '11111111-1111-1111-1111-111111111111',
            array_fill(0.0::real, array[384])::vector, 'm', 'h') $$),
  'ok', 'a plaintext embedding is accepted for an encrypted account (embed-entities keeps working)');

-- ── mentions: a sealed entry keeps readable links, never words ──────────────
select is((select entity_ids from public.journal_entries), array['lisbon', 'maya'],
  'the sealed entry keeps the ids of entities that exist (a made-up id is dropped)');
select is((select relation_ids from public.journal_entries), array['maya__lives_in__lisbon'],
  'and its relation ids');
select is((select text from public.journal_entries), '', 'with no text beside them');
select is(public.get_entity_mentions('maya')->>'total', '1', 'get_entity_mentions finds the sealed entry for the entity');
select is(public.get_entity_mentions('maya')->'mentions'->0->>'excerpt', '',
  'its excerpt is empty (the words are sealed)');
select is(public.get_entity_mentions('lisbon')->'mentions'->0->>'notebookId', 'a1111111-0000-0000-0000-000000000001',
  'and says which session it was');
select is(
  public.commit_notebook('a1111111-0000-0000-0000-000000000001',
    (select revision from public.notebooks where id = 'a1111111-0000-0000-0000-000000000001'), gen_random_uuid(),
    jsonb_build_object('kind', 'applyTurnSealed',
      'entry', jsonb_build_object('id', gen_random_uuid(), 'keyId', 'c1111111-0000-0000-0000-000000000001',
        'payload', public._t_b64('c1111111-0000-0000-0000-000000000001', 300),
        'entityIds', (select jsonb_agg('e' || g) from generate_series(1, 101) g)),
      'entities', '[]'::jsonb, 'relations', '[]'::jsonb)),
  '{"status": "rejected", "code": "invalidChange"}'::jsonb, 'more than 100 entry ids is refused');

-- ── new users: the notebook row the app creates before the first conversation
reset role;
select is(public._t_try($$ insert into public.notebooks (id, user_id, title, started_at)
    values ('a1111111-0000-0000-0000-0000000000f1', '11111111-1111-1111-1111-111111111111', 'Untitled', now()) $$),
  'ok', 'an encrypted account can create the placeholder notebook row (no first-conversation failure)');
select is(public._t_try($$ insert into public.notebooks (id, user_id, title, started_at)
    values (gen_random_uuid(), '11111111-1111-1111-1111-111111111111', 'Trip to Lisbon', now()) $$),
  '23514', 'but not one with a real title');
select is(public._t_try($$ insert into public.notebooks (id, user_id, title, summary, started_at)
    values (gen_random_uuid(), '11111111-1111-1111-1111-111111111111', 'Untitled', 'a summary', now()) $$),
  '23514', 'nor one with a summary');
select is(public._t_try($$ insert into public.notebooks (id, user_id, title, started_at, mode_context)
    values (gen_random_uuid(), '11111111-1111-1111-1111-111111111111', 'Untitled', now(), '{"about":"my sister"}') $$),
  '23514', 'nor one with mode text');
select is(public._t_try($$ update public.notebooks set ended_at = now()
    where id = 'a1111111-0000-0000-0000-0000000000f1' $$),
  'ok', 'ending the notebook (ended_at) still works');
select is(public._t_try($$ update public.notebooks set title = 'Lisbon'
    where id = 'a1111111-0000-0000-0000-0000000000f1' $$),
  '23514', 'a title cannot be written afterwards');

-- ── which rows are still plaintext (the privacy-claim gate) ────────────────
set local role authenticated;
set local request.jwt.claim.sub = '11111111-1111-1111-1111-111111111111';
select is((select (public.conversation_plaintext_counts()) - 'notebooks'),
  '{"journal_entries": 0, "conversation_turns": 0, "follow_ups": 0, "asked_questions": 0, "session_cards": 0, "session_briefs": 0, "conversation_state": 0}'::jsonb,
  'a new account has no plaintext conversation rows');
select is((public.conversation_plaintext_counts()->>'notebooks')::int, 0,
  'and the placeholder notebooks do not count');
reset role;
insert into auth.users (id) values ('33333333-3333-3333-3333-333333333333');
insert into public.notebooks (id, user_id, title, started_at) values
  ('a3333333-0000-0000-0000-000000000001', '33333333-3333-3333-3333-333333333333', 'Old trip', now());
insert into public.journal_entries (user_id, notebook_id, text, created_at) values
  ('33333333-3333-3333-3333-333333333333', 'a3333333-0000-0000-0000-000000000001', 'old words', now());
set local role authenticated;
set local request.jwt.claim.sub = '33333333-3333-3333-3333-333333333333';
select is((public.conversation_plaintext_counts()->>'journal_entries')::int, 1,
  'an account with old plaintext rows is told so (counts only)');
select is((public.conversation_plaintext_counts()->>'notebooks')::int, 1, 'including a titled notebook');

-- ── conversation_state is sealed ────────────────────────────────────────────
reset role;
insert into public.notebooks (id, user_id, title, started_at) values
  ('a1111111-0000-0000-0000-0000000000f2', '11111111-1111-1111-1111-111111111111', 'Untitled', now());
insert into public.wrapped_keys (key_id, user_id, purpose, notebook_id, wrapped) values
  ('c1111111-0000-0000-0000-000000000002', '11111111-1111-1111-1111-111111111111', 'notebook',
   'a1111111-0000-0000-0000-0000000000f2', '\x00');
set local role authenticated;
set local request.jwt.claim.sub = '11111111-1111-1111-1111-111111111111';
select throws_ok($$ select public.save_conversation_state('a1111111-0000-0000-0000-0000000000f2', '{"note": "my sister"}') $$,
  '23514', null, 'a plaintext session state is refused for an encrypted account');
select lives_ok($$ select public.save_conversation_state_enc('a1111111-0000-0000-0000-0000000000f2',
    'c1111111-0000-0000-0000-000000000002'::uuid,
    decode(public._t_b64('c1111111-0000-0000-0000-000000000002', 200), 'base64')) $$,
  'a sealed session state is saved');
select is((select enc_v from public.conversation_state where notebook_id = 'a1111111-0000-0000-0000-0000000000f2'), 1::smallint,
  'as ciphertext');
select is((select state from public.conversation_state where notebook_id = 'a1111111-0000-0000-0000-0000000000f2'), '{}'::jsonb,
  'with no state beside it');
select lives_ok($$ select public.save_conversation_state_enc('a1111111-0000-0000-0000-0000000000f2',
    'c1111111-0000-0000-0000-000000000002'::uuid,
    decode(public._t_b64('c1111111-0000-0000-0000-000000000002', 220), 'base64')) $$,
  'a second save replaces it');
select throws_ok($$ select public.save_conversation_state_enc('a1111111-0000-0000-0000-0000000000f2',
    gen_random_uuid(), decode(public._t_b64('c1111111-0000-0000-0000-000000000002', 200), 'base64')) $$,
  '22023', null, 'a key that is not the sender''s is refused');
select throws_ok($$ select public.save_conversation_state_enc('a1111111-0000-0000-0000-0000000000f2',
    'c1111111-0000-0000-0000-000000000002'::uuid, '\x0102'::bytea) $$,
  '22023', null, 'a malformed envelope is refused');
select throws_ok($$ select public.save_conversation_state_enc(gen_random_uuid(),
    'c1111111-0000-0000-0000-000000000002'::uuid,
    decode(public._t_b64('c1111111-0000-0000-0000-000000000002', 200), 'base64')) $$,
  '22023', null, 'a notebook that is not the sender''s is refused');
select is((public.conversation_plaintext_counts()->>'conversation_state')::int, 0, 'sealed state is not counted as plaintext');

-- ── Forget on ciphertext: rewrite_sealed_rows ───────────────────────────────
reset role;
insert into public.conversation_turns (notebook_id, turn_id, user_id, speaker, text, spoken_at, enc_v, key_id, payload)
select 'a1111111-0000-0000-0000-000000000001', 'tr' || g, '11111111-1111-1111-1111-111111111111', 'user', '', now(),
       1, 'c1111111-0000-0000-0000-000000000001', decode(public._t_b64('c1111111-0000-0000-0000-000000000001', 120), 'base64')
  from generate_series(1, 3) g;
create function public._t_rw(p_turn text, p_n int, p_expect text) returns jsonb language sql as $f$
  select jsonb_build_object('kind', 'turn', 'notebookId', 'a1111111-0000-0000-0000-000000000001',
    'id', p_turn, 'keyId', 'c1111111-0000-0000-0000-000000000001',
    'payload', public._t_b64('c1111111-0000-0000-0000-000000000001', p_n), 'expect', p_expect);
$f$;
grant execute on function public._t_rw(text, int, text) to authenticated;
set local role authenticated;
set local request.jwt.claim.sub = '11111111-1111-1111-1111-111111111111';

select is(public.rewrite_sealed_rows(jsonb_build_array(
    public._t_rw('tr1', 130, encode(sha256((select payload from public.conversation_turns where turn_id = 'tr1')), 'hex')),
    public._t_rw('tr2', 140, encode(sha256((select payload from public.conversation_turns where turn_id = 'tr2')), 'hex'))))->>'rewritten',
  '2', 'two sealed turns are rewritten in one call');
select is((select octet_length(payload) from public.conversation_turns where turn_id = 'tr1'), 130, 'with the new ciphertext');
select is((select octet_length(payload) from public.conversation_turns where turn_id = 'tr3'), 120, 'and no other row touched');
select is((select text from public.conversation_turns where turn_id = 'tr1'), '', 'the row still carries no text');

-- atomic: the second row is stale, so the first is not applied either
select throws_ok($$ select public.rewrite_sealed_rows(jsonb_build_array(
    public._t_rw('tr3', 150, encode(sha256((select payload from public.conversation_turns where turn_id = 'tr3')), 'hex')),
    public._t_rw('tr1', 150, repeat('0', 64)))) $$, '40001', null,
  'a stale row fails the whole call');
select is((select octet_length(payload) from public.conversation_turns where turn_id = 'tr3'), 120,
  'and the earlier row in the same call was rolled back (all or nothing)');
select throws_ok($$ select public.rewrite_sealed_rows(jsonb_build_array(
    public._t_rw('tr3', 150, encode(sha256((select payload from public.conversation_turns where turn_id = 'tr3')), 'hex')),
    jsonb_set(public._t_rw('tr2', 150, encode(sha256((select payload from public.conversation_turns where turn_id = 'tr2')), 'hex')),
              '{keyId}', to_jsonb(gen_random_uuid()::text)))) $$, '22023', null,
  'a key that is not the sender''s fails the whole call');
select is((select octet_length(payload) from public.conversation_turns where turn_id = 'tr3'), 120, 'rolled back again');
select throws_ok($$ select public.rewrite_sealed_rows(jsonb_build_array(
    jsonb_set(public._t_rw('tr3', 150, encode(sha256((select payload from public.conversation_turns where turn_id = 'tr3')), 'hex')),
              '{payload}', to_jsonb('AAAA'::text)))) $$, '22023', null, 'a malformed envelope is refused');
select throws_ok($$ select public.rewrite_sealed_rows((select jsonb_agg(public._t_rw('tr3', 100, repeat('a', 64))) from generate_series(1, 501))) $$,
  '22023', null, 'more than 500 rows is refused');
select throws_ok($$ select public.rewrite_sealed_rows('[{"kind":"turn"}]') $$, '22023', null, 'a row without a hash is refused');
select throws_ok($$ select public.rewrite_sealed_rows(jsonb_build_array(jsonb_build_object('kind', 'bogus', 'expect', repeat('a', 64)))) $$,
  '22023', null, 'an unknown kind is refused');

reset role;
set local role authenticated;
set local request.jwt.claim.sub = '33333333-3333-3333-3333-333333333333';
select throws_ok($$ select public.rewrite_sealed_rows(jsonb_build_array(
    public._t_rw('tr3', 150, encode(sha256((select payload from public.conversation_turns where turn_id = 'tr3' limit 1)), 'hex')))) $$,
  '22023', null, 'another user cannot rewrite these rows (their key is not theirs)');
set local request.jwt.claim.sub = '11111111-1111-1111-1111-111111111111';

-- the server's erase does not look inside sealed rows, and leaves them alone
select throws_ok($$ select public.forget_entity('maya', true) $$, '22023', null,
  'the server still refuses to erase a one-word name (R34)');
select is(public.forget_entity_preview('maya')->>'transcriptPassages', '0',
  'the server counts no passage in sealed rows (the phone counts them)');
select is(public.forget_entity('maya', false) ? 'sealedRowsSkipped', false, 'no marker is returned');
select is((select count(*)::int from public.conversation_turns where enc_v = 1), 3, 'no sealed row was changed or removed by it');

-- follow-ups, questions and entry links on a forget
reset role;
insert into public.follow_ups (id, user_id, notebook_id, question, reason, enc_v, key_id, payload)
select ('f0000000-0000-0000-0000-00000000000' || g)::uuid, '11111111-1111-1111-1111-111111111111',
       'a1111111-0000-0000-0000-000000000001', '', '', 1, 'c1111111-0000-0000-0000-000000000001',
       decode(public._t_b64('c1111111-0000-0000-0000-000000000001', 100 + g), 'base64')
  from generate_series(1, 2) g;
insert into public.asked_questions (id, user_id, notebook_id, question, enc_v, key_id, payload)
values ('a0000000-0000-0000-0000-000000000001', '11111111-1111-1111-1111-111111111111',
        'a1111111-0000-0000-0000-000000000001', '', 1, 'c1111111-0000-0000-0000-000000000001',
        decode(public._t_b64('c1111111-0000-0000-0000-000000000001', 111), 'base64'));
set local role authenticated;
set local request.jwt.claim.sub = '11111111-1111-1111-1111-111111111111';
select is(public.rewrite_sealed_rows(jsonb_build_array(
    jsonb_build_object('kind', 'follow_up_delete', 'notebookId', 'a1111111-0000-0000-0000-000000000001',
      'id', 'f0000000-0000-0000-0000-000000000001',
      'expect', encode(sha256((select payload from public.follow_ups where id = 'f0000000-0000-0000-0000-000000000001')), 'hex')),
    jsonb_build_object('kind', 'asked_question_delete', 'notebookId', 'a1111111-0000-0000-0000-000000000001',
      'id', 'a0000000-0000-0000-0000-000000000001',
      'expect', encode(sha256((select payload from public.asked_questions where id = 'a0000000-0000-0000-0000-000000000001')), 'hex'))))->>'rewritten',
  '2', 'a sealed follow-up and question about the person are deleted');
select is((select count(*)::int from public.follow_ups where id::text like 'f0000000%'), 1, 'only the named follow-up went');
select is((select count(*)::int from public.asked_questions where id::text like 'a0000000%'), 0, 'and the question');
select throws_ok($$ select public.rewrite_sealed_rows(jsonb_build_array(
    jsonb_build_object('kind', 'follow_up_delete', 'notebookId', 'a1111111-0000-0000-0000-000000000001',
      'id', 'f0000000-0000-0000-0000-000000000002', 'expect', repeat('0', 64)))) $$, '40001', null,
  'a delete of a row that changed since it was read fails');
select is((select count(*)::int from public.follow_ups where id::text like 'f0000000%'), 1, 'and deletes nothing');

-- an entry's readable links are replaced with the rewrite
select is(public.rewrite_sealed_rows(jsonb_build_array(jsonb_build_object('kind', 'entry',
    'notebookId', 'a1111111-0000-0000-0000-000000000001',
    'id', (select id from public.journal_entries limit 1), 'keyId', 'c1111111-0000-0000-0000-000000000001',
    'payload', public._t_b64('c1111111-0000-0000-0000-000000000001', 330),
    'expect', encode(sha256((select payload from public.journal_entries limit 1)), 'hex'),
    'entityIds', jsonb_build_array('lisbon'), 'relationIds', '[]'::jsonb)))->>'rewritten', '1',
  'an entry is rewritten with its readable links');
select is((select entity_ids from public.journal_entries limit 1), array['lisbon'], 'and the person''s id is gone from them');

-- auto-forget (LM-98) works on sealed rows: it goes by date
reset role;
insert into public.profiles (user_id, transcript_retention_days) values ('11111111-1111-1111-1111-111111111111', 30)
  on conflict (user_id) do update set transcript_retention_days = 30;
update public.conversation_turns set created_at = now() - interval '40 days' where turn_id in ('tr1', 'tr2');
update public.journal_entries set created_at = now() - interval '40 days';
select is((public.forget_old_transcripts()->>'turns')::int, 2, 'auto-forget deletes the old sealed turns');
select is((public.forget_old_transcripts()->>'entries')::int, 0, 'and the sealed entry went with the first run');
select is((select count(*)::int from public.conversation_turns where turn_id = 'tr3'), 1, 'a recent sealed turn stays');

-- ── the backfill never hands out a sealed entry (it has no text) ─────────────
select is(public.list_backfill_entries(), '[]'::jsonb, 'list_backfill_entries skips sealed entries');

-- ── applyTurnSealed: failure and atomicity ───────────────────────────────────
reset role;
create function public._t_sealed(p_req uuid, p_rev bigint, p_change jsonb) returns jsonb language sql as $f$
  select public.commit_notebook('a1111111-0000-0000-0000-000000000001', p_rev, p_req, p_change)
$f$;
create function public._t_counts() returns jsonb language sql security definer as $f$
  select jsonb_build_object(
    'entries', (select count(*) from public.journal_entries where notebook_id = 'a1111111-0000-0000-0000-000000000001'),
    'entities', (select count(*) from public.entities where notebook_id = 'a1111111-0000-0000-0000-000000000001'),
    'follow_ups', (select count(*) from public.follow_ups where notebook_id = 'a1111111-0000-0000-0000-000000000001'),
    'revision', (select revision from public.notebooks where id = 'a1111111-0000-0000-0000-000000000001'))
$f$;
grant execute on function public._t_sealed(uuid, bigint, jsonb), public._t_counts() to authenticated;
create temp table _t_before as select public._t_counts() as c;
grant select on _t_before to authenticated;
set local role authenticated;
set local request.jwt.claim.sub = '11111111-1111-1111-1111-111111111111';

-- a follow-up under a key that is not this notebook's: the entities and the
-- entry before it in the same commit must not survive
select is(public._t_sealed(gen_random_uuid(), (select (c->>'revision')::bigint from _t_before),
    jsonb_build_object('kind', 'applyTurnSealed',
      'entry', jsonb_build_object('id', gen_random_uuid(), 'keyId', 'c1111111-0000-0000-0000-000000000001',
        'payload', public._t_b64('c1111111-0000-0000-0000-000000000001', 300)),
      'entities', jsonb_build_array(jsonb_build_object('id', 'newperson', 'name', 'New Person', 'type', 'person',
        'mentions', 1, 'firstSeen', now(), 'lastSeen', now())),
      'relations', '[]'::jsonb,
      'followUps', jsonb_build_array(jsonb_build_object('id', gen_random_uuid(),
        'keyId', 'c1111111-0000-0000-0000-000000000002',
        'payload', public._t_b64('c1111111-0000-0000-0000-000000000002', 200))))),
  '{"status": "rejected", "code": "invalidChange"}'::jsonb,
  'a commit whose follow-up key is not this notebook''s is rejected');
select is(public._t_counts(), (select c from _t_before),
  'and nothing of it remains: no entry, no placeholder, no entity, no follow-up, same revision');

-- an entity over its cap is rejected before anything is written
select is(public._t_sealed(gen_random_uuid(), (select (c->>'revision')::bigint from _t_before),
    jsonb_build_object('kind', 'applyTurnSealed',
      'entry', jsonb_build_object('id', gen_random_uuid(), 'keyId', 'c1111111-0000-0000-0000-000000000001',
        'payload', public._t_b64('c1111111-0000-0000-0000-000000000001', 300)),
      'entities', jsonb_build_array(jsonb_build_object('id', 'x', 'name', repeat('n', 201), 'type', 'person',
        'mentions', 1, 'firstSeen', now(), 'lastSeen', now())),
      'relations', '[]'::jsonb)),
  '{"status": "rejected", "code": "invalidChange"}'::jsonb, 'an entity over its field limit is refused');
select is(public._t_counts(), (select c from _t_before), 'and changes nothing');

-- a retry of the same request id returns the first answer, once
create temp table _t_req as select gen_random_uuid() as id,
  jsonb_build_object('kind', 'applyTurnSealed',
      'entry', jsonb_build_object('id', gen_random_uuid(), 'keyId', 'c1111111-0000-0000-0000-000000000001',
        'payload', public._t_b64('c1111111-0000-0000-0000-000000000001', 310)),
      'entities', jsonb_build_array(jsonb_build_object('id', 'retry', 'name', 'Retry Person', 'type', 'person',
        'mentions', 1, 'firstSeen', now(), 'lastSeen', now())),
      'relations', '[]'::jsonb) as change;
grant select on _t_req to authenticated;
create temp table _t_first as select public._t_sealed((select id from _t_req),
  (select (c->>'revision')::bigint from _t_before), (select change from _t_req)) as r;
grant select on _t_first to authenticated;
select is((select r->>'status' from _t_first), 'committed', 'a fresh sealed commit is applied');
select is(public._t_sealed((select id from _t_req), (select (c->>'revision')::bigint from _t_before), (select change from _t_req)),
  (select r from _t_first), 'its exact retry returns the first answer verbatim');
select is((select count(*)::int from public.entities where id = 'retry'), 1, 'and applies it once');

-- the same request id with different ciphertext is refused
select is(public._t_sealed((select id from _t_req), (select (c->>'revision')::bigint from _t_before),
    jsonb_set((select change from _t_req), '{entry,payload}', to_jsonb(public._t_b64('c1111111-0000-0000-0000-000000000001', 320)))),
  '{"status": "rejected", "code": "requestIdReused"}'::jsonb, 'a request id reused with other bytes is refused');

-- a stale expected revision conflicts and writes nothing
select is(public._t_sealed(gen_random_uuid(), -1,
    jsonb_build_object('kind', 'applyTurnSealed',
      'entry', jsonb_build_object('id', gen_random_uuid(), 'keyId', 'c1111111-0000-0000-0000-000000000001',
        'payload', public._t_b64('c1111111-0000-0000-0000-000000000001', 300)),
      'entities', '[]'::jsonb, 'relations', '[]'::jsonb))->>'status',
  'conflict', 'a stale expected revision conflicts');

-- the placeholder switch is off again once the commit has returned
select is(current_setting('lumen.placeholder_entry', true), 'off', 'the placeholder switch is off after a commit');

select * from finish();
rollback;
