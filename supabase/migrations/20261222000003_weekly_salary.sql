-- Weekly earnings and payroll: Thursday through Wednesday, India time.
begin;
create function public.sg_week_start(p_date date) returns date language sql immutable
as $$ select p_date - ((extract(dow from p_date)::integer - 4 + 7) % 7) $$;
create table public.staff_pay_settings (
 staff_id uuid primary key references public.staff(id),
 shift_rate numeric(10,2) check(shift_rate>=0),
 show_pay boolean not null default true,
 upi_id text check(upi_id is null or upi_id ~ '^[A-Za-z0-9._-]+@[A-Za-z0-9._-]+
);
create table public.staff_shifts (
 staff_id uuid not null references public.staff(id),
 shift_date date not null,
 shift_count numeric(6,2) not null check(shift_count>0),
 rate numeric(10,2) check(rate>=0),
 recorded_by uuid not null references public.staff(id),
 primary key(staff_id,shift_date)
);
create table public.salary_adjustments (
 id uuid primary key default gen_random_uuid(),
 staff_id uuid not null references public.staff(id),
 week_start date not null check(week_start=public.sg_week_start(week_start)),
 kind text not null check(kind in ('bonus','credit','advance','deduction')),
 amount numeric(12,2) not null check(amount>0),
 note text not null check(btrim(note)<>''),
 recorded_by uuid not null references public.staff(id),
 created_at timestamptz not null default now()
);
create table public.salary_closures (
 staff_id uuid not null references public.staff(id),
 week_start date not null check(week_start=public.sg_week_start(week_start)),
 piece_qty bigint not null,
 piece_pay numeric(16,2) not null,
 shift_count numeric(12,2) not null,
 shift_pay numeric(16,2) not null,
 extra_pay numeric(16,2) not null,
 advance numeric(16,2) not null,
 deduction numeric(16,2) not null,
 net_pay numeric(16,2) not null check(net_pay>=0),
 payment_method text not null check(payment_method in ('Cash','GPay')),
 upi_id text,
 closed_by uuid not null references public.staff(id),
 closed_at timestamptz not null default now(),
 primary key(staff_id,week_start)
);
alter table public.staff_pay_settings enable row level security;
alter table public.staff_shifts enable row level security;
alter table public.salary_adjustments enable row level security;
alter table public.salary_closures enable row level security;
create policy pay_settings_owner on public.staff_pay_settings for select to authenticated using(public.my_role()='owner');
create policy shifts_owner on public.staff_shifts for select to authenticated using(public.my_role()='owner');
create policy salary_adjustments_owner on public.salary_adjustments for select to authenticated using(public.my_role()='owner');
create policy salary_closures_owner on public.salary_closures for select to authenticated using(public.my_role()='owner');
revoke all on public.staff_pay_settings,public.staff_shifts,public.salary_adjustments,public.salary_closures from public,anon,authenticated;
grant select on public.staff_pay_settings,public.staff_shifts,public.salary_adjustments,public.salary_closures to authenticated;

create function public.set_staff_pay_settings(p_staff uuid,p_rate numeric,p_show boolean,p_upi text) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
begin
 if public.my_role() is distinct from 'owner' then raise exception 'Only the owner can set salary rates'; end if;
 if not exists(select 1 from public.staff where id=p_staff and role in ('tailor','helper','supervisor')) then raise exception 'Choose a staff account'; end if;
 if p_rate<0 or p_show is null then raise exception 'Invalid pay settings'; end if;
 if nullif(btrim(p_upi),'') is not null and btrim(p_upi) !~ '^[A-Za-z0-9._-]+@[A-Za-z0-9._-]+
 insert into public.staff_pay_settings(staff_id,shift_rate,show_pay,upi_id) values(p_staff,p_rate,p_show,nullif(btrim(p_upi),''))
 on conflict(staff_id) do update set shift_rate=excluded.shift_rate,show_pay=excluded.show_pay,upi_id=excluded.upi_id;
 -- Fill only previously pending, still-open shift rates. Existing snapshots stay unchanged.
 if p_rate is not null then update public.staff_shifts sh set rate=p_rate where sh.staff_id=p_staff and sh.rate is null and not exists(select 1 from public.salary_closures c where c.staff_id=sh.staff_id and c.week_start=public.sg_week_start(sh.shift_date)); end if;
end $$;
create function public.record_staff_shift(p_staff uuid,p_date date,p_count numeric) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
declare r text; price numeric(10,2); w date;
begin
 if not public.is_boss() then raise exception 'Only the owner or supervisor can record shifts'; end if;
 select role into r from public.staff where id=p_staff and active for no key update;
 if r not in ('helper','supervisor') or r is null then raise exception 'Choose active helper or supervisor'; end if;
 if public.my_role()<>'owner' and r<>'helper' then raise exception 'Only the owner can record supervisor shifts'; end if;
 if p_date is null or p_date>(now() at time zone 'Asia/Kolkata')::date or p_count is null or p_count<=0 or p_count>99 or p_count<>round(p_count,2) then raise exception 'Enter a valid shift date and positive shift count'; end if;
 w:=public.sg_week_start(p_date);
 if exists(select 1 from public.salary_closures where staff_id=p_staff and week_start=w) then raise exception 'This salary week is closed'; end if;
 select shift_rate into price from public.staff_pay_settings where staff_id=p_staff;
 insert into public.staff_shifts(staff_id,shift_date,shift_count,rate,recorded_by) values(p_staff,p_date,p_count,price,(public.me()).id)
 on conflict(staff_id,shift_date) do update set shift_count=excluded.shift_count,rate=coalesce(public.staff_shifts.rate,excluded.rate),recorded_by=excluded.recorded_by;
 insert into public.activity_log(staff_id,action,detail) values((public.me()).id,'shift_saved',jsonb_build_object('worker',p_staff,'date',p_date,'count',p_count));
end $$;
create function public.weekly_shift_counts(p_week date) returns table(staff_id uuid,name text,role text,shift_date date,shift_count numeric)
language sql stable security definer set search_path=public,pg_temp as $$
 select s.id,s.name,s.role,h.shift_date,h.shift_count from public.staff_shifts h join public.staff s on s.id=h.staff_id
 where h.shift_date>=public.sg_week_start(p_week) and h.shift_date<public.sg_week_start(p_week)+7
 and (public.my_role()='owner' or (public.my_role()='supervisor' and s.role='helper') or s.id=(public.me()).id)
 order by h.shift_date,s.name
$$;
create function public.add_salary_adjustment(p_staff uuid,p_week date,p_kind text,p_amount numeric,p_note text) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
begin
 if public.my_role() is distinct from 'owner' then raise exception 'Only the owner can record pay adjustments'; end if;
 perform 1 from public.staff where id=p_staff and role in ('tailor','helper','supervisor') for no key update;
 if not found then raise exception 'Staff not found'; end if;
 if p_week is null or exists(select 1 from public.salary_closures where staff_id=p_staff and week_start=public.sg_week_start(p_week)) then raise exception 'Choose an open salary week'; end if;
 if p_kind not in ('bonus','credit','advance','deduction') or p_amount is null or p_amount<=0 or nullif(btrim(p_note),'') is null then raise exception 'Enter a valid amount and reason'; end if;
 insert into public.salary_adjustments(staff_id,week_start,kind,amount,note,recorded_by) values(p_staff,public.sg_week_start(p_week),p_kind,p_amount,btrim(p_note),(public.me()).id);
end $$;

create function public.weekly_salary_summary(p_week date) returns table(
 staff_id uuid,name text,role text,week_start date,piece_qty bigint,piece_pay numeric,shift_count numeric,shift_pay numeric,
 extra_pay numeric,advance numeric,deduction numeric,net_pay numeric,pending_count bigint,pay_visible boolean,
 closed boolean,payment_method text
) language sql stable security definer set search_path=public,pg_temp as $$
 with wk as (select public.sg_week_start(p_week) w),
 calc as (
 select s.id,s.name,s.role,wk.w,
 coalesce(c.piece_qty,p.qty,0)::bigint piece_qty,
 coalesce(c.piece_pay,p.amount,0) piece_pay,
 coalesce(c.shift_count,h.n,0) shift_count,
 coalesce(c.shift_pay,h.amount,0) shift_pay,
 coalesce(c.extra_pay,a.extra,0) extra_pay,
 coalesce(c.advance,a.adv,0) advance,
 coalesce(c.deduction,a.ded,0) deduction,
 coalesce(c.net_pay,coalesce(p.amount,0)+coalesce(h.amount,0)+coalesce(a.extra,0)-coalesce(a.adv,0)-coalesce(a.ded,0)) net_pay,
 case when c.staff_id is not null then 0 else coalesce(p.pending,0)+coalesce(h.pending,0) end pending_count,
 (public.my_role()='owner' or coalesce(ps.show_pay,true)) visible,
 c.staff_id is not null closed,c.payment_method
 from public.staff s cross join wk
 left join public.staff_pay_settings ps on ps.staff_id=s.id
 left join public.salary_closures c on c.staff_id=s.id and c.week_start=wk.w
 left join lateral (select sum(qty)::bigint qty,sum(qty*rate) amount,count(*) filter(where rate is null) pending from public.work where staff_id=s.id and s.role='tailor' and done_at >= (wk.w::timestamp at time zone 'Asia/Kolkata') and done_at < ((wk.w+7)::timestamp at time zone 'Asia/Kolkata')) p on true
 left join lateral (select sum(shift_count) n,sum(round(shift_count*rate,2)) amount,count(*) filter(where rate is null) pending from public.staff_shifts where staff_id=s.id and shift_date>=wk.w and shift_date<wk.w+7) h on true
 left join lateral (select sum(amount) filter(where kind in ('bonus','credit')) extra,sum(amount) filter(where kind='advance') adv,sum(amount) filter(where kind='deduction') ded from public.salary_adjustments where staff_id=s.id and week_start=wk.w) a on true
 where s.role in ('tailor','helper','supervisor') and (public.my_role()='owner' or s.id=(public.me()).id)
 )
 select id,name,role,w,piece_qty,case when visible then piece_pay end,shift_count,case when visible then shift_pay end,
 case when visible then extra_pay end,case when visible then advance end,case when visible then deduction end,
 case when visible then net_pay end,pending_count,visible,closed,case when visible then payment_method end
 from calc order by role,name
$$;

create function public.close_weekly_salary(p_staff uuid,p_week date,p_method text) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
declare r record; w date:=public.sg_week_start(p_week); payment_upi text;
begin
 if public.my_role() is distinct from 'owner' then raise exception 'Only the owner closes salary'; end if;
 if w is null or w+7>(now() at time zone 'Asia/Kolkata')::date then raise exception 'Close salary only after Wednesday ends'; end if;
 if p_method is null or p_method not in ('GPay','Cash') then raise exception 'Choose payment method'; end if;
 perform 1 from public.staff where id=p_staff for no key update;
 select * into r from public.weekly_salary_summary(w) where staff_id=p_staff;
 if not found then raise exception 'Staff not found'; end if;
 if r.closed then raise exception 'This week is already closed'; end if;
 if r.pending_count>0 then raise exception 'Set pending piece or shift rates first'; end if;
 if r.net_pay<0 then raise exception 'Advances exceed payable salary. Review the balance first.'; end if;
 if p_method='GPay' then select upi_id into payment_upi from public.staff_pay_settings where staff_id=p_staff; if payment_upi is null then raise exception 'Save the staff UPI ID first'; end if; end if;
 insert into public.salary_closures(staff_id,week_start,piece_qty,piece_pay,shift_count,shift_pay,extra_pay,advance,deduction,net_pay,payment_method,upi_id,closed_by)
 values(p_staff,w,r.piece_qty,r.piece_pay,r.shift_count,r.shift_pay,r.extra_pay,r.advance,r.deduction,r.net_pay,p_method,payment_upi,(public.me()).id);
 insert into public.activity_log(staff_id,action,detail) values((public.me()).id,'salary_closed',jsonb_build_object('worker',p_staff,'week',w,'method',p_method));
end $$;
-- Work creation and closure serialize on the worker row; closed salary snapshots
-- remain fixed. A correction should be recorded in a later open salary week.
create function public.sg_guard_closed_work() returns trigger language plpgsql security definer set search_path=public,pg_temp as $$
declare worker uuid; d date;
begin
 if tg_op='INSERT' then worker:=new.staff_id;d:=(new.done_at at time zone 'Asia/Kolkata')::date;
 else worker:=old.staff_id;d:=(old.done_at at time zone 'Asia/Kolkata')::date; end if;
 perform 1 from public.staff where id=worker for no key update;
 if exists(select 1 from public.salary_closures where staff_id=worker and week_start=public.sg_week_start(d)) then raise exception 'Salary for this work is closed; use an adjustment in an open week'; end if;
 if tg_op='DELETE' then return old;end if;
 return new;
end $$;
create trigger sg_closed_work_guard before insert or update or delete on public.work for each row execute function public.sg_guard_closed_work();
revoke execute on function public.sg_week_start(date),public.set_staff_pay_settings(uuid,numeric,boolean,text),public.record_staff_shift(uuid,date,numeric),public.weekly_shift_counts(date),public.add_salary_adjustment(uuid,date,text,numeric,text),public.weekly_salary_summary(date),public.close_weekly_salary(uuid,date,text),public.sg_guard_closed_work() from public,anon,authenticated;
grant execute on function public.sg_week_start(date),public.set_staff_pay_settings(uuid,numeric,boolean,text),public.record_staff_shift(uuid,date,numeric),public.weekly_shift_counts(date),public.add_salary_adjustment(uuid,date,text,numeric,text),public.weekly_salary_summary(date),public.close_weekly_salary(uuid,date,text) to authenticated;
notify pgrst,'reload schema';
commit;
)
);
create table public.staff_shifts (
 staff_id uuid not null references public.staff(id),
 shift_date date not null,
 shift_count numeric(6,2) not null check(shift_count>0),
 rate numeric(10,2) check(rate>=0),
 recorded_by uuid not null references public.staff(id),
 primary key(staff_id,shift_date)
);
create table public.salary_adjustments (
 id uuid primary key default gen_random_uuid(),
 staff_id uuid not null references public.staff(id),
 week_start date not null check(week_start=public.sg_week_start(week_start)),
 kind text not null check(kind in ('bonus','credit','advance','deduction')),
 amount numeric(12,2) not null check(amount>0),
 note text not null check(btrim(note)<>''),
 recorded_by uuid not null references public.staff(id),
 created_at timestamptz not null default now()
);
create table public.salary_closures (
 staff_id uuid not null references public.staff(id),
 week_start date not null check(week_start=public.sg_week_start(week_start)),
 piece_qty bigint not null,
 piece_pay numeric(16,2) not null,
 shift_count numeric(12,2) not null,
 shift_pay numeric(16,2) not null,
 extra_pay numeric(16,2) not null,
 advance numeric(16,2) not null,
 deduction numeric(16,2) not null,
 net_pay numeric(16,2) not null check(net_pay>=0),
 payment_method text not null check(payment_method in ('Cash','GPay')),
 closed_by uuid not null references public.staff(id),
 closed_at timestamptz not null default now(),
 primary key(staff_id,week_start)
);
alter table public.staff_pay_settings enable row level security;
alter table public.staff_shifts enable row level security;
alter table public.salary_adjustments enable row level security;
alter table public.salary_closures enable row level security;
create policy pay_settings_owner on public.staff_pay_settings for select to authenticated using(public.my_role()='owner');
create policy shifts_owner on public.staff_shifts for select to authenticated using(public.my_role()='owner');
create policy salary_adjustments_owner on public.salary_adjustments for select to authenticated using(public.my_role()='owner');
create policy salary_closures_owner on public.salary_closures for select to authenticated using(public.my_role()='owner');
revoke all on public.staff_pay_settings,public.staff_shifts,public.salary_adjustments,public.salary_closures from public,anon,authenticated;
grant select on public.staff_pay_settings,public.staff_shifts,public.salary_adjustments,public.salary_closures to authenticated;

