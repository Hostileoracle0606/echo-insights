-- pgTAP tests for MP-04: Mem0 erase queue, rebuild flag, grants.
create extension if not exists pgtap;

begin;
select plan(48);

insert into auth.users (id) values
  ('11111111-1111-1111-1111-111111111111'),
  ('22222222-2222-2222-2222-222222222222'),
  ('33333333-3333-3333-3333-333333333333');
insert into public.notebooks (id, user_id, title, started_at) values
  ('a1111111-0000-0000-0000-000000000001', '11111111-1111-1111-1111-111111111111', 'one', now()),
  ('a1111111-0000-0000-0000-000000000002', '11111111-1111-1111-1111-111111111111', 'two', now()),
  ('b2222222-0000-0000-0000-000000000001', '22222222-2222-2222-2222-222222222222', 'b', now()),
  ('c3333333-0000-0000-0000-000000000001', '33333333-3333-3333-3333-333333333333', 'c', now());
insert into public.journal_entries (id, user_id, notebook_id, text, created_at) values
  ('e1111111-0000-0000-0000-000000000001', '11111111-1111-1111-1111-111111111111', 'a1111111-0000-0000-0000-000000000001', 'x', now()),
  ('e1111111-0000-0000-0000-000000000002', '11111111-1111-1111-1111-111111111111', 'a1111111-0000-0000-0000-000000000001', 'y', now()),
  ('e2222222-0000-0000-0000-000000000001', '22222222-2222-2222-2222-222222222222', 'b2222222-0000-0000-0000-000000000001', 'z', now()),
  ('e3333333-0000-0000-0000-000000000001', '33333333-3333-3333-3333-333333333333', 'c3333333-0000-0000-0000-000000000001', 'w', now());
delete from public.mem0_erasures;  -- inserts above enqueue nothing, but start clean

-- ── table shape ────────────────────────────────────────────────────────────
select columns_are('public', 'mem0_erasures',
  array['id', 'user_id', 'kind', 'target', 'attempts', 'last_error', 'claimed_at', 'created_at', 'done_at', 'retry_after']);
select ok((select relrowsecurity from pg_class where oid = 'public.mem0_erasures'::regclass), 'mem0_erasures has RLS on');
select is_empty($$ select 1 from pg_constraint where conrelid = 'public.mem0_erasures'::regclass and contype = 'f' $$,
  'mem0_erasures has no foreign key');
select throws_ok($$ insert into public.mem0_erasures (user_id, kind) values (gen_random_uuid(), 'bogus') $$, '23514', null, 'kind is checked');
delete from public.mem0_erasures;

-- ── enqueue: entry ─────────────────────────────────────────────────────────
delete from public.journal_entries where id = 'e1111111-0000-0000-0000-000000000002';
select results_eq($$ select user_id::text, kind, target from public.mem0_erasures $$,
  $$ values ('11111111-1111-1111-1111-111111111111', 'entry', 'e1111111-0000-0000-0000-000000000002') $$,
  'deleting one entry enqueues an entry row');
delete from public.mem0_erasures;

-- ── enqueue: notebook (its entries cascade and add nothing) ────────────────
delete from public.notebooks where id = 'a1111111-0000-0000-0000-000000000001';
select results_eq($$ select user_id::text, kind, target from public.mem0_erasures order by id $$,
  $$ values ('11111111-1111-1111-1111-111111111111', 'notebook', 'a1111111-0000-0000-0000-000000000001') $$,
  'deleting a notebook enqueues one notebook row and none for its cascaded entries');
delete from public.mem0_erasures;

-- ── enqueue: forget a person ───────────────────────────────────────────────
insert into public.entity_suppressions (user_id, entity_hash, kind)
  values ('22222222-2222-2222-2222-222222222222', 'h-removed', 'removed');
-- Remove erases too (20261219200000): Mem0 notes are free text, so a removed person is erased and rebuilt.
select is((select count(*) from public.mem0_erasures where kind = 'person'), 1::bigint, 'a removal enqueues a person erasure');
select is((select count(*) from public.mem0_rebuild_requests where completed_at is null), 1::bigint, 'a removal flags a rebuild');

