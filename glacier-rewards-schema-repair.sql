create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  email text,
  first_name text not null,
  last_name text not null,
  birthday date,
  phone text,
  favorite_team text,
  sms_consent boolean not null default false,
  email_consent boolean not null default false,
  is_admin boolean not null default false,
  last_birthday_reward_year int,
  created_at timestamptz not null default now()
);

alter table public.profiles add column if not exists last_birthday_reward_year int;

alter table public.profiles enable row level security;

drop policy if exists "profiles: read own" on public.profiles;
create policy "profiles: read own" on public.profiles
  for select using (auth.uid() = id);

drop policy if exists "profiles: update own" on public.profiles;
create policy "profiles: update own" on public.profiles
  for update using (auth.uid() = id);

drop policy if exists "profiles: insert own" on public.profiles;
create policy "profiles: insert own" on public.profiles
  for insert with check (auth.uid() = id);

drop policy if exists "profiles: admin read all" on public.profiles;
create policy "profiles: admin read all" on public.profiles
  for select using (
    exists (select 1 from public.profiles p where p.id = auth.uid() and p.is_admin = true)
  );

create table if not exists public.loyalty_status (
  user_id uuid primary key references public.profiles(id) on delete cascade,
  visits_count int not null default 0 check (visits_count >= 0 and visits_count <= 8),
  points int not null default 0 check (points >= 0),
  lifetime_visits int not null default 0 check (lifetime_visits >= 0),
  reward_unlocked boolean not null default false,
  reward_redeemed_at timestamptz,
  last_visit_date date,
  updated_at timestamptz not null default now()
);

alter table public.loyalty_status add column if not exists points int not null default 0;
alter table public.loyalty_status add column if not exists lifetime_visits int not null default 0;

alter table public.loyalty_status enable row level security;

drop policy if exists "loyalty: read own" on public.loyalty_status;
create policy "loyalty: read own" on public.loyalty_status
  for select using (auth.uid() = user_id);

drop policy if exists "loyalty: admin read all" on public.loyalty_status;
create policy "loyalty: admin read all" on public.loyalty_status
  for select using (
    exists (select 1 from public.profiles p where p.id = auth.uid() and p.is_admin = true)
  );

drop policy if exists "loyalty: admin update (redeem)" on public.loyalty_status;
create policy "loyalty: admin update (redeem)" on public.loyalty_status
  for update using (
    exists (select 1 from public.profiles p where p.id = auth.uid() and p.is_admin = true)
  );

create table if not exists public.loyalty_visits (
  id bigint generated always as identity primary key,
  user_id uuid not null references public.profiles(id) on delete cascade,
  visit_date date not null default current_date,
  created_at timestamptz not null default now(),
  unique (user_id, visit_date)
);

alter table public.loyalty_visits enable row level security;

drop policy if exists "visits: read own" on public.loyalty_visits;
create policy "visits: read own" on public.loyalty_visits
  for select using (auth.uid() = user_id);

drop policy if exists "visits: admin read all" on public.loyalty_visits;
create policy "visits: admin read all" on public.loyalty_visits
  for select using (
    exists (select 1 from public.profiles p where p.id = auth.uid() and p.is_admin = true)
  );

create table if not exists public.daily_codes (
  id int primary key default 1,
  code text not null,
  code_date date not null default current_date,
  updated_at timestamptz not null default now(),
  constraint single_row check (id = 1)
);

insert into public.daily_codes (id, code, code_date)
values (1, 'GLACIER26', current_date)
on conflict (id) do nothing;

alter table public.daily_codes enable row level security;

drop policy if exists "daily_codes: admin read" on public.daily_codes;
create policy "daily_codes: admin read" on public.daily_codes
  for select using (
    exists (select 1 from public.profiles p where p.id = auth.uid() and p.is_admin = true)
  );

drop policy if exists "daily_codes: admin update" on public.daily_codes;
create policy "daily_codes: admin update" on public.daily_codes
  for update using (
    exists (select 1 from public.profiles p where p.id = auth.uid() and p.is_admin = true)
  );

create or replace function public.redeem_daily_code(p_code text)
returns json
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user uuid := auth.uid();
  v_correct_code text;
  v_already_visited boolean;
  v_new_count int;
  v_new_points int;
  v_new_lifetime int;
  v_unlocked boolean;
