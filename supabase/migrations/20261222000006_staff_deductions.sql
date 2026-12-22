begin;
create table public.staff_deduction_options(
 staff_id uuid primary key references public.staff(id),
 esi boolean not null default false,
 pf boolean not null default false,
 room_rent boolean not null default false,
 canteen boolean not null default false
);
alter table public.staff_deduction_options enable row level security;
revoke all on public.staff_deduction_options from public,anon,authenticated;
grant select on public.staff_deduction_options to authenticated;
create policy deductions_owner on public.staff_deduction_options for select to authenticated using(public.my_role()='owner');
create function public.set_staff_deduction_options(p_staff uuid,p_esi boolean,p_pf boolean,p_room boolean,p_canteen boolean) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
begin
 if public.my_role() is distinct from 'owner' then raise exception 'Only the owner sets deduction options';end if;
 if not exists(select 1 from public.staff where id=p_staff and role in ('tailor','helper','supervisor')) then raise exception 'Choose staff';end if;
 insert into public.staff_deduction_options values(p_staff,p_esi,p_pf,p_room,p_canteen)
 on conflict(staff_id) do update set esi=excluded.esi,pf=excluded.pf,room_rent=excluded.room_rent,canteen=excluded.canteen;
 insert into public.activity_log(staff_id,action,detail) values((public.me()).id,'deduction_options_saved',jsonb_build_object('staff',p_staff,'esi',p_esi,'pf',p_pf,'room_rent',p_room,'canteen',p_canteen));
end $$;
create function public.create_staff_with_deductions(p_name text,p_phone text,p_role text,p_upi text,p_payment_phone text,p_whatsapp text,p_esi boolean,p_pf boolean,p_room boolean,p_canteen boolean) returns uuid
language plpgsql security definer set search_path=public,pg_temp as $$
declare person uuid;
begin
 if public.my_role() is distinct from 'owner' then raise exception 'Only owner creates staff';end if;
 person:=public.create_staff_with_payment(p_name,p_phone,p_role,p_upi,p_payment_phone,p_whatsapp);
 perform public.set_staff_deduction_options(person,p_esi,p_pf,p_room,p_canteen);
 return person;
end $$;
alter table public.salary_adjustments drop constraint salary_adjustments_kind_check;
alter table public.salary_adjustments add constraint salary_adjustments_kind_check check(kind in ('bonus','credit','advance','advance_credit','deduction','esi','pf','room_rent','canteen'));
create or replace function public.add_salary_adjustment(p_staff uuid,p_week date,p_kind text,p_amount numeric,p_note text) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
declare enabled boolean;
begin
 if public.my_role() is distinct from 'owner' then raise exception 'Only owner records adjustments';end if;
 perform 1 from public.staff where id=p_staff and role in ('tailor','helper','supervisor') for no key update;if not found then raise exception 'Staff not found';end if;
 if p_week is null or exists(select 1 from public.salary_closures where staff_id=p_staff and week_start=public.sg_week_start(p_week)) then raise exception 'Choose an open salary week';end if;
 if p_kind is null or p_kind not in ('bonus','credit','advance','advance_credit','deduction','esi','pf','room_rent','canteen') or p_amount is null or p_amount<=0 or p_amount<>round(p_amount,2) or nullif(btrim(p_note),'') is null then raise exception 'Enter valid amount and reason';end if;
 if p_kind in ('esi','pf','room_rent','canteen') then
 select case p_kind when 'esi' then esi when 'pf' then pf when 'room_rent' then room_rent when 'canteen' then canteen end into enabled from public.staff_deduction_options where staff_id=p_staff;
 if not coalesce(enabled,false) then raise exception 'Deduction is not enabled for this staff';end if;
 end if;
 insert into public.salary_adjustments(staff_id,week_start,kind,amount,note,recorded_by) values(p_staff,public.sg_week_start(p_week),p_kind,p_amount,btrim(p_note),(public.me()).id);
end $$;
create function public.deduction_history(p_from date,p_to date,p_staff uuid default null)
returns table(id uuid,staff_id uuid,week_start date,kind text,amount numeric,note text,recorded_at timestamptz,cancelled boolean)
language sql stable security definer set search_path=public,pg_temp as $$
 select a.id,a.staff_id,a.week_start,a.kind,a.amount,a.note,a.created_at,a.voided_at is not null from public.salary_adjustments a
 where a.kind in ('advance','advance_credit','deduction','esi','pf','room_rent','canteen')
 and a.week_start between public.sg_week_start(p_from) and public.sg_week_start(p_to)
 and (p_staff is null or a.staff_id=p_staff) and (public.my_role()='owner' or a.staff_id=(public.me()).id)
 order by a.week_start desc,a.created_at desc
$$;
create or replace function public.weekly_salary_summary(p_week date) returns table(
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
 left join lateral (select sum(shift_count) filter(where approval_status='approved') n,sum(round(shift_count*rate,2)) filter(where approval_status='approved') amount,count(*) filter(where approval_status='pending' or (approval_status='approved' and rate is null)) pending from public.staff_shifts where staff_id=s.id and shift_date>=wk.w and shift_date<wk.w+7) h on true
 left join lateral (select sum(amount) filter(where kind in ('bonus','credit','advance_credit')) extra,sum(amount) filter(where kind='advance') adv,sum(amount) filter(where kind in ('deduction','esi','pf','room_rent','canteen')) ded from public.salary_adjustments where staff_id=s.id and week_start=wk.w and voided_at is null) a on true
 where s.role in ('tailor','helper','supervisor') and (public.my_role()='owner' or s.id=(public.me()).id)
 )
 select id,name,role,w,piece_qty,case when visible then piece_pay end,shift_count,case when visible then shift_pay end,
 case when visible then extra_pay end,case when visible then advance end,case when visible then deduction end,
 case when visible then net_pay end,pending_count,visible,closed,case when visible then payment_method end
 from calc order by role,name
$$;
revoke execute on function public.set_staff_deduction_options(uuid,boolean,boolean,boolean,boolean),public.create_staff_with_deductions(text,text,text,text,text,text,boolean,boolean,boolean,boolean),public.deduction_history(date,date,uuid) from public,anon,authenticated;
grant execute on function public.set_staff_deduction_options(uuid,boolean,boolean,boolean,boolean),public.create_staff_with_deductions(text,text,text,text,text,text,boolean,boolean,boolean,boolean),public.deduction_history(date,date,uuid) to authenticated;
notify pgrst,'reload schema';
commit;