insert into public.entity_suppressions (user_id, entity_hash, kind)
  values ('22222222-2222-2222-2222-222222222222', 'h-forgot-1', 'forgotten'),
         ('22222222-2222-2222-2222-222222222222', 'h-forgot-2', 'forgotten');
select results_eq($$ select user_id::text, kind, target from public.mem0_erasures $$,
  $$ values ('22222222-2222-2222-2222-222222222222', 'person', null::text) $$,
  'forgetting a person enqueues one person row (pending ones are not duplicated)');
update public.entity_suppressions set kind = 'forgotten'
  where entity_hash = 'h-removed';  -- a removed person becomes forgotten
select is((select count(*) from public.mem0_erasures where kind = 'person'), 1::bigint,
  'becoming forgotten while a person row is pending adds none');
select ok((select requested_at is not null and completed_at is null from public.mem0_rebuild_requests
            where user_id = '22222222-2222-2222-2222-222222222222'), 'forget flags a rebuild');

-- a claimed person row no longer dedupes
select public.claim_mem0_erasures(10);
insert into public.entity_suppressions (user_id, entity_hash, kind)
  values ('22222222-2222-2222-2222-222222222222', 'h-forgot-3', 'forgotten');
select is((select count(*) from public.mem0_erasures where kind = 'person'), 2::bigint,
  'a forget after the previous one was claimed enqueues again');
delete from public.mem0_erasures;

-- ── enqueue: account deletion ──────────────────────────────────────────────
delete from auth.users where id = '11111111-1111-1111-1111-111111111111';
select results_eq($$ select user_id::text, kind, target from public.mem0_erasures order by id $$,
  $$ values ('11111111-1111-1111-1111-111111111111', 'user', null::text) $$,
  'deleting an account enqueues one user row and nothing for its cascades');
select is((select count(*) from public.mem0_erasures where user_id = '11111111-1111-1111-1111-111111111111'), 1::bigint,
  'the queue row outlives the user');
select is((select count(*) from public.mem0_rebuild_requests where user_id = '11111111-1111-1111-1111-111111111111'), 0::bigint,
  'rebuild flag cascades with the user');
delete from public.mem0_erasures;

-- ── claim / finish ─────────────────────────────────────────────────────────
insert into public.mem0_erasures (user_id, kind, target)
  select '33333333-3333-3333-3333-333333333333', 'notebook', g::text from generate_series(1, 5) g;
select is(jsonb_array_length(public.claim_mem0_erasures(3)), 3, 'claim honours the limit');
select is(jsonb_array_length(public.claim_mem0_erasures(10)), 2, 'claimed rows are not handed out again');
select is(jsonb_array_length(public.claim_mem0_erasures(10)), 0, 'nothing left to claim');
select results_eq($$ select (public.claim_mem0_erasures(1)) $$, $$ values ('[]'::jsonb) $$, 'empty claim is []');

update public.mem0_erasures set claimed_at = now() - interval '3 minutes' where target = '1';
select results_eq($$ select (c ->> 'target') from jsonb_array_elements(public.claim_mem0_erasures(10)) c $$,
  $$ values ('1') $$, 'a claim older than 2 minutes is handed out again');

update public.mem0_erasures set claimed_at = null;
select results_eq($$ select jsonb_object_keys(c) from jsonb_array_elements(public.claim_mem0_erasures(1)) c order by 1 $$,
  $$ values ('id'), ('kind'), ('target'), ('userId') $$, 'claim returns id, userId, kind, target');

select public.finish_mem0_erasure((select id from public.mem0_erasures where target = '1'));
select ok((select done_at is not null and last_error is null from public.mem0_erasures where target = '1'), 'success sets done_at');
update public.mem0_erasures set claimed_at = null;
select ok(not exists (select 1 from jsonb_array_elements(public.claim_mem0_erasures(10)) c where c ->> 'target' = '1'),
  'finished rows are never claimed');

select public.finish_mem0_erasure((select id from public.mem0_erasures where target = '2'), 'boom');
select ok((select done_at is null and last_error = 'boom' and attempts = 1 and claimed_at is null
             from public.mem0_erasures where target = '2'), 'error records last_error, attempts+1, releases the claim');
select ok((select (c ->> 'target') = '2' from jsonb_array_elements(public.claim_mem0_erasures(1)) c), 'a failed row is retried');

