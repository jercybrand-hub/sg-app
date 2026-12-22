begin;
alter table public.company_week_settlement_entries drop constraint company_week_settlement_entries_kind_check;
alter table public.company_week_settlement_entries add constraint company_week_settlement_entries_kind_check check(kind in ('received','canteen','room_rent','esi','pf','other','diwali_savings','tds'));
create or replace function public.record_company_week_settlement(p_week date,p_date date,p_kind text,p_amount numeric,p_note text,p_ref text) returns uuid
language plpgsql security definer set search_path=public,pg_temp as $$
declare w date:=public.sg_week_start(p_week); gross numeric; allocated numeric; eid uuid;
begin
 if public.my_role() is distinct from 'owner' then raise exception 'Owner records company settlement';end if;
 if p_week is null or p_date is null or p_date>(now() at time zone 'Asia/Kolkata')::date or p_kind is null or p_kind not in ('received','canteen','room_rent','esi','pf','other','diwali_savings','tds') or p_amount is null or p_amount<=0 or p_amount<>round(p_amount,2) or nullif(btrim(p_note),'') is null then raise exception 'Enter week, actual date, category, amount and reason';end if;
 perform pg_advisory_xact_lock(hashtext('sg-company-settlement:'||w::text));
 select coalesce(sum(gross),0) into gross from public.company_bill_events where bill_date>=w and bill_date<w+7;
 select coalesce(sum(amount),0) into allocated from public.company_week_settlement_entries where bill_week=w and voided_at is null;
 if allocated+p_amount>gross then raise exception 'Amount exceeds unpaid bill balance for selected week';end if;
 insert into public.company_week_settlement_entries(bill_week,entry_date,kind,amount,note,reference,recorded_by)
 values(w,p_date,p_kind,p_amount,btrim(p_note),nullif(btrim(p_ref),''),(public.me()).id) returning id into eid;
 return eid;
end $$;

create or replace function public.company_week_settlement(p_week date) returns jsonb language sql stable security definer set search_path=public,pg_temp as $$
 with wk as(select public.sg_week_start(p_week) w),
 bills as(select coalesce(sum(e.amount),0) amount,coalesce(sum(e.gst),0) gst,coalesce(sum(e.gross),0) gross from public.company_bill_events e cross join wk where e.bill_date>=w and e.bill_date<w+7),
 d as(select coalesce(sum(amount) filter(where kind='received'),0) received,coalesce(sum(amount) filter(where kind<>'received'),0) deducted,
 coalesce(sum(amount) filter(where kind='canteen'),0) canteen,coalesce(sum(amount) filter(where kind='room_rent'),0) room_rent,
 coalesce(sum(amount) filter(where kind='esi'),0) esi,coalesce(sum(amount) filter(where kind='pf'),0) pf,coalesce(sum(amount) filter(where kind='other'),0) other,coalesce(sum(amount) filter(where kind='diwali_savings'),0) savings,coalesce(sum(amount) filter(where kind='tds'),0) tds
 from public.company_week_settlement_entries x cross join wk where x.bill_week=w and x.voided_at is null),
 actual as(select coalesce(sum(amount),0) received_in_week from public.company_week_settlement_entries x cross join wk where x.kind='received' and x.entry_date>=w and x.entry_date<w+7 and x.voided_at is null)
 select case when public.my_role()='owner' or (public.my_role()='supervisor' and public.supervisor_can('earnings')) then jsonb_build_object('bill_amount',bills.amount,'gst',bills.gst,'gross',bills.gross,'received',d.received,'received_in_week',actual.received_in_week,'deducted',d.deducted,'net_payable',bills.gross-d.deducted,'balance',bills.gross-d.deducted-d.received,'canteen',d.canteen,'room_rent',d.room_rent,'esi',d.esi,'pf',d.pf,'other',d.other,'savings',case when public.my_role()='owner' then d.savings end,'tds',case when public.my_role()='owner' then d.tds end) end from bills,d,actual
$$;

create or replace function public.company_week_settlement_history(p_week date) returns table(id uuid,entry_date date,kind text,amount numeric,note text,reference text,voided_at timestamptz)
language sql stable security definer set search_path=public,pg_temp as $$
 select e.id,e.entry_date,e.kind,e.amount,e.note,e.reference,e.voided_at from public.company_week_settlement_entries e where e.bill_week=public.sg_week_start(p_week) and (public.my_role()='owner' or (public.my_role()='supervisor' and public.supervisor_can('earnings') and e.kind not in ('diwali_savings','tds'))) order by e.entry_date desc,e.created_at desc
$$;

create table public.company_savings_releases(id uuid primary key default gen_random_uuid(),release_date date not null,amount numeric(16,2) not null check(amount>0),reference text not null unique,recorded_by uuid not null references public.staff(id),created_at timestamptz not null default now());
create table public.company_savings_bonus_allocations(id uuid primary key default gen_random_uuid(),staff_id uuid not null references public.staff(id),week_start date not null,amount numeric(16,2) not null check(amount>0),adjustment_id uuid not null unique references public.salary_adjustments(id),recorded_by uuid not null references public.staff(id),recorded_at timestamptz not null default now());
alter table public.company_savings_releases enable row level security;
alter table public.company_savings_bonus_allocations enable row level security;
revoke all on public.company_savings_releases,public.company_savings_bonus_allocations from public,anon,authenticated;
grant select on public.company_savings_releases,public.company_savings_bonus_allocations to authenticated;
create policy savings_releases_owner_read on public.company_savings_releases for select to authenticated using(public.my_role()='owner');
create policy savings_bonus_owner_read on public.company_savings_bonus_allocations for select to authenticated using(public.my_role()='owner');
create function public.owner_company_savings() returns jsonb language sql stable security definer set search_path=public,pg_temp as $$
 with held as(select coalesce(sum(amount),0) total from public.company_week_settlement_entries where kind='diwali_savings' and voided_at is null),
 released as(select coalesce(sum(amount),0) total from public.company_savings_releases),
 bonus as(select coalesce(sum(a.amount),0) total from public.company_savings_bonus_allocations a join public.salary_adjustments s on s.id=a.adjustment_id where s.voided_at is null),
 tds as(select coalesce(sum(amount),0) total from public.company_week_settlement_entries where kind='tds' and voided_at is null)
 select case when public.my_role()='owner' then jsonb_build_object('held_total',held.total,'released_total',released.total,'held_balance',held.total-released.total,'bonus_allocated',bonus.total,'available_bonus',released.total-bonus.total,'tds_total',tds.total) end from held,released,bonus,tds
