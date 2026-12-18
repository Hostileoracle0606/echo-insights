-- pgTAP: the opening brief's redaction covers removed AND forgotten names
-- (redact_suppressed_text), including names under other ids, aliases, long
-- names and a person's first name; Remove / Forget delete a stored brief that
-- names them; a brief made before a Remove can't be saved after it.
-- redact_forgotten_text still leaves a plain Remove alone.
-- Run: supabase test db
create extension if not exists pgtap;

begin;
select plan(47);

insert into auth.users (id) values
  ('11111111-1111-1111-1111-111111111111'),
  ('22222222-2222-2222-2222-222222222222'),
  ('33333333-3333-3333-3333-333333333333'),
  ('44444444-4444-4444-4444-444444444444'),
  ('55555555-5555-5555-5555-555555555555');

insert into public.notebooks (id, user_id, title, summary, started_at, revision, conversation_mode) values
  ('a1111111-0000-0000-0000-000000000001', '11111111-1111-1111-1111-111111111111', 'N', 'S', now(), 3, 'just_talk'),
  ('c3333333-0000-0000-0000-000000000001', '33333333-3333-3333-3333-333333333333', 'N', 'S', now(), 3, 'just_talk'),
  ('d4444444-0000-0000-0000-000000000001', '44444444-4444-4444-4444-444444444444', 'N', 'S', now(), 3, 'just_talk'),
  ('e5555555-0000-0000-0000-000000000001', '55555555-5555-5555-5555-555555555555', 'N', 'S', now(), 3, 'just_talk');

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
  ('kept-project', '11111111-1111-1111-1111-111111111111', 'a1111111-0000-0000-0000-000000000001', 'Kite Club', 'project', null, '{}', null, 1, now(), now()),
  ('greta-hall', '11111111-1111-1111-1111-111111111111', 'a1111111-0000-0000-0000-000000000001', 'Greta Hall', 'person', null, '{}', null, 1, now(), now()),
  -- user 4: honorific, stopword, initial, and two live people sharing a first name / alias
  ('dr-dana-lee', '44444444-4444-4444-4444-444444444444', 'd4444444-0000-0000-0000-000000000001', 'Dr. Dana Lee', 'person', null, '{}', null, 1, now(), now()),
  ('the-dentist', '44444444-4444-4444-4444-444444444444', 'd4444444-0000-0000-0000-000000000001', 'The Dentist', 'person', null, '{}', null, 1, now(), now()),
  ('j-smith', '44444444-4444-4444-4444-444444444444', 'd4444444-0000-0000-0000-000000000001', 'J. Smith', 'person', null, '{}', null, 1, now(), now()),
  ('priya-nair', '44444444-4444-4444-4444-444444444444', 'd4444444-0000-0000-0000-000000000001', 'Priya Nair', 'person', null, '{}', null, 1, now(), now()),
  ('priya-rao', '44444444-4444-4444-4444-444444444444', 'd4444444-0000-0000-0000-000000000001', 'Priya Rao', 'person', null, '{}', null, 1, now(), now()),
  ('gil-brown', '44444444-4444-4444-4444-444444444444', 'd4444444-0000-0000-0000-000000000001', 'Gil Brown', 'person', null, '{"aliases":["GB"]}', null, 1, now(), now()),
  -- user 5: a relationship title, and two names whose first token is a particle
  ('aunt-priya', '55555555-5555-5555-5555-555555555555', 'e5555555-0000-0000-0000-000000000001', 'Aunt Priya', 'person', null, '{}', null, 1, now(), now()),
  ('mac-miller', '55555555-5555-5555-5555-555555555555', 'e5555555-0000-0000-0000-000000000001', 'Mac Miller', 'person', null, '{}', null, 1, now(), now()),
  ('al-pacino', '55555555-5555-5555-5555-555555555555', 'e5555555-0000-0000-0000-000000000001', 'Al Pacino', 'person', null, '{}', null, 1, now(), now()),
  ('bob-stone', '55555555-5555-5555-5555-555555555555', 'e5555555-0000-0000-0000-000000000001', 'Bob Stone', 'person', null, '{}', null, 1, now(), now()),
  ('cy-young', '55555555-5555-5555-5555-555555555555', 'e5555555-0000-0000-0000-000000000001', 'Cy Young', 'person', null, '{}', null, 1, now(), now()),
  ('gina-black', '44444444-4444-4444-4444-444444444444', 'd4444444-0000-0000-0000-000000000001', 'Gina Black', 'person', null, '{"aliases":["GB"]}', null, 1, now(), now());

