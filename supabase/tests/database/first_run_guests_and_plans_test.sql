-- pgTAP tests for 20261223000000_first_run_guests_and_plans: a guest may start a few first
-- conversations and nothing else; only the server writes plans; a guest's plan can move.
create extension if not exists pgtap;

begin;
select plan(19);

insert into auth.users (id, is_anonymous, created_at) values
  ('11111111-1111-1111-1111-111111111111', true, now()),
  ('22222222-2222-2222-2222-222222222222', false, now()),
  ('33333333-3333-3333-3333-333333333333', true, now() - interval '8 days'),
  ('44444444-4444-4444-4444-444444444444', true, now() - interval '8 days'),
  ('55555555-5555-5555-5555-555555555555', false, now() - interval '8 days');

-- a guest
set local role authenticated;
set local request.jwt.claims = '{"sub":"11111111-1111-1111-1111-111111111111","role":"authenticated","is_anonymous":true}';
set local request.jwt.claim.sub = '11111111-1111-1111-1111-111111111111';
select throws_ok(
  $$ insert into public.notebooks (user_id, title, started_at)
     values ('11111111-1111-1111-1111-111111111111', 'x', now()) $$,
  '42501', null, 'a guest cannot make a notebook');
select ok(public.start_guest_conversation(), 'first start');
select ok(public.start_guest_conversation(), 'second start');
select ok(public.start_guest_conversation(), 'third start');
select ok(not public.start_guest_conversation(), 'no fourth');
select throws_ok('select * from public.guest_conversations', '42501', null, 'the count is not theirs to read');
select throws_ok('select * from public.plans', '42501', null, 'nor the plans');
select ok(not public.has_plan(), 'no plan yet');
reset role;

-- an account
set local role authenticated;
set local request.jwt.claims = '{"sub":"22222222-2222-2222-2222-222222222222","role":"authenticated","is_anonymous":false}';
set local request.jwt.claim.sub = '22222222-2222-2222-2222-222222222222';
select lives_ok(
  $$ insert into public.notebooks (user_id, title, started_at)
     values ('22222222-2222-2222-2222-222222222222', 'x', now()) $$,
  'an account can make a notebook');
select ok(not public.start_guest_conversation(), 'and has no guest conversations');
select throws_ok(
  $$ select public.move_plan('11111111-1111-1111-1111-111111111111', '22222222-2222-2222-2222-222222222222') $$,
  '42501', null, 'nobody moves a plan themselves');
reset role;

-- the server
set local role service_role;
insert into public.plans (user_id, customer_id) values
  ('11111111-1111-1111-1111-111111111111', 'cus_1'),
  ('44444444-4444-4444-4444-444444444444', 'cus_4');
select public.save_plan('cus_1', 'sub_1', 'active', now() + interval '1 year');
select public.save_plan('cus_4', 'sub_4', 'active', now() + interval '1 year');
select public.save_plan('cus_1', 'sub_0', 'canceled', null);
reset role;
select is((select subscription_id || ' ' || status from public.plans where customer_id = 'cus_1'),
  'sub_1 active', 'an old subscription ending does not end the new one');

set local role service_role;
select public.move_plan('11111111-1111-1111-1111-111111111111', '22222222-2222-2222-2222-222222222222');
reset role;
set local role authenticated;
set local request.jwt.claim.sub = '22222222-2222-2222-2222-222222222222';
select ok(public.has_plan(), 'the account has the plan its guest paid for');
set local request.jwt.claims = '{"sub":"11111111-1111-1111-1111-111111111111","role":"authenticated","is_anonymous":true}';
set local request.jwt.claim.sub = '11111111-1111-1111-1111-111111111111';
select ok(not public.has_plan(), 'and the guest no longer');
reset role;

select public.save_plan('cus_1', 'sub_1', 'canceled', null);
select is((select status from public.plans where customer_id = 'cus_1'), 'canceled', 'its own subscription ending ends it');

select public.remove_old_guests();
select is(
  (select array_agg(left(id::text, 1) order by id) from auth.users
    where id::text ~ '^[1-5]{8}-'),
  array['1', '2', '4', '5'], 'a week-old guest goes, unless it paid; accounts stay');

select ok(not has_function_privilege('authenticated', 'public.save_plan(text, text, text, timestamptz)', 'execute'), 'save_plan is the server''s');
select ok(not has_function_privilege('authenticated', 'public.remove_old_guests()', 'execute'), 'so is removing guests');
select ok(not has_function_privilege('anon', 'public.has_plan()', 'execute'), 'signed out, nobody asks');

select * from finish();
rollback;
