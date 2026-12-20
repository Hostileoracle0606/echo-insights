-- pgTAP tests for 20261219500000_increment_retry: a retried increment finds its row by its ORIGINAL
-- key, value, unit and event time, before any join target is resolved, so
--   * a retry after the join target changed (a new close total, or a total on its own key) adds nothing;
--   * two increments of the same size said for different days in one entry are both kept.
create extension if not exists pgtap;

begin;
select plan(7);

insert into auth.users (id) values ('11111111-1111-1111-1111-111111111111');
insert into public.notebooks (id, user_id, title, started_at) values
  ('33333333-3333-3333-3333-333333333333', '11111111-1111-1111-1111-111111111111', 'A', now());
insert into public.entities (id, user_id, notebook_id, name, type, first_seen, last_seen) values
  ('pre-1920-american-coins', '11111111-1111-1111-1111-111111111111', '33333333-3333-3333-3333-333333333333', 'pre-1920 American coins', 'concept', now(), now()),
  ('pre-1920-american-coin-collection', '11111111-1111-1111-1111-111111111111', '33333333-3333-3333-3333-333333333333', 'pre-1920 American coin collection', 'concept', now(), now()),
  ('pre-1920-american-coin-set', '11111111-1111-1111-1111-111111111111', '33333333-3333-3333-3333-333333333333', 'pre-1920 American coin set', 'concept', now(), now()),
  ('walks', '11111111-1111-1111-1111-111111111111', '33333333-3333-3333-3333-333333333333', 'walks', 'concept', now(), now());
insert into public.journal_entries (id, user_id, notebook_id, text, entity_ids, created_at)
select ('e0000000-0000-0000-0000-0000000000' || lpad(n::text, 2, '0'))::uuid,
       '11111111-1111-1111-1111-111111111111', '33333333-3333-3333-3333-333333333333',
       'entry ' || n, array[]::text[], '2023-05-01T10:00:00Z'::timestamptz + (n || ' days')::interval
  from generate_series(1, 9) n;

set local role authenticated;
set local request.jwt.claim.sub = '11111111-1111-1111-1111-111111111111';

create function pg_temp.cur(p_entity text, p_attr text) returns numeric language sql as $$
  select (f ->> 'valueNum')::numeric from jsonb_array_elements(public.get_current_facts(array[p_entity])) f
   where f ->> 'attribute' = p_attr limit 1 $$;
create function pg_temp.rec(p_entry int, p_facts text) returns jsonb language sql as $$
  select public.record_memory_facts('33333333-3333-3333-3333-333333333333',
    ('e0000000-0000-0000-0000-0000000000' || lpad(p_entry::text, 2, '0'))::uuid, p_facts::jsonb) $$;

-- +1 joins the one close total (37 → 38).
select pg_temp.rec(1, '[{"entityId":"pre-1920-american-coins","attribute":"count","valueNum":37,"status":"confirmed"}]');
select pg_temp.rec(2, '[{"entityId":"pre-1920-american-coin-collection","attribute":"coin count","valueNum":1,"status":"confirmed","change":"increment"}]');
select is(pg_temp.cur('pre-1920-american-coins', 'count'), 38::numeric, 'the increment joined the total');

-- A second close total appears: the join would now be ambiguous. The retry must still find its row.
select pg_temp.rec(3, '[{"entityId":"pre-1920-american-coin-set","attribute":"count","valueNum":5,"status":"confirmed"}]');
select is(pg_temp.rec(2, '[{"entityId":"pre-1920-american-coin-collection","attribute":"coin count","valueNum":1,"status":"confirmed","change":"increment"}]')
            -> 'recorded' -> 0 ->> 'outcome', 'repeat', 'a retry after the join target changed is a repeat');
select is((select count(*)::int from public.memory_facts where change = 'increment'), 1, 'and adds no second row');
select is((select count(*)::int from public.memory_facts where change = 'increment' and entity_id = 'pre-1920-american-coin-collection'), 0,
  'nothing was stored under the original key either');

-- Two walks of the same length on different days, said in one entry: both count.
select pg_temp.rec(4, '[{"entityId":"walks","attribute":"km","valueNum":10,"status":"confirmed"}]');
select pg_temp.rec(5, '[{"entityId":"walks","attribute":"km","valueNum":3,"status":"confirmed","change":"increment","eventAt":"2023-05-06"},
                        {"entityId":"walks","attribute":"km","valueNum":3,"status":"confirmed","change":"increment","eventAt":"2023-05-07"}]');
select is(pg_temp.cur('walks', 'km'), 16::numeric, 'same size, different days: both increments count');
-- and its retry adds neither again
select pg_temp.rec(5, '[{"entityId":"walks","attribute":"km","valueNum":3,"status":"confirmed","change":"increment","eventAt":"2023-05-06"},
                        {"entityId":"walks","attribute":"km","valueNum":3,"status":"confirmed","change":"increment","eventAt":"2023-05-07"}]');
select is(pg_temp.cur('walks', 'km'), 16::numeric, 'a retry of that entry counts neither twice');
select is((select count(*)::int from public.memory_facts where entity_id = 'walks' and change = 'increment'), 2,
  'two increment rows');

reset role;
select * from finish();
rollback;
