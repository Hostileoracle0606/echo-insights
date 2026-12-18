-- Remove and Forget suppress everything the entity goes by, and Remove drops
-- a stored brief that names it. After 20261218000000 and 20261112300000.
--
-- Until now remove_entity stored only the hash of the entity's id (name_words
-- left at its default of 3), and never touched session_briefs, so:
--   * an entity under an older random id (e-<millis>), a renamed one, or one
--     known by an alias was not matched in text;
--   * a name of four or more words was not matched whole;
--   * a stored brief that already named the entity kept opening the next
--     conversation;
--   * a person said as "Dana" alone (for "Dana Whitfield") was never matched.
--
-- Both remove_entity and forget_entity are wrapped (as 20261112100000 did):
-- the wrapper reads what the entity is called before the core deletes it,
-- then stores a keyed hash for each surface (the id, the name's slug, each
-- alias's slug and, for a person, the first-name token), with name_words from
-- the longest of them, and deletes a stored brief that names any of them.
--
-- These hashes go in their own table, brief_name_hashes, read only by
-- redact_suppressed (the brief's input). They are not entity_suppressions
-- rows: those also keep ids out of the graph on commit and drive Forget's
-- rewrite of stored text, and a first name must not do that to another
-- person who shares it (two Priyas). Over-redaction is accepted for the
-- brief: a first name or alias is redacted from its input wherever it appears.

create table public.brief_name_hashes (
  user_id      uuid not null references auth.users(id) on delete cascade,
  name_hash    text not null,
  match_inside boolean not null default false,
  name_words   smallint not null default 1,
  primary key (user_id, name_hash)
);
alter table public.brief_name_hashes enable row level security;
revoke all on table public.brief_name_hashes from anon, authenticated;

-- The brief's matcher: every suppression, and these.
create or replace function public.redact_suppressed(p_uid uuid, p_text text)
returns text
language plpgsql
stable
security definer
set search_path = public, extensions, pg_temp
as $$
declare
  v_key bytea;
  v_hashes text[];
  v_inside boolean;
  v_words int;
begin
  if p_text is null or p_text = '' then
    return p_text;
  end if;
  select k.key into v_key from public.suppression_keys k where k.user_id = p_uid;
  if v_key is null then
    return p_text;
  end if;
  select coalesce(array_agg(h), '{}'), coalesce(bool_or(i), false), coalesce(max(w), 1)
    into v_hashes, v_inside, v_words
    from (
      select s.entity_hash as h, s.match_inside as i, s.name_words::int as w
        from public.entity_suppressions s where s.user_id = p_uid
      union all
      select b.name_hash, b.match_inside, b.name_words::int
        from public.brief_name_hashes b where b.user_id = p_uid
    ) all_hashes;
  return public._redact_text(p_text, v_key, v_hashes, v_inside, v_words);
end;
$$;
revoke all on function public.redact_suppressed(uuid, text) from public, anon, authenticated;

-- Every slug the entity goes by, read before the core removes the rows.
create function public._suppression_surfaces(p_uid uuid, p_entity_id text)
returns text[]
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select coalesce(array_agg(distinct s), '{}') from (
    select p_entity_id as s
    union select public._slugify(e.name) from public.entities e
      where e.user_id = p_uid and e.id = p_entity_id
    union select public._slugify(a) from public.entities e,
      jsonb_array_elements_text(
        case when jsonb_typeof(e.metadata -> 'aliases') = 'array' then e.metadata -> 'aliases' else '[]'::jsonb end
      ) a
      where e.user_id = p_uid and e.id = p_entity_id
    -- A person is also said by the first name alone.
    union select split_part(public._slugify(e.name), '-', 1) from public.entities e
      where e.user_id = p_uid and e.id = p_entity_id and e.type = 'person'
  ) x where s <> '';
$$;

-- Stores each slug in brief_name_hashes. [p_kind] is unused but kept so the
-- wrappers read alike: the brief redacts removed and forgotten the same way.
create function public._suppress_surfaces(p_uid uuid, p_slugs text[], p_kind text)
returns void
language plpgsql
security definer
set search_path = public, extensions, pg_temp
as $$
begin
  insert into public.brief_name_hashes (user_id, name_hash, match_inside, name_words)
    select p_uid, public._suppression_hash(p_uid, s), public._no_word_gaps(s),
           greatest(public._slug_words(s), 1)
    from unnest(p_slugs) s
    on conflict (user_id, name_hash) do update
      set match_inside = public.brief_name_hashes.match_inside or excluded.match_inside,
          name_words = greatest(public.brief_name_hashes.name_words, excluded.name_words);
end;
$$;

-- A stored brief (its audio goes with it) that names the entity by any surface.
create function public._drop_brief_naming(p_uid uuid, p_entity_id text, p_slugs text[])
returns void
language plpgsql
security definer
set search_path = public, extensions, pg_temp
as $$
declare
  v_key bytea := '\x00'::bytea;
  v_hashes text[] := array(select encode(hmac(convert_to(s, 'UTF8'), '\x00'::bytea, 'sha256'), 'hex') from unnest(p_slugs) s);
  v_inside boolean := exists (select 1 from unnest(p_slugs) s where public._no_word_gaps(s));
  v_words int := (select coalesce(max(public._slug_words(s)), 1) from unnest(p_slugs) s);
begin
  delete from public.session_briefs b
   where b.user_id = p_uid
     and public._forget_mentions(b.brief, v_key, v_hashes, v_inside, v_words, p_entity_id);
end;
$$;

alter function public.remove_entity(text) rename to _remove_entity_outer;
alter function public.forget_entity(text) rename to _forget_entity_outer;

create function public.remove_entity(p_entity_id text)
returns jsonb
language plpgsql
security definer
set search_path = public, extensions, pg_temp
as $$
declare
  v_uid uuid := auth.uid();
  v_slugs text[];
  v_result jsonb;
begin
  if v_uid is null then
    raise exception 'not authenticated' using errcode = '42501';
  end if;
  perform 1 from public.notebooks where user_id = v_uid order by id for update;
  v_slugs := public._suppression_surfaces(v_uid, p_entity_id);
  v_result := public._remove_entity_outer(p_entity_id);
  perform public._suppress_surfaces(v_uid, v_slugs, 'removed');
  perform public._drop_brief_naming(v_uid, p_entity_id, v_slugs);
  return v_result;
end;
$$;

create function public.forget_entity(p_entity_id text)
returns jsonb
language plpgsql
security definer
set search_path = public, extensions, pg_temp
as $$
declare
  v_uid uuid := auth.uid();
  v_slugs text[];
  v_result jsonb;
begin
  if v_uid is null then
    raise exception 'not authenticated' using errcode = '42501';
  end if;
  perform 1 from public.notebooks where user_id = v_uid order by id for update;
  v_slugs := public._suppression_surfaces(v_uid, p_entity_id);
  v_result := public._forget_entity_outer(p_entity_id);
  perform public._suppress_surfaces(v_uid, v_slugs, 'forgotten');
  perform public._drop_brief_naming(v_uid, p_entity_id, v_slugs);
  return v_result;
end;
$$;

revoke all on function public._suppression_surfaces(uuid, text) from public, anon, authenticated;
revoke all on function public._suppress_surfaces(uuid, text[], text) from public, anon, authenticated;
revoke all on function public._drop_brief_naming(uuid, text, text[]) from public, anon, authenticated;
revoke all on function public._remove_entity_outer(text) from public, anon, authenticated;
revoke all on function public._forget_entity_outer(text) from public, anon, authenticated;
revoke all on function public.remove_entity(text) from public, anon;
grant execute on function public.remove_entity(text) to authenticated;
revoke all on function public.forget_entity(text) from public, anon;
grant execute on function public.forget_entity(text) to authenticated;
