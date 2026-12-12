-- pgTAP tests for LM-92 (migrations 20261125000000 and 20261125000200): the key
-- RPCs, the account flag, commit_notebook's ciphertext kind, the ciphertext
-- card, brief and forget-entry writes, and their size caps.
-- Run: supabase test db
--
-- Every function under test is SECURITY DEFINER and runs as a signed-in user,
-- so each check that matters also runs as a second user. The "ciphertext" is
-- only an envelope of the right shape: no function here decrypts.
create extension if not exists pgtap;

begin;
select plan(135);

-- ── fixtures ───────────────────────────────────────────────────────────────
-- A becomes an encrypted account; B stays plaintext.
insert into auth.users (id) values
  ('11111111-1111-1111-1111-111111111111'),
  ('22222222-2222-2222-2222-222222222222');

insert into public.notebooks (id, user_id, title, started_at, revision) values
  ('a1111111-0000-0000-0000-000000000001', '11111111-1111-1111-1111-111111111111', 'N1', now(), 0),
  ('a1111111-0000-0000-0000-000000000002', '11111111-1111-1111-1111-111111111111', 'N2', now(), 0),
  ('b2222222-0000-0000-0000-000000000003', '22222222-2222-2222-2222-222222222222', 'NB', now(), 0);

-- B has plaintext graph rows already (the legacy state).
insert into public.entities (id, user_id, notebook_id, name, type, first_seen, last_seen) values
  ('e1', '22222222-2222-2222-2222-222222222222', 'b2222222-0000-0000-0000-000000000003', 'Maya', 'person', now(), now());

create function public._t_env(p_key uuid, p_n int) returns bytea language sql immutable as $$
  select substring(('\x01'::bytea || decode(replace(p_key::text, '-', ''), 'hex')
         || decode(repeat('cd', 12), 'hex')            -- nonce, bytes 17-28
         || decode(repeat('ab', greatest(p_n - 45, 0)), 'hex')      -- ciphertext (any length)
         || decode(repeat('ef', 16), 'hex')           -- GCM tag, last 16 bytes
         ) from 1 for p_n)
$$;
create function public._t_b64(p_key uuid, p_n int) returns text language sql immutable as $$
  select translate(encode(public._t_env(p_key, p_n), 'base64'), E'\n', '');
$$;
-- one ciphertext row of a putEncrypted change
create function public._t_row(p_id text, p_key uuid, p_n int) returns jsonb language sql immutable as $$
  select jsonb_build_object('id', p_id, 'keyId', p_key, 'payload', public._t_b64(p_key, p_n));
$$;
create function public._t_rev(p_nb uuid) returns bigint language sql stable security definer as $$
  select revision from public.notebooks where id = p_nb;
$$;
create function public._t_hashlen(p_req uuid) returns int language sql stable security definer as $$
  select length(request_hash) from public.notebook_commit_requests where request_id = p_req;
$$;
grant execute on function public._t_hashlen(uuid) to anon, authenticated;
-- a putEncrypted commit at the notebook's current revision
create function public._t_put(p_nb uuid, p_req uuid, p_change jsonb) returns jsonb language sql as $$
  select public.commit_notebook(p_nb, public._t_rev(p_nb), p_req, p_change || '{"kind": "putEncrypted"}'::jsonb);
$$;
grant execute on function public._t_env(uuid, int), public._t_b64(uuid, int), public._t_row(text, uuid, int),
  public._t_rev(uuid), public._t_put(uuid, uuid, jsonb) to anon, authenticated;

-- ── 1. anon can call none of it ────────────────────────────────────────────
set local role anon;
select throws_ok($$ select public.put_key_bundle('\x00', '{}', 1, '\x00') $$, '42501', null, 'anon cannot put a key bundle');
select throws_ok($$ select public.enable_account_encryption() $$, '42501', null, 'anon cannot enable encryption');
select throws_ok($$ select public.commit_notebook('a1111111-0000-0000-0000-000000000001', 0, gen_random_uuid(), '{}') $$,
  '42501', null, 'anon cannot commit');
select throws_ok($$ select public.put_forget_entry(gen_random_uuid(), gen_random_uuid(), '\x00') $$,
  '42501', null, 'anon cannot put a forget entry');
reset role;

-- ── 2. key bundle ──────────────────────────────────────────────────────────
set local role authenticated;
set local request.jwt.claim.sub = '11111111-1111-1111-1111-111111111111';

select throws_ok($$ select public.put_key_bundle('\x', '{}', 1, '\x00') $$, '22023', null, 'an empty wrapped master key is refused');
select throws_ok($$ select public.put_key_bundle(decode(repeat('ab', 1025), 'hex'), '{}', 1, '\x00') $$, '22023', null,
  'a wrapped master key over 1024 bytes is refused');
select throws_ok($$ select public.put_key_bundle('\x00', '[]', 1, '\x00') $$, '22023', null, 'kdf must be an object');
select throws_ok($$ select public.put_key_bundle('\x00', jsonb_build_object('x', repeat('a', 1100)), 1, '\x00') $$,
  '22023', null, 'kdf over 1024 bytes is refused');
select throws_ok($$ select public.put_key_bundle('\x00', '{}', 0, '\x00') $$, '22023', null, 'mk_version below 1 is refused');
select throws_ok($$ select public.put_key_bundle('\x00', '{}', 1, decode(repeat('ab', 257), 'hex')) $$, '22023', null,
  'a check value over 256 bytes is refused');

select throws_ok($$ select public.enable_account_encryption() $$, '55000', null,
  'an account cannot be flagged encrypted before it has a key bundle');

select is(public.put_key_bundle('\x0102', '{"alg": "argon2id", "m": 65536}', 2, '\x03'),
  '{"status": "saved", "mkVersion": 2}'::jsonb, 'a key bundle is saved');