-- A user with a suppression key and no suppressions.
select public._suppression_hash('33333333-3333-3333-3333-333333333333', 'anything');

-- A stored brief per case: one row per user, so each case replaces it.
create function pg_temp.put_brief(p_text text) returns void language sql as $$
  insert into public.session_briefs (user_id, source_notebook_id, source_revision, brief, audio, sample_rate)
  values ('11111111-1111-1111-1111-111111111111', 'a1111111-0000-0000-0000-000000000001', 3,
          jsonb_build_object('focus', jsonb_build_array(p_text), 'openingThread', 'x', 'openingLine', 'Hi'), '\x00', 24000)
  on conflict (user_id) do update set brief = excluded.brief;
$$;
grant execute on function pg_temp.put_brief(text) to public;

set local role authenticated;
set local request.jwt.claim.sub = '11111111-1111-1111-1111-111111111111';

-- ── a stored brief that names them is deleted, by every surface ───────────
reset role; select pg_temp.put_brief('Wren Box for Otto'); set local role authenticated;
select is(public.remove_entity('wren-box')->>'briefDeleted', 'true', 'remove reports the brief it deleted');
select is((select count(*) from public.session_briefs), 0::bigint, 'remove deletes a brief that names the entity');

reset role; select pg_temp.put_brief('Dana is thinking about Oslo'); set local role authenticated;
select is(public.forget_entity('dana-whitfield')->>'briefDeleted', 'true', 'forget reports the brief it deleted (first name only)');
select is((select count(*) from public.session_briefs), 0::bigint, 'forget deletes a brief that names only "Dana"');

reset role; select pg_temp.put_brief('Back to the Nest Thing'); set local role authenticated;
select public.remove_entity('e-1730000000000');
select is((select count(*) from public.session_briefs), 0::bigint, 'remove deletes a brief that names only an alias');

reset role; select pg_temp.put_brief('Met Mary Jane Watson Parker'); set local role authenticated;
select public.remove_entity('mary-jane-watson-parker');
select is((select count(*) from public.session_briefs), 0::bigint, 'remove deletes a brief that names a four-word name');

reset role; select pg_temp.put_brief('Ravi is coming'); set local role authenticated;
select public.remove_entity('ravi-patel');
select is((select count(*) from public.session_briefs), 0::bigint, 'remove deletes a brief that names only the first name');

reset role; select pg_temp.put_brief('Kite Club on Sunday'); set local role authenticated;
select is(public.remove_entity('greta-hall')->>'briefDeleted', 'false', 'remove reports no brief when none named her');
select is((select count(*) from public.session_briefs), 1::bigint, 'a brief that does not name them stays');

-- ── what the brief's matcher redacts ──────────────────────────────────────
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

-- ── a brief made before a Remove can't be saved after it ──────────────────
select is(public.save_session_brief('a1111111-0000-0000-0000-000000000001', 4,
  '{"focus":[],"openingThread":"x","openingLine":"How is Wren Box going?"}'::jsonb, encode('x'::bytea, 'base64'), 24000)->>'status',
  'suppressed', 'save_session_brief refuses a removed name, with its own status');
select is(public.save_session_brief('a1111111-0000-0000-0000-000000000001', 4,
  '{"focus":[],"openingThread":"x","openingLine":"Is Dana back from Oslo?"}'::jsonb, encode('x'::bytea, 'base64'), 24000)->>'status',
  'suppressed', 'save_session_brief refuses a forgotten first name');
select is(public.save_session_brief('a1111111-0000-0000-0000-000000000001', 4,
  '{"focus":[],"openingThread":"x","openingLine":"How is the kite going?"}'::jsonb, encode('x'::bytea, 'base64'), 24000)->>'status',
  'saved', 'save_session_brief still saves a clean brief');

-- ── the one-time backfill statement drops a brief that names a removed id ─
reset role;
select pg_temp.put_brief('Wren Box again');
delete from public.session_briefs b where public._json_mentions_suppressed(b.user_id, b.brief)
  and exists (select 1 from public.suppression_keys k where k.user_id = b.user_id);
