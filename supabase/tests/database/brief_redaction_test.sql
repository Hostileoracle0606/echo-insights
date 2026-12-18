-- pgTAP: the opening brief's redaction covers removed AND forgotten names
-- (redact_suppressed_text), including names under other ids, aliases, long
-- names and a person's first name; and Remove / Forget delete a stored brief
-- that names them. redact_forgotten_text still leaves a plain Remove alone.
-- Run: supabase test db
create extension if not exists pgtap;

begin;
select plan(20);

insert into auth.users (id) values
  ('11111111-1111-1111-1111-111111111111'),
  ('22222222-2222-2222-2222-222222222222'),
  ('33333333-3333-3333-3333-333333333333');

insert into public.notebooks (id, user_id, title, summary, started_at, revision, conversation_mode) values
  ('a1111111-0000-0000-0000-000000000001', '11111111-1111-1111-1111-111111111111', 'N', 'S', now(), 3, 'just_talk'),
  ('c3333333-0000-0000-0000-000000000001', '33333333-3333-3333-3333-333333333333', 'N', 'S', now(), 3, 'just_talk');

insert into public.entities (id, user_id, notebook_id, name, type, description, metadata, questions, mentions, first_seen, last_seen) values
  ('dana-whitfield', '11111111-1111-1111-1111-111111111111', 'a1111111-0000-0000-0000-000000000001', 'Dana Whitfield', 'person', null, '{}', null, 1, now(), now()),
  ('wren-box', '11111111-1111-1111-1111-111111111111', 'a1111111-0000-0000-0000-000000000001', 'Wren Box', 'project', null, '{}', null, 1, now(), now()),
  ('otto', '11111111-1111-1111-1111-111111111111', 'a1111111-0000-0000-0000-000000000001', 'Otto', 'person', null, '{}', null, 1, now(), now()),
  -- an older random id, a renamed entity with an alias, a four-word name
  ('e-1730000000000', '11111111-1111-1111-1111-111111111111', 'a1111111-0000-0000-0000-000000000001', 'Birdhouse Plan', 'project', null,
   '{"aliases":["Nest Thing"]}', null, 1, now(), now()),
  ('mary-jane-watson-parker', '11111111-1111-1111-1111-111111111111', 'a1111111-0000-0000-0000-000000000001', 'Mary Jane Watson Parker', 'organization', null, '{}', null, 1, now(), now()),
  ('ravi-patel', '11111111-1111-1111-1111-111111111111', 'a1111111-0000-0000-0000-000000000001', 'Ravi Patel', 'person', null,
   '{"aliases":["Rav"]}', null, 1, now(), now()),
  ('kept-project', '11111111-1111-1111-1111-111111111111', 'a1111111-0000-0000-0000-000000000001', 'Kite Club', 'project', null, '{}', null, 1, now(), now());

insert into public.session_briefs (user_id, source_notebook_id, source_revision, brief, audio, sample_rate) values
  ('11111111-1111-1111-1111-111111111111', 'a1111111-0000-0000-0000-000000000001', 3,
   '{"focus":["Wren Box for Otto"],"openingThread":"Wren Box is going well.","openingLine":"How is Wren Box?"}', '\x00', 24000);

insert into public.entities (id, user_id, notebook_id, name, type, description, metadata, questions, mentions, first_seen, last_seen) values
  ('greta-hall', '11111111-1111-1111-1111-111111111111', 'a1111111-0000-0000-0000-000000000001', 'Greta Hall', 'person', null, '{}', null, 1, now(), now());

-- A user with a suppression key and no suppressions.
select public._suppression_hash('33333333-3333-3333-3333-333333333333', 'anything');

set local role authenticated;
set local request.jwt.claim.sub = '11111111-1111-1111-1111-111111111111';

-- Remove deletes a stored brief that names the removed project.
select public.remove_entity('wren-box');
select is((select count(*) from public.session_briefs), 0::bigint, 'remove deletes a brief that names the entity');

