-- pgTAP tests for 20261219200000_mem0_remove_erases:
--   * remove_entity queues a person erasure and a rebuild, as forget_entity does;
--   * mem0_recall_blocked covers every open erasure of the caller (entry and notebook too);
--   * finishing a person erasure re-flags the rebuild, so a rebuild that ran before it restarts.
create extension if not exists pgtap;

begin;
select plan(9);

insert into auth.users (id) values ('11111111-1111-1111-1111-111111111111');
insert into public.notebooks (id, user_id, title, started_at, revision) values
  ('a1111111-0000-0000-0000-000000000001', '11111111-1111-1111-1111-111111111111', 'one', now(), 0);
insert into public.entities (id, user_id, notebook_id, name, type, first_seen, last_seen) values
  ('sam-lee', '11111111-1111-1111-1111-111111111111', 'a1111111-0000-0000-0000-000000000001', 'Sam Lee', 'person', now(), now());
delete from public.mem0_erasures;

set local role authenticated;
set local request.jwt.claim.sub = '11111111-1111-1111-1111-111111111111';
select is(public.mem0_recall_blocked(), false, 'nothing open');
select lives_ok($$ select public.remove_entity('sam-lee') $$, 'remove_entity runs');
reset role;
select is((select count(*)::int from public.mem0_erasures where kind = 'person' and done_at is null), 1,
  'Remove queues a person erasure, as Forget does');
select is((select completed_at is null from public.mem0_rebuild_requests
            where user_id = '11111111-1111-1111-1111-111111111111'), true, 'and flags a rebuild');

-- recall gate: any open erasure
update public.mem0_erasures set done_at = now();
insert into public.mem0_erasures (user_id, kind, target)
  values ('11111111-1111-1111-1111-111111111111', 'entry', 'turn-1');
set local role authenticated;
set local request.jwt.claim.sub = '11111111-1111-1111-1111-111111111111';
select is(public.mem0_recall_blocked(), true, 'an open entry erasure blocks Mem0 recall and backfill');
reset role;
update public.mem0_erasures set done_at = now();
insert into public.mem0_erasures (user_id, kind, target)
  values ('11111111-1111-1111-1111-111111111111', 'notebook', 'a1111111-0000-0000-0000-000000000001');
set local role authenticated;
set local request.jwt.claim.sub = '11111111-1111-1111-1111-111111111111';
select is(public.mem0_recall_blocked(), true, 'so does an open notebook erasure');
reset role;

-- finishing a person erasure re-flags the rebuild
update public.mem0_erasures set done_at = now() where done_at is null;
update public.mem0_rebuild_requests set requested_at = now() - interval '1 hour', completed_at = now() - interval '30 minutes';
insert into public.mem0_erasures (user_id, kind) values ('11111111-1111-1111-1111-111111111111', 'person');
update public.mem0_rebuild_requests set requested_at = now() - interval '1 hour', completed_at = now() - interval '30 minutes';
select public.finish_mem0_erasure((select id from public.mem0_erasures where kind = 'person' and done_at is null));
select ok((select requested_at > now() - interval '1 minute' and completed_at is null from public.mem0_rebuild_requests
            where user_id = '11111111-1111-1111-1111-111111111111'),
  'a finished person erasure re-flags the rebuild (a rebuild that slipped in before it starts again)');
insert into public.mem0_erasures (user_id, kind, target) values ('11111111-1111-1111-1111-111111111111', 'entry', 'x');
update public.mem0_rebuild_requests set requested_at = now() - interval '1 hour', completed_at = now() - interval '30 minutes';
select public.finish_mem0_erasure((select id from public.mem0_erasures where kind = 'entry' and done_at is null));
select ok((select completed_at is not null from public.mem0_rebuild_requests
            where user_id = '11111111-1111-1111-1111-111111111111'), 'an entry erasure does not');
select public.finish_mem0_erasure((select id from public.mem0_erasures where kind = 'entry' and target = 'x'), 'boom');
select ok((select completed_at is not null from public.mem0_rebuild_requests
            where user_id = '11111111-1111-1111-1111-111111111111'), 'nor does a failed attempt');

select * from finish();
rollback;