create function public.set_staff_pay_settings(p_staff uuid,p_rate numeric,p_show boolean) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
begin
 if public.my_role() is distinct from 'owner' then raise exception 'Only the owner can set salary rates'; end if;
 if not exists(select 1 from public.staff where id=p_staff and role in ('tailor','helper','supervisor')) then raise exception 'Choose a staff account'; end if;
 if p_rate<0 or p_show is null then raise exception 'Invalid pay settings'; end if;
 insert into public.staff_pay_settings(staff_id,shift_rate,show_pay) values(p_staff,p_rate,p_show)
 on conflict(staff_id) do update set shift_rate=excluded.shift_rate,show_pay=excluded.show_pay;
 -- Fill only previously pending, still-open shift rates. Existing snapshots stay unchanged.
 if p_rate is not null then update public.staff_shifts sh set rate=p_rate where sh.staff_id=p_staff and sh.rate is null and not exists(select 1 from public.salary_closures c where c.staff_id=sh.staff_id and c.week_start=public.sg_week_start(sh.shift_date)); end if;
end $$;
create function public.record_staff_shift(p_staff uuid,p_date date,p_count numeric) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
declare r text; price numeric(10,2); w date;
begin
 if not public.is_boss() then raise exception 'Only the owner or supervisor can record shifts'; end if;
 select role into r from public.staff where id=p_staff and active for no key update;
 if r not in ('helper','supervisor') or r is null then raise exception 'Choose active helper or supervisor'; end if;
 if public.my_role()<>'owner' and r<>'helper' then raise exception 'Only the owner can record supervisor shifts'; end if;
 if p_date is null or p_date>(now() at time zone 'Asia/Kolkata')::date or p_count is null or p_count<=0 or p_count>99 or p_count<>round(p_count,2) then raise exception 'Enter a valid shift date and positive shift count'; end if;
 w:=public.sg_week_start(p_date);
 if exists(select 1 from public.salary_closures where staff_id=p_staff and week_start=w) then raise exception 'This salary week is closed'; end if;
 select shift_rate into price from public.staff_pay_settings where staff_id=p_staff;
 insert into public.staff_shifts(staff_id,shift_date,shift_count,rate,recorded_by) values(p_staff,p_date,p_count,price,(public.me()).id)
 on conflict(staff_id,shift_date) do update set shift_count=excluded.shift_count,rate=coalesce(public.staff_shifts.rate,excluded.rate),recorded_by=excluded.recorded_by;
 insert into public.activity_log(staff_id,action,detail) values((public.me()).id,'shift_saved',jsonb_build_object('worker',p_staff,'date',p_date,'count',p_count));
