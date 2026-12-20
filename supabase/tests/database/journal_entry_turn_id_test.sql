-- pgTAP: a committed entry keeps the turn id it came from, and deleting it
-- queues a Mem0 erasure for that turn (20261214000000_journal_entry_turn_id.sql).
-- Run: supabase test db
create extension if not exists pgtap;

begin;
select plan(6);

insert into auth.users (id) values ('11111111-1111-1111-1111-111111111111');
insert into public.notebooks (id, user_id, title, started_at)
values ('33333333-3333-3333-3333-333333333333', '11111111-1111-1111-1111-111111111111', 'Test NB', now());

set local request.jwt.claim.sub = '11111111-1111-1111-1111-111111111111';

create temp table out (name text primary key, result jsonb);

insert into out select 'with', public.commit_notebook(
  '33333333-3333-3333-3333-333333333333'::uuid, 0::bigint, 'aaaaaaaa-0000-0000-0000-000000000001'::uuid,
  '{"kind": "applyTurn",
    "entry": {"text": "Atlas ships Friday.", "entityIds": [], "relationIds": [], "turnId": "turn-abc"},
    "entities": [], "relations": []}'::jsonb);
insert into out select 'without', public.commit_notebook(
  '33333333-3333-3333-3333-333333333333'::uuid, 1::bigint, 'aaaaaaaa-0000-0000-0000-000000000002'::uuid,
  '{"kind": "applyTurn",
    "entry": {"text": "An older app sends no turn id.", "entityIds": [], "relationIds": []},
    "entities": [], "relations": []}'::jsonb);

select is((select turn_id from public.journal_entries where text = 'Atlas ships Friday.'), 'turn-abc',
  'the commit stores the entry''s turn id');
select is((select turn_id from public.journal_entries where text = 'An older app sends no turn id.'), null,
  'an entry committed without a turn id has none');

select is((select count(*)::int from public.commit_notebook(
  '33333333-3333-3333-3333-333333333333'::uuid, 2::bigint, 'aaaaaaaa-0000-0000-0000-000000000003'::uuid,
  jsonb_build_object('kind', 'applyTurn', 'entities', '[]'::jsonb, 'relations', '[]'::jsonb,
    'entry', jsonb_build_object('text', 'Too long.', 'entityIds', '[]'::jsonb, 'relationIds', '[]'::jsonb,
                                'turnId', repeat('x', 129)))) r
  where r::text like '%rejected%' or r::text like '%invalid%' or r::text like '%Failed%'), 1,
  'a turn id over 128 characters is refused');
select is((select count(*)::int from public.journal_entries where text = 'Too long.'), 0,
  'the refused turn leaves no entry');

delete from public.journal_entries where text = 'Atlas ships Friday.';
delete from public.journal_entries where text = 'An older app sends no turn id.';

select is((select count(*)::int from public.mem0_erasures where kind = 'entry' and target = 'turn-abc'), 1,
  'deleting the entry queues an erasure for its turn');
select is((select count(*)::int from public.mem0_erasures e
            where kind = 'entry' and target <> 'turn-abc'), 1,
  'an entry without a turn id still queues one erasure (its own id)');

select * from finish();
rollback;
