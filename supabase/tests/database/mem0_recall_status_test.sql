-- pgTAP tests for 20261220200000_mem0_recall_status: the app can tell the user that Mem0 recall is
-- paused because an erasure of their store reached the attempt cap (it stays blocked until it is
-- resolved by hand).
create extension if not exists pgtap;

begin;
select plan(7);

insert into auth.users (id) values
  ('11111111-1111-1111-1111-111111111111'), ('22222222-2222-2222-2222-222222222222');
delete from public.mem0_erasures;

set local role authenticated;
set local request.jwt.claim.sub = '11111111-1111-1111-1111-111111111111';
select is(public.mem0_recall_status(), '{"blocked": false, "paused": false}'::jsonb, 'nothing open');
reset role;

insert into public.mem0_erasures (user_id, kind, attempts) values ('11111111-1111-1111-1111-111111111111', 'person', 3);
set local role authenticated;
set local request.jwt.claim.sub = '11111111-1111-1111-1111-111111111111';
select is(public.mem0_recall_status(), '{"blocked": true, "paused": false}'::jsonb,
  'an erasure in progress blocks recall but is not a pause to show');
reset role;

update public.mem0_erasures set attempts = 10, retry_after = now() + interval '6 hours';
set local role authenticated;
set local request.jwt.claim.sub = '11111111-1111-1111-1111-111111111111';
select is(public.mem0_recall_status(), '{"blocked": true, "paused": true}'::jsonb,
  'an erasure at the attempt cap: recall is paused, and the app says so');
set local request.jwt.claim.sub = '22222222-2222-2222-2222-222222222222';
select is(public.mem0_recall_status(), '{"blocked": false, "paused": false}'::jsonb, 'only for that user');
reset role;

update public.mem0_erasures set done_at = now();
set local role authenticated;
set local request.jwt.claim.sub = '11111111-1111-1111-1111-111111111111';
select is(public.mem0_recall_status(), '{"blocked": false, "paused": false}'::jsonb, 'resolved: recall is back');
reset role;

select ok(has_function_privilege('authenticated', 'public.mem0_recall_status()', 'execute'), 'signed-in users can ask');
select ok(not has_function_privilege('anon', 'public.mem0_recall_status()', 'execute'), 'anon cannot');

select * from finish();
rollback;