select is(public.put_key_bundle('\x0102', '{"alg": "argon2id", "m": 65536}', 1, '\x03'),
  '{"status": "stale", "currentVersion": 2}'::jsonb, 'a stale phone cannot roll the master key version back');
select is(public.put_key_bundle('\x0aaa', '{"alg": "argon2id", "m": 65536}', 2, '\x03')->>'status', 'saved',
  'the same version can be re-sealed (a phrase change)');
select is((select encrypted_at from public.key_bundles), null, 'saving a bundle does not flag the account');

-- keys
select throws_ok($$ select public.put_wrapped_key(gen_random_uuid(), 'master', null, '\x00', 1) $$, '22023', null, 'an unknown purpose is refused');
select throws_ok($$ select public.put_wrapped_key(gen_random_uuid(), 'notebook', null, '\x00', 1) $$, '22023', null, 'a notebook key must name its notebook');
select throws_ok($$ select public.put_wrapped_key(gen_random_uuid(), 'suppression', 'a1111111-0000-0000-0000-000000000001', '\x00', 1) $$,
  '22023', null, 'only a notebook key names a notebook');
select throws_ok($$ select public.put_wrapped_key(gen_random_uuid(), 'user_data', null, '\x', 1) $$, '22023', null, 'an empty wrapped key is refused');

select is(public.put_wrapped_key('c1111111-0000-0000-0000-000000000001', 'notebook', 'a1111111-0000-0000-0000-000000000001', '\x01', 1),
  '{"status": "saved"}'::jsonb, 'a notebook key is registered');
select is(public.put_wrapped_key('c1111111-0000-0000-0000-000000000001', 'notebook', 'a1111111-0000-0000-0000-000000000001', '\x02', 2),
  '{"status": "saved"}'::jsonb, 'the same key can be re-sealed under a new master key');
select is(public.put_wrapped_key('c1111111-0000-0000-0000-000000000001', 'notebook', 'a1111111-0000-0000-0000-000000000002', '\x02', 2),
  '{"status": "rejected", "code": "keyIdTaken"}'::jsonb, 'a key''s notebook never changes');
select is(public.put_wrapped_key('c1111111-0000-0000-0000-000000000002', 'notebook', 'a1111111-0000-0000-0000-000000000002', '\x01', 1)->>'status', 'saved', 'N2 gets its own key');
select is(public.put_wrapped_key('c1111111-0000-0000-0000-000000000003', 'suppression', null, '\x01', 1)->>'status', 'saved', 'the suppression key is registered');
select is(public.put_wrapped_key('c1111111-0000-0000-0000-0000000000a4', 'user_data', null, '\x01', 1)->>'status', 'saved', 'the user-data key is registered');
select is(public.put_wrapped_key('c1111111-0000-0000-0000-000000000005', 'notebook', 'a1111111-0000-0000-0000-000000000001', '\x01', 1)->>'status', 'saved', 'a key to be retired is registered');
select is(public.retire_wrapped_key('c1111111-0000-0000-0000-000000000005'), '{"status": "retired"}'::jsonb, 'a key is retired');
select isnt((select retired_at from public.wrapped_keys where key_id = 'c1111111-0000-0000-0000-000000000005'), null, 'and it is marked retired');

-- B cannot touch A's keys or bundle
set local request.jwt.claim.sub = '22222222-2222-2222-2222-222222222222';
select is(public.put_wrapped_key('c1111111-0000-0000-0000-000000000001', 'notebook', 'a1111111-0000-0000-0000-000000000001', '\x09', 1),
  '{"status": "rejected", "code": "keyIdTaken"}'::jsonb, 'B cannot overwrite A''s key');
select is(public.retire_wrapped_key('c1111111-0000-0000-0000-000000000001'),
  '{"status": "rejected", "code": "notFound"}'::jsonb, 'B cannot retire A''s key');
select is(public.delete_wrapped_key('c1111111-0000-0000-0000-000000000001'),
  '{"status": "rejected", "code": "notFound"}'::jsonb, 'B cannot delete A''s key');
select is((select count(*)::int from public.key_bundles), 0, 'B cannot read A''s bundle');
select throws_ok($$ select public.enable_account_encryption() $$, '55000', null, 'B has no bundle, so B cannot be flagged encrypted');
select throws_ok($$ select public.mark_account_migrated() $$, '55000', null, 'an account that is not encrypted cannot be marked migrated');

-- B registers its own keys for later
select is(public.put_key_bundle('\x01', '{}', 1, '\x01')->>'status', 'saved', 'B has a bundle (not flagged)');
select is(public.put_wrapped_key('c2222222-0000-0000-0000-000000000001', 'notebook', 'b2222222-0000-0000-0000-000000000003', '\x01', 1)->>'status', 'saved', 'B registers a notebook key');
select is(public.put_wrapped_key('c2222222-0000-0000-0000-000000000003', 'suppression', null, '\x01', 1)->>'status', 'saved', 'B registers a suppression key');

-- ── 3. a plaintext account is unchanged ────────────────────────────────────
-- B is not flagged encrypted: the plaintext commit still works.
select is(
  (public.commit_notebook('b2222222-0000-0000-0000-000000000003', 0, gen_random_uuid(),
    jsonb_build_object('kind', 'applyTurn',
      'entry', jsonb_build_object('text', 'hello', 'entityIds', '[]'::jsonb, 'relationIds', '[]'::jsonb),
      'entities', '[]'::jsonb, 'relations', '[]'::jsonb)))->>'status',
  'committed', 'an applyTurn commit for a plaintext account still works');
select is((select enc_v from public.journal_entries where user_id = '22222222-2222-2222-2222-222222222222'), 0::smallint,
  'and stores plaintext, flagged enc_v = 0');

