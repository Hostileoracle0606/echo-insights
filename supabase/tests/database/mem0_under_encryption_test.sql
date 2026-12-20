-- pgTAP tests for 20261219100000_mem0_under_encryption (Mem0 under MVP
-- conversation encryption):
--   * a sealed turn's entry keeps its turn id, so deleting it queues an
--     erasure Mem0 can match; a bad turn id is refused;
--   * the sealed path's placeholder entry queues no erasure;
--   * deleting the sealed entry queues one, for its turn;
--   * forget_entity on an encrypted account queues the 'person' erasure and
--     the rebuild, and a repeated forget (the unfinished-Forget re-run) queues
--     it again once the first has been claimed;
--   * mem0_recall_blocked is true while a person/user erasure is open, for the
--     caller only, and false once it is done.
-- Run: supabase test db
create extension if not exists pgtap;

begin;
select plan(15);

insert into auth.users (id) values
  ('11111111-1111-1111-1111-111111111111'), ('22222222-2222-2222-2222-222222222222');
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
grant execute on function public._t_b64(uuid, int) to authenticated;

set local role authenticated;
set local request.jwt.claim.sub = '11111111-1111-1111-1111-111111111111';

select is(
  public.commit_notebook('a1111111-0000-0000-0000-000000000001', 0, gen_random_uuid(),
    jsonb_build_object(
      'kind', 'applyTurnSealed',
      'entry', jsonb_build_object('id', 'd1111111-0000-0000-0000-000000000001',
        'keyId', 'c1111111-0000-0000-0000-000000000001',
        'payload', public._t_b64('c1111111-0000-0000-0000-000000000001', 300),
        'turnId', 'turn-sealed-1',
        'entityIds', jsonb_build_array('dana-whitfield')),
      'entities', jsonb_build_array(
        jsonb_build_object('id', 'dana-whitfield', 'name', 'Dana Whitfield', 'type', 'person',
          'mentions', 1, 'firstSeen', now(), 'lastSeen', now())),
      'relations', '[]'::jsonb))->>'status',
  'committed', 'a sealed turn with a turn id commits');

reset role;
select is((select turn_id from public.journal_entries where id = 'd1111111-0000-0000-0000-000000000001'),
  'turn-sealed-1', 'the sealed entry keeps its turn id');
select is((select enc_v from public.journal_entries where id = 'd1111111-0000-0000-0000-000000000001'),
  1::smallint, 'and is still ciphertext');
select is((select count(*)::int from public.mem0_erasures where kind = 'entry'), 0,
  'the placeholder entry the sealed path deletes queues no erasure');
select is(current_setting('lumen.sealed_commit', true), 'off', 'the sealed-commit marker is off after the commit');

set local role authenticated;
set local request.jwt.claim.sub = '11111111-1111-1111-1111-111111111111';
select is(
  public.commit_notebook('a1111111-0000-0000-0000-000000000001',
    (select revision from public.notebooks where id = 'a1111111-0000-0000-0000-000000000001'), gen_random_uuid(),
    jsonb_build_object('kind', 'applyTurnSealed',
      'entry', jsonb_build_object('id', gen_random_uuid(), 'keyId', 'c1111111-0000-0000-0000-000000000001',
        'payload', public._t_b64('c1111111-0000-0000-0000-000000000001', 300),
        'turnId', repeat('x', 129)),
      'entities', '[]'::jsonb, 'relations', '[]'::jsonb)),
  '{"status": "rejected", "code": "invalidChange"}'::jsonb, 'a turn id over 128 characters is refused');

reset role;
delete from public.journal_entries where id = 'd1111111-0000-0000-0000-000000000001';
select results_eq(
  $$ select kind, target from public.mem0_erasures where kind = 'entry' $$,
  $$ values ('entry'::text, 'turn-sealed-1'::text) $$,
  'deleting the sealed entry queues an erasure for its turn');

-- ── forget under encryption ─────────────────────────────────────────────────
update public.mem0_erasures set done_at = now();  -- the entry erasure has drained
set local role authenticated;
set local request.jwt.claim.sub = '11111111-1111-1111-1111-111111111111';
select is(public.mem0_recall_blocked(), false, 'nothing open: Mem0 recall is allowed');
select lives_ok($$ select public.forget_entity('dana-whitfield') $$, 'forget_entity runs for an encrypted account');
reset role;
select is((select count(*)::int from public.mem0_erasures where kind = 'person' and done_at is null), 1,
  'the forget queues one person erasure');
select is((select completed_at is null from public.mem0_rebuild_requests
              where user_id = '11111111-1111-1111-1111-111111111111'), true, 'and flags the rebuild');

set local role authenticated;
set local request.jwt.claim.sub = '11111111-1111-1111-1111-111111111111';
select is(public.mem0_recall_blocked(), true, 'Mem0 recall is off while the erasure is open');
set local request.jwt.claim.sub = '22222222-2222-2222-2222-222222222222';
select is(public.mem0_recall_blocked(), false, 'only for that user');

-- The Lambda claims the row; the phone's unfinished-Forget marker re-runs the forget.
reset role;
update public.mem0_erasures set claimed_at = now() where kind = 'person';
set local role authenticated;
set local request.jwt.claim.sub = '11111111-1111-1111-1111-111111111111';
select public.forget_entity('dana-whitfield');
reset role;
select is((select count(*)::int from public.mem0_erasures where kind = 'person'), 2,
  'a repeated forget queues the erasure again (a turn may have reached Mem0 in between)');

update public.mem0_erasures set done_at = now();
set local role authenticated;
set local request.jwt.claim.sub = '11111111-1111-1111-1111-111111111111';
select is(public.mem0_recall_blocked(), false, 'Mem0 recall is back once the erasure is done');
reset role;

select * from finish();
rollback;
