-- Saravana Garments production app · database setup (version 1)
-- Paste this whole file into Supabase > SQL Editor > New query, then press Run.
-- Before running: change the owner's phone number and name in the last section.
-- After a fresh setup, apply the SQL files in supabase/migrations in order.

create extension if not exists pgcrypto;

-- ───────── Tables ─────────

create table if not exists staff (
  id uuid primary key default gen_random_uuid(),
  phone text not null unique,
  name text not null,
  role text not null check (role in ('owner','supervisor','tailor','helper')),
  user_id uuid unique references auth.users(id) on delete set null,
  active boolean not null default true,
  created_at timestamptz not null default now()
);

create table if not exists operations (
  id uuid primary key default gen_random_uuid(),
  line int not null default 1,
  seq int not null,
  name text not null,
  created_at timestamptz not null default now(),
  unique (line, seq)
);

create table if not exists rate_groups (
  id uuid primary key default gen_random_uuid(),
  name text not null unique,
  company_rate numeric(10,2),
  created_at timestamptz not null default now()
);

create table if not exists group_op_rates (
  group_id uuid not null references rate_groups(id) on delete cascade,
  operation_id uuid not null references operations(id) on delete cascade,
  rate numeric(10,2) not null,
  primary key (group_id, operation_id)
);

create table if not exists styles (
  id uuid primary key default gen_random_uuid(),
  style_no text not null,
  style_key text not null unique,          -- style_no without spaces/dashes, upper case
  colour text,
  group_id uuid references rate_groups(id) on delete set null,
  created_at timestamptz not null default now()
);

create table if not exists bundles (
  id uuid primary key default gen_random_uuid(),
  barcode text not null unique,
  style_id uuid not null references styles(id),
  size text,
  bundle_no text,
  qty int not null check (qty > 0),
  line int not null default 1,
  manual boolean not null default false,   -- true = no barcode, typed by supervisor
  created_by uuid references staff(id),
  created_at timestamptz not null default now()
);

create table if not exists work (
  id uuid primary key default gen_random_uuid(),
  bundle_id uuid not null references bundles(id) on delete cascade,
  operation_id uuid not null references operations(id),
  staff_id uuid not null references staff(id),
  qty int not null,
  rate numeric(10,2),                      -- null until the style has a rate
  how text not null default 'scan' check (how in ('scan','typed','photo')),
  done_at timestamptz not null default now(),
  unique (bundle_id, operation_id)         -- one bundle, one operation, only once
);

create table if not exists activity_log (
  id bigint generated always as identity primary key,
  staff_id uuid references staff(id),
  action text not null,
  detail jsonb,
  at timestamptz not null default now()
);

-- ───────── Helpers ─────────

create or replace function style_key(p text) returns text
language sql immutable as $$ select upper(regexp_replace(coalesce(p,''), '[^A-Za-z0-9]', '', 'g')) $$;

create or replace function phone_key(p text) returns text
language sql immutable as $$ select right(regexp_replace(coalesce(p,''), '[^0-9]', '', 'g'), 10) $$;

create or replace function me() returns staff
language sql stable security definer set search_path = public as $$
  select * from staff where user_id = auth.uid() and active limit 1
$$;

create or replace function my_role() returns text
language sql stable security definer set search_path = public as $$
  select role from staff where user_id = auth.uid() and active limit 1
$$;

create or replace function is_boss() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(my_role() in ('owner','supervisor'), false)
$$;

-- Normalise phone + style key on save
create or replace function trg_staff_norm() returns trigger language plpgsql as $$
begin new.phone := phone_key(new.phone); return new; end $$;
drop trigger if exists staff_norm on staff;
create trigger staff_norm before insert or update on staff for each row execute function trg_staff_norm();

create or replace function trg_style_norm() returns trigger language plpgsql as $$
begin new.style_key := style_key(new.style_no); return new; end $$;
drop trigger if exists style_norm on styles;
create trigger style_norm before insert or update on styles for each row execute function trg_style_norm();

-- ───────── Sign-up: only phones the owner added ─────────
-- The app signs people in as <10-digit phone>@saravana.app

create or replace function can_signup(p_phone text) returns json
language plpgsql stable security definer set search_path = public as $$
declare s staff;
begin
  select * into s from staff where phone = phone_key(p_phone) and active;
  if not found then return json_build_object('ok', false, 'reason', 'not_added'); end if;
  if s.user_id is not null then return json_build_object('ok', false, 'reason', 'has_password'); end if;
  return json_build_object('ok', true, 'name', s.name);
end $$;

create or replace function trg_link_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
declare ph text;
begin
  ph := phone_key(split_part(new.email, '@', 1));
  update staff set user_id = new.id where phone = ph and user_id is null and active;
  if not found then raise exception 'This phone number is not added by the owner'; end if;
  return new;
end $$;
drop trigger if exists link_new_user on auth.users;
create trigger link_new_user after insert on auth.users for each row execute function trg_link_new_user();

-- Owner resets a password: unlinks the login so the person can make a new one
create or replace function reset_login(p_staff uuid) returns void
language plpgsql security definer set search_path = public as $$
declare uid uuid;
begin
  if coalesce(my_role(), '') <> 'owner' then raise exception 'Only the owner can reset a login'; end if;
  select user_id into uid from staff where id = p_staff;
  update staff set user_id = null where id = p_staff;
  if uid is not null then delete from auth.users where id = uid; end if;
end $$;

-- ───────── Rates ─────────

create or replace function rate_for(p_bundle uuid, p_op uuid) returns numeric
language sql stable security definer set search_path = public as $$
  select g.rate from bundles b
  join styles s on s.id = b.style_id
  join group_op_rates g on g.group_id = s.group_id and g.operation_id = p_op
  where b.id = p_bundle
