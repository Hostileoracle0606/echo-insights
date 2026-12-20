-- The app can show that Mem0 recall is paused for this user. After 20261220100000.
--
-- An erasure of the user's Mem0 store that failed 10 times is retried every 6
-- hours (20261219300000) and keeps Mem0 recall and backfill off for that user
-- (mem0_recall_blocked) until it succeeds, which may need someone to fix it by
-- hand (the Mem0ErasureStuck alarm). Until now the user could not tell.
-- mem0_recall_status() returns, for the caller only:
--   blocked  any erasure of their store is open (recall and backfill wait);
--   paused   one of them reached the attempt cap: the app shows "Memory recall
--            is paused; we're looking into it."
-- Read-only, ids and counts only.

create function public.mem0_recall_status()
returns jsonb
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select jsonb_build_object(
    'blocked', auth.uid() is null or exists (
      select 1 from public.mem0_erasures e where e.user_id = auth.uid() and e.done_at is null),
    'paused', auth.uid() is not null and exists (
      select 1 from public.mem0_erasures e
       where e.user_id = auth.uid() and e.done_at is null and e.attempts >= 10));
$$;
revoke all on function public.mem0_recall_status() from public, anon;
grant execute on function public.mem0_recall_status() to authenticated;