begin
  if v_user is null then
    return json_build_object('ok', false, 'error', 'not_logged_in');
  end if;

  select code into v_correct_code from public.daily_codes
    where id = 1 and code_date = current_date;

  if v_correct_code is null or lower(trim(p_code)) <> lower(trim(v_correct_code)) then
    return json_build_object('ok', false, 'error', 'invalid_code');
  end if;

  select exists(
    select 1 from public.loyalty_visits
    where user_id = v_user and visit_date = current_date
  ) into v_already_visited;

  if v_already_visited then
    return json_build_object('ok', false, 'error', 'already_redeemed_today');
  end if;

  insert into public.loyalty_visits (user_id, visit_date) values (v_user, current_date);

  insert into public.loyalty_status (user_id, visits_count, points, lifetime_visits, last_visit_date)
  values (v_user, 1, 100, 1, current_date)
  on conflict (user_id) do update
    set visits_count = least(public.loyalty_status.visits_count + 1, 8),
        points = public.loyalty_status.points + 100,
        lifetime_visits = public.loyalty_status.lifetime_visits + 1,
        last_visit_date = current_date,
        updated_at = now()
  returning visits_count, points, lifetime_visits into v_new_count, v_new_points, v_new_lifetime;

  v_unlocked := v_new_count >= 8;

  if v_unlocked then
    update public.loyalty_status set reward_unlocked = true where user_id = v_user;
  end if;

  return json_build_object(
    'ok', true,
    'visits_count', v_new_count,
    'points', v_new_points,
    'lifetime_visits', v_new_lifetime,
    'reward_unlocked', v_unlocked
  );
end;
$$;

create table if not exists public.redemption_codes (
  id bigint generated always as identity primary key,
  user_id uuid not null references public.profiles(id) on delete cascade,
  reward_label text not null,
  points_cost int not null,
  code text not null unique,
  status text not null default 'pending' check (status in ('pending','confirmed','void')),
  created_at timestamptz not null default now(),
  confirmed_at timestamptz,
  confirmed_by uuid references public.profiles(id)
);

alter table public.redemption_codes enable row level security;

drop policy if exists "redemption_codes: read own" on public.redemption_codes;
create policy "redemption_codes: read own" on public.redemption_codes
  for select using (auth.uid() = user_id);

drop policy if exists "redemption_codes: admin read all" on public.redemption_codes;
create policy "redemption_codes: admin read all" on public.redemption_codes
  for select using (
    exists (select 1 from public.profiles p where p.id = auth.uid() and p.is_admin = true)
  );

drop policy if exists "redemption_codes: admin update" on public.redemption_codes;
create policy "redemption_codes: admin update" on public.redemption_codes
  for update using (
    exists (select 1 from public.profiles p where p.id = auth.uid() and p.is_admin = true)
  );

create or replace function public.request_reward_redemption(p_reward_label text, p_points_cost int)
returns json
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user uuid := auth.uid();
  v_points int;
  v_code text;
begin
  if v_user is null then
    return json_build_object('ok', false, 'error', 'not_logged_in');
  end if;

  select points into v_points from public.loyalty_status where user_id = v_user;
  if coalesce(v_points, 0) < p_points_cost then
    return json_build_object('ok', false, 'error', 'insufficient_points');
  end if;

  v_code := upper(substr(md5(random()::text || clock_timestamp()::text), 1, 6));

  insert into public.redemption_codes (user_id, reward_label, points_cost, code)
  values (v_user, p_reward_label, p_points_cost, v_code);

  return json_build_object('ok', true, 'code', v_code);
end;
$$;

create or replace function public.admin_confirm_redemption(p_code text)
returns json
language plpgsql
security definer
set search_path = public
as $$
declare
  v_is_admin boolean;
  v_row public.redemption_codes%rowtype;
  v_points int;
  v_guest_name text;