-- B converts a legacy entity in place with a ciphertext commit
select is(
  (public._t_put('b2222222-0000-0000-0000-000000000003', gen_random_uuid(),
    jsonb_build_object('entities', jsonb_build_array(public._t_row('e1', 'c2222222-0000-0000-0000-000000000001', 300)))))->>'status',
  'committed', 'a ciphertext commit converts a legacy plaintext entity (same id)');
select results_eq(
  $$ select enc_v, name, type from public.entities where id = 'e1' $$,
  $$ values (1::smallint, ''::text, ''::text) $$,
  'the row is now ciphertext and no longer carries the name');

-- B's account can be flagged and migrated only once no plaintext is left
select is(public.enable_account_encryption()->>'status', 'encrypted', 'B is flagged encrypted');
select is(public.enable_account_encryption()->>'status', 'encrypted', 'flagging twice is harmless');
select is(public.mark_account_migrated()->'remaining', '{"notebooks": 1, "journal_entries": 1}'::jsonb,
  'migration cannot be marked complete while plaintext remains (counts only are returned)');
select is(
  (public.commit_notebook('b2222222-0000-0000-0000-000000000003', public._t_rev('b2222222-0000-0000-0000-000000000003'), gen_random_uuid(),
    jsonb_build_object('kind', 'applyTurn', 'entry', jsonb_build_object('text', 'again'),
                       'entities', '[]'::jsonb, 'relations', '[]'::jsonb))),
  '{"status": "rejected", "code": "plaintextRefused"}'::jsonb,
  'once flagged, B''s plaintext applyTurn is refused');
reset role;
delete from public.journal_entries where user_id = '22222222-2222-2222-2222-222222222222';
update public.notebooks set title = '', enc_v = 1, key_id = 'c2222222-0000-0000-0000-000000000001',
       payload = public._t_env('c2222222-0000-0000-0000-000000000001', 300)
 where id = 'b2222222-0000-0000-0000-000000000003';
set local role authenticated;
set local request.jwt.claim.sub = '22222222-2222-2222-2222-222222222222';
select is(public.mark_account_migrated()->>'status', 'migrated', 'with no plaintext left, B is marked migrated');
select isnt((select migrated_at from public.key_bundles), null, 'and the flag is recorded');

-- ── 4. A: the encrypted account ────────────────────────────────────────────
set local request.jwt.claim.sub = '11111111-1111-1111-1111-111111111111';
select is(public.enable_account_encryption()->>'status', 'encrypted', 'A is flagged encrypted');
select isnt((select encrypted_at from public.key_bundles), null, 'the flag is recorded');

-- plaintext kinds are refused, as data, and change nothing
select is(
  public.commit_notebook('a1111111-0000-0000-0000-000000000001', 0, gen_random_uuid(),
    jsonb_build_object('kind', 'applyTurn', 'entry', jsonb_build_object('text', 'hello'),
                       'entities', '[]'::jsonb, 'relations', '[]'::jsonb)),
  '{"status": "rejected", "code": "plaintextRefused"}'::jsonb, 'a plaintext applyTurn is refused for an encrypted account');
select is(
  public.commit_notebook('a1111111-0000-0000-0000-000000000001', 0, gen_random_uuid(),
    jsonb_build_object('kind', 'answerFollowUp', 'followUpId', gen_random_uuid())),
  '{"status": "rejected", "code": "plaintextRefused"}'::jsonb, 'a plaintext answerFollowUp is refused');
select is(public._t_rev('a1111111-0000-0000-0000-000000000001'), 0::bigint, 'and the revision did not move');
select is((select count(*)::int from public.journal_entries where user_id = '11111111-1111-1111-1111-111111111111'), 0,
  'and nothing was stored');

-- the ciphertext commit
select is(
  public.commit_notebook('a1111111-0000-0000-0000-000000000001', 0, '11111111-aaaa-aaaa-aaaa-000000000001',
    jsonb_build_object('kind', 'putEncrypted',
      'entries', jsonb_build_array(public._t_row('d0000000-0000-0000-0000-000000000001', 'c1111111-0000-0000-0000-000000000001', 500)),
      'entities', jsonb_build_array(public._t_row('ent-1', 'c1111111-0000-0000-0000-000000000001', 400),
                                    public._t_row('ent-2', 'c1111111-0000-0000-0000-000000000001', 400)),
      'relations', jsonb_build_array(public._t_row('rel-1', 'c1111111-0000-0000-0000-000000000001', 300)),
      'followUps', jsonb_build_array(public._t_row('d0000000-0000-0000-0000-000000000002', 'c1111111-0000-0000-0000-000000000001', 300)),
      'askedQuestions', jsonb_build_array(public._t_row('d0000000-0000-0000-0000-000000000003', 'c1111111-0000-0000-0000-000000000001', 300)))),
  '{"kind": "putEncrypted", "status": "committed", "requestId": "11111111-aaaa-aaaa-aaaa-000000000001", "revision": 1}'::jsonb,
  'a ciphertext commit stores every kind of row and bumps the revision');
select results_eq(
  $$ select (select count(*) from public.journal_entries where enc_v = 1),
            (select count(*) from public.entities where enc_v = 1),
            (select count(*) from public.relations where enc_v = 1),
            (select count(*) from public.follow_ups where enc_v = 1),
            (select count(*) from public.asked_questions where enc_v = 1) $$,
  $$ values (1::bigint, 2::bigint, 1::bigint, 1::bigint, 1::bigint) $$,
  'every row is flagged ciphertext');
select is(
  (select count(*)::int from public.entities
    where name <> '' or type <> '' or description is not null or metadata <> '{}'::jsonb or questions is not null),
  0, 'no entity carries a readable field');
select is((select entity_count from public.notebooks where id = 'a1111111-0000-0000-0000-000000000001'), 2,
  'the notebook still counts its rows (the server can count them anyway)');