end $$;
create function public.weekly_shift_counts(p_week date) returns table(staff_id uuid,name text,role text,shift_date date,shift_count numeric)
language sql stable security definer set search_path=public,pg_temp as $$
 select s.id,s.name,s.role,h.shift_date,h.shift_count from public.staff_shifts h join public.staff s on s.id=h.staff_id
 where h.shift_date>=public.sg_week_start(p_week) and h.shift_date<public.sg_week_start(p_week)+7
 and (public.my_role()='owner' or (public.my_role()='supervisor' and s.role='helper') or s.id=(public.me()).id)
 order by h.shift_date,s.name
$$;
create function public.add_salary_adjustment(p_staff uuid,p_week date,p_kind text,p_amount numeric,p_note text) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
begin
 if public.my_role() is distinct from 'owner' then raise exception 'Only the owner can record pay adjustments'; end if;
 perform 1 from public.staff where id=p_staff and role in ('tailor','helper','supervisor') for no key update;
 if not found then raise exception 'Staff not found'; end if;
 if p_week is null or exists(select 1 from public.salary_closures where staff_id=p_staff and week_start=public.sg_week_start(p_week)) then raise exception 'Choose an open salary week'; end if;
 if p_kind not in ('bonus','credit','advance','deduction') or p_amount is null or p_amount<=0 or nullif(btrim(p_note),'') is null then raise exception 'Enter a valid amount and reason'; end if;
 insert into public.salary_adjustments(staff_id,week_start,kind,amount,note,recorded_by) values(p_staff,public.sg_week_start(p_week),p_kind,p_amount,btrim(p_note),(public.me()).id);
