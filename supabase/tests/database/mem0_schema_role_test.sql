-- pgTAP: Mem0 has its own schema and role (20261219000000_mem0_schema_role.sql).
-- mem0ai creates its tables unqualified, so mem0_app's search path decides where
-- they land. Checked through the catalog: switching to the role inside a test
-- is not possible here. Run: supabase test db
create extension if not exists pgtap;

begin;
select plan(17);

select has_schema('mem0', 'the mem0 schema exists');
select is((select rolcanlogin from pg_roles where rolname = 'mem0_app'), false,
  'mem0_app cannot log in until the owner sets its password');
select is((select setconfig[1] like 'search_path=%, mem0' from pg_db_role_setting s
             join pg_roles r on r.oid = s.setrole where r.rolname = 'mem0_app'), true,
  'mem0_app''s search path ends with mem0 (the extension''s schema first, 20261220000000), so unqualified Mem0 tables resolve there');
select ok(has_schema_privilege('mem0_app', 'mem0', 'CREATE'),
  'mem0_app can create its tables in mem0');
select ok(not has_schema_privilege('mem0_app', 'public', 'CREATE'),
  'mem0_app cannot create tables in public');
select ok(not has_table_privilege('mem0_app', 'public.journal_entries', 'SELECT'),
  'mem0_app cannot read journal entries');
select ok(not has_schema_privilege('authenticated', 'mem0', 'USAGE'),
  'signed-in API users cannot reach the mem0 schema');

-- ── mem0_ro: the search Lambda's read-only role (20261219400000) ───────────
select is((select rolcanlogin from pg_roles where rolname = 'mem0_ro'), false,
  'mem0_ro cannot log in until the owner sets its password');
select is((select setconfig @> array['search_path=' || (select substring(c from 'search_path=(.*)') from pg_db_role_setting s2
             join pg_roles r2 on r2.oid = s2.setrole, unnest(s2.setconfig) c where r2.rolname = 'mem0_app' and c like 'search_path=%')]
           from pg_db_role_setting s join pg_roles r on r.oid = s.setrole where r.rolname = 'mem0_ro'), true,
  'mem0_ro resolves Mem0''s tables the same way as mem0_app');
select is((select defaclacl::text from pg_default_acl
            where defaclrole = 'mem0_app'::regrole and defaclnamespace = 'mem0'::regnamespace and defaclobjtype = 'r'),
  '{mem0_ro=r/mem0_app}', 'every table mem0_app creates in mem0 is readable (SELECT only) by mem0_ro');
select ok(not has_table_privilege('mem0_ro', 'public.journal_entries', 'SELECT'),
  'mem0_ro cannot read journal entries');
select ok(not has_schema_privilege('mem0_ro', 'public', 'CREATE'), 'mem0_ro cannot create tables in public');
select ok(not pg_has_role('postgres', 'mem0_app', 'SET'), 'the migration''s temporary SET membership is gone');
select is((select rolconnlimit from pg_roles where rolname = 'mem0_app'), 20, 'mem0_app has a connection limit');
select is((select rolconnlimit from pg_roles where rolname = 'mem0_ro'), 10, 'mem0_ro has a connection limit');
select ok((select 'statement_timeout=20s' = any (setconfig) from pg_db_role_setting s
             join pg_roles r on r.oid = s.setrole where r.rolname = 'mem0_app'), 'mem0_app statements time out after 20s');
select ok((select 'statement_timeout=5s' = any (setconfig) from pg_db_role_setting s
             join pg_roles r on r.oid = s.setrole where r.rolname = 'mem0_ro'), 'mem0_ro statements time out after 5s');

select * from finish();
rollback;