-- the idempotency ledger
select is(
  public.commit_notebook('a1111111-0000-0000-0000-000000000001', 0, '11111111-aaaa-aaaa-aaaa-000000000001',
    jsonb_build_object('kind', 'putEncrypted',
      'entries', jsonb_build_array(public._t_row('d0000000-0000-0000-0000-000000000001', 'c1111111-0000-0000-0000-000000000001', 500)),
      'entities', jsonb_build_array(public._t_row('ent-1', 'c1111111-0000-0000-0000-000000000001', 400),
                                    public._t_row('ent-2', 'c1111111-0000-0000-0000-000000000001', 400)),
      'relations', jsonb_build_array(public._t_row('rel-1', 'c1111111-0000-0000-0000-000000000001', 300)),
      'followUps', jsonb_build_array(public._t_row('d0000000-0000-0000-0000-000000000002', 'c1111111-0000-0000-0000-000000000001', 300)),
      'askedQuestions', jsonb_build_array(public._t_row('d0000000-0000-0000-0000-000000000003', 'c1111111-0000-0000-0000-000000000001', 300)))),
  '{"kind": "putEncrypted", "status": "committed", "requestId": "11111111-aaaa-aaaa-aaaa-000000000001", "revision": 1}'::jsonb,
  'an exact retry of the same ciphertext bytes returns the prior result');
select is(public._t_rev('a1111111-0000-0000-0000-000000000001'), 1::bigint, 'and does not commit twice');
select is(
  public.commit_notebook('a1111111-0000-0000-0000-000000000001', 0, '11111111-aaaa-aaaa-aaaa-000000000001',
    jsonb_build_object('kind', 'putEncrypted', 'entities', jsonb_build_array(public._t_row('ent-1', 'c1111111-0000-0000-0000-000000000001', 401)))),
  '{"status": "rejected", "code": "requestIdReused"}'::jsonb, 're-encrypted bytes under the same request id are refused');
select is(public._t_hashlen('11111111-aaaa-aaaa-aaaa-000000000001'), 64,
  'a ciphertext commit is ledgered under a SHA-256, not the plaintext md5');
select is(
  public.commit_notebook('a1111111-0000-0000-0000-000000000001', 0, gen_random_uuid(),
    jsonb_build_object('kind', 'putEncrypted', 'entities', jsonb_build_array(public._t_row('ent-3', 'c1111111-0000-0000-0000-000000000001', 300)))),
  '{"status": "conflict", "currentRevision": 1}'::jsonb, 'a stale expected revision conflicts');

-- size caps on ciphertext: just under and just over
select is(
  (public._t_put('a1111111-0000-0000-0000-000000000001', gen_random_uuid(),
    jsonb_build_object('entities', jsonb_build_array(public._t_row('cap-ent', 'c1111111-0000-0000-0000-000000000001', public._enc_cap('entity'))))))->>'status',
  'committed', 'an entity at its ciphertext cap is accepted');
select is(
  public._t_put('a1111111-0000-0000-0000-000000000001', gen_random_uuid(),
    jsonb_build_object('entities', jsonb_build_array(public._t_row('cap-ent', 'c1111111-0000-0000-0000-000000000001', public._enc_cap('entity') + 1)))),
  '{"status": "rejected", "code": "invalidChange"}'::jsonb, 'an entity one byte over its cap is refused');
select is(
  (public._t_put('a1111111-0000-0000-0000-000000000001', gen_random_uuid(),
    jsonb_build_object('entries', jsonb_build_array(public._t_row('d0000000-0000-0000-0000-000000000010', 'c1111111-0000-0000-0000-000000000001', public._enc_cap('entry'))))))->>'status',
  'committed', 'an entry at its cap is accepted');
select is(
  public._t_put('a1111111-0000-0000-0000-000000000001', gen_random_uuid(),
    jsonb_build_object('entries', jsonb_build_array(public._t_row('d0000000-0000-0000-0000-000000000011', 'c1111111-0000-0000-0000-000000000001', public._enc_cap('entry') + 1)))),
  '{"status": "rejected", "code": "invalidChange"}'::jsonb, 'an entry one byte over is refused');
select is(
  (public._t_put('a1111111-0000-0000-0000-000000000001', gen_random_uuid(),
    jsonb_build_object('relations', jsonb_build_array(public._t_row('cap-rel', 'c1111111-0000-0000-0000-000000000001', public._enc_cap('relation'))))))->>'status',
  'committed', 'a relation at its cap is accepted');
select is(
  public._t_put('a1111111-0000-0000-0000-000000000001', gen_random_uuid(),
    jsonb_build_object('relations', jsonb_build_array(public._t_row('cap-rel2', 'c1111111-0000-0000-0000-000000000001', public._enc_cap('relation') + 1)))),
  '{"status": "rejected", "code": "invalidChange"}'::jsonb, 'a relation one byte over is refused');
select is(
  (public._t_put('a1111111-0000-0000-0000-000000000001', gen_random_uuid(),
    jsonb_build_object('followUps', jsonb_build_array(public._t_row('d0000000-0000-0000-0000-000000000012', 'c1111111-0000-0000-0000-000000000001', public._enc_cap('follow_up'))),
                       'askedQuestions', jsonb_build_array(public._t_row('d0000000-0000-0000-0000-000000000013', 'c1111111-0000-0000-0000-000000000001', public._enc_cap('asked_question'))))))->>'status',
  'committed', 'a follow-up and an asked question at their caps are accepted');
select is(
  public._t_put('a1111111-0000-0000-0000-000000000001', gen_random_uuid(),
    jsonb_build_object('followUps', jsonb_build_array(public._t_row('d0000000-0000-0000-0000-000000000014', 'c1111111-0000-0000-0000-000000000001', public._enc_cap('follow_up') + 1)))),
  '{"status": "rejected", "code": "invalidChange"}'::jsonb, 'a follow-up one byte over is refused');
