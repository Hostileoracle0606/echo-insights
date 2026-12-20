-- pgTAP tests for 20261220000000_mem0_precreated_tables: mem0ai 3.3.1's tables exist before any Lambda
-- starts (owned by mem0_app, its exact DDL), mem0_ro can only read them, and the search query mem0ai
-- runs works as mem0_ro. The test grants its own user SET on the two roles, by name, inside the
-- rolled-back transaction, so it can act as them.
create extension if not exists pgtap;

begin;
select plan(24);

-- ── the tables, as mem0ai 3.3.1 creates them (pgvector.ts createCol, _doInitialize) ──
select columns_are('mem0', 'mem0_memories', array['id', 'vector', 'payload'], 'mem0_memories: id, vector, payload');
select col_type_is('mem0', 'mem0_memories', 'id', 'uuid', 'id is a uuid');
select col_is_pk('mem0', 'mem0_memories', 'id', 'id is the primary key');
select is((select format_type(a.atttypid, a.atttypmod) from pg_attribute a
            where a.attrelid = 'mem0.mem0_memories'::regclass and a.attname = 'vector'), 'vector(768)',
  'vector is vector(768) (gemini-embedding-001 at 768 dims)');
select col_type_is('mem0', 'mem0_memories', 'payload', 'jsonb', 'payload is jsonb');
select columns_are('mem0', 'mem0_memories_entities', array['id', 'vector', 'payload'], 'the entity store, same shape');
select columns_are('mem0', 'memory_migrations', array['id', 'user_id'], 'memory_migrations: id, user_id');
select is((select string_agg(tableowner, ',' order by tablename) from pg_tables where schemaname = 'mem0'),
  'mem0_app,mem0_app,mem0_app', 'all three are owned by mem0_app');

-- ── mem0_ro: USAGE and SELECT only ───────────────────────────────────────────
select ok(not has_schema_privilege('mem0_ro', 'mem0', 'CREATE'), 'mem0_ro has no CREATE on mem0');
select ok(has_schema_privilege('mem0_ro', 'mem0', 'USAGE'), 'mem0_ro has USAGE on mem0');
select ok(has_table_privilege('mem0_ro', 'mem0.mem0_memories', 'SELECT')
      and not has_table_privilege('mem0_ro', 'mem0.mem0_memories', 'INSERT,UPDATE,DELETE,TRUNCATE'),
  'mem0_ro can read mem0_memories and not write it');
select is((select setconfig[1] from pg_db_role_setting s join pg_roles r on r.oid = s.setrole where r.rolname = 'mem0_app'),
  'search_path=' || (select n.nspname from pg_extension e join pg_namespace n on n.oid = e.extnamespace where e.extname = 'vector') || ', mem0',
  'mem0_app resolves the vector type and operators from the extension''s schema before mem0');

do $$ begin
  execute format('grant mem0_app to %I with set true, inherit false', current_user);
  execute format('grant mem0_ro to %I with set true, inherit false', current_user);
  -- pgTAP's own functions must stay callable as the two roles (rolled back with the test).
  execute format('grant usage on schema %I to mem0_app, mem0_ro',
    (select n.nspname from pg_extension e join pg_namespace n on n.oid = e.extnamespace where e.extname = 'pgtap'));
end $$;

-- A note written as mem0_app, as mem0ai inserts it.
set local role mem0_app;
select set_config('search_path', (select n.nspname from pg_extension e join pg_namespace n on n.oid = e.extnamespace
  where e.extname = 'vector') || ', mem0, ' || current_setting('search_path'), true);
insert into mem0_memories (id, vector, payload)
  values ('7b1c0d1e-0000-4000-8000-000000000001', array_fill(0.1::real, array[768])::vector,
          '{"user_id": "u1", "data": "User has 38 coins", "entryId": "turn-1"}');
reset role;

set local role mem0_ro;
select set_config('search_path', (select n.nspname from pg_extension e join pg_namespace n on n.oid = e.extnamespace
  where e.extname = 'vector') || ', mem0, ' || current_setting('search_path'), true);
select throws_ok($$ create table mem0.shadow (id int) $$, '42501', null, 'mem0_ro cannot create a table in mem0');
select throws_ok($$ create function mem0.f() returns int language sql as 'select 1' $$, '42501', null,
  'mem0_ro cannot create a function in mem0');
select throws_ok($$ create operator mem0.<=> (leftarg = int, rightarg = int, function = int4eq) $$, '42501', null,
  'mem0_ro cannot create an operator in mem0');
select throws_ok($$ create table if not exists memory_migrations (id serial primary key, user_id text not null unique) $$,
  '42501', null, 'mem0ai''s start-up DDL fails for mem0_ro (so the search Lambda skips it)');
select throws_ok($$ insert into mem0_memories (id, vector, payload)
                    values (gen_random_uuid(), array_fill(0.1::real, array[768])::vector, '{}') $$,
  '42501', null, 'mem0_ro cannot write');
-- The query PGVector.search runs (mem0ai 3.3.1), with a user filter.
select results_eq(
  $$ select payload->>'data' from (
       select id, vector <=> (select array_fill(0.1::real, array[768])::vector) as distance, payload
         from mem0_memories where payload->>'user_id' = 'u1' order by distance limit 5) s $$,
  $$ values ('User has 38 coins') $$, 'search works as mem0_ro on the pre-created tables');
select is((select count(*)::int from mem0_memories where payload->>'user_id' = 'u2'), 0, 'and is scoped by the user filter');
reset role;

-- ── a table an earlier run created as mem0_ro is taken back ─────────────────
-- Simulate it: memory_migrations re-made by mem0_ro, which could then write it.
do $$ begin
  execute format('grant mem0_ro to %I with set true, inherit false', current_user);
end $$;
drop table mem0.memory_migrations;
grant create on schema mem0 to mem0_ro;
set local role mem0_ro;
create table mem0.memory_migrations (id serial primary key, user_id text not null unique);
reset role;
revoke create on schema mem0 from mem0_ro;
select is((select tableowner::text from pg_tables where schemaname = 'mem0' and tablename = 'memory_migrations'),
  'mem0_ro', 'starting point: a mem0_ro-owned table, writable by mem0_ro');
select lives_ok($$ select public._mem0_own_tables() $$, 'the migration''s ownership step runs');
select is((select string_agg(tableowner, ',' order by tablename) from pg_tables where schemaname = 'mem0'),
  'mem0_app,mem0_app,mem0_app', 'every Mem0 table is mem0_app''s again');
select ok(not has_table_privilege('mem0_ro', 'mem0.memory_migrations', 'INSERT,UPDATE,DELETE,TRUNCATE')
      and has_table_privilege('mem0_ro', 'mem0.memory_migrations', 'SELECT'),
  'mem0_ro can only read it now');
select ok(not exists (select 1 from information_schema.role_table_grants
                       where grantee = 'mem0_ro' and table_schema = 'mem0' and privilege_type <> 'SELECT'),
  'mem0_ro holds SELECT and nothing else on any Mem0 table');

select * from finish();
rollback;