end $$;

create function public.weekly_salary_summary(p_week date) returns table(
 staff_id uuid,name text,role text,week_start date,piece_qty bigint,piece_pay numeric,shift_count numeric,shift_pay numeric,
 extra_pay numeric,advance numeric,deduction numeric,net_pay numeric,pending_count bigint,pay_visible boolean,
 closed boolean,payment_method text
) language sql stable security definer set search_path=public,pg_temp as $$
 with wk as (select public.sg_week_start(p_week) w),
 calc as (
 select s.id,s.name,s.role,wk.w,
 coalesce(c.piece_qty,p.qty,0)::bigint piece_qty,
 coalesce(c.piece_pay,p.amount,0) piece_pay,
 coalesce(c.shift_count,h.n,0) shift_count,
 coalesce(c.shift_pay,h.amount,0) shift_pay,
 coalesce(c.extra_pay,a.extra,0) extra_pay,
 coalesce(c.advance,a.adv,0) advance,
 coalesce(c.deduction,a.ded,0) deduction,
 coalesce(c.net_pay,coalesce(p.amount,0)+coalesce(h.amount,0)+coalesce(a.extra,0)-coalesce(a.adv,0)-coalesce(a.ded,0)) net_pay,
 case when c.staff_id is not null then 0 else coalesce(p.pending,0)+coalesce(h.pending,0) end pending_count,
 (public.my_role()='owner' or coalesce(ps.show_pay,true)) visible,
 c.staff_id is not null closed,c.payment_method
 from public.staff s cross join wk
 left join public.staff_pay_settings ps on ps.staff_id=s.id
 left join public.salary_closures c on c.staff_id=s.id and c.week_start=wk.w
 left join lateral (select sum(qty)::bigint qty,sum(qty*rate) amount,count(*) filter(where rate is null) pending from public.work where staff_id=s.id and s.role='tailor' and done_at >= (wk.w::timestamp at time zone 'Asia/Kolkata') and done_at < ((wk.w+7)::timestamp at time zone 'Asia/Kolkata')) p on true
 left join lateral (select sum(shift_count) n,sum(round(shift_count*rate,2)) amount,count(*) filter(where rate is null) pending from public.staff_shifts where staff_id=s.id and shift_date>=wk.w and shift_date<wk.w+7) h on true
 left join lateral (select sum(amount) filter(where kind in ('bonus','credit')) extra,sum(amount) filter(where kind='advance') adv,sum(amount) filter(where kind='deduction') ded from public.salary_adjustments where staff_id=s.id and week_start=wk.w) a on true
 where s.role in ('tailor','helper','supervisor') and (public.my_role()='owner' or s.id=(public.me()).id)
 )
 select id,name,role,w,piece_qty,case when visible then piece_pay end,shift_count,case when visible then shift_pay end,
 case when visible then extra_pay end,case when visible then advance end,case when visible then deduction end,
 case when visible then net_pay end,pending_count,visible,closed,case when visible then payment_method end
 from calc order by role,name
$$;

create function public.close_weekly_salary(p_staff uuid,p_week date,p_method text) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
declare r record; w date:=public.sg_week_start(p_week);
begin
 if public.my_role() is distinct from 'owner' then raise exception 'Only the owner closes salary'; end if;
 if w is null or w+7>(now() at time zone 'Asia/Kolkata')::date then raise exception 'Close salary only after Wednesday ends'; end if;
 if p_method is null or p_method not in ('GPay','Cash') then raise exception 'Choose payment method'; end if;
 perform 1 from public.staff where id=p_staff for no key update;
 select * into r from public.weekly_salary_summary(w) where staff_id=p_staff;
 if not found then raise exception 'Staff not found'; end if;
 if r.closed then raise exception 'This week is already closed'; end if;
 if r.pending_count>0 then raise exception 'Set pending piece or shift rates first'; end if;
 if r.net_pay<0 then raise exception 'Advances exceed payable salary. Review the balance first.'; end if;
 insert into public.salary_closures(staff_id,week_start,piece_qty,piece_pay,shift_count,shift_pay,extra_pay,advance,deduction,net_pay,payment_method,closed_by)
 values(p_staff,w,r.piece_qty,r.piece_pay,r.shift_count,r.shift_pay,r.extra_pay,r.advance,r.deduction,r.net_pay,p_method,(public.me()).id);
 insert into public.activity_log(staff_id,action,detail) values((public.me()).id,'salary_closed',jsonb_build_object('worker',p_staff,'week',w,'method',p_method));
