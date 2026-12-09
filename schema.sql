-- =====================================================================
--  HandyHub database setup for Supabase
--  Matches the HandyHub web app (index.html, SupabaseBackend).
--
--  How to run:
--    Supabase dashboard > SQL Editor > New query > paste this whole file > Run.
--    Safe to run on a new, empty project. Run it once.
--
--  After running:
--    1. Sign up in the app with your own email.
--    2. Make yourself admin (bottom of this file, section 9).
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1. TABLES
-- ---------------------------------------------------------------------

-- Public profile for every account (names are visible to other signed-in users)
create table public.profiles (
  id           uuid primary key references auth.users(id) on delete cascade,
  full_name    text not null default '',
  role         text not null default 'customer' check (role in ('customer','pro','agent')),
  trade        text,
  ref_code     text unique,                         -- agents only, e.g. AGT-7K2Q
  referred_by  uuid references public.profiles(id) on delete set null,
  is_admin     boolean not null default false,      -- staff access to the admin console
  created_at   timestamptz not null default now()
);

-- Private details: only the owner and admins can read
create table public.profile_private (
  user_id  uuid primary key references public.profiles(id) on delete cascade,
  phone    text
);

-- Service fee tiers. Edit these rows to change pricing; the app reads them live.
create table public.agent_commission_tiers (
  id                serial primary key,
  min_price         numeric not null,
  max_price         numeric,                        -- null = no upper limit
  fee_rate          numeric not null check (fee_rate >= 0 and fee_rate < 1),
  agent_share_rate  numeric not null check (agent_share_rate >= 0 and agent_share_rate <= 1)
);

create table public.jobs (
  id                  uuid primary key default gen_random_uuid(),
  customer_id         uuid not null references public.profiles(id),
  agent_id            uuid references public.profiles(id),
  pro_id              uuid references public.profiles(id),
  title               text not null check (char_length(title) between 1 and 80),
  service             text not null,
  description         text default '' check (char_length(description) <= 600),
  location            text not null,
  budget              numeric check (budget is null or budget > 0),
  status              text not null default 'open'
                        check (status in ('open','negotiating','accepted','in_progress','completed','cancelled')),
  price               numeric,                      -- pro's agreed price
  fee_rate            numeric,
  fee_amount          numeric,
  agent_share_amount  numeric,
  total               numeric,                      -- what the customer pays
  paid_method         text check (paid_method in ('cash','mpesa')),
  mpesa_receipt       text,
  paid_at             timestamptz,
  rating              smallint check (rating between 1 and 5),
  created_at          timestamptz not null default now()
);
-- Foreign-key names the app relies on (Postgres default names):
--   jobs_customer_id_fkey, jobs_pro_id_fkey, jobs_agent_id_fkey

create table public.job_offers (
  id          uuid primary key default gen_random_uuid(),
  job_id      uuid not null references public.jobs(id) on delete cascade,
  pro_id      uuid not null references public.profiles(id),
  amount      numeric not null check (amount >= 100),
  from_role   text not null check (from_role in ('pro','customer','agent')),
  status      text not null default 'pending' check (status in ('pending','countered','accepted','declined')),
  created_at  timestamptz not null default now()
);

create table public.agent_shifts (
  id         uuid primary key default gen_random_uuid(),
  agent_id   uuid not null references public.profiles(id) on delete cascade,
  clock_in   timestamptz not null default now(),
  clock_out  timestamptz
);

create table public.notifications (
  id          uuid primary key default gen_random_uuid(),
  user_id     uuid not null references public.profiles(id) on delete cascade,
  body        text not null,
  job_id      uuid references public.jobs(id) on delete cascade,
  read        boolean not null default false,
  created_at  timestamptz not null default now()
);

-- M-Pesa STK push requests. Written only by the "mpesa-stk" Edge Function
-- (service role), never by the browser.
create table public.mpesa_requests (
  id                   uuid primary key default gen_random_uuid(),
  job_id               uuid not null references public.jobs(id) on delete cascade,
  phone                text not null,
  amount               numeric not null,
  checkout_request_id  text unique,
  status               text not null default 'pending' check (status in ('pending','paid','failed')),
  result_desc          text,
  mpesa_receipt        text,
  created_at           timestamptz not null default now()
);