select is(
  public._t_put('a1111111-0000-0000-0000-000000000001', gen_random_uuid(),
    jsonb_build_object('askedQuestions', jsonb_build_array(public._t_row('d0000000-0000-0000-0000-000000000015', 'c1111111-0000-0000-0000-000000000001', public._enc_cap('asked_question') + 1)))),
  '{"status": "rejected", "code": "invalidChange"}'::jsonb, 'an asked question one byte over is refused');

-- the whole change: 262,144 bytes of ciphertext (the old change cap, on ciphertext)
select is(
  (public._t_put('a1111111-0000-0000-0000-000000000001', gen_random_uuid(),
    jsonb_build_object('entities', jsonb_build_array(
      public._t_row('t1', 'c1111111-0000-0000-0000-000000000001', public._enc_cap('entity')),
      public._t_row('t2', 'c1111111-0000-0000-0000-000000000001', public._enc_cap('entity')),
      public._t_row('t3', 'c1111111-0000-0000-0000-000000000001', public._enc_cap('entity')),
      public._t_row('t4', 'c1111111-0000-0000-0000-000000000001', 262144 - 3 * public._enc_cap('entity'))))))->>'status',
  'committed', 'a change of exactly 262,144 ciphertext bytes is accepted');
select is(
  public._t_put('a1111111-0000-0000-0000-000000000001', gen_random_uuid(),
    jsonb_build_object('entities', jsonb_build_array(
      public._t_row('u1', 'c1111111-0000-0000-0000-000000000001', public._enc_cap('entity')),
      public._t_row('u2', 'c1111111-0000-0000-0000-000000000001', public._enc_cap('entity')),
      public._t_row('u3', 'c1111111-0000-0000-0000-000000000001', public._enc_cap('entity')),
      public._t_row('u4', 'c1111111-0000-0000-0000-000000000001', 262145 - 3 * public._enc_cap('entity'))))),
  '{"status": "rejected", "code": "invalidChange"}'::jsonb, 'one byte more is refused');

-- row counts, ids, base64, keys
select is(
  public._t_put('a1111111-0000-0000-0000-000000000001', gen_random_uuid(),
    jsonb_build_object('entities', (select jsonb_agg(public._t_row('m' || g, 'c1111111-0000-0000-0000-000000000001', 100)) from generate_series(1, 51) g))),
  '{"status": "rejected", "code": "invalidChange"}'::jsonb, 'more than 50 rows in one list is refused (LM-46)');
select is(
  (public._t_put('a1111111-0000-0000-0000-000000000001', gen_random_uuid(),
    jsonb_build_object('entities', (select jsonb_agg(public._t_row('m' || g, 'c1111111-0000-0000-0000-000000000001', 100)) from generate_series(1, 50) g))))->>'status',
  'committed', '50 rows are accepted');
select is(
  public._t_put('a1111111-0000-0000-0000-000000000001', gen_random_uuid(),
    jsonb_build_object('entities', jsonb_build_array(jsonb_build_object('id', 'x', 'keyId', 'c1111111-0000-0000-0000-000000000001', 'payload', '***not base64***')))),
  '{"status": "rejected", "code": "invalidChange"}'::jsonb, 'a payload that is not base64 is refused');
select is(
  public._t_put('a1111111-0000-0000-0000-000000000001', gen_random_uuid(),
    jsonb_build_object('entities', jsonb_build_array(jsonb_build_object('id', 'x', 'keyId', 'c1111111-0000-0000-0000-000000000001',
      'payload', translate(encode(set_byte(public._t_env('c1111111-0000-0000-0000-000000000001', 300), 0, 9), 'base64'), E'\n', ''))))),
  '{"status": "rejected", "code": "invalidChange"}'::jsonb, 'an envelope with an unknown version is refused');
select is(
  public._t_put('a1111111-0000-0000-0000-000000000001', gen_random_uuid(),
    jsonb_build_object('entities', jsonb_build_array(jsonb_build_object('id', 'x', 'keyId', 'c1111111-0000-0000-0000-000000000001',
      'payload', public._t_b64('c1111111-0000-0000-0000-000000000002', 300))))),
  '{"status": "rejected", "code": "invalidChange"}'::jsonb, 'the key id in the envelope must match the key id sent');
select is(
  public._t_put('a1111111-0000-0000-0000-000000000001', gen_random_uuid(),
    jsonb_build_object('entities', jsonb_build_array(public._t_row('x', 'c1111111-0000-0000-0000-000000000002', 300)))),
  '{"status": "rejected", "code": "invalidChange"}'::jsonb, 'another notebook''s key is refused');
select is(
  public._t_put('a1111111-0000-0000-0000-000000000001', gen_random_uuid(),
    jsonb_build_object('entities', jsonb_build_array(public._t_row('x', 'c1111111-0000-0000-0000-000000000005', 300)))),
  '{"status": "rejected", "code": "invalidChange"}'::jsonb, 'a retired key is refused');
select is(
  public._t_put('a1111111-0000-0000-0000-000000000001', gen_random_uuid(),
    jsonb_build_object('entities', jsonb_build_array(public._t_row('x', 'c2222222-0000-0000-0000-000000000001', 300)))),
  '{"status": "rejected", "code": "invalidChange"}'::jsonb, 'another user''s key is refused');
select is(
  public._t_put('a1111111-0000-0000-0000-000000000001', gen_random_uuid(),
    jsonb_build_object('entries', jsonb_build_array(public._t_row('not-a-uuid', 'c1111111-0000-0000-0000-000000000001', 300)))),
  '{"status": "rejected", "code": "invalidChange"}'::jsonb, 'an entry id that is not a uuid is refused');