end $$;
-- Work creation and closure serialize on the worker row; closed salary snapshots
-- remain fixed. A correction should be recorded in a later open salary week.
create function public.sg_guard_closed_work() returns trigger language plpgsql security definer set search_path=public,pg_temp as $$
declare worker uuid; d date;
begin
 if tg_op='INSERT' then worker:=new.staff_id;d:=(new.done_at at time zone 'Asia/Kolkata')::date;
 else worker:=old.staff_id;d:=(old.done_at at time zone 'Asia/Kolkata')::date; end if;
 perform 1 from public.staff where id=worker for no key update;
 if exists(select 1 from public.salary_closures where staff_id=worker and week_start=public.sg_week_start(d)) then raise exception 'Salary for this work is closed; use an adjustment in an open week'; end if;
 if tg_op='DELETE' then return old;end if;
 return new;
end $$;
create trigger sg_closed_work_guard before insert or update or delete on public.work for each row execute function public.sg_guard_closed_work();
revoke execute on function public.sg_week_start(date),public.set_staff_pay_settings(uuid,numeric,boolean,text),public.record_staff_shift(uuid,date,numeric),public.weekly_shift_counts(date),public.add_salary_adjustment(uuid,date,text,numeric,text),public.weekly_salary_summary(date),public.close_weekly_salary(uuid,date,text),public.sg_guard_closed_work() from public,anon,authenticated;
grant execute on function public.sg_week_start(date),public.set_staff_pay_settings(uuid,numeric,boolean,text),public.record_staff_shift(uuid,date,numeric),public.weekly_shift_counts(date),public.add_salary_adjustment(uuid,date,text,numeric,text),public.weekly_salary_summary(date),public.close_weekly_salary(uuid,date,text) to authenticated;
notify pgrst,'reload schema';
commit;
 then raise exception 'Enter a valid UPI ID'; end if;
 insert into public.staff_pay_settings(staff_id,shift_rate,show_pay) values(p_staff,p_rate,p_show)
 on conflict(staff_id) do update set shift_rate=excluded.shift_rate,show_pay=excluded.show_pay;
 -- Fill only previously pending, still-open shift rates. Existing snapshots stay unchanged.
 if p_rate is not null then update public.staff_shifts sh set rate=p_rate where sh.staff_id=p_staff and sh.rate is null and not exists(select 1 from public.salary_closures c where c.staff_id=sh.staff_id and c.week_start=public.sg_week_start(sh.shift_date)); end if;
end $$;
create function public.record_staff_shift(p_staff uuid,p_date date,p_count numeric) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
declare r text; price numeric(10,2); w date;
begin
 if not public.is_boss() then raise exception 'Only the owner or supervisor can record shifts'; end if;
 select role into r from public.staff where id=p_staff and active for no key update;
 if r not in ('helper','supervisor') or r is null then raise exception 'Choose active helper or supervisor'; end if;
 if public.my_role()<>'owner' and r<>'helper' then raise exception 'Only the owner can record supervisor shifts'; end if;
 if p_date is null or p_date>(now() at time zone 'Asia/Kolkata')::date or p_count is null or p_count<=0 or p_count>99 or p_count<>round(p_count,2) then raise exception 'Enter a valid shift date and positive shift count'; end if;
 w:=public.sg_week_start(p_date);
 if exists(select 1 from public.salary_closures where staff_id=p_staff and week_start=w) then raise exception 'This salary week is closed'; end if;
 select shift_rate into price from public.staff_pay_settings where staff_id=p_staff;
 insert into public.staff_shifts(staff_id,shift_date,shift_count,rate,recorded_by) values(p_staff,p_date,p_count,price,(public.me()).id)
 on conflict(staff_id,shift_date) do update set shift_count=excluded.shift_count,rate=coalesce(public.staff_shifts.rate,excluded.rate),recorded_by=excluded.recorded_by;
 insert into public.activity_log(staff_id,action,detail) values((public.me()).id,'shift_saved',jsonb_build_object('worker',p_staff,'date',p_date,'count',p_count));
end $$;
create function public.weekly_shift_counts(p_week date) returns table(staff_id uuid,name text,role text,shift_date date,shift_count numeric)
language sql stable security definer set search_path=public,pg_temp as $$
 select s.id,s.name,s.role,h.shift_date,h.shift_count from public.staff_shifts h join public.staff s on s.id=h.staff_id
 where h.shift_date>=public.sg_week_start(p_week) and h.shift_date<public.sg_week_start(p_week)+7
 and (public.my_role()='owner' or (public.my_role()='supervisor' and s.role='helper') or s.id=(public.me()).id)
 order by h.shift_date,s.name
$$;
create function public.add_salary_adjustment(p_staff uuid,p_week date,p_kind text,p_amount numeric,p_note text) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
begin
 if public.my_role() is distinct from 'owner' then raise exception 'Only the owner can record pay adjustments'; end if;
 perform 1 from public.staff where id=p_staff and role in ('tailor','helper','supervisor') for no key update;
 if not found then raise exception 'Staff not found'; end if;
 if p_week is null or exists(select 1 from public.salary_closures where staff_id=p_staff and week_start=public.sg_week_start(p_week)) then raise exception 'Choose an open salary week'; end if;
 if p_kind not in ('bonus','credit','advance','deduction') or p_amount is null or p_amount<=0 or nullif(btrim(p_note),'') is null then raise exception 'Enter a valid amount and reason'; end if;
 insert into public.salary_adjustments(staff_id,week_start,kind,amount,note,recorded_by) values(p_staff,public.sg_week_start(p_week),p_kind,p_amount,btrim(p_note),(public.me()).id);
end $$;