$$;
create function public.record_company_savings_release(p_date date,p_amount numeric,p_reference text) returns void language plpgsql security definer set search_path=public,pg_temp as $$
declare available numeric;
begin
 if public.my_role() is distinct from 'owner' then raise exception 'Only owner records actual savings release';end if;
 if p_date is null or p_date>(now() at time zone 'Asia/Kolkata')::date or p_amount is null or p_amount<=0 or p_amount<>round(p_amount,2) or nullif(btrim(p_reference),'') is null then raise exception 'Enter actual release date, amount and reference';end if;
 perform pg_advisory_xact_lock(hashtext('sg-company-savings'));
 select (public.owner_company_savings()->>'held_balance')::numeric into available;
 if p_amount>available then raise exception 'Release exceeds confirmed company savings';end if;
 insert into public.company_savings_releases(release_date,amount,reference,recorded_by) values(p_date,p_amount,btrim(p_reference),(public.me()).id);
end $$;
create function public.allocate_company_savings_bonus(p_staff uuid,p_week date,p_amount numeric,p_note text) returns void language plpgsql security definer set search_path=public,pg_temp as $$
declare w date:=public.sg_week_start(p_week); available numeric; a uuid;
begin
 if public.my_role() is distinct from 'owner' then raise exception 'Owner only bonus allocation';end if;
 if p_week is null or p_amount is null or p_amount<=0 or p_amount<>round(p_amount,2) or nullif(btrim(p_note),'') is null then raise exception 'Enter week, bonus amount and reason';end if;
 if not exists(select 1 from public.staff where id=p_staff and role in ('tailor','helper','supervisor') and active) then raise exception 'Choose active staff';end if;
 perform pg_advisory_xact_lock(hashtext('sg-company-savings'));
 select (public.owner_company_savings()->>'available_bonus')::numeric into available;
 if p_amount>available then raise exception 'Bonus exceeds released unallocated savings';end if;
 perform 1 from public.staff where id=p_staff for no key update;
 if exists(select 1 from public.salary_closures where staff_id=p_staff and week_start=w) then raise exception 'Salary week already closed';end if;
 insert into public.salary_adjustments(staff_id,week_start,kind,amount,note,recorded_by) values(p_staff,w,'bonus',p_amount,'Diwali bonus: '||btrim(p_note),(public.me()).id) returning id into a;
 insert into public.company_savings_bonus_allocations(staff_id,week_start,amount,adjustment_id,recorded_by) values(p_staff,w,p_amount,a,(public.me()).id);
end $$;
revoke execute on function public.owner_company_savings(),public.record_company_savings_release(date,numeric,text),public.allocate_company_savings_bonus(uuid,date,numeric,text) from public,anon,authenticated;
grant execute on function public.owner_company_savings(),public.record_company_savings_release(date,numeric,text),public.allocate_company_savings_bonus(uuid,date,numeric,text) to authenticated;
create function public.confirm_company_standard_withholding(p_week date,p_date date) returns void language plpgsql security definer set search_path=public,pg_temp as $$
declare w date:=public.sg_week_start(p_week); base numeric; savings numeric; tax numeric; prior_s numeric; prior_t numeric;
begin
 if public.my_role() is distinct from 'owner' then raise exception 'Owner confirms actual company deductions';end if;
 if p_week is null or p_date is null or p_date>(now() at time zone 'Asia/Kolkata')::date then raise exception 'Choose actual deduction date';end if;
 perform pg_advisory_xact_lock(hashtext('sg-company-settlement:'||w::text));
 select coalesce(sum(amount),0) into base from public.company_bill_events where bill_date>=w and bill_date<w+7;
 select round(base*.05,2),round(base*.01,2) into savings,tax;
 select coalesce(sum(amount) filter(where kind='diwali_savings'),0),coalesce(sum(amount) filter(where kind='tds'),0) into prior_s,prior_t from public.company_week_settlement_entries where bill_week=w and voided_at is null;
 if savings<prior_s or tax<prior_t then raise exception 'Existing actual deduction exceeds standard estimate; review manually';end if;
 if savings>prior_s then perform public.record_company_week_settlement(w,p_date,'diwali_savings',savings-prior_s,'Confirmed 5% Diwali savings on bill before GST',null);end if;
 if tax>prior_t then perform public.record_company_week_settlement(w,p_date,'tds',tax-prior_t,'Confirmed 1% TDS on bill before GST',null);end if;
end $$;
revoke execute on function public.confirm_company_standard_withholding(date,date) from public,anon,authenticated;
grant execute on function public.confirm_company_standard_withholding(date,date) to authenticated;
notify pgrst,'reload schema';
commit;