-- an entry id already used by another notebook is refused, never silently skipped
select is(
  (public._t_put('a1111111-0000-0000-0000-000000000002', gen_random_uuid(),
    jsonb_build_object('entries', jsonb_build_array(public._t_row('d0000000-0000-0000-0000-0000000000f1', 'c1111111-0000-0000-0000-000000000002', 300)))))->>'status',
  'committed', 'N2 stores an entry under its own key');
select is(
  public._t_put('a1111111-0000-0000-0000-000000000001', gen_random_uuid(),
    jsonb_build_object('entries', jsonb_build_array(public._t_row('d0000000-0000-0000-0000-0000000000f1', 'c1111111-0000-0000-0000-000000000001', 300)))),
  '{"status": "rejected", "code": "invalidChange"}'::jsonb, 'a row id that belongs to another notebook is refused');

-- deletes, and the unchanged kinds
select is(
  (public._t_put('a1111111-0000-0000-0000-000000000001', gen_random_uuid(),
    jsonb_build_object('deleteEntityIds', jsonb_build_array('ent-1', 'ent-2'), 'deleteRelationIds', jsonb_build_array('rel-1'),
                       'deleteFollowUpIds', jsonb_build_array('d0000000-0000-0000-0000-000000000002'),
                       'deleteAskedQuestionIds', jsonb_build_array('d0000000-0000-0000-0000-000000000003'))))->>'status',
  'committed', 'a change can delete rows by id');
select is((select count(*)::int from public.entities where id in ('ent-1', 'ent-2')), 0, 'the named entities are gone');
select is((select count(*)::int from public.relations where id = 'rel-1'), 0, 'the named relation is gone');
select is((select count(*)::int from public.follow_ups where id = 'd0000000-0000-0000-0000-000000000002'), 0, 'the named follow-up is gone');
select is(
  public.commit_notebook('a1111111-0000-0000-0000-000000000001', public._t_rev('a1111111-0000-0000-0000-000000000001'), gen_random_uuid(),
    '{"kind": "nope"}'),
  '{"status": "rejected", "code": "invalidChange"}'::jsonb, 'an unknown kind is still invalidChange');
select is(
  public.commit_notebook('a1111111-0000-0000-0000-000000000001', public._t_rev('a1111111-0000-0000-0000-000000000001'), gen_random_uuid(),
    '[]'),
  '{"status": "rejected", "code": "invalidChange"}'::jsonb, 'a change that is not an object is still invalidChange');
set local request.jwt.claim.sub = '22222222-2222-2222-2222-222222222222';
select is(
  public.commit_notebook('a1111111-0000-0000-0000-000000000001', 0, gen_random_uuid(),
    jsonb_build_object('kind', 'putEncrypted', 'entities', jsonb_build_array(public._t_row('x', 'c2222222-0000-0000-0000-000000000001', 300)))),
  '{"status": "rejected", "code": "notFound"}'::jsonb, 'B cannot commit to A''s notebook');
set local request.jwt.claim.sub = '11111111-1111-1111-1111-111111111111';

-- ── 5. the ciphertext card ─────────────────────────────────────────────────
select is(public._t_rev('a1111111-0000-0000-0000-000000000002'), 1::bigint, 'N2 is at revision 1 (one ciphertext commit)');
select throws_ok($$ select public.save_session_card_enc('a1111111-0000-0000-0000-000000000002', 1,
    'c1111111-0000-0000-0000-000000000002', public._t_env('c1111111-0000-0000-0000-000000000002', 44), false) $$,
  '22023', null, 'an envelope under 45 bytes is refused');
select throws_ok(format($$ select public.save_session_card_enc('a1111111-0000-0000-0000-000000000002', 1,
    'c1111111-0000-0000-0000-000000000002', %L, false) $$, public._t_env('c1111111-0000-0000-0000-000000000002', public._enc_cap('card') + 1)),
  '22023', null, 'a card one byte over its cap is refused');
select throws_ok(format($$ select public.save_session_card_enc('a1111111-0000-0000-0000-000000000002', 1,
    'c1111111-0000-0000-0000-000000000001', %L, false) $$, public._t_env('c1111111-0000-0000-0000-000000000002', 300)),
  '22023', null, 'the key id in the envelope must match the key id sent');
select is(public.save_session_card_enc('a1111111-0000-0000-0000-000000000002', 1,
    'c1111111-0000-0000-0000-000000000001', public._t_env('c1111111-0000-0000-0000-000000000001', 300), false),
  '{"status": "rejected", "code": "unknownKey"}'::jsonb, 'another notebook''s key is refused');
select is(public.save_session_card_enc('a1111111-0000-0000-0000-000000000002', 0,
    'c1111111-0000-0000-0000-000000000002', public._t_env('c1111111-0000-0000-0000-000000000002', 300), false),
  '{"status": "stale", "currentRevision": 1}'::jsonb, 'a card for an old revision is stale');
select is(public.save_session_card_enc('a1111111-0000-0000-0000-000000000002', 1,
    'c1111111-0000-0000-0000-000000000002', public._t_env('c1111111-0000-0000-0000-000000000002', public._enc_cap('card')), true),
  '{"status": "saved", "stored": true, "sourceRevision": 1}'::jsonb, 'a draft card at its cap is saved');
select results_eq($$ select enc_v, card, is_draft, conversation_mode from public.session_cards where notebook_id = 'a1111111-0000-0000-0000-000000000002' $$,
  $$ values (1::smallint, '{}'::jsonb, true, 'just_talk'::text) $$, 'stored as ciphertext, with no readable card');