create function public.weekly_salary_summary(p_week date) returns table(
 staff_id uuid,name text,role text,week_start date,piece_qty bigint,piece_pay numeric,shift_count numeric,shift_pay numeric,
 extra_pay numeric,advance numeric,deduction numeric,net_pay numeric,pending_count bigint,pay_visible boolean,
 closed boolean,payment_method text
) language sql stable security definer set search_path=public,pg_temp as $$
 with wk as (select public.sg_week_start(p_week) w),
 calc as (
 select s.id,s.name,s.role,wk.w,
 coalesce(c.piece_qty,p.qty,0)::bigint piece_qty,
 coalesce(c.piece_pay,p.amount,0) piece_pay,
 coalesce(c.shift_count,h.n,0) shift_count,
 coalesce(c.shift_pay,h.amount,0) shift_pay,
 coalesce(c.extra_pay,a.extra,0) extra_pay,
 coalesce(c.advance,a.adv,0) advance,
 coalesce(c.deduction,a.ded,0) deduction,
 coalesce(c.net_pay,coalesce(p.amount,0)+coalesce(h.amount,0)+coalesce(a.extra,0)-coalesce(a.adv,0)-coalesce(a.ded,0)) net_pay,
 case when c.staff_id is not null then 0 else coalesce(p.pending,0)+coalesce(h.pending,0) end pending_count,
 (public.my_role()='owner' or coalesce(ps.show_pay,true)) visible,
 c.staff_id is not null closed,c.payment_method
 from public.staff s cross join wk
 left join public.staff_pay_settings ps on ps.staff_id=s.id
 left join public.salary_closures c on c.staff_id=s.id and c.week_start=wk.w
 left join lateral (select sum(qty)::bigint qty,sum(qty*rate) amount,count(*) filter(where rate is null) pending from public.work where staff_id=s.id and s.role='tailor' and done_at >= (wk.w::timestamp at time zone 'Asia/Kolkata') and done_at < ((wk.w+7)::timestamp at time zone 'Asia/Kolkata')) p on true
 left join lateral (select sum(shift_count) n,sum(round(shift_count*rate,2)) amount,count(*) filter(where rate is null) pending from public.staff_shifts where staff_id=s.id and shift_date>=wk.w and shift_date<wk.w+7) h on true
 left join lateral (select sum(amount) filter(where kind in ('bonus','credit')) extra,sum(amount) filter(where kind='advance') adv,sum(amount) filter(where kind='deduction') ded from public.salary_adjustments where staff_id=s.id and week_start=wk.w) a on true
 where s.role in ('tailor','helper','supervisor') and (public.my_role()='owner' or s.id=(public.me()).id)
 )
 select id,name,role,w,piece_qty,case when visible then piece_pay end,shift_count,case when visible then shift_pay end,
 case when visible then extra_pay end,case when visible then advance end,case when visible then deduction end,
 case when visible then net_pay end,pending_count,visible,closed,case when visible then payment_method end
 from calc order by role,name
$$;

create function public.close_weekly_salary(p_staff uuid,p_week date,p_method text) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
declare r record; w date:=public.sg_week_start(p_week);
begin
 if public.my_role() is distinct from 'owner' then raise exception 'Only the owner closes salary'; end if;
 if w is null or w+7>(now() at time zone 'Asia/Kolkata')::date then raise exception 'Close salary only after Wednesday ends'; end if;
 if p_method is null or p_method not in ('GPay','Cash') then raise exception 'Choose payment method'; end if;
 perform 1 from public.staff where id=p_staff for no key update;
 select * into r from public.weekly_salary_summary(w) where staff_id=p_staff;
 if not found then raise exception 'Staff not found'; end if;
 if r.closed then raise exception 'This week is already closed'; end if;
 if r.pending_count>0 then raise exception 'Set pending piece or shift rates first'; end if;
 if r.net_pay<0 then raise exception 'Advances exceed payable salary. Review the balance first.'; end if;
 insert into public.salary_closures(staff_id,week_start,piece_qty,piece_pay,shift_count,shift_pay,extra_pay,advance,deduction,net_pay,payment_method,closed_by)
 values(p_staff,w,r.piece_qty,r.piece_pay,r.shift_count,r.shift_pay,r.extra_pay,r.advance,r.deduction,r.net_pay,p_method,(public.me()).id);
 insert into public.activity_log(staff_id,action,detail) values((public.me()).id,'salary_closed',jsonb_build_object('worker',p_staff,'week',w,'method',p_method));
end $$;
-- Work creation and closure serialize on the worker row; closed salary snapshots
-- remain fixed. A correction should be recorded in a later open salary week.
create function public.sg_guard_closed_work() returns trigger language plpgsql security definer set search_path=public,pg_temp as $$
declare worker uuid; d date;
begin
 if tg_op='INSERT' then worker:=new.staff_id;d:=(new.done_at at time zone 'Asia/Kolkata')::date;
 else worker:=old.staff_id;d:=(old.done_at at time zone 'Asia/Kolkata')::date; end if;
 perform 1 from public.staff where id=worker for no key update;
 if exists(select 1 from public.salary_closures where staff_id=worker and week_start=public.sg_week_start(d)) then raise exception 'Salary for this work is closed; use an adjustment in an open week'; end if;
 if tg_op='DELETE' then return old;end if;
 return new;
