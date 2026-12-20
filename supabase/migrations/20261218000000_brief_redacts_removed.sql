-- The session-close brief must never raise a removed or forgotten name.
--
-- redact_forgotten_text reads kind = 'forgotten' alone, on purpose: a plain
-- Remove of "Work" must not rewrite the word in cards (final review C1). The
-- opening brief is different. It is Lumen speaking first, and the transcript
-- (still holding the name unless Forget also erased it) is what the model
-- reads, so a removed project came back in the brief's opening line.
--
-- redact_suppressed_text is the same matcher (_redact_text, the same hashes of
-- the entity's slug, the same capitalization rule for single words) over both
-- kinds. Only the brief's Lambda calls it; nothing stored is rewritten.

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
  select coalesce(array_agg(s.entity_hash), '{}'), coalesce(bool_or(s.match_inside), false),
         coalesce(max(s.name_words), 1)
    into v_hashes, v_inside, v_words
    from public.entity_suppressions s
    where s.user_id = p_uid;
  return public._redact_text(p_text, v_key, v_hashes, v_inside, v_words);
end;
$$;

revoke all on function public.redact_suppressed(uuid, text) from public, anon, authenticated;

create or replace function public.redact_suppressed_text(p_text text)
returns text
language plpgsql
stable
security definer
set search_path = public, pg_temp
as $$
begin
  if auth.uid() is null then
    raise exception 'not authenticated' using errcode = '42501';
  end if;
  if octet_length(coalesce(p_text, '')) > 2097152 then
    raise exception 'text is too large (max 2097152 bytes)' using errcode = '22023';
  end if;
  return public.redact_suppressed(auth.uid(), p_text);
end;
$$;

revoke all on function public.redact_suppressed_text(text) from public, anon;
grant execute on function public.redact_suppressed_text(text) to authenticated;
