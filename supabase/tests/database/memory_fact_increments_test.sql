-- pgTAP tests for increments as an event log (20261218100000_memory_fact_increments.sql):
-- "one more coin" is stored as a change, and the current value is the last total plus the
-- changes after it. A stated total starts over. Run: supabase test db.
create extension if not exists pgtap;

begin;
select plan(10);

insert into auth.users (id) values ('11111111-1111-1111-1111-111111111111');
insert into public.notebooks (id, user_id, title, started_at) values
  ('33333333-3333-3333-3333-333333333333', '11111111-1111-1111-1111-111111111111', 'A', now());
insert into public.entities (id, user_id, notebook_id, name, type, first_seen, last_seen) values
  ('coins', '11111111-1111-1111-1111-111111111111', '33333333-3333-3333-3333-333333333333',
   'pre-1920 coins', 'concept', now(), now()),
  ('stamps', '11111111-1111-1111-1111-111111111111', '33333333-3333-3333-3333-333333333333',
   'stamps', 'concept', now(), now());
insert into public.journal_entries (id, user_id, notebook_id, text, entity_ids, created_at) values
  ('e0000000-0000-0000-0000-000000000001', '11111111-1111-1111-1111-111111111111',
   '33333333-3333-3333-3333-333333333333', 'I have 37 coins.', array['coins'], '2023-05-01T10:00:00Z'),
  ('e0000000-0000-0000-0000-000000000002', '11111111-1111-1111-1111-111111111111',
   '33333333-3333-3333-3333-333333333333', 'Got one more.', array['coins'], '2023-06-01T10:00:00Z'),
  ('e0000000-0000-0000-0000-000000000003', '11111111-1111-1111-1111-111111111111',
   '33333333-3333-3333-3333-333333333333', 'And another one.', array['coins'], '2023-07-01T10:00:00Z'),
  ('e0000000-0000-0000-0000-000000000004', '11111111-1111-1111-1111-111111111111',
   '33333333-3333-3333-3333-333333333333', 'Counted: 50 coins.', array['coins'], '2023-08-01T10:00:00Z'),
  ('e0000000-0000-0000-0000-000000000005', '11111111-1111-1111-1111-111111111111',
   '33333333-3333-3333-3333-333333333333', 'Bought 3 more stamps.', array['stamps'], '2023-08-02T10:00:00Z');

create temp table out (name text primary key, result jsonb);
grant all on out to public;

set local role authenticated;
set local request.jwt.claim.sub = '11111111-1111-1111-1111-111111111111';

create function pg_temp.current_num(p_entity text) returns numeric language sql as $$
  select (f ->> 'valueNum')::numeric from jsonb_array_elements(public.get_current_facts(array[p_entity])) f
   where f ->> 'attribute' = 'count' limit 1 $$;

select public.record_memory_facts('33333333-3333-3333-3333-333333333333', 'e0000000-0000-0000-0000-000000000001',
  '[{"entityId":"coins","attribute":"count","valueNum":37,"status":"confirmed"}]');
insert into out select 'inc1', public.record_memory_facts('33333333-3333-3333-3333-333333333333',
  'e0000000-0000-0000-0000-000000000002',
  '[{"entityId":"coins","attribute":"count","valueNum":1,"status":"confirmed","change":"increment"}]');
select is((select result -> 'recorded' -> 0 ->> 'outcome' from out where name = 'inc1'), 'event',
  'an increment is recorded as an event');
select is(pg_temp.current_num('coins'), 38::numeric, 'current value is the total plus the increment');

-- The same increment again in another entry is another event (two coins), not a repeat.
insert into out select 'inc2', public.record_memory_facts('33333333-3333-3333-3333-333333333333',
  'e0000000-0000-0000-0000-000000000003',
  '[{"entityId":"coins","attribute":"count","valueNum":1,"status":"confirmed","change":"increment"}]');
select is((select result -> 'recorded' -> 0 ->> 'outcome' from out where name = 'inc2'), 'event',
  'an equal increment from a new entry is a new event');
select is(pg_temp.current_num('coins'), 39::numeric, 'both increments count');

-- A retry of the same entry adds nothing.
insert into out select 'retry', public.record_memory_facts('33333333-3333-3333-3333-333333333333',
  'e0000000-0000-0000-0000-000000000003',
  '[{"entityId":"coins","attribute":"count","valueNum":1,"status":"confirmed","change":"increment"}]');
select is((select result -> 'recorded' -> 0 ->> 'outcome' from out where name = 'retry'), 'repeat',
  'a retried entry finds its increment');
select is(pg_temp.current_num('coins'), 39::numeric, 'a retry does not count twice');

-- A stated total starts over; earlier increments stop counting.
select public.record_memory_facts('33333333-3333-3333-3333-333333333333', 'e0000000-0000-0000-0000-000000000004',
  '[{"entityId":"coins","attribute":"count","valueNum":50,"status":"confirmed"}]');
select is(pg_temp.current_num('coins'), 50::numeric, 'a stated total replaces total + increments');
select is((select count(*)::int from public.memory_facts where entity_id = 'coins' and change = 'increment'), 2,
  'the increments stay in the log as history');

-- An increment with no total before it is returned as a change, not a total.
select public.record_memory_facts('33333333-3333-3333-3333-333333333333', 'e0000000-0000-0000-0000-000000000005',
  '[{"entityId":"stamps","attribute":"count","valueNum":3,"status":"confirmed","change":"increment"}]');
select is((select f ->> 'change' from jsonb_array_elements(public.get_current_facts(array['stamps'])) f limit 1),
  'increment', 'without a starting total the current fact is marked as a change');
select is(public.get_entity_fact_history(array['coins']) -> 1 ->> 'change', 'increment',
  'history carries the change type');
reset role;

select * from finish();
rollback;