end $$;
create trigger sg_closed_work_guard before insert or update or delete on public.work for each row execute function public.sg_guard_closed_work();
revoke execute on function public.sg_week_start(date),public.set_staff_pay_settings(uuid,numeric,boolean,text),public.record_staff_shift(uuid,date,numeric),public.weekly_shift_counts(date),public.add_salary_adjustment(uuid,date,text,numeric,text),public.weekly_salary_summary(date),public.close_weekly_salary(uuid,date,text),public.sg_guard_closed_work() from public,anon,authenticated;
grant execute on function public.sg_week_start(date),public.set_staff_pay_settings(uuid,numeric,boolean,text),public.record_staff_shift(uuid,date,numeric),public.weekly_shift_counts(date),public.add_salary_adjustment(uuid,date,text,numeric,text),public.weekly_salary_summary(date),public.close_weekly_salary(uuid,date,text) to authenticated;
notify pgrst,'reload schema';
commit;
)
);
create table public.staff_shifts (
 staff_id uuid not null references public.staff(id),
 shift_date date not null,
 shift_count numeric(6,2) not null check(shift_count>0),
 rate numeric(10,2) check(rate>=0),
 recorded_by uuid not null references public.staff(id),
 primary key(staff_id,shift_date)
);
create table public.salary_adjustments (
 id uuid primary key default gen_random_uuid(),
 staff_id uuid not null references public.staff(id),
 week_start date not null check(week_start=public.sg_week_start(week_start)),
 kind text not null check(kind in ('bonus','credit','advance','deduction')),
 amount numeric(12,2) not null check(amount>0),
 note text not null check(btrim(note)<>''),
 recorded_by uuid not null references public.staff(id),
 created_at timestamptz not null default now()
);
create table public.salary_closures (
 staff_id uuid not null references public.staff(id),
 week_start date not null check(week_start=public.sg_week_start(week_start)),
 piece_qty bigint not null,
 piece_pay numeric(16,2) not null,
 shift_count numeric(12,2) not null,
 shift_pay numeric(16,2) not null,
 extra_pay numeric(16,2) not null,
 advance numeric(16,2) not null,
 deduction numeric(16,2) not null,
 net_pay numeric(16,2) not null check(net_pay>=0),
 payment_method text not null check(payment_method in ('Cash','GPay')),
 closed_by uuid not null references public.staff(id),
 closed_at timestamptz not null default now(),
 primary key(staff_id,week_start)
);
alter table public.staff_pay_settings enable row level security;
alter table public.staff_shifts enable row level security;
alter table public.salary_adjustments enable row level security;
alter table public.salary_closures enable row level security;
create policy pay_settings_owner on public.staff_pay_settings for select to authenticated using(public.my_role()='owner');
create policy shifts_owner on public.staff_shifts for select to authenticated using(public.my_role()='owner');
create policy salary_adjustments_owner on public.salary_adjustments for select to authenticated using(public.my_role()='owner');
create policy salary_closures_owner on public.salary_closures for select to authenticated using(public.my_role()='owner');
revoke all on public.staff_pay_settings,public.staff_shifts,public.salary_adjustments,public.salary_closures from public,anon,authenticated;
grant select on public.staff_pay_settings,public.staff_shifts,public.salary_adjustments,public.salary_closures to authenticated;

create function public.set_staff_pay_settings(p_staff uuid,p_rate numeric,p_show boolean) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
begin
 if public.my_role() is distinct from 'owner' then raise exception 'Only the owner can set salary rates'; end if;
 if not exists(select 1 from public.staff where id=p_staff and role in ('tailor','helper','supervisor')) then raise exception 'Choose a staff account'; end if;
 if p_rate<0 or p_show is null then raise exception 'Invalid pay settings'; end if;
 insert into public.staff_pay_settings(staff_id,shift_rate,show_pay) values(p_staff,p_rate,p_show)
 on conflict(staff_id) do update set shift_rate=excluded.shift_rate,show_pay=excluded.show_pay;
 -- Fill only previously pending, still-open shift rates. Existing snapshots stay unchanged.
 if p_rate is not null then update public.staff_shifts sh set rate=p_rate where sh.staff_id=p_staff and sh.rate is null and not exists(select 1 from public.salary_closures c where c.staff_id=sh.staff_id and c.week_start=public.sg_week_start(sh.shift_date)); end if;
end $$;
create function public.record_staff_shift(p_staff uuid,p_date date,p_count numeric) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
declare r text; price numeric(10,2); w date;
begin
 if not public.is_boss() then raise exception 'Only the owner or supervisor can record shifts'; end if;
 select role into r from public.staff where id=p_staff and active for no key update;
 if r not in ('helper','supervisor') or r is null then raise exception 'Choose active helper or supervisor'; end if;
 if public.my_role()<>'owner' and r<>'helper' then raise exception 'Only the owner can record supervisor shifts'; end if;
 if p_date is null or p_date>(now() at time zone 'Asia/Kolkata')::date or p_count is null or p_count<=0 or p_count>99 or p_count<>round(p_count,2) then raise exception 'Enter a valid shift date and positive shift count'; end if;
 w:=public.sg_week_start(p_date);
 if exists(select 1 from public.salary_closures where staff_id=p_staff and week_start=w) then raise exception 'This salary week is closed'; end if;
 select shift_rate into price from public.staff_pay_settings where staff_id=p_staff;
 insert into public.staff_shifts(staff_id,shift_date,shift_count,rate,recorded_by) values(p_staff,p_date,p_count,price,(public.me()).id)
 on conflict(staff_id,shift_date) do update set shift_count=excluded.shift_count,rate=coalesce(public.staff_shifts.rate,excluded.rate),recorded_by=excluded.recorded_by;
 insert into public.activity_log(staff_id,action,detail) values((public.me()).id,'shift_saved',jsonb_build_object('worker',p_staff,'date',p_date,'count',p_count));
end $$;
create function public.weekly_shift_counts(p_week date) returns table(staff_id uuid,name text,role text,shift_date date,shift_count numeric)
language sql stable security definer set search_path=public,pg_temp as $$
 select s.id,s.name,s.role,h.shift_date,h.shift_count from public.staff_shifts h join public.staff s on s.id=h.staff_id
 where h.shift_date>=public.sg_week_start(p_week) and h.shift_date<public.sg_week_start(p_week)+7
 and (public.my_role()='owner' or (public.my_role()='supervisor' and s.role='helper') or s.id=(public.me()).id)
 order by h.shift_date,s.name
$$;
create function public.add_salary_adjustment(p_staff uuid,p_week date,p_kind text,p_amount numeric,p_note text) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
begin
 if public.my_role() is distinct from 'owner' then raise exception 'Only the owner can record pay adjustments'; end if;
 perform 1 from public.staff where id=p_staff and role in ('tailor','helper','supervisor') for no key update;
 if not found then raise exception 'Staff not found'; end if;
 if p_week is null or exists(select 1 from public.salary_closures where staff_id=p_staff and week_start=public.sg_week_start(p_week)) then raise exception 'Choose an open salary week'; end if;
 if p_kind not in ('bonus','credit','advance','deduction') or p_amount is null or p_amount<=0 or nullif(btrim(p_note),'') is null then raise exception 'Enter a valid amount and reason'; end if;
 insert into public.salary_adjustments(staff_id,week_start,kind,amount,note,recorded_by) values(p_staff,public.sg_week_start(p_week),p_kind,p_amount,btrim(p_note),(public.me()).id);
end $$;

