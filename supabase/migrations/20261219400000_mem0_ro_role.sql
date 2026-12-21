-- MP-03: the search Lambda gets its own read-only Mem0 role, and both Mem0
-- roles get a statement timeout and a connection limit. After 20261219300000.
--
-- mem0_ro: SELECT on every table mem0_app creates in mem0 (default
-- privileges), nothing else of Lumen's. It also has CREATE on the mem0
-- schema, for one reason only: mem0ai runs CREATE TABLE IF NOT EXISTS for its
-- tables every time it starts, and Postgres checks CREATE on the schema before
-- it sees the table exists. It cannot insert, update or delete anything in
-- mem0_app's tables. Like mem0_app it has no LOGIN until the owner sets the
-- search Lambda's own secret (echo-insights/mem0-ro-connection):
--   alter role mem0_ro with login password '<from the secret>';
--
-- Default privileges FOR mem0_app can only be set as mem0_app, so the
-- migration grants its own user SET on the role (it already administers it,
-- having created it), sets them, and revokes the membership again.
--
-- Limits: mem0_app 20 connections, statements 20 s (the writing Lambdas run up
-- to 30 s); mem0_ro 10 connections, statements 5 s (search answers within the
-- app's 3.5 s budget anyway).

do $$
begin
  if not exists (select 1 from pg_roles where rolname = 'mem0_ro') then
    create role mem0_ro nologin;
  end if;
end $$;

grant usage, create on schema mem0 to mem0_ro;
do $$
declare
  v_schema text;
  v_path text;
begin
  select n.nspname into v_schema
    from pg_extension e join pg_namespace n on n.oid = e.extnamespace
   where e.extname = 'vector';
  execute format('grant usage on schema %I to mem0_ro', v_schema);
  execute format('alter role mem0_ro set search_path = mem0, %I', v_schema);
end $$;

-- By name, not CURRENT_USER: Supabase's role hooks crash the backend on a
-- GRANT ... TO CURRENT_USER (seen on the local 17.6 image).
do $$ begin execute format('grant mem0_app to %I with set true, inherit false', current_user); end $$;
-- Remember the migration role: on hosted Supabase the CLI logs in as
-- cli_login_postgres and runs migrations after SET ROLE postgres, so RESET ROLE
-- would drop to the login role (no CREATEROLE, no ADMIN on mem0_app) and every
-- statement after it would fail or create objects with the wrong owner.
select set_config('lumen.migration_role', current_user, false);
set role mem0_app;
alter default privileges in schema mem0 grant select on tables to mem0_ro;
-- Tables Mem0 already created (mem0_app owns them).
do $$
declare
  v_table text;
begin
  for v_table in select tablename from pg_tables where schemaname = 'mem0' and tableowner = 'mem0_app' loop
    execute format('grant select on mem0.%I to mem0_ro', v_table);
  end loop;
end $$;
do $$ begin execute format('set role %I', current_setting('lumen.migration_role')); end $$;
do $$
begin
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
end $$;

alter role mem0_app connection limit 20;
alter role mem0_app set statement_timeout = '20s';
alter role mem0_ro connection limit 10;
alter role mem0_ro set statement_timeout = '5s';

revoke all on schema mem0 from anon, authenticated;