select public.forget_entity('dana-whitfield');
select public.remove_entity('e-1730000000000');
select public.remove_entity('mary-jane-watson-parker');
select public.remove_entity('ravi-patel');

select is(public.redact_suppressed_text('Lunch with Dana Whitfield about Oslo'), 'Lunch with someone about Oslo', 'forgotten person');
select is(public.redact_suppressed_text('Dana called about Oslo'), 'someone called about Oslo', 'forgotten person: first name alone');
select is(public.redact_suppressed_text('Building Wren Box for Otto'), 'Building someone for Otto', 'removed project');
select is(public.redact_suppressed_text('Wren Box is not Wren'), 'someone is not Wren', 'a project''s own first word is not hashed');
select is(public.redact_suppressed_text('Otto won on Sunday'), 'Otto won on Sunday', 'unrelated entity kept');
select is(public.redact_suppressed_text('Kite Club met'), 'Kite Club met', 'kept project untouched');
select is(public.redact_suppressed_text('The Birdhouse Plan is late'), 'The someone is late', 'removed under an e-<millis> id: the name''s slug');
select is(public.redact_suppressed_text('That Nest Thing again'), 'That someone again', 'removed entity''s alias');
select is(public.redact_suppressed_text('Met Mary Jane Watson Parker today'), 'Met someone today', 'a four-word name');
select is(public.redact_suppressed_text('Ravi said hi'), 'someone said hi', 'removed person: first name alone');
select is(public.redact_suppressed_text('Rav said hi'), 'someone said hi', 'removed person: alias');
select is(public.redact_forgotten_text('Building Wren Box for Otto'), 'Building Wren Box for Otto', 'redact_forgotten_text still leaves a plain Remove alone');
select is(public.redact_forgotten_text('Dana called about Oslo'), 'Dana called about Oslo', 'the first name is redacted for the brief only, not in stored text');
select is(public.redact_suppressed_text(null), null, 'null in, null out');

-- Forget deletes a brief that names only the first name.
reset role;
insert into public.session_briefs (user_id, source_notebook_id, source_revision, brief, audio, sample_rate) values
  ('11111111-1111-1111-1111-111111111111', 'a1111111-0000-0000-0000-000000000001', 3,
   '{"focus":["Oslo"],"openingThread":"Otto won.","openingLine":"Hi"}', '\x00', 24000);
set local role authenticated;
set local request.jwt.claim.sub = '11111111-1111-1111-1111-111111111111';
select public.remove_entity('otto');
select is((select count(*) from public.session_briefs), 0::bigint, 'remove deletes a brief naming another entity too');

reset role;
insert into public.session_briefs (user_id, source_notebook_id, source_revision, brief, audio, sample_rate) values
  ('11111111-1111-1111-1111-111111111111', 'a1111111-0000-0000-0000-000000000001', 3,
   '{"focus":["Kite Club"],"openingThread":"Kites.","openingLine":"Hi"}', '\x00', 24000);
set local role authenticated;
set local request.jwt.claim.sub = '11111111-1111-1111-1111-111111111111';
select public.remove_entity('greta-hall');
select is((select count(*) from public.session_briefs), 1::bigint, 'a brief that does not name them stays');

set local request.jwt.claim.sub = '22222222-2222-2222-2222-222222222222';
select is(public.redact_suppressed_text('Dana Whitfield and Wren Box'), 'Dana Whitfield and Wren Box', 'another user''s suppressions never apply');

set local request.jwt.claim.sub = '33333333-3333-3333-3333-333333333333';
select is(public.redact_suppressed_text('Dana Whitfield and Wren Box'), 'Dana Whitfield and Wren Box', 'a key but no suppression rows: unchanged');

reset role;
set local request.jwt.claim.sub = '';
set local role authenticated;
select throws_ok($$select public.redact_suppressed_text('x')$$, '42501', 'not authenticated', 'needs a signed-in user');

select * from finish();
rollback;
