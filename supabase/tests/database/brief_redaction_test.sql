-- pgTAP: the opening brief's redaction covers removed AND forgotten names
-- (redact_suppressed_text), while redact_forgotten_text still leaves a plain
-- Remove alone. Run: supabase test db
create extension if not exists pgtap;

begin;
select plan(7);

insert into auth.users (id) values
  ('11111111-1111-1111-1111-111111111111'),
  ('22222222-2222-2222-2222-222222222222');

insert into public.notebooks (id, user_id, title, summary, started_at, revision, conversation_mode) values
  ('a1111111-0000-0000-0000-000000000001', '11111111-1111-1111-1111-111111111111', 'N', 'S', now(), 3, 'just_talk');

insert into public.entities (id, user_id, notebook_id, name, type, description, metadata, questions, mentions, first_seen, last_seen) values
  ('dana-whitfield', '11111111-1111-1111-1111-111111111111', 'a1111111-0000-0000-0000-000000000001', 'Dana Whitfield', 'person', null, '{}', null, 1, now(), now()),
  ('wren-box', '11111111-1111-1111-1111-111111111111', 'a1111111-0000-0000-0000-000000000001', 'Wren Box', 'project', null, '{}', null, 1, now(), now()),
  ('otto', '11111111-1111-1111-1111-111111111111', 'a1111111-0000-0000-0000-000000000001', 'Otto', 'person', null, '{}', null, 1, now(), now());

set local role authenticated;
set local request.jwt.claim.sub = '11111111-1111-1111-1111-111111111111';
select public.forget_entity('dana-whitfield');
select public.remove_entity('wren-box');

select is(public.redact_suppressed_text('Lunch with Dana Whitfield about Oslo'), 'Lunch with someone about Oslo', 'forgotten person');
select is(public.redact_suppressed_text('Building Wren Box for Otto'), 'Building someone for Otto', 'removed project');
select is(public.redact_suppressed_text('Otto won on Sunday'), 'Otto won on Sunday', 'unrelated entity kept');
select is(public.redact_forgotten_text('Building Wren Box for Otto'), 'Building Wren Box for Otto', 'redact_forgotten_text still leaves a plain Remove alone');
select is(public.redact_suppressed_text(null), null, 'null in, null out');

set local request.jwt.claim.sub = '22222222-2222-2222-2222-222222222222';
select is(public.redact_suppressed_text('Dana Whitfield and Wren Box'), 'Dana Whitfield and Wren Box', 'another user''s suppressions never apply');

reset role;
set local request.jwt.claim.sub = '';
set local role authenticated;
select throws_ok($$select public.redact_suppressed_text('x')$$, '42501', 'not authenticated', 'needs a signed-in user');

select * from finish();
rollback;