create function public.weekly_salary_summary(p_week date) returns table(
 staff_id uuid,name text,role text,week_start date,piece_qty bigint,piece_pay numeric,shift_count numeric,shift_pay numeric,
 extra_pay numeric,advance numeric,deduction numeric,net_pay numeric,pending_count bigint,pay_visible boolean,
 closed boolean,payment_method text
) language sql stable security definer set search_path=public,pg_temp as $$
 with wk as (select public.sg_week_start(p_week) w),
 calc as (
 select s.id,s.name,s.role,wk.w,
 coalesce(c.piece_qty,p.qty,0)::bigint piece_qty,
 coalesce(c.piece_pay,p.amount,0) piece_pay,
 coalesce(c.shift_count,h.n,0) shift_count,
 coalesce(c.shift_pay,h.amount,0) shift_pay,
 coalesce(c.extra_pay,a.extra,0) extra_pay,
 coalesce(c.advance,a.adv,0) advance,
 coalesce(c.deduction,a.ded,0) deduction,
 coalesce(c.net_pay,coalesce(p.amount,0)+coalesce(h.amount,0)+coalesce(a.extra,0)-coalesce(a.adv,0)-coalesce(a.ded,0)) net_pay,
 case when c.staff_id is not null then 0 else coalesce(p.pending,0)+coalesce(h.pending,0) end pending_count,
 (public.my_role()='owner' or coalesce(ps.show_pay,true)) visible,
 c.staff_id is not null closed,c.payment_method
 from public.staff s cross join wk
 left join public.staff_pay_settings ps on ps.staff_id=s.id
 left join public.salary_closures c on c.staff_id=s.id and c.week_start=wk.w
 left join lateral (select sum(qty)::bigint qty,sum(qty*rate) amount,count(*) filter(where rate is null) pending from public.work where staff_id=s.id and s.role='tailor' and done_at >= (wk.w::timestamp at time zone 'Asia/Kolkata') and done_at < ((wk.w+7)::timestamp at time zone 'Asia/Kolkata')) p on true
 left join lateral (select sum(shift_count) n,sum(round(shift_count*rate,2)) amount,count(*) filter(where rate is null) pending from public.staff_shifts where staff_id=s.id and shift_date>=wk.w and shift_date<wk.w+7) h on true
 left join lateral (select sum(amount) filter(where kind in ('bonus','credit')) extra,sum(amount) filter(where kind='advance') adv,sum(amount) filter(where kind='deduction') ded from public.salary_adjustments where staff_id=s.id and week_start=wk.w) a on true
 where s.role in ('tailor','helper','supervisor') and (public.my_role()='owner' or s.id=(public.me()).id)
 )
 select id,name,role,w,piece_qty,case when visible then piece_pay end,shift_count,case when visible then shift_pay end,
 case when visible then extra_pay end,case when visible then advance end,case when visible then deduction end,
 case when visible then net_pay end,pending_count,visible,closed,case when visible then payment_method end
 from calc order by role,name
$$;

create function public.close_weekly_salary(p_staff uuid,p_week date,p_method text) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
declare r record; w date:=public.sg_week_start(p_week);
begin
 if public.my_role() is distinct from 'owner' then raise exception 'Only the owner closes salary'; end if;
 if w is null or w+7>(now() at time zone 'Asia/Kolkata')::date then raise exception 'Close salary only after Wednesday ends'; end if;
 if p_method is null or p_method not in ('GPay','Cash') then raise exception 'Choose payment method'; end if;
 perform 1 from public.staff where id=p_staff for no key update;
 select * into r from public.weekly_salary_summary(w) where staff_id=p_staff;
 if not found then raise exception 'Staff not found'; end if;
 if r.closed then raise exception 'This week is already closed'; end if;
 if r.pending_count>0 then raise exception 'Set pending piece or shift rates first'; end if;
 if r.net_pay<0 then raise exception 'Advances exceed payable salary. Review the balance first.'; end if;
 insert into public.salary_closures(staff_id,week_start,piece_qty,piece_pay,shift_count,shift_pay,extra_pay,advance,deduction,net_pay,payment_method,closed_by)
 values(p_staff,w,r.piece_qty,r.piece_pay,r.shift_count,r.shift_pay,r.extra_pay,r.advance,r.deduction,r.net_pay,p_method,(public.me()).id);
 insert into public.activity_log(staff_id,action,detail) values((public.me()).id,'salary_closed',jsonb_build_object('worker',p_staff,'week',w,'method',p_method));
end $$;
-- Work creation and closure serialize on the worker row; closed salary snapshots
-- remain fixed. A correction should be recorded in a later open salary week.
create function public.sg_guard_closed_work() returns trigger language plpgsql security definer set search_path=public,pg_temp as $$
declare worker uuid; d date;
begin
 if tg_op='INSERT' then worker:=new.staff_id;d:=(new.done_at at time zone 'Asia/Kolkata')::date;
 else worker:=old.staff_id;d:=(old.done_at at time zone 'Asia/Kolkata')::date; end if;
 perform 1 from public.staff where id=worker for no key update;
 if exists(select 1 from public.salary_closures where staff_id=worker and week_start=public.sg_week_start(d)) then raise exception 'Salary for this work is closed; use an adjustment in an open week'; end if;
 if tg_op='DELETE' then return old;end if;
 return new;
end $$;
create trigger sg_closed_work_guard before insert or update or delete on public.work for each row execute function public.sg_guard_closed_work();
revoke execute on function public.sg_week_start(date),public.set_staff_pay_settings(uuid,numeric,boolean,text),public.record_staff_shift(uuid,date,numeric),public.weekly_shift_counts(date),public.add_salary_adjustment(uuid,date,text,numeric,text),public.weekly_salary_summary(date),public.close_weekly_salary(uuid,date,text),public.sg_guard_closed_work() from public,anon,authenticated;
grant execute on function public.sg_week_start(date),public.set_staff_pay_settings(uuid,numeric,boolean,text),public.record_staff_shift(uuid,date,numeric),public.weekly_shift_counts(date),public.add_salary_adjustment(uuid,date,text,numeric,text),public.weekly_salary_summary(date),public.close_weekly_salary(uuid,date,text) to authenticated;
notify pgrst,'reload schema';
commit;