$$;

-- Fill in pay for work done before a rate existed (all of it, or from a date)
create or replace function apply_rates(p_from date default null) returns int
language plpgsql security definer set search_path = public as $$
declare n int;
begin
  if not is_boss() then raise exception 'Not allowed'; end if;
  update work w set rate = rate_for(w.bundle_id, w.operation_id)
  where (w.rate is null or p_from is not null)
    and (p_from is null or w.done_at::date >= p_from)
    and rate_for(w.bundle_id, w.operation_id) is not null;
  get diagnostics n = row_count;
  insert into activity_log(staff_id, action, detail) values ((me()).id, 'apply_rates', json_build_object('from', p_from, 'rows', n));
  return n;
end $$;

-- ───────── Tailor marks a bundle done ─────────

create or replace function complete_bundle(p_barcode text, p_operation uuid, p_how text default 'scan')
returns json language plpgsql security definer set search_path = public as $$
declare
  s staff; b bundles; op operations; prev operations; r numeric; st styles;
begin
  s := me();
  if s.id is null then raise exception 'Please log in again'; end if;
  if s.role not in ('tailor','supervisor','owner') then raise exception 'Only tailors can mark work'; end if;

  select * into b from bundles where barcode = trim(p_barcode) or bundle_no = trim(p_barcode)
    order by (barcode = trim(p_barcode)) desc, manual desc, created_at desc limit 1;
  if not found then raise exception 'This bundle is not in the list. Ask the supervisor to scan it in.'; end if;
  if p_how = 'typed' and not b.manual then raise exception 'This bundle has a barcode. Please scan it.'; end if;

  select * into op from operations where id = p_operation;
  if not found or op.line <> b.line then raise exception 'This operation is not on this bundle''s line'; end if;

  if exists (select 1 from work where bundle_id = b.id and operation_id = op.id) then
    raise exception 'Already done: bundle % at %', coalesce(b.bundle_no, b.barcode), op.name;
  end if;

  select * into prev from operations where line = op.line and seq < op.seq order by seq desc limit 1;
  if found and not exists (select 1 from work where bundle_id = b.id and operation_id = prev.id) then
    raise exception 'Bundle % has not finished % yet', coalesce(b.bundle_no, b.barcode), prev.name;
  end if;

  r := rate_for(b.id, op.id);
  insert into work(bundle_id, operation_id, staff_id, qty, rate, how)
  values (b.id, op.id, s.id, b.qty, r, p_how);

  select * into st from styles where id = b.style_id;
  return json_build_object(
    'bundle', coalesce(b.bundle_no, b.barcode), 'size', b.size, 'qty', b.qty,
    'style', st.style_no, 'colour', st.colour, 'operation', op.name,
    'rate', r, 'amount', case when r is null then null else r * b.qty end);
end $$;

-- Supervisor/owner removes a wrong entry (logged)
create or replace function undo_work(p_work uuid) returns void
language plpgsql security definer set search_path = public as $$
declare w work;
begin
  if not is_boss() then raise exception 'Only the supervisor or owner can undo'; end if;
  delete from work where id = p_work returning * into w;
  insert into activity_log(staff_id, action, detail) values ((me()).id, 'undo_work', to_jsonb(w));
end $$;

-- ───────── Security rules ─────────

alter table staff enable row level security;
alter table operations enable row level security;
alter table rate_groups enable row level security;
alter table group_op_rates enable row level security;
alter table styles enable row level security;
alter table bundles enable row level security;
alter table work enable row level security;
alter table activity_log enable row level security;

drop policy if exists staff_read on staff;
create policy staff_read on staff for select using (user_id = auth.uid() or is_boss());
drop policy if exists staff_write on staff;
create policy staff_write on staff for all using (my_role() = 'owner') with check (my_role() = 'owner');

drop policy if exists ops_read on operations;
create policy ops_read on operations for select using (my_role() is not null);
drop policy if exists ops_write on operations;
create policy ops_write on operations for all using (is_boss()) with check (is_boss());

drop policy if exists groups_read on rate_groups;
create policy groups_read on rate_groups for select using (is_boss());
drop policy if exists groups_write on rate_groups;
create policy groups_write on rate_groups for all using (is_boss()) with check (is_boss());

drop policy if exists gor_read on group_op_rates;
create policy gor_read on group_op_rates for select using (my_role() is not null);
drop policy if exists gor_write on group_op_rates;
create policy gor_write on group_op_rates for all using (is_boss()) with check (is_boss());

drop policy if exists styles_read on styles;
create policy styles_read on styles for select using (my_role() is not null);
drop policy if exists styles_write on styles;
create policy styles_write on styles for all using (is_boss()) with check (is_boss());

drop policy if exists bundles_read on bundles;
create policy bundles_read on bundles for select using (my_role() is not null);
drop policy if exists bundles_write on bundles;
create policy bundles_write on bundles for all using (is_boss()) with check (is_boss());

drop policy if exists work_read on work;
create policy work_read on work for select using (is_boss() or staff_id = (me()).id);
-- tailors write work only through complete_bundle(); no direct insert policy

drop policy if exists log_read on activity_log;
create policy log_read on activity_log for select using (my_role() = 'owner');

revoke execute on function reset_login(uuid), apply_rates(date), complete_bundle(text, uuid, text), undo_work(uuid) from public, anon;
grant execute on function reset_login(uuid), apply_rates(date), complete_bundle(text, uuid, text), undo_work(uuid) to authenticated;
grant execute on function can_signup(text) to anon, authenticated;

-- ───────── Owner (change these two values before running) ─────────

insert into staff (phone, name, role) values ('9000000000', 'Owner', 'owner')
on conflict (phone) do nothing;
