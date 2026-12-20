-- pgTAP tests for 20261213100000_increment_key_match.sql: an increment whose own key has no total
-- joins the user's one close total key (same last attribute word, compatible unit, close entity).
-- Run: supabase test db.
create extension if not exists pgtap;

begin;
select plan(11);

insert into auth.users (id) values ('11111111-1111-1111-1111-111111111111');
insert into public.notebooks (id, user_id, title, started_at) values
  ('33333333-3333-3333-3333-333333333333', '11111111-1111-1111-1111-111111111111', 'A', now());
insert into public.entities (id, user_id, notebook_id, name, type, first_seen, last_seen) values
  ('pre-1920-american-coins', '11111111-1111-1111-1111-111111111111', '33333333-3333-3333-3333-333333333333', 'pre-1920 American coins', 'concept', now(), now()),
  ('pre-1920-american-coin-collection', '11111111-1111-1111-1111-111111111111', '33333333-3333-3333-3333-333333333333', 'pre-1920 American coin collection', 'concept', now(), now()),
  -- ambiguity: two close totals
  ('stamps-album-a', '11111111-1111-1111-1111-111111111111', '33333333-3333-3333-3333-333333333333', 'stamps album a', 'concept', now(), now()),
  ('stamps-album-b', '11111111-1111-1111-1111-111111111111', '33333333-3333-3333-3333-333333333333', 'stamps album b', 'concept', now(), now()),
  ('stamps', '11111111-1111-1111-1111-111111111111', '33333333-3333-3333-3333-333333333333', 'stamps', 'concept', now(), now()),
  -- units
  ('wine-cellar', '11111111-1111-1111-1111-111111111111', '33333333-3333-3333-3333-333333333333', 'wine cellar', 'concept', now(), now()),
  ('wine-cellar-stock', '11111111-1111-1111-1111-111111111111', '33333333-3333-3333-3333-333333333333', 'wine cellar stock', 'concept', now(), now()),
  -- exact key
  ('books', '11111111-1111-1111-1111-111111111111', '33333333-3333-3333-3333-333333333333', 'books', 'concept', now(), now()),
  ('book-shelf', '11111111-1111-1111-1111-111111111111', '33333333-3333-3333-3333-333333333333', 'book shelf', 'concept', now(), now()),
  ('cats', '11111111-1111-1111-1111-111111111111', '33333333-3333-3333-3333-333333333333', 'cats', 'concept', now(), now());
insert into public.journal_entries (id, user_id, notebook_id, text, entity_ids, created_at)
select ('e0000000-0000-0000-0000-0000000000' || lpad(n::text, 2, '0'))::uuid,
       '11111111-1111-1111-1111-111111111111', '33333333-3333-3333-3333-333333333333',
       'entry ' || n, array[]::text[], '2023-05-01T10:00:00Z'::timestamptz + (n || ' days')::interval
  from generate_series(1, 20) n;

create temp table out (name text primary key, result jsonb);
grant all on out to public;

set local role authenticated;
set local request.jwt.claim.sub = '11111111-1111-1111-1111-111111111111';

create function pg_temp.cur(p_entity text, p_attr text) returns numeric language sql as $$
  select (f ->> 'valueNum')::numeric from jsonb_array_elements(public.get_current_facts(array[p_entity])) f
   where f ->> 'attribute' = p_attr limit 1 $$;
create function pg_temp.rec(p_entry int, p_facts text) returns jsonb language sql as $$
  select public.record_memory_facts('33333333-3333-3333-3333-333333333333',
    ('e0000000-0000-0000-0000-0000000000' || lpad(p_entry::text, 2, '0'))::uuid, p_facts::jsonb) $$;

-- The coins case: total on one key, "+1 coin" on a drifted key.
select pg_temp.rec(1, '[{"entityId":"pre-1920-american-coins","attribute":"count","valueNum":37,"status":"confirmed"}]');
insert into out select 'coins', pg_temp.rec(2,
  '[{"entityId":"pre-1920-american-coin-collection","attribute":"coin count","valueNum":1,"status":"confirmed","change":"increment"}]');
select is((select result -> 'recorded' -> 0 ->> 'entityId' from out where name = 'coins'),
  'pre-1920-american-coins', 'the increment is stored on the total''s entity');
select is((select result -> 'recorded' -> 0 ->> 'joinedFrom' from out where name = 'coins'),
  'pre-1920-american-coin-collection / coin count', 'the original key is reported');
select is(pg_temp.cur('pre-1920-american-coins', 'count'), 38::numeric, 'the coins case answers 38');
select is((select joined_from from public.memory_facts where change = 'increment' and entity_id = 'pre-1920-american-coins'),
  'pre-1920-american-coin-collection / coin count', 'the original key is kept on the row');
-- A retry of the same entry adds nothing.
insert into out select 'coins-retry', pg_temp.rec(2,
  '[{"entityId":"pre-1920-american-coin-collection","attribute":"coin count","valueNum":1,"status":"confirmed","change":"increment"}]');
select is(pg_temp.cur('pre-1920-american-coins', 'count'), 38::numeric, 'a retry does not count twice');

-- Ambiguous: two close totals, so the increment stays on its own key.
select pg_temp.rec(3, '[{"entityId":"stamps-album-a","attribute":"count","valueNum":10,"status":"confirmed"},
                        {"entityId":"stamps-album-b","attribute":"count","valueNum":20,"status":"confirmed"}]');
insert into out select 'amb', pg_temp.rec(4,
  '[{"entityId":"stamps","attribute":"stamp count","valueNum":1,"status":"confirmed","change":"increment"}]');
select is((select result -> 'recorded' -> 0 ->> 'entityId' from out where name = 'amb'), 'stamps',
  'ambiguous candidates: the increment is not joined');
select is(pg_temp.cur('stamps-album-a', 'count'), 10::numeric, 'neither total moved');

-- Different units never join.
select pg_temp.rec(5, '[{"entityId":"wine-cellar","attribute":"count","valueNum":40,"unit":"bottles","status":"confirmed"}]');
insert into out select 'unit', pg_temp.rec(6,
  '[{"entityId":"wine-cellar-stock","attribute":"bottle count","valueNum":2,"unit":"kg","status":"confirmed","change":"increment"}]');
select is((select result -> 'recorded' -> 0 ->> 'entityId' from out where name = 'unit'), 'wine-cellar-stock',
  'a different unit is not joined');
select is(pg_temp.cur('wine-cellar', 'count'), 40::numeric, 'the total in another unit is unchanged');

-- An exact-key total wins over a close key.
select pg_temp.rec(7, '[{"entityId":"books","attribute":"count","valueNum":5,"status":"confirmed"},
                        {"entityId":"book-shelf","attribute":"count","valueNum":3,"status":"confirmed"}]');
insert into out select 'exact', pg_temp.rec(8,
  '[{"entityId":"books","attribute":"count","valueNum":1,"status":"confirmed","change":"increment"}]');
select is(pg_temp.cur('books', 'count'), 6::numeric, 'an exact-key total takes the increment');

-- No total anywhere: unchanged behaviour (stored as a change on its own key).
insert into out select 'none', pg_temp.rec(9,
  '[{"entityId":"cats","attribute":"count","valueNum":1,"status":"confirmed","change":"increment"}]');
select is((select result -> 'recorded' -> 0 ->> 'entityId' from out where name = 'none'), 'cats',
  'no candidate: stored as today');

select * from finish();
rollback;