select is(public.save_session_card_enc('a1111111-0000-0000-0000-000000000002', 1,
    'c1111111-0000-0000-0000-000000000002', public._t_env('c1111111-0000-0000-0000-000000000002', 300), false),
  '{"status": "saved", "stored": true, "sourceRevision": 1}'::jsonb, 'the final card replaces the draft');
select is(public.save_session_card_enc('a1111111-0000-0000-0000-000000000002', 1,
    'c1111111-0000-0000-0000-000000000002', public._t_env('c1111111-0000-0000-0000-000000000002', 300), false)->>'stored', 'false',
  'the same bytes again: nothing changes (idempotent)');
select is(public.save_session_card_enc('a1111111-0000-0000-0000-000000000002', 1,
    'c1111111-0000-0000-0000-000000000002', public._t_env('c1111111-0000-0000-0000-000000000002', 301), false),
  '{"status": "rejected", "code": "keyReused"}'::jsonb, 'different bytes for the same revision are refused');
select is(public.save_session_card_enc('a1111111-0000-0000-0000-0000000000ff', 1,
    'c1111111-0000-0000-0000-000000000002', public._t_env('c1111111-0000-0000-0000-000000000002', 300), false),
  '{"status": "rejected", "code": "notFound"}'::jsonb, 'an unknown notebook is not found');
select throws_ok($$ select public.save_session_card('a1111111-0000-0000-0000-000000000001', public._t_rev('a1111111-0000-0000-0000-000000000001'),
    jsonb_build_object('version', 1, 'notebookId', 'a1111111-0000-0000-0000-000000000001',
                       'sourceRevision', public._t_rev('a1111111-0000-0000-0000-000000000001'),
                       'conversationMode', 'just_talk', 'notes', jsonb_build_array('x')), 'T', 'S') $$,
  '23514', null, 'the plaintext save_session_card is refused for an encrypted account');
set local request.jwt.claim.sub = '22222222-2222-2222-2222-222222222222';
select is(public.save_session_card_enc('a1111111-0000-0000-0000-000000000002', 1,
    'c2222222-0000-0000-0000-000000000001', public._t_env('c2222222-0000-0000-0000-000000000001', 300), false),
  '{"status": "rejected", "code": "notFound"}'::jsonb, 'B cannot save a card on A''s notebook');
set local request.jwt.claim.sub = '11111111-1111-1111-1111-111111111111';

-- ── 6. the ciphertext brief ────────────────────────────────────────────────
select throws_ok(format($$ select public.save_session_brief_enc('a1111111-0000-0000-0000-000000000001', 1,
    'c1111111-0000-0000-0000-0000000000a4', %L, null, 24000) $$,
    public._t_env('c1111111-0000-0000-0000-0000000000a4', public._enc_cap('brief') + 1)),
  '22023', null, 'a brief one byte over its cap is refused');
select throws_ok(format($$ select public.save_session_brief_enc('a1111111-0000-0000-0000-000000000001', 1,
    'c1111111-0000-0000-0000-0000000000a4', %L, %L, 24000) $$,
    public._t_env('c1111111-0000-0000-0000-0000000000a4', 300),
    public._t_env('c1111111-0000-0000-0000-0000000000a4', public._enc_cap('brief_audio') + 1)),
  '22023', null, 'sealed audio one byte over its cap is refused');
select throws_ok(format($$ select public.save_session_brief_enc('a1111111-0000-0000-0000-000000000001', 1,
    'c1111111-0000-0000-0000-0000000000a4', %L, %L, 24000) $$,
    public._t_env('c1111111-0000-0000-0000-0000000000a4', 300),
    public._t_env('c1111111-0000-0000-0000-000000000001', 300)),
  '22023', null, 'audio sealed under a different key is refused');
select throws_ok(format($$ select public.save_session_brief_enc('a1111111-0000-0000-0000-000000000001', 1,
    'c1111111-0000-0000-0000-0000000000a4', %L, null, 0) $$, public._t_env('c1111111-0000-0000-0000-0000000000a4', 300)),
  '22023', null, 'a sample rate of 0 is refused');
select is(public.save_session_brief_enc('a1111111-0000-0000-0000-000000000001', 1,
    'c1111111-0000-0000-0000-000000000001', public._t_env('c1111111-0000-0000-0000-000000000001', 300), null, 24000),
  '{"status": "rejected", "code": "unknownKey"}'::jsonb, 'a notebook key does not seal a brief (it needs the user-data key)');
select is(public.save_session_brief_enc('a1111111-0000-0000-0000-000000000001', 1,
    'c1111111-0000-0000-0000-0000000000a4', public._t_env('c1111111-0000-0000-0000-0000000000a4', public._enc_cap('brief')),
    public._t_env('c1111111-0000-0000-0000-0000000000a4', public._enc_cap('brief_audio')), 24000),
  '{"status": "saved"}'::jsonb, 'a brief and audio at their caps are saved');
select results_eq($$ select enc_v, brief, sample_rate from public.session_briefs where user_id = '11111111-1111-1111-1111-111111111111' $$,
  $$ values (1::smallint, '{}'::jsonb, 24000) $$, 'stored as ciphertext, with no readable brief');
select is(public.save_session_brief_enc('a1111111-0000-0000-0000-000000000001', 1,
    'c1111111-0000-0000-0000-0000000000a4', public._t_env('c1111111-0000-0000-0000-0000000000a4', public._enc_cap('brief')),
    null, 24000),
  '{"status": "unchanged"}'::jsonb, 'the same brief again is unchanged');
select is(public.save_session_brief_enc('a1111111-0000-0000-0000-000000000001', 1,
    'c1111111-0000-0000-0000-0000000000a4', public._t_env('c1111111-0000-0000-0000-0000000000a4', 300), null, 24000),
  '{"status": "rejected", "code": "keyReused"}'::jsonb, 'a different brief for the same revision is refused');