select is((select count(*) from public.session_briefs where user_id = '11111111-1111-1111-1111-111111111111'), 0::bigint, 'backfill deletes a brief redact_suppressed would change');
select pg_temp.put_brief('Kite Club');
delete from public.session_briefs b where public._json_mentions_suppressed(b.user_id, b.brief)
  and exists (select 1 from public.suppression_keys k where k.user_id = b.user_id);
select is((select count(*) from public.session_briefs where user_id = '11111111-1111-1111-1111-111111111111'), 1::bigint, 'backfill keeps a clean brief');

-- a user without a key has no suppressions: the backfill leaves the brief alone
insert into public.session_briefs (user_id, source_notebook_id, source_revision, brief, audio, sample_rate)
  values ('22222222-2222-2222-2222-222222222222', null, 1, '{"focus":["Wren Box"],"openingThread":"x","openingLine":"Hi"}', '\x00', 24000);
delete from public.session_briefs b where public._json_mentions_suppressed(b.user_id, b.brief)
  and exists (select 1 from public.suppression_keys k where k.user_id = b.user_id);
select is((select count(*) from public.session_briefs where user_id = '22222222-2222-2222-2222-222222222222'), 1::bigint, 'backfill leaves a user without a key alone');

-- ── which first-name surface is picked (user 4) ───────────────────────────
set local role authenticated;
set local request.jwt.claim.sub = '44444444-4444-4444-4444-444444444444';
select public.remove_entity('dr-dana-lee');
select public.remove_entity('the-dentist');
select public.remove_entity('j-smith');
select public.forget_entity('priya-nair');
select public.remove_entity('gil-brown');

select is(public.redact_suppressed_text('Dana said hi'), 'someone said hi', '"Dr. Dana Lee" gives the first name "dana"');
select is(public.redact_suppressed_text('Dr said hi'), 'Dr said hi', 'the honorific is not a surface');
select is(public.redact_suppressed_text('The weather is fine'), 'The weather is fine', '"The Dentist" gives no first-name surface');
select is(public.redact_suppressed_text('J called and Smith came'), 'J called and Smith came', '"J. Smith": no initial, no lone surname');
select is(public.redact_suppressed_text('Met J. Smith'), 'Met someone', '"J. Smith" is still matched whole');

-- ── a first name or alias a live entity still carries is not stored ───────
select is(public.redact_suppressed_text('Priya Nair called'), 'someone called', 'forgotten Priya Nair, whole');
select is(public.redact_suppressed_text('Priya called'), 'Priya called', 'another live Priya keeps her first name');
select is(public.redact_suppressed_text('GB called'), 'GB called', 'an alias a live entity carries is not stored');
select is(public.redact_suppressed_text('Gil Brown called'), 'someone called', 'the removed entity''s own name still is');

-- ── titles are skipped, a particle that leads the name is the given name (user 5)
set local request.jwt.claim.sub = '55555555-5555-5555-5555-555555555555';
-- the Forget screen's preview says whether the stored brief will go
reset role;
insert into public.session_briefs (user_id, source_notebook_id, source_revision, brief, audio, sample_rate)
  values ('55555555-5555-5555-5555-555555555555', 'e5555555-0000-0000-0000-000000000001', 3,
          '{"focus":["Bob is coming"],"openingThread":"x","openingLine":"Hi"}', '\x00', 24000);
set local role authenticated;
select is(public.forget_entity_preview('bob-stone')->>'briefDeleted', 'true', 'preview: the brief naming only the first name will be removed');
select is(public.forget_entity_preview('cy-young')->>'briefDeleted', 'false', 'preview: a brief that does not name them stays');
select is((select count(*) from public.session_briefs where user_id = '55555555-5555-5555-5555-555555555555'), 1::bigint, 'the preview deletes nothing');
select public.remove_entity('aunt-priya');
select public.remove_entity('mac-miller');
select public.remove_entity('al-pacino');
select is(public.redact_suppressed_text('Priya called'), 'someone called', '"Aunt Priya" gives the first name "priya"');
select is(public.redact_suppressed_text('Mac called'), 'someone called', '"Mac Miller" gives "mac"');
select is(public.redact_suppressed_text('Al called'), 'someone called', '"Al Pacino" gives "al"');

-- ── isolation ─────────────────────────────────────────────────────────────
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
