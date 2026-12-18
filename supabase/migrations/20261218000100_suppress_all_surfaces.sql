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

-- The given name of a person's name slug. Leading honorifics and relationship
-- or role titles ("dr", "aunt", "pastor") are skipped, and so are leading
-- stopwords and one-letter initials; a title leaves one token enough ("aunt-
-- priya" gives "priya"), stopwords and initials do not ("the-dentist" and
-- "j-smith" give nothing, the whole name being stored already). A particle is
-- never skipped when it leads: "mac-miller" gives "mac", "al-pacino" gives
-- "al" (over-redaction is accepted); one after the first real token is just
-- not the first token.
create function public._first_given_token(p_slug text)
returns text
language plpgsql
immutable
set search_path = public, pg_temp
as $$
declare
  c_title constant text[] := array[
    'dr', 'mr', 'mrs', 'ms', 'mx', 'miss', 'mister', 'prof', 'professor', 'sir', 'madam', 'madame',
    'monsieur', 'mme', 'dame', 'lord', 'lady', 'rev', 'reverend', 'fr', 'sr', 'jr', 'st', 'saint',
    'doctor', 'coach', 'captain', 'capt', 'aunt', 'auntie', 'aunty', 'uncle', 'grandma', 'grandpa',
    'grandmother', 'grandfather', 'granny', 'nana', 'nanna', 'papa', 'mama', 'mom', 'mum', 'dad',
    'pastor', 'father', 'mother', 'brother', 'sister', 'judge', 'officer', 'nurse', 'chef', 'rabbi',
    'imam', 'sheikh', 'cousin', 'detective', 'sergeant', 'sgt', 'senator', 'president', 'mayor'];
  c_stop constant text[] := array['the', 'my', 'our', 'a', 'an', 'of', 'and'];
  v_toks text[] := array_remove(string_to_array(coalesce(p_slug, ''), '-'), '');
  v_i int := 1;
  v_titled boolean := false;
begin
  while v_i <= coalesce(cardinality(v_toks), 0) loop
    if v_toks[v_i] = any(c_title) then
      v_titled := true;
    elsif not (v_toks[v_i] = any(c_stop) or char_length(v_toks[v_i]) < 2) then
      exit;
    end if;
    v_i := v_i + 1;
  end loop;
  if cardinality(v_toks) - v_i + 1 < (case when v_titled then 1 else 2 end) then
    return null;
  end if;
  return v_toks[v_i];
end;
$$;

-- Every slug the entity goes by, read before the core removes the rows: the
-- id and the name's slug always; each alias and, for a person, the first
-- given name unless another live entity of the user still carries that slug
-- (by name, first name or alias), so forgetting one Priya leaves another
-- live Priya in briefs. Another row with the same name or id is the same
-- person under another id, not a carrier.
create function public._suppression_surfaces(p_uid uuid, p_entity_id text)
returns text[]
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  with mine as (
    select e.name, e.type, e.metadata from public.entities e
    where e.user_id = p_uid and e.id = p_entity_id
  ),
  hard as (
    select p_entity_id as s
    union select public._slugify(name) from mine
  ),
  soft as (
    select public._slugify(a) as s from mine,
      jsonb_array_elements_text(
        case when jsonb_typeof(metadata -> 'aliases') = 'array' then metadata -> 'aliases' else '[]'::jsonb end
      ) a
    union select public._first_given_token(public._slugify(name)) from mine where type = 'person'
  ),
  others as (
    select e.id, e.name, e.type, e.metadata from public.entities e
    where e.user_id = p_uid and e.id <> p_entity_id
      and public._slugify(e.name) not in (select s from hard)
  ),
  carried as (
    select public._slugify(name) as s from others
    union select public._first_given_token(public._slugify(name)) from others where type = 'person'
    union select public._slugify(a) from others,
      jsonb_array_elements_text(
        case when jsonb_typeof(metadata -> 'aliases') = 'array' then metadata -> 'aliases' else '[]'::jsonb end
      ) a
  )
  select coalesce(array_agg(distinct s), '{}') from (
    select s from hard
    union select s from soft where s not in (select s from carried where s is not null)
  ) x where s is not null and s <> '';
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
returns int
language plpgsql
security definer
set search_path = public, extensions, pg_temp
as $$
declare
  v_key bytea := '\x00'::bytea;
  v_hashes text[] := array(select encode(hmac(convert_to(s, 'UTF8'), '\x00'::bytea, 'sha256'), 'hex') from unnest(p_slugs) s);
  v_inside boolean := exists (select 1 from unnest(p_slugs) s where public._no_word_gaps(s));
  v_words int := (select coalesce(max(public._slug_words(s)), 1) from unnest(p_slugs) s);
  v_n int;
