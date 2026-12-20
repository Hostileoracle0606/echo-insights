-- Mem0 erasures are never dropped. After 20261219200000.
--
-- Until now a row that failed 10 times stayed open but was never claimed
-- again, so a deleted or forgotten person's notes could stay in Mem0 for good
-- with nothing to say so.
--   * retry_after: the 10th and every later failure sets it 6 hours ahead; the
--     claim and the sweep skip a row until then, then take it again (a long
--     back-off, never a drop). Earlier failures are retried by the next sweep,
--     as before.
--   * the sweep wakes the drain while ANY row is open (not only claimable
--     ones), so each drain reports mem0_erasure_health() as CloudWatch metrics
--     and the alarms (infra-stack.ts) fire on a row at the cap or one open
--     longer than 15 minutes.
--   * mem0_erasure_health(): {stuck, overdue} counts, service_role only.

alter table public.mem0_erasures add column retry_after timestamptz;

create or replace function public.claim_mem0_erasures(p_limit int)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v jsonb;
begin
  with c as (
    select e.id from public.mem0_erasures e
     where e.done_at is null
       and (e.retry_after is null or e.retry_after <= now())
       and (e.claimed_at is null or e.claimed_at < now() - interval '2 minutes')
     order by e.id
     limit greatest(1, least(coalesce(p_limit, 20), 200))
       for update skip locked
  ), u as (
    update public.mem0_erasures e set claimed_at = now()
      from c where e.id = c.id
    returning e.id, e.user_id, e.kind, e.target
  )
  select coalesce(jsonb_agg(jsonb_build_object('id', u.id, 'userId', u.user_id, 'kind', u.kind, 'target', u.target)
                            order by u.id), '[]'::jsonb)
    into v from u;
  return v;
end;
$$;
revoke all on function public.claim_mem0_erasures(int) from public, anon, authenticated;
grant execute on function public.claim_mem0_erasures(int) to service_role;

-- 20261219200000's body (person re-flags the rebuild), plus the back-off.
create or replace function public.finish_mem0_erasure(p_id bigint, p_error text default null)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_row public.mem0_erasures;
begin
  update public.mem0_erasures
     set done_at     = case when p_error is null then now() else done_at end,
         last_error  = case when p_error is null then null else left(p_error, 500) end,
         attempts    = case when p_error is null then attempts else attempts + 1 end,
         claimed_at  = case when p_error is null then claimed_at else null end,
         retry_after = case when p_error is not null and attempts + 1 >= 10
                            then now() + interval '6 hours' else retry_after end
   where id = p_id and done_at is null
  returning * into v_row;
  if p_error is null and v_row.kind = 'person' then
    update public.mem0_rebuild_requests
       set requested_at = now(), completed_at = null
     where user_id = v_row.user_id;
  end if;
end;
$$;
revoke all on function public.finish_mem0_erasure(bigint, text) from public, anon, authenticated;
grant execute on function public.finish_mem0_erasure(bigint, text) to service_role;

create or replace function public.mem0_erase_sweep()
returns void language plpgsql security definer set search_path = public, pg_temp as $$
begin
  -- Any open row: a claimable one is drained, and every drain reports health for the alarms.
  if exists (select 1 from public.mem0_erasures e where e.done_at is null) then
    perform public._mem0_wake();
  end if;
end $$;
revoke all on function public.mem0_erase_sweep() from public, anon, authenticated;

create function public.mem0_erasure_health()
returns jsonb
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select jsonb_build_object(
    'stuck', (select count(*) from public.mem0_erasures where done_at is null and attempts >= 10),
    'overdue', (select count(*) from public.mem0_erasures
                 where done_at is null and created_at < now() - interval '15 minutes'));
$$;
revoke all on function public.mem0_erasure_health() from public, anon, authenticated;
grant execute on function public.mem0_erasure_health() to service_role;