-- Indexes for the lookups the app does most
create index on public.profiles (referred_by);
create index on public.jobs (customer_id);
create index on public.jobs (agent_id);
create index on public.jobs (pro_id);
create index on public.jobs (status);
create index on public.job_offers (job_id);
create index on public.job_offers (pro_id);
create index on public.agent_shifts (agent_id);
create unique index one_open_shift_per_agent on public.agent_shifts (agent_id) where clock_out is null;
create index on public.notifications (user_id, created_at desc);
create index on public.mpesa_requests (job_id);

-- Default pricing (same as the app's built-in tiers)
insert into public.agent_commission_tiers (min_price, max_price, fee_rate, agent_share_rate) values
  (0,     2000,  0.10, 0.40),
  (2001,  10000, 0.08, 0.40),
  (10001, 30000, 0.06, 0.40),
  (30001, null,  0.05, 0.40);

-- ---------------------------------------------------------------------
-- 2. HELPER FUNCTIONS
-- ---------------------------------------------------------------------

create or replace function public.is_admin()
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((select is_admin from profiles where id = auth.uid()), false);
$$;

create or replace function public.my_role()
returns text language sql stable security definer set search_path = public as $$
  select role from profiles where id = auth.uid();
$$;

-- Fee breakdown for a price, using the tier table
create or replace function public.quote(p_price numeric, p_has_agent boolean)
returns table (price numeric, fee_rate numeric, fee_amount numeric, agent_share_amount numeric, total numeric)
language plpgsql stable security definer set search_path = public as $$
declare t agent_commission_tiers; v_price numeric := round(p_price); v_fee numeric; v_agent numeric;
begin
  select * into t from agent_commission_tiers
   where v_price >= min_price and (max_price is null or v_price <= max_price)
   order by min_price desc limit 1;
  if not found then
    select * into t from agent_commission_tiers order by min_price desc limit 1;
  end if;
  v_fee   := round(v_price * t.fee_rate);
  v_agent := case when p_has_agent then round(v_fee * t.agent_share_rate) else 0 end;
  return query select v_price, t.fee_rate, v_fee, v_agent, v_price + v_fee;
end $$;

create or replace function public.notify(p_user uuid, p_body text, p_job uuid)
returns void language sql security definer set search_path = public as $$
  insert into notifications (user_id, body, job_id) select p_user, p_body, p_job where p_user is not null;
$$;

-- Notify everyone on a job except one person
create or replace function public.notify_job(p_job jobs, p_body text, p_except uuid default null)
returns void language sql security definer set search_path = public as $$
  insert into notifications (user_id, body, job_id)
  select distinct u, p_body, p_job.id
  from unnest(array[p_job.customer_id, p_job.agent_id, p_job.pro_id]) as u
  where u is not null and u is distinct from p_except;
$$;

create or replace function public.fmt_ksh(n numeric)
returns text language sql immutable as $$ select 'KSh ' || to_char(round(n), 'FM999,999,999'); $$;

-- ---------------------------------------------------------------------
-- 3. NEW ACCOUNTS: create the profile from sign-up details
-- ---------------------------------------------------------------------

create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  m jsonb := coalesce(new.raw_user_meta_data, '{}'::jsonb);
  v_role text := coalesce(m->>'role', 'customer');
  v_ref uuid;
  v_code text;
begin
  if v_role not in ('customer','pro','agent') then v_role := 'customer'; end if;  -- nobody signs up as admin

  if nullif(trim(m->>'referral_code'), '') is not null then
    select id into v_ref from profiles where role = 'agent' and ref_code = upper(trim(m->>'referral_code'));
    -- an unknown code is ignored rather than blocking sign-up
  end if;

  if v_role = 'agent' then
    loop
      v_code := 'AGT-' || upper(substr(md5(random()::text || clock_timestamp()::text), 1, 4));
      exit when not exists (select 1 from profiles where ref_code = v_code);
    end loop;
  end if;

  insert into profiles (id, full_name, role, trade, ref_code, referred_by)
  values (new.id, coalesce(m->>'full_name', ''), v_role,
          case when v_role = 'pro' then m->>'trade' end, v_code, v_ref);
  insert into profile_private (user_id, phone) values (new.id, m->>'phone');
  return new;
end $$;

create trigger on_auth_user_created
  after insert on auth.users for each row execute function public.handle_new_user();

-- ---------------------------------------------------------------------
-- 4. APP ACTIONS (called from the browser with supabase.rpc)
--    All changes to jobs and offers go through these, so the rules
--    cannot be skipped from the browser.
-- ---------------------------------------------------------------------

create or replace function public.create_job(
  p_title text, p_service text, p_description text, p_location text,
  p_budget numeric default null, p_customer_id uuid default null)
returns uuid language plpgsql security definer set search_path = public as $$
declare me profiles; v_customer uuid; v_agent uuid; v_id uuid;
begin
  select * into me from profiles where id = auth.uid();
  if me.id is null then raise exception 'Please sign in again.'; end if;

  if me.role = 'agent' then
    if not exists (select 1 from profiles where id = p_customer_id and role = 'customer' and referred_by = me.id) then
      raise exception 'Choose one of your linked customers.';
    end if;
    v_customer := p_customer_id; v_agent := me.id;
  elsif me.role = 'customer' then
    v_customer := me.id;
  else
    raise exception 'Only customers and agents can post jobs.';
  end if;

  insert into jobs (customer_id, agent_id, title, service, description, location, budget)
  values (v_customer, v_agent, trim(p_title), p_service, coalesce(p_description, ''), trim(p_location), p_budget)
  returning id into v_id;

  insert into notifications (user_id, body, job_id)
  select id, format('New %s job in %s: "%s".', lower(p_service), trim(p_location), trim(p_title)), v_id
  from profiles where role = 'pro';

  if v_agent is not null then
    perform notify(v_customer, format('%s posted "%s" for you.', me.full_name, trim(p_title)), v_id);
  end if;
  return v_id;
end $$;

create or replace function public.make_offer(p_job_id uuid, p_amount numeric)
returns void language plpgsql security definer set search_path = public as $$
declare me profiles; j jobs;
begin
  select * into me from profiles where id = auth.uid();
  if me.role is distinct from 'pro' then raise exception 'Only pros can send offers.'; end if;
  if p_amount is null or p_amount < 100 then raise exception 'Enter an amount of at least KSh 100.'; end if;
  select * into j from jobs where id = p_job_id for update;
  if j.id is null then raise exception 'That job no longer exists.'; end if;
  if j.status not in ('open','negotiating') then raise exception 'This job is no longer taking offers.'; end if;
  if exists (select 1 from job_offers where job_id = j.id and pro_id = me.id and status = 'pending') then
    raise exception 'You already have an offer waiting on this job.';
  end if;

  insert into job_offers (job_id, pro_id, amount, from_role) values (j.id, me.id, round(p_amount), 'pro');
  update jobs set status = 'negotiating' where id = j.id;
  perform notify(coalesce(j.agent_id, j.customer_id),
    format('%s offered %s on "%s".', me.full_name, fmt_ksh(p_amount), j.title), j.id);
end $$;

create or replace function public.counter_offer(p_offer_id uuid, p_amount numeric)
returns void language plpgsql security definer set search_path = public as $$
declare me profiles; o job_offers; j jobs; is_owner boolean; is_pro boolean;
begin
  select * into me from profiles where id = auth.uid();
  if p_amount is null or p_amount < 100 then raise exception 'Enter an amount of at least KSh 100.'; end if;
  select * into o from job_offers where id = p_offer_id for update;
  if o.id is null then raise exception 'That offer no longer exists.'; end if;
  select * into j from jobs where id = o.job_id for update;
  if o.status <> 'pending' or j.status not in ('open','negotiating') then raise exception 'That offer has already been answered.'; end if;

  is_owner := me.id = coalesce(j.agent_id, j.customer_id);
  is_pro   := me.id = o.pro_id;
  if not (case when o.from_role = 'pro' then is_owner else is_pro end) then
    raise exception 'You can only counter the other side''s offer.';
  end if;

  update job_offers set status = 'countered' where id = o.id;
  insert into job_offers (job_id, pro_id, amount, from_role)
  values (j.id, o.pro_id, round(p_amount),
          case when is_pro then 'pro' when j.agent_id is not null then 'agent' else 'customer' end);
  perform notify(case when is_pro then coalesce(j.agent_id, j.customer_id) else o.pro_id end,
    format('%s countered with %s on "%s".', me.full_name, fmt_ksh(p_amount), j.title), j.id);
end $$;

create or replace function public.accept_offer(p_offer_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare me profiles; o job_offers; j jobs; q record;
begin
  select * into me from profiles where id = auth.uid();
  select * into o from job_offers where id = p_offer_id for update;
  if o.id is null then raise exception 'That offer no longer exists.'; end if;
  select * into j from jobs where id = o.job_id for update;
  if o.status <> 'pending' or j.status not in ('open','negotiating') then raise exception 'That offer can no longer be accepted.'; end if;
  if not (case when o.from_role = 'pro' then me.id = coalesce(j.agent_id, j.customer_id) else me.id = o.pro_id end) then
    raise exception 'You can only accept the other side''s offer.';
  end if;

  select * into q from quote(o.amount, j.agent_id is not null);
  update jobs set pro_id = o.pro_id, price = q.price, fee_rate = q.fee_rate, fee_amount = q.fee_amount,
                  agent_share_amount = q.agent_share_amount, total = q.total, status = 'accepted'
   where id = j.id returning * into j;
  update job_offers set status = case when id = o.id then 'accepted' else 'declined' end
   where job_id = j.id and status = 'pending';
  perform notify_job(j, format('"%s" was agreed at %s.', j.title, fmt_ksh(q.price)), me.id);
end $$;

create or replace function public.set_job_status(p_job_id uuid, p_status text)
returns void language plpgsql security definer set search_path = public as $$
declare me profiles; j jobs;
begin
  select * into me from profiles where id = auth.uid();
  select * into j from jobs where id = p_job_id for update;
  if j.id is null then raise exception 'That job no longer exists.'; end if;

  if p_status = 'in_progress' then
    if me.id is distinct from j.pro_id or j.status <> 'accepted' then
      raise exception 'Only the assigned pro can start an accepted job.';
    end if;
  elsif p_status = 'cancelled' then
    if me.id not in (j.customer_id, coalesce(j.agent_id, j.customer_id)) or j.status not in ('open','negotiating','accepted') then
      raise exception 'This job can no longer be cancelled.';
    end if;
    update job_offers set status = 'declined' where job_id = j.id and status = 'pending';
  else
    raise exception 'Unknown status.';
  end if;

  update jobs set status = p_status where id = j.id returning * into j;
  perform notify_job(j, case when p_status = 'cancelled' then format('"%s" was cancelled.', j.title)
                             else format('%s started work on "%s".', me.full_name, j.title) end, me.id);
end $$;

-- Cash payment: completes the job
create or replace function public.record_job_payment(p_job_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare j jobs;
begin
  select * into j from jobs where id = p_job_id for update;
  if j.id is null or auth.uid() is null or auth.uid() not in (j.customer_id, coalesce(j.agent_id, j.customer_id), coalesce(j.pro_id, j.customer_id))
     or j.status not in ('accepted','in_progress') then
    raise exception 'This job cannot be paid right now.';
  end if;
  update jobs set status = 'completed', paid_method = 'cash', paid_at = now() where id = j.id returning * into j;
  perform notify_job(j, format('"%s" was paid (cash) and marked completed.', j.title));
end $$;

create or replace function public.rate_job(p_job_id uuid, p_score int)
returns void language plpgsql security definer set search_path = public as $$
declare j jobs; me profiles;
begin
  select * into me from profiles where id = auth.uid();
  select * into j from jobs where id = p_job_id for update;
  if j.id is null or me.id is distinct from j.customer_id or j.status <> 'completed' or j.rating is not null
     or p_score not between 1 and 5 then
    raise exception 'This job cannot be rated.';
  end if;
  update jobs set rating = p_score where id = j.id;
  perform notify(j.pro_id, format('%s rated "%s" %s/5.', me.full_name, j.title, p_score), j.id);
end $$;

-- Returns true when the agent is now on shift
create or replace function public.toggle_shift()
returns boolean language plpgsql security definer set search_path = public as $$
declare s agent_shifts;
begin
  if my_role() is distinct from 'agent' then raise exception 'Only agents have shifts.'; end if;
  select * into s from agent_shifts where agent_id = auth.uid() and clock_out is null for update;
  if s.id is not null then
    update agent_shifts set clock_out = now() where id = s.id;
    return false;
  end if;
  insert into agent_shifts (agent_id) values (auth.uid());
  return true;
end $$;

-- Called by the mpesa-stk Edge Function's callback (service role only) once Safaricom confirms payment
create or replace function public.complete_mpesa_payment(p_checkout_request_id text, p_receipt text)
returns void language plpgsql security definer set search_path = public as $$
declare r mpesa_requests; j jobs;
begin
  select * into r from mpesa_requests where checkout_request_id = p_checkout_request_id for update;
  if r.id is null or r.status <> 'pending' then return; end if;
  update mpesa_requests set status = 'paid', mpesa_receipt = p_receipt where id = r.id;
  update jobs set status = 'completed', paid_method = 'mpesa', mpesa_receipt = p_receipt, paid_at = now()
   where id = r.job_id and status in ('accepted','in_progress') returning * into j;
  if j.id is not null then
    perform notify_job(j, format('"%s" was paid (M-Pesa) and marked completed.', j.title));
  end if;
end $$;

-- ---------------------------------------------------------------------
-- 5. WHO CAN CALL WHAT
-- ---------------------------------------------------------------------

revoke execute on all functions in schema public from public, anon, authenticated;
grant execute on function public.is_admin(), public.my_role(), public.quote(numeric, boolean),
  public.create_job(text, text, text, text, numeric, uuid), public.make_offer(uuid, numeric),
  public.counter_offer(uuid, numeric), public.accept_offer(uuid), public.set_job_status(uuid, text),
  public.record_job_payment(uuid), public.rate_job(uuid, int), public.toggle_shift()
  to authenticated;
grant execute on function public.complete_mpesa_payment(text, text) to service_role;
-- helper functions (notify, notify_job, fmt_ksh, handle_new_user) stay internal

-- ---------------------------------------------------------------------
-- 6. ROW LEVEL SECURITY (what each person can read)
-- ---------------------------------------------------------------------

alter table public.profiles               enable row level security;
alter table public.profile_private        enable row level security;
alter table public.agent_commission_tiers enable row level security;
alter table public.jobs                   enable row level security;
alter table public.job_offers             enable row level security;
alter table public.agent_shifts           enable row level security;
alter table public.notifications          enable row level security;
alter table public.mpesa_requests         enable row level security;

-- Profiles: signed-in users see names/roles (needed for job lists); nobody edits role or is_admin from the browser
create policy "profiles readable when signed in" on public.profiles
  for select to authenticated using (true);
create policy "update own name" on public.profiles
  for update to authenticated using (id = auth.uid()) with check (id = auth.uid());
revoke update on public.profiles from authenticated;
grant update (full_name) on public.profiles to authenticated;

-- Phone numbers: owner and admins only
create policy "own private row" on public.profile_private
  for select to authenticated using (user_id = auth.uid() or is_admin());
create policy "update own phone" on public.profile_private
  for update to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());

-- Pricing tiers: anyone can read; change them in the dashboard
create policy "tiers readable" on public.agent_commission_tiers
  for select to anon, authenticated using (true);

-- Jobs: your own jobs; pros also see jobs open for offers; admins see all
create policy "jobs visible to parties" on public.jobs
  for select to authenticated using (
    auth.uid() in (customer_id, agent_id, pro_id)
    or (status in ('open','negotiating') and my_role() = 'pro')
    or is_admin());

-- Offers: the pro who made them, the job's customer/agent, admins
create policy "offers visible to parties" on public.job_offers
  for select to authenticated using (
    pro_id = auth.uid()
    or exists (select 1 from jobs j where j.id = job_id and auth.uid() in (j.customer_id, j.agent_id))
    or is_admin());

-- Shifts: the agent and admins
create policy "own shifts" on public.agent_shifts
  for select to authenticated using (agent_id = auth.uid() or is_admin());

-- Notifications: read your own and mark them read
create policy "own notifications" on public.notifications
  for select to authenticated using (user_id = auth.uid());
create policy "mark own read" on public.notifications
  for update to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());
revoke update on public.notifications from authenticated;
grant update (read) on public.notifications to authenticated;

-- M-Pesa requests: admins can read; only the Edge Function (service role) writes
create policy "admins read mpesa" on public.mpesa_requests
  for select to authenticated using (is_admin());

-- No insert/delete policies anywhere: all writes go through the functions in section 4.

-- ---------------------------------------------------------------------
-- 7. (Optional) live updates for notifications
-- ---------------------------------------------------------------------
-- alter publication supabase_realtime add table public.notifications;

-- ---------------------------------------------------------------------
-- 8. Checks you can run after setup
-- ---------------------------------------------------------------------
-- select * from public.agent_commission_tiers;
-- select * from public.quote(3200, true);   -- expect fee 256, agent 102, total 3456

-- ---------------------------------------------------------------------
-- 9. MAKE YOURSELF ADMIN (run after you sign up in the app)
--    Replace the email, then run just this statement.
-- ---------------------------------------------------------------------
-- update public.profiles set is_admin = true
--  where id = (select id from auth.users where email = 'you@handyhub.co.ke');