update public.mem0_erasures set attempts = 9, claimed_at = null where target = '3';
select public.finish_mem0_erasure((select id from public.mem0_erasures where target = '3'), 'x');
select is((select attempts from public.mem0_erasures where target = '3'), 10, 'tenth failure reaches the cap');
select ok(not exists (select 1 from jsonb_array_elements(public.claim_mem0_erasures(10)) c where c ->> 'target' = '3'),
  'rows at the attempts cap are not claimed');
select ok((select retry_after > now() + interval '5 hours' from public.mem0_erasures where target = '3'),
  'a row at the cap is re-armed with a long back-off, not dropped');
update public.mem0_erasures set retry_after = now() - interval '1 minute', claimed_at = null where target = '3';
select ok(exists (select 1 from jsonb_array_elements(public.claim_mem0_erasures(10)) c where c ->> 'target' = '3'),
  'once its back-off has passed it is claimed again');
select public.finish_mem0_erasure((select id from public.mem0_erasures where target = '3'), 'x');
select is((select attempts from public.mem0_erasures where target = '3'), 11, 'and a further failure is counted');
select ok((select retry_after > now() + interval '5 hours' from public.mem0_erasures where target = '3'),
  'and backs off again');
update public.mem0_erasures set created_at = now() - interval '20 minutes' where target = '2';
select is(public.mem0_erasure_health(), jsonb_build_object('stuck', 1, 'overdue', 1),
  'health counts rows at the cap and rows open longer than 15 minutes');

-- ── rebuild flag + race ────────────────────────────────────────────────────
delete from public.mem0_rebuild_requests;
insert into public.mem0_rebuild_requests (user_id, requested_at)
  values ('33333333-3333-3333-3333-333333333333', now() - interval '1 hour');

set local role authenticated;
set local request.jwt.claim.sub = '22222222-2222-2222-2222-222222222222';
select is((select count(*) from public.mem0_rebuild_requests), 0::bigint, 'a user cannot see another user''s rebuild row');
select is(public.complete_mem0_rebuild(now()), false, 'completing without a row of your own does nothing');

set local request.jwt.claim.sub = '33333333-3333-3333-3333-333333333333';
select is((select count(*) from public.mem0_rebuild_requests), 1::bigint, 'the owner sees their rebuild row');
select is(public.complete_mem0_rebuild(now() - interval '2 hours'), false,
  'a forget after the rebuild started keeps the flag (race)');
select is((select completed_at is null from public.mem0_rebuild_requests), true, 'still pending after the raced complete');
select is(public.complete_mem0_rebuild(now()), true, 'complete after the forget succeeds');
select is((select completed_at is not null from public.mem0_rebuild_requests), true, 'completed_at set');
select throws_ok($$ insert into public.mem0_rebuild_requests (user_id, requested_at) values (auth.uid(), now()) $$,
  '42501', null, 'the owner cannot write the flag directly');
select throws_ok($$ select * from public.mem0_erasures $$, '42501', null, 'authenticated cannot read the queue');
select throws_ok($$ select public.claim_mem0_erasures(1) $$, '42501', null, 'authenticated cannot claim');

set local role anon;
select throws_ok($$ select public.finish_mem0_erasure(1) $$, '42501', null, 'anon cannot finish');
select throws_ok($$ select public.complete_mem0_rebuild(now()) $$, '42501', null, 'anon cannot complete a rebuild');

reset role;
select ok(has_function_privilege('service_role', 'public.claim_mem0_erasures(int)', 'execute')
      and has_function_privilege('service_role', 'public.finish_mem0_erasure(bigint, text)', 'execute'),
  'service_role can claim and finish');
select is((select count(*) from cron.job where jobname = 'mem0-erase-sweep' and schedule = '*/5 * * * *'), 1::bigint,
  'sweep runs every 5 minutes');
select is((select command from cron.job where jobname = 'mem0-erase-heartbeat' and schedule = '*/15 * * * *'),
  'select public._mem0_wake()', 'the drain is woken every 15 minutes even with an empty queue (heartbeat)');
set local role authenticated;
set local request.jwt.claim.sub = '33333333-3333-3333-3333-333333333333';
select is((public.export_my_data()) -> 'mem0' ->> 'included', 'false', 'export says Mem0 is exported through the Lambda route');
reset role;

select * from finish();
rollback;
