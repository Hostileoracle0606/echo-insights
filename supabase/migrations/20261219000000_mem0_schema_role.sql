-- MP-02: Mem0 gets its own schema and database role.
--
-- mem0ai's pgvector store has no schema option: it creates its tables
-- (mem0_memories, mem0_memories_entities, memory_migrations) unqualified, so
-- they land in the first schema on the connection's search_path. Connecting as
-- mem0_app, whose search_path starts with mem0, keeps them out of public (where
-- they would sit beside user data and trip the deletion guard) and gives the
-- Lambda no access to Lumen's tables.
--
-- The role is created without LOGIN and without a password. Turning it on is
-- part of setting the mem0-db-connection secret, done by the owner:
--   alter role mem0_app with login password '<from the secret>';

create extension if not exists vector;

create schema if not exists mem0;

do $$
begin
  if not exists (select 1 from pg_roles where rolname = 'mem0_app') then
    create role mem0_app nologin;
  end if;
end $$;

revoke all on schema mem0 from public;
grant usage, create on schema mem0 to mem0_app;

-- The vector type and its operators live with the extension; the role needs to
-- resolve them, not to read anything else there.
do $$
declare
  v_schema text;
begin
  select n.nspname into v_schema
    from pg_extension e join pg_namespace n on n.oid = e.extnamespace
   where e.extname = 'vector';
  execute format('grant usage on schema %I to mem0_app', v_schema);
  execute format('alter role mem0_app set search_path = mem0, %I', v_schema);
end $$;

-- The API roles never see Mem0's schema. Tables mem0_app creates are its own
-- and grant nothing to anyone else unless it does so.
revoke all on schema mem0 from anon, authenticated;
