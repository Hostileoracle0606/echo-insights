-- pgTAP: Mem0 has its own schema and role (20261219000000_mem0_schema_role.sql).
-- mem0ai creates its tables unqualified, so mem0_app's search path decides where
-- they land. Checked through the catalog: switching to the role inside a test
-- is not possible here. Run: supabase test db
create extension if not exists pgtap;

begin;
select plan(7);

select has_schema('mem0', 'the mem0 schema exists');
select is((select rolcanlogin from pg_roles where rolname = 'mem0_app'), false,
  'mem0_app cannot log in until the owner sets its password');
select is((select setconfig[1] like 'search_path=mem0,%' from pg_db_role_setting s
             join pg_roles r on r.oid = s.setrole where r.rolname = 'mem0_app'), true,
  'mem0_app''s search path starts with mem0, so unqualified Mem0 tables land there');
select ok(has_schema_privilege('mem0_app', 'mem0', 'CREATE'),
  'mem0_app can create its tables in mem0');
select ok(not has_schema_privilege('mem0_app', 'public', 'CREATE'),
  'mem0_app cannot create tables in public');
select ok(not has_table_privilege('mem0_app', 'public.journal_entries', 'SELECT'),
  'mem0_app cannot read journal entries');
select ok(not has_schema_privilege('authenticated', 'mem0', 'USAGE'),
  'signed-in API users cannot reach the mem0 schema');

select * from finish();
rollback;