select is(public.save_session_brief_enc('a1111111-0000-0000-0000-000000000001', public._t_rev('a1111111-0000-0000-0000-000000000001'),
    'c1111111-0000-0000-0000-0000000000a4', public._t_env('c1111111-0000-0000-0000-0000000000a4', 300), null, 24000),
  '{"status": "saved"}'::jsonb, 'a newer revision, without audio, replaces it');
select throws_ok($$ select public.save_session_brief('a1111111-0000-0000-0000-000000000001', 99,
    '{"openingLine": "Hi", "openingThread": "", "focus": []}'::jsonb, '', 24000) $$,
  '23514', null, 'the plaintext save_session_brief is refused for an encrypted account');

-- ── 7. encrypted forget entries ────────────────────────────────────────────
select is((select forgotten_count from public.forgotten_marker()), 0::bigint, 'no forgets yet');
select throws_ok(format($$ select public.put_forget_entry(gen_random_uuid(), 'c1111111-0000-0000-0000-000000000003', %L) $$,
    public._t_env('c1111111-0000-0000-0000-000000000003', public._enc_cap('forget_entry') + 1)),
  '22023', null, 'a forget entry one byte over its cap is refused');
select is(public.put_forget_entry('f1111111-0000-0000-0000-000000000001', 'c1111111-0000-0000-0000-000000000001',
    public._t_env('c1111111-0000-0000-0000-000000000001', 300)),
  '{"status": "rejected", "code": "unknownKey"}'::jsonb, 'a notebook key does not seal a forget entry');
select is(public.put_forget_entry('f1111111-0000-0000-0000-000000000001', 'c1111111-0000-0000-0000-000000000003',
    public._t_env('c1111111-0000-0000-0000-000000000003', public._enc_cap('forget_entry'))),
  '{"status": "saved"}'::jsonb, 'a forget entry at its cap is saved');
select is((select forgotten_count from public.forgotten_marker()), 1::bigint, 'the marker counts it');
select is(public.put_forget_entry('f1111111-0000-0000-0000-000000000001', 'c1111111-0000-0000-0000-000000000003',
    public._t_env('c1111111-0000-0000-0000-000000000003', 400))->>'status', 'saved', 're-sealing the same entry is idempotent');
select is((select forgotten_count from public.forgotten_marker()), 1::bigint, 'and does not count twice');
select is(public.put_forget_entry('f1111111-0000-0000-0000-000000000002', 'c1111111-0000-0000-0000-000000000003',
    public._t_env('c1111111-0000-0000-0000-000000000003', 300))->>'status', 'saved', 'a second name');
select is((select forgotten_count from public.forgotten_marker()), 2::bigint, 'the marker counts two');
select is((select count(*)::int from public.forget_entries where user_id = '11111111-1111-1111-1111-111111111111'
            and payload = public._t_env('c1111111-0000-0000-0000-000000000003', 400)), 1,
  'the server holds only the envelope (no name, slug or hash column exists to hold one)');
set local request.jwt.claim.sub = '22222222-2222-2222-2222-222222222222';
select is(public.put_forget_entry('f1111111-0000-0000-0000-000000000001', 'c2222222-0000-0000-0000-000000000003',
    public._t_env('c2222222-0000-0000-0000-000000000003', 300)),
  '{"status": "rejected", "code": "idTaken"}'::jsonb, 'B cannot overwrite A''s entry');
select is((select forgotten_count from public.forgotten_marker()), 0::bigint, 'and B''s marker does not count A''s entries');
reset role;
insert into public.entity_suppressions (user_id, entity_hash, kind)
  values ('22222222-2222-2222-2222-222222222222', 'oldhash', 'forgotten');
set local role authenticated;
set local request.jwt.claim.sub = '22222222-2222-2222-2222-222222222222';
select is((select forgotten_count from public.forgotten_marker()), 1::bigint, 'the old keyed hashes still count in the marker');
set local request.jwt.claim.sub = '11111111-1111-1111-1111-111111111111';

-- ── 8. deleting a key, and the migration flag ──────────────────────────────
select is(public.delete_wrapped_key('c1111111-0000-0000-0000-000000000001'),
  '{"status": "rejected", "code": "keyInUse"}'::jsonb, 'a key that rows still name cannot be deleted');
select is(public.delete_wrapped_key('c1111111-0000-0000-0000-000000000005'),
  '{"status": "deleted"}'::jsonb, 'a rotated-out key nothing names is deleted');
select is(public.mark_account_migrated()->'remaining', '{"notebooks": 2}'::jsonb,
  'A still has two plaintext notebook rows, so migration is not complete');
update public.notebooks set title = '', enc_v = 1, key_id = 'c1111111-0000-0000-0000-000000000001',
       payload = public._t_env('c1111111-0000-0000-0000-000000000001', 300)
 where id = 'a1111111-0000-0000-0000-000000000001';
update public.notebooks set title = '', enc_v = 1, key_id = 'c1111111-0000-0000-0000-000000000002',
       payload = public._t_env('c1111111-0000-0000-0000-000000000002', 300)
 where id = 'a1111111-0000-0000-0000-000000000002';
select is(public.mark_account_migrated()->>'status', 'migrated', 'with no plaintext left, A is marked migrated');
select throws_ok($$ insert into public.notebooks (id, user_id, title, started_at)
    values (gen_random_uuid(), '11111111-1111-1111-1111-111111111111', 'late plaintext', now()) $$,
  '23514', null, 'and a late plaintext notebook is still refused');
select is(
  (public._t_put('a1111111-0000-0000-0000-000000000001', gen_random_uuid(),
    jsonb_build_object('entities', jsonb_build_array(public._t_row('after', 'c1111111-0000-0000-0000-000000000001', 300)))))->>'status',
  'committed', 'ciphertext commits keep working after migration');
reset role;

select * from finish();
rollback;