begin
  delete from public.session_briefs b
   where b.user_id = p_uid
     and public._forget_mentions(b.brief, v_key, v_hashes, v_inside, v_words, p_entity_id);
  get diagnostics v_n = row_count;
  return v_n;
end;
$$;

-- True when a stored brief names the entity by any of p_slugs: what
-- _drop_brief_naming would delete, without deleting it.
create function public._brief_names_entity(p_uid uuid, p_entity_id text, p_slugs text[])
returns boolean
language sql
stable
security definer
set search_path = public, extensions, pg_temp
as $$
  select exists (
    select 1 from public.session_briefs b
    where b.user_id = p_uid
      and public._forget_mentions(
        b.brief, '\x00'::bytea,
        array(select encode(hmac(convert_to(s, 'UTF8'), '\x00'::bytea, 'sha256'), 'hex') from unnest(p_slugs) s),
        exists (select 1 from unnest(p_slugs) s where public._no_word_gaps(s)),
        (select coalesce(max(public._slug_words(s)), 1) from unnest(p_slugs) s),
        p_entity_id)
  );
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
  v_before int;
begin
  if v_uid is null then
    raise exception 'not authenticated' using errcode = '42501';
  end if;
  perform 1 from public.notebooks where user_id = v_uid order by id for update;
  v_slugs := public._suppression_surfaces(v_uid, p_entity_id);
  select count(*) into v_before from public.session_briefs where user_id = v_uid;
  v_result := public._remove_entity_outer(p_entity_id);
  perform public._suppress_surfaces(v_uid, v_slugs, 'removed');
  perform public._drop_brief_naming(v_uid, p_entity_id, v_slugs);
  return v_result || jsonb_build_object('briefDeleted',
    (select count(*) from public.session_briefs where user_id = v_uid) < v_before);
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
  v_before int;
begin
  if v_uid is null then
    raise exception 'not authenticated' using errcode = '42501';
  end if;
  perform 1 from public.notebooks where user_id = v_uid order by id for update;
  v_slugs := public._suppression_surfaces(v_uid, p_entity_id);
  select count(*) into v_before from public.session_briefs where user_id = v_uid;
  v_result := public._forget_entity_outer(p_entity_id);
  perform public._suppress_surfaces(v_uid, v_slugs, 'forgotten');
  perform public._drop_brief_naming(v_uid, p_entity_id, v_slugs);
  -- By count, not the core's flag: that is read before the core's own
  -- deletes, and the ones deleted here have to show too.
  return v_result || jsonb_build_object('briefDeleted',
    (select count(*) from public.session_briefs where user_id = v_uid) < v_before);
end;
$$;