begin
  select is_admin into v_is_admin from public.profiles where id = auth.uid();
  if not coalesce(v_is_admin, false) then
    return json_build_object('ok', false, 'error', 'not_admin');
  end if;

  select * into v_row from public.redemption_codes
    where code = upper(trim(p_code)) and status = 'pending';

  if v_row.id is null then
    return json_build_object('ok', false, 'error', 'invalid_or_used_code');
  end if;

  select points into v_points from public.loyalty_status where user_id = v_row.user_id;
  if coalesce(v_points, 0) < v_row.points_cost then
    return json_build_object('ok', false, 'error', 'insufficient_points_now');
  end if;

  update public.loyalty_status
    set points = points - v_row.points_cost, updated_at = now()
    where user_id = v_row.user_id;

  update public.redemption_codes
    set status = 'confirmed', confirmed_at = now(), confirmed_by = auth.uid()
    where id = v_row.id;

  select first_name || ' ' || last_name into v_guest_name from public.profiles where id = v_row.user_id;

  return json_build_object(
    'ok', true,
    'reward_label', v_row.reward_label,
    'points_cost', v_row.points_cost,
    'guest_name', coalesce(v_guest_name, 'Guest')
  );
end;
$$;

create or replace function public.admin_redeem_reward(p_user_id uuid)
returns json
language plpgsql
security definer
set search_path = public
as $$
declare
  v_is_admin boolean;
begin
  select is_admin into v_is_admin from public.profiles where id = auth.uid();
  if not coalesce(v_is_admin, false) then
    return json_build_object('ok', false, 'error', 'not_admin');
  end if;

  update public.loyalty_status
    set visits_count = 0, reward_unlocked = false, reward_redeemed_at = now(), updated_at = now()
    where user_id = p_user_id;

  return json_build_object('ok', true);
end;
$$;

create or replace function public.admin_redeem_birthday(p_user_id uuid)
returns json
language plpgsql
security definer
set search_path = public
as $$
declare
  v_is_admin boolean;
begin
  select is_admin into v_is_admin from public.profiles where id = auth.uid();
  if not coalesce(v_is_admin, false) then
    return json_build_object('ok', false, 'error', 'not_admin');
  end if;

  update public.profiles
    set last_birthday_reward_year = extract(year from now())::int
    where id = p_user_id;

  return json_build_object('ok', true);
end;
$$;

create table if not exists public.announcements (
  id int primary key default 1,
  message text not null default 'Welcome to the New Ice Age',
  icon text default 'snowflake',
  active boolean not null default true,
  updated_at timestamptz not null default now(),
  constraint single_row check (id = 1)
);

insert into public.announcements (id, message, icon)
values (1, 'Welcome to the New Ice Age', 'snowflake')
on conflict (id) do nothing;

alter table public.announcements enable row level security;

drop policy if exists "announcements: public read" on public.announcements;
create policy "announcements: public read" on public.announcements
  for select using (true);

drop policy if exists "announcements: admin update" on public.announcements;
create policy "announcements: admin update" on public.announcements
  for update using (
    exists (select 1 from public.profiles p where p.id = auth.uid() and p.is_admin = true)
  );

create table if not exists public.events (
  id bigint generated always as identity primary key,
  league text not null,
  event_date date not null,
  weekday text,
  opponent text not null,
  event_time text,
  sort_order int default 0,
  created_at timestamptz not null default now()
);

alter table public.events enable row level security;

drop policy if exists "events: public read" on public.events;
create policy "events: public read" on public.events
  for select using (true);

drop policy if exists "events: admin write" on public.events;
create policy "events: admin write" on public.events
  for all using (
    exists (select 1 from public.profiles p where p.id = auth.uid() and p.is_admin = true)
  );

create table if not exists public.business_hours (
  id int primary key default 1,
  hours_text text not null default 'Mon-Fri 11am-2am, Sat 10am-2am, Sun 10am-12am',
  brunch_text text not null default 'Weekend Brunch: Sat & Sun 10am-3:30pm',
  updated_at timestamptz not null default now(),
  constraint single_row check (id = 1)
);

insert into public.business_hours (id) values (1) on conflict (id) do nothing;

alter table public.business_hours enable row level security;

drop policy if exists "hours: public read" on public.business_hours;
create policy "hours: public read" on public.business_hours
  for select using (true);

drop policy if exists "hours: admin update" on public.business_hours;
create policy "hours: admin update" on public.business_hours
  for update using (
    exists (select 1 from public.profiles p where p.id = auth.uid() and p.is_admin = true)
  );
