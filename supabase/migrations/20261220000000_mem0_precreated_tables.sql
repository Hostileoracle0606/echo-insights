-- Mem0's tables are created here, not by mem0ai at run time, and mem0_ro is
-- read-only for real. After 20261219500000.
--
-- 1. The tables mem0ai 3.3.1 creates (vector_stores/pgvector.ts: _doInitialize
--    and createCol, with the config in mem0.mjs createMem0FromConfig:
--    collectionName mem0_memories, embeddingModelDims 768, no diskann/hnsw so
--    no index), with exactly its DDL, owned by mem0_app:
--      memory_migrations       (id SERIAL PRIMARY KEY, user_id TEXT NOT NULL UNIQUE)
--      mem0_memories           (id UUID PRIMARY KEY, vector vector(768), payload JSONB)
--      mem0_memories_entities  (same; the entity store is "<collection>_entities")
--    mem0ai also runs CREATE EXTENSION IF NOT EXISTS vector; the extension is
--    already installed (20261219000000). The Lambdas no longer run mem0ai's
--    start-up DDL at all (mem0.mjs installNoDdlInit): it connects and nothing
--    else, so a role without CREATE works and the schema never changes at run
--    time.
-- 2. mem0_ro loses CREATE on mem0: USAGE plus SELECT on these tables only.
-- 3. Both roles resolve the vector extension's schema BEFORE mem0
--    (search_path = <vector's schema>, mem0): mem0ai's SQL is unqualified
--    (`::vector`, `<=>`), and a type or operator of the same name created in
--    mem0 must never be picked over the extension's. Table names still
--    resolve to mem0 (none of these exist in the extension's schema).
--
-- Created as mem0_app through a temporary SET membership (by name: GRANT ...
-- TO CURRENT_USER crashes the local Supabase backend), revoked at the end.

do $$
declare
  v_vec text;
  v_prev text := current_user;  -- not RESET ROLE: see 20261219400000
begin
  select n.nspname into v_vec
    from pg_extension e join pg_namespace n on n.oid = e.extnamespace
   where e.extname = 'vector';

  execute format('grant mem0_app to %I with set true, inherit false', current_user);
  set local role mem0_app;
  execute 'create table if not exists mem0.memory_migrations (
             id serial primary key,
             user_id text not null unique
           )';
  execute format('create table if not exists mem0.mem0_memories (
             id uuid primary key,
             vector %I.vector(768),
             payload jsonb
           )', v_vec);
  execute format('create table if not exists mem0.mem0_memories_entities (
             id uuid primary key,
             vector %I.vector(768),
             payload jsonb
           )', v_vec);
  -- Default privileges (20261219400000) cover new tables; these were just
  -- created by mem0_app, so they have them. Stated again for clarity.
  grant select on mem0.memory_migrations, mem0.mem0_memories, mem0.mem0_memories_entities to mem0_ro;
  execute format('set local role %I', v_prev);
  begin
    execute format('revoke mem0_app from %I', current_user);
  exception when others then
    -- Hosted Supabase runs migrations as the CLI login role, which holds its
    -- ADMIN on mem0_app only through postgres: a plain REVOKE there fails with
    -- 'no possible grantors'. Name the grantor, and if that fails too, keep the
    -- membership (the migration user is already the database owner's).
    begin
      execute format('revoke mem0_app from %I granted by postgres', current_user);
    exception when others then
      raise notice 'mem0: % keeps membership in mem0_app (%)', current_user, sqlerrm;
    end;
  end;

  execute format('alter role mem0_app set search_path = %I, mem0', v_vec);
  execute format('alter role mem0_ro set search_path = %I, mem0', v_vec);
end $$;

revoke create on schema mem0 from mem0_ro;
grant usage on schema mem0 to mem0_ro;

-- 4. Ownership and grants are made right even if an earlier run of mem0ai (as
--    either role, before this migration) created a table: CREATE TABLE IF NOT
--    EXISTS above leaves an existing table as it is, and a table mem0_ro owns
--    would stay writable by it. Each of the three goes to mem0_app, mem0_ro
--    loses every privilege on it, and gets SELECT back. Kept as a function so
--    the step can be tested on a mem0_ro-owned table; migration user only.
create function public._mem0_own_tables()
returns void
language plpgsql
set search_path = pg_catalog, pg_temp
as $$
declare
  v_table text;
begin
  -- ALTER ... OWNER needs the privileges of the old owner and SET on the new
  -- one, so both memberships inherit for the length of this call; by name
  -- (GRANT ... TO CURRENT_USER crashes the local Supabase backend).
  execute format('grant mem0_app to %I with set true, inherit true', current_user);
  execute format('grant mem0_ro to %I with set true, inherit true', current_user);
  foreach v_table in array array['memory_migrations', 'mem0_memories', 'mem0_memories_entities'] loop
    if to_regclass('mem0.' || v_table) is not null then
      execute format('alter table mem0.%I owner to mem0_app', v_table);
      execute format('revoke all on table mem0.%I from mem0_ro', v_table);
      execute format('grant select on table mem0.%I to mem0_ro', v_table);
    end if;
  end loop;
  begin
    execute format('revoke mem0_ro from %I', current_user);
  exception when others then
    -- Hosted Supabase runs migrations as the CLI login role, which holds its
    -- ADMIN on mem0_ro only through postgres: a plain REVOKE there fails with
    -- 'no possible grantors'. Name the grantor, and if that fails too, keep the
    -- membership (the migration user is already the database owner's).
    begin
      execute format('revoke mem0_ro from %I granted by postgres', current_user);
    exception when others then
      raise notice 'mem0: % keeps membership in mem0_ro (%)', current_user, sqlerrm;
    end;
  end;
  begin
    execute format('revoke mem0_app from %I', current_user);
  exception when others then
    -- Hosted Supabase runs migrations as the CLI login role, which holds its
    -- ADMIN on mem0_app only through postgres: a plain REVOKE there fails with
    -- 'no possible grantors'. Name the grantor, and if that fails too, keep the
    -- membership (the migration user is already the database owner's).
    begin
      execute format('revoke mem0_app from %I granted by postgres', current_user);
    exception when others then
      raise notice 'mem0: % keeps membership in mem0_app (%)', current_user, sqlerrm;
    end;
  end;
end;
$$;
revoke all on function public._mem0_own_tables() from public, anon, authenticated, service_role;

select public._mem0_own_tables();