-- A string in p_json that redact_suppressed would change.
create function public._json_mentions_suppressed(p_uid uuid, p_json jsonb)
returns boolean
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select exists (
    select 1 from jsonb_path_query(p_json, 'strict $.**') v
    where jsonb_typeof(v) = 'string'
      and public.redact_suppressed(p_uid, v #>> '{}') is distinct from (v #>> '{}')
  );
$$;
revoke all on function public._json_mentions_suppressed(uuid, jsonb) from public, anon, authenticated;

-- save_session_brief: 20261116000000's body, with the save-time guard on the
-- brief's own matcher (removed, forgotten, brief_name_hashes).
create or replace function public.save_session_brief(
  p_notebook_id uuid,
  p_source_revision bigint,
  p_brief jsonb,
  p_audio_base64 text,
  p_sample_rate int
) returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  c_max_audio_bytes  constant int := 2097152;  -- 2 MiB decoded
  c_max_audio_chars  constant int := 2796204;  -- base64 length of 2 MiB (4/3 rounded up)
  c_max_sample_rate  constant int := 192000;
  c_max_focus_items  constant int := 10;
  c_max_focus_chars  constant int := 500;
  c_max_thread_chars constant int := 1000;
  c_max_line_chars   constant int := 160;
  v_uid uuid := auth.uid();
  v_line text;
  v_thread text;
  v_brief jsonb;
  v_audio bytea;
  v_saved uuid;
  v_hash text;
  v_existing record;
begin
  if v_uid is null then
    return jsonb_build_object('status', 'rejected', 'code', 'notFound');
  end if;

  if p_source_revision is null then
    raise exception 'source revision is required' using errcode = '22023';
  end if;

  if jsonb_typeof(p_brief) is distinct from 'object' then
    raise exception 'brief must be an object' using errcode = '22023';
  end if;

  v_line := btrim(coalesce(p_brief->>'openingLine', ''), E' \t\r\n');
  if jsonb_typeof(p_brief->'openingLine') is distinct from 'string'
     or v_line = '' or char_length(v_line) > c_max_line_chars then
    raise exception 'openingLine must be 1 to % characters', c_max_line_chars using errcode = '22023';
  end if;

  if p_brief->'openingThread' is null or jsonb_typeof(p_brief->'openingThread') = 'null' then
    v_thread := '';
  elsif jsonb_typeof(p_brief->'openingThread') <> 'string' then
    raise exception 'openingThread must be a string' using errcode = '22023';
  else
    v_thread := p_brief->>'openingThread';
    if char_length(v_thread) > c_max_thread_chars then
      raise exception 'openingThread must be at most % characters', c_max_thread_chars using errcode = '22023';
    end if;
  end if;

  if p_brief->'focus' is not null and jsonb_typeof(p_brief->'focus') <> 'null' then
    if jsonb_typeof(p_brief->'focus') <> 'array' then
      raise exception 'focus must be an array' using errcode = '22023';
    end if;
    if jsonb_array_length(p_brief->'focus') > c_max_focus_items then
      raise exception 'focus must have at most % items', c_max_focus_items using errcode = '22023';
    end if;
    if exists (select 1 from jsonb_array_elements(p_brief->'focus') f
               where jsonb_typeof(f) is distinct from 'string'
                  or char_length(f #>> '{}') > c_max_focus_chars) then
      raise exception 'focus items must be strings of at most % characters', c_max_focus_chars
        using errcode = '22023';
    end if;
  end if;

  if p_sample_rate is null or p_sample_rate <= 0 or p_sample_rate > c_max_sample_rate then
    raise exception 'sample rate must be between 1 and %', c_max_sample_rate using errcode = '22023';
  end if;

  if char_length(coalesce(p_audio_base64, '')) > c_max_audio_chars then
    raise exception 'audio is too large (max % bytes)', c_max_audio_bytes using errcode = '22023';
  end if;
  -- LM-56: no audio (null or '') is allowed. The app saves a brief without
  -- audio when its opening line, with the real names back, can't be spoken
  -- (too long for speech, or refused by the speak check). An empty clip is
  -- never playable (get_session_brief returns audioBase64 '' and the app
  -- plays the standard clip), but the brief's text carries forward.
  if coalesce(p_audio_base64, '') = '' then
    v_audio := ''::bytea;
  else
    begin
      v_audio := decode(p_audio_base64, 'base64');
    exception when others then
      raise exception 'audio is not valid base64' using errcode = '22023';
    end;
    if v_audio is null or octet_length(v_audio) = 0 then
      raise exception 'audio is empty' using errcode = '22023';
    end if;
    if octet_length(v_audio) > c_max_audio_bytes then
      raise exception 'audio is too large (max % bytes)', c_max_audio_bytes using errcode = '22023';
    end if;
  end if;

  perform 1
    from public.notebooks
    where id = p_notebook_id and user_id = v_uid
    for update;

  if not found then
    return jsonb_build_object('status', 'rejected', 'code', 'notFound');
  end if;

  v_brief := jsonb_build_object(
    'focus', case when jsonb_typeof(p_brief->'focus') = 'array'
                  then p_brief->'focus' else '[]'::jsonb end,
    'openingThread', v_thread,
    'openingLine', v_line);

  -- LM-49 (R10): the audio already speaks whatever the text says, so a brief
  -- that names someone the user forgot or removed (by any surface the brief's
  -- redaction knows) is not saved at all, so one made before a Remove can't
  -- be stored after it. The previous
  -- brief stays, and 'unchanged' tells the runtime not to retry.
  if public._json_mentions_suppressed(v_uid, v_brief) then
    return jsonb_build_object('status', 'suppressed');
  end if;

  -- LM-102: the key is (user, notebook, source revision); what is stored under
  -- it is a hash of the normalised brief, never the brief again.
  v_hash := encode(sha256(convert_to(v_brief::text, 'UTF8')), 'hex');

  select sb.source_notebook_id, sb.source_revision, sb.payload_hash into v_existing
    from public.session_briefs sb
    where sb.user_id = v_uid;
  if found
     and v_existing.source_notebook_id is not distinct from p_notebook_id
     and v_existing.source_revision = p_source_revision then
    if v_existing.payload_hash is null then
      -- Saved before the ledger existed: adopt this payload as the key's hash.
      update public.session_briefs set payload_hash = v_hash where user_id = v_uid;
    elsif v_existing.payload_hash <> v_hash then
      return jsonb_build_object('status', 'rejected', 'code', 'keyReused');
    end if;
    return jsonb_build_object('status', 'unchanged');
  end if;

  insert into public.session_briefs as sb
      (user_id, source_notebook_id, source_revision, brief, audio, sample_rate,
       created_at, played_at, payload_hash)
    values
      (v_uid, p_notebook_id, p_source_revision, v_brief, v_audio, p_sample_rate,
       now(), null, v_hash)
  on conflict (user_id) do update
    set source_notebook_id = excluded.source_notebook_id,
        source_revision = excluded.source_revision,
        brief = excluded.brief,
        audio = excluded.audio,
        sample_rate = excluded.sample_rate,
        created_at = now(),
        played_at = null,
        payload_hash = excluded.payload_hash
    where sb.user_id = v_uid
      and (sb.source_notebook_id is distinct from excluded.source_notebook_id
           or sb.source_revision < excluded.source_revision)
  returning sb.user_id into v_saved;

  if v_saved is null then
    return jsonb_build_object('status', 'unchanged');
  end if;
  return jsonb_build_object('status', 'saved');
end;
$$;

-- The Forget screen's "your briefing will be removed" line: the core's flag
-- OR the same surfaces and matcher the wrapper deletes by.
alter function public.forget_entity_preview(text) rename to _forget_entity_preview_outer;

create function public.forget_entity_preview(p_entity_id text)
returns jsonb
language plpgsql
stable
security definer
set search_path = public, extensions, pg_temp
as $$
declare
  v_uid uuid := auth.uid();
  v_result jsonb;
begin
  if v_uid is null then
    raise exception 'not authenticated' using errcode = '42501';
  end if;
  v_result := public._forget_entity_preview_outer(p_entity_id);
  return v_result || jsonb_build_object('briefDeleted',
    coalesce((v_result ->> 'briefDeleted')::boolean, false)
    or public._brief_names_entity(v_uid, p_entity_id, public._suppression_surfaces(v_uid, p_entity_id)));
end;
$$;

revoke all on function public._first_given_token(text) from public, anon, authenticated;
revoke all on function public._suppression_surfaces(uuid, text) from public, anon, authenticated;
revoke all on function public._suppress_surfaces(uuid, text[], text) from public, anon, authenticated;
revoke all on function public._brief_names_entity(uuid, text, text[]) from public, anon, authenticated;
revoke all on function public._forget_entity_preview_outer(text) from public, anon, authenticated;
revoke all on function public._drop_brief_naming(uuid, text, text[]) from public, anon, authenticated;
revoke all on function public._remove_entity_outer(text) from public, anon, authenticated;
revoke all on function public._forget_entity_outer(text) from public, anon, authenticated;
revoke all on function public.remove_entity(text) from public, anon;
grant execute on function public.remove_entity(text) to authenticated;
revoke all on function public.forget_entity(text) from public, anon;
grant execute on function public.forget_entity(text) to authenticated;

-- One time: a stored brief that redact_suppressed would change is deleted.
-- Earlier removals have no brief_name_hashes rows, so they are covered by
-- their id slug only (an older random id or an alias is not).
delete from public.session_briefs b where public._json_mentions_suppressed(b.user_id, b.brief)
  and exists (select 1 from public.suppression_keys k where k.user_id = b.user_id);
revoke all on function public.save_session_brief(uuid, bigint, jsonb, text, int) from public, anon;
grant execute on function public.save_session_brief(uuid, bigint, jsonb, text, int) to authenticated;
revoke all on function public.forget_entity_preview(text) from public, anon;
grant execute on function public.forget_entity_preview(text) to authenticated;
