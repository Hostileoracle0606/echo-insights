-- The first conversation before an account, and plans.
--
-- A first conversation runs under an anonymous Supabase user (a guest). Its
-- words stay on the phone until there is an account. A guest may start a few
-- live sessions and pay for a plan, and nothing else: it cannot make a
-- notebook, and unused guests are removed after a week.
--
-- plans holds what Stripe says of a subscription: ids and a status, no card
-- or address. Only the billing and stripe-webhook functions write it.

-- 1. Guests ----------------------------------------------------------------

create policy "guests hold no notebooks" on public.notebooks
  as restrictive for insert to authenticated
  with check (coalesce((auth.jwt() ->> 'is_anonymous')::boolean, false) = false);

create table public.guest_conversations (
  user_id uuid primary key references auth.users (id) on delete cascade,
  starts int not null default 0
);
alter table public.guest_conversations enable row level security;
revoke all on public.guest_conversations from anon, authenticated;

-- Counts one start for the calling guest. False once it has had three (one
-- conversation, and room for a dropped connection), or for anyone else.
create function public.start_guest_conversation()
returns boolean
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_starts int;
begin
  if not exists (select 1 from auth.users where id = auth.uid() and is_anonymous) then
    return false;
  end if;
  insert into public.guest_conversations as g (user_id, starts) values (auth.uid(), 1)
  on conflict (user_id) do update set starts = g.starts + 1
  returning starts into v_starts;
  return v_starts <= 3;
end;
$$;
revoke all on function public.start_guest_conversation() from public, anon;
grant execute on function public.start_guest_conversation() to authenticated;

-- 2. Plans -----------------------------------------------------------------

create table public.plans (
  user_id uuid primary key references auth.users (id) on delete cascade,
  customer_id text not null unique,
  subscription_id text,
  status text not null default 'none',
  current_period_end timestamptz,
  updated_at timestamptz not null default now()
);
alter table public.plans enable row level security;
revoke all on public.plans from anon, authenticated;
grant select, insert on public.plans to service_role;

-- A failed renewal (past_due) is given time to be fixed.
create function public._plan_is_live(p_status text)
returns boolean language sql immutable set search_path = pg_temp
as $$ select p_status in ('active', 'trialing', 'past_due') $$;
revoke all on function public._plan_is_live(text) from public, anon, authenticated;

create function public.has_plan()
returns boolean
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select exists (select 1 from public.plans
                  where user_id = auth.uid() and public._plan_is_live(status));
$$;
revoke all on function public.has_plan() from public, anon;
grant execute on function public.has_plan() to authenticated;

-- What Stripe says now. An ended old subscription never overwrites a live one
-- of the same customer.
create function public.save_plan(
  p_customer text, p_subscription text, p_status text, p_period_end timestamptz)
returns void
language sql
security definer
set search_path = public, pg_temp
as $$
  update public.plans
     set subscription_id = p_subscription, status = p_status,
         current_period_end = p_period_end, updated_at = now()
   where customer_id = p_customer
     and (subscription_id is null or subscription_id = p_subscription
          or not public._plan_is_live(status) or public._plan_is_live(p_status));
$$;
revoke all on function public.save_plan(text, text, text, timestamptz) from public, anon, authenticated;
grant execute on function public.save_plan(text, text, text, timestamptz) to service_role;

-- A guest's plan becomes the account's.
create function public.move_plan(p_from uuid, p_to uuid)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  delete from public.plans where user_id = p_to and not public._plan_is_live(status);
  update public.plans set user_id = p_to, updated_at = now() where user_id = p_from;
end;
$$;
revoke all on function public.move_plan(uuid, uuid) from public, anon, authenticated;
grant execute on function public.move_plan(uuid, uuid) to service_role;

-- 3. Guests nobody came back to --------------------------------------------

create function public.remove_old_guests()
returns void
language sql
security definer
set search_path = public, pg_temp
as $$
  delete from auth.users u
   where u.is_anonymous and u.created_at < now() - interval '7 days'
     and not exists (select 1 from public.plans p
                      where p.user_id = u.id and public._plan_is_live(p.status));
$$;
revoke all on function public.remove_old_guests() from public, anon, authenticated;
select cron.schedule('remove-old-guests', '23 4 * * *', 'select public.remove_old_guests()');
