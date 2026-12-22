begin;
-- Actual company pass / advance bills are separate from dispatch DCs.
create table public.company_style_orders(
 style_id uuid primary key references public.styles(id), order_qty integer not null check(order_qty>0),
 changed_at timestamptz not null default now(), changed_by uuid not null references public.staff(id)
);
create table public.company_pass_advance_bills(
 id uuid primary key default gen_random_uuid(),style_id uuid not null references public.styles(id),
 bill_no text not null check(btrim(bill_no)<>''),bill_date date not null,
 pass_qty integer not null check(pass_qty>=0),advance_qty integer not null check(advance_qty>=0),check(pass_qty+advance_qty>0),
 rate numeric(10,2) not null check(rate>=0),advance_percent numeric(5,2) not null default 80 check(advance_percent>=0 and advance_percent<=100),
 recorded_by uuid not null references public.staff(id),recorded_at timestamptz not null default now(),
 voided_at timestamptz,voided_by uuid references public.staff(id)
);
create unique index company_pass_advance_ref on public.company_pass_advance_bills(style_id,upper(btrim(bill_no))) where voided_at is null;
create table public.company_advance_releases(
 id uuid primary key default gen_random_uuid(),bill_id uuid not null references public.company_pass_advance_bills(id),pass_date date not null,
 pass_reference text not null check(btrim(pass_reference)<>''),qty integer not null check(qty>0),recorded_by uuid not null references public.staff(id),
 recorded_at timestamptz not null default now(),voided_at timestamptz,voided_by uuid references public.staff(id)
);
create unique index company_advance_pass_ref on public.company_advance_releases(bill_id,upper(btrim(pass_reference))) where voided_at is null;
alter table public.company_style_orders enable row level security;
alter table public.company_pass_advance_bills enable row level security;
alter table public.company_advance_releases enable row level security;
revoke all on public.company_style_orders,public.company_pass_advance_bills,public.company_advance_releases from public,anon,authenticated;
grant select on public.company_style_orders to authenticated;
create policy company_style_order_read on public.company_style_orders for select to authenticated using(public.is_boss());
create function public.set_company_order_qty(p_style uuid,p_qty integer) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
begin
 if not coalesce(public.is_boss(),false) then raise exception 'Only owner or supervisor enters order quantity';end if;
 if p_qty is null or p_qty<=0 then raise exception 'Enter company order quantity';end if;
 perform 1 from public.styles where id=p_style for no key update;
 if not found then raise exception 'Style missing';end if;
 if p_qty<(select coalesce(sum(pass_qty+advance_qty),0) from public.company_pass_advance_bills where style_id=p_style and voided_at is null) then raise exception 'Order quantity cannot be less than pieces already billed';end if;
 insert into public.company_style_orders(style_id,order_qty,changed_by) values(p_style,p_qty,(public.me()).id) on conflict(style_id) do update set order_qty=excluded.order_qty,changed_at=now(),changed_by=excluded.changed_by;
 insert into public.activity_log(staff_id,action,detail) values((public.me()).id,'company_order_quantity',jsonb_build_object('style',p_style,'qty',p_qty));
end $$;
create function public.record_pass_advance_bill(p_style uuid,p_bill_no text,p_date date,p_pass integer,p_advance integer) returns uuid
language plpgsql security definer set search_path=public,pg_temp as $$
declare target bigint; already bigint; r numeric; bid uuid;
begin
 if not coalesce(public.is_boss(),false) then raise exception 'Only owner or supervisor enters company bill';end if;
 if p_date is null or p_date>(now() at time zone 'Asia/Kolkata')::date or nullif(btrim(p_bill_no),'') is null or p_pass is null or p_advance is null or p_pass<0 or p_advance<0 or p_pass::bigint+p_advance=0 then raise exception 'Enter bill reference, date and positive pass or advance quantity';end if;
 perform 1 from public.styles where id=p_style for no key update;
 if not found then raise exception 'Style missing';end if;
 select coalesce((select order_qty from public.company_style_orders where style_id=p_style),(select sum(qty) from public.style_sizes where style_id=p_style)) into target;
 if target is null or target<=0 then raise exception 'Set company order quantity first';end if;
 select coalesce(sum(pass_qty+advance_qty),0) into already from public.company_pass_advance_bills where style_id=p_style and voided_at is null;
 if already+p_pass::bigint+p_advance>target then raise exception 'Only % pieces remain billable against company order',greatest(target-already,0);end if;
 select rg.company_rate into r from public.styles st left join public.rate_groups rg on rg.id=st.group_id where st.id=p_style;
 if r is null then raise exception 'Owner must set company rate first';end if;
 insert into public.company_pass_advance_bills(style_id,bill_no,bill_date,pass_qty,advance_qty,rate,recorded_by) values(p_style,btrim(p_bill_no),p_date,p_pass,p_advance,r,(public.me()).id) returning id into bid;
 return bid;
end $$;
create function public.release_company_advance(p_bill uuid,p_date date,p_ref text,p_qty integer) returns uuid
language plpgsql security definer set search_path=public,pg_temp as $$
declare b public.company_pass_advance_bills; released bigint; rid uuid;
begin
 if not coalesce(public.is_boss(),false) then raise exception 'Only owner or supervisor confirms company pass bill';end if;
 select * into b from public.company_pass_advance_bills where id=p_bill and voided_at is null for update;
 if not found then raise exception 'Advance bill missing';end if;
 if p_date is null or p_date<b.bill_date or p_date>(now() at time zone 'Asia/Kolkata')::date or nullif(btrim(p_ref),'') is null or p_qty is null or p_qty<=0 then raise exception 'Enter actual pass date, reference and pieces';end if;
 select coalesce(sum(qty),0) into released from public.company_advance_releases where bill_id=p_bill and voided_at is null;
 if released+p_qty>b.advance_qty then raise exception 'Only % advance pieces remain pending',b.advance_qty-released;end if;
 insert into public.company_advance_releases(bill_id,pass_date,pass_reference,qty,recorded_by) values(p_bill,p_date,btrim(p_ref),p_qty,(public.me()).id) returning id into rid;
 return rid;
end $$;
create function public.void_pass_advance_bill(p_bill uuid) returns void language plpgsql security definer set search_path=public,pg_temp as $$
begin
 if public.my_role() is distinct from 'owner' then raise exception 'Only owner can cancel bill entries';end if;
 perform 1 from public.company_pass_advance_bills where id=p_bill and voided_at is null for update;
 if not found then raise exception 'Bill missing';end if;
 if exists(select 1 from public.company_advance_releases where bill_id=p_bill and voided_at is null) then raise exception 'Cancel pass release entries first';end if;
 update public.company_pass_advance_bills set voided_at=now(),voided_by=(public.me()).id where id=p_bill;
end $$;
create function public.void_company_advance_release(p_release uuid) returns void language plpgsql security definer set search_path=public,pg_temp as $$
begin
 if public.my_role() is distinct from 'owner' then raise exception 'Only owner can cancel release';end if;
 update public.company_advance_releases set voided_at=now(),voided_by=(public.me()).id where id=p_release and voided_at is null;
 if not found then raise exception 'Pass release missing';end if;
end $$;
-- Quantity is counted only on a new bill; a later pass releases money without re-counting any pieces.
create view public.company_bill_events as
 with base as(select b.id,b.style_id,b.bill_no,b.bill_date,b.pass_qty+b.advance_qty new_qty,b.pass_qty,b.advance_qty,round((b.pass_qty+b.advance_qty*b.advance_percent/100)*b.rate,2) amount from public.company_pass_advance_bills b where b.voided_at is null),
 releases as(select r.id,b.style_id,r.pass_reference bill_no,r.pass_date bill_date,0 new_qty,0 pass_qty,0 advance_qty,round(r.qty*b.rate*(100-b.advance_percent)/100,2) amount from public.company_advance_releases r join public.company_pass_advance_bills b on b.id=r.bill_id where r.voided_at is null and b.voided_at is null),
 events as(select * from base union all select * from releases)
 select e.*,round(e.amount*0.025,2)*2 gst,e.amount+round(e.amount*0.025,2)*2 gross from events e;
revoke all on public.company_bill_events from public,anon,authenticated;
create function public.company_order_progress() returns table(style_id uuid,style_no text,colour text,order_qty bigint,delivered bigint,billed_qty bigint,pass_qty bigint,pending_advance_qty bigint,unbilled_order_qty bigint,excess_pieces bigint,rate numeric)
language sql stable security definer set search_path=public,pg_temp as $$
 with p as(select s.id,s.style_no,s.colour,coalesce(o.order_qty::bigint,(select sum(z.qty) from public.style_sizes z where z.style_id=s.id)) target,coalesce((select sum(d.qty) from public.delivery_challan_bundles d join public.delivery_challans c on c.id=d.dc_id where c.style_id=s.id),0) delivered,rg.company_rate
 from public.styles s left join public.company_style_orders o on o.style_id=s.id left join public.rate_groups rg on rg.id=s.group_id),
 b as(select b.style_id,sum(b.pass_qty+b.advance_qty) billed,sum(b.pass_qty) passed,sum(b.advance_qty) advanced from public.company_pass_advance_bills b where b.voided_at is null group by 1),
 r as(select b.style_id,sum(r.qty) released from public.company_advance_releases r join public.company_pass_advance_bills b on b.id=r.bill_id where r.voided_at is null and b.voided_at is null group by 1)
 select p.id,p.style_no,p.colour,p.target,p.delivered,coalesce(b.billed,0),coalesce(b.passed,0)+coalesce(r.released,0),coalesce(b.advanced,0)-coalesce(r.released,0),case when p.target is not null then greatest(p.target-coalesce(b.billed,0),0) end,case when p.target is not null then greatest(p.delivered-p.target,0) else 0 end,case when public.my_role()='owner' or public.supervisor_can('earnings') then p.company_rate end
 from p left join b on b.style_id=p.id left join r on r.style_id=p.id where public.is_boss() order by p.style_no,p.colour
$$;
create function public.company_pass_bill_register() returns table(id uuid,style_id uuid,style_no text,colour text,bill_no text,bill_date date,pass_qty integer,advance_qty integer,released_qty bigint,pending_qty bigint,rate numeric,advance_percent numeric,issued_amount numeric,pending_value numeric)
language sql stable security definer set search_path=public,pg_temp as $$
 select b.id,b.style_id,s.style_no,s.colour,b.bill_no,b.bill_date,b.pass_qty,b.advance_qty,coalesce(r.qty,0),b.advance_qty-coalesce(r.qty,0),
 case when public.my_role()='owner' or public.supervisor_can('earnings') then b.rate end,b.advance_percent,
 case when public.my_role()='owner' or public.supervisor_can('earnings') then round((b.pass_qty+b.advance_qty*b.advance_percent/100+coalesce(r.qty,0)*(100-b.advance_percent)/100)*b.rate,2) end,
 case when public.my_role()='owner' or public.supervisor_can('earnings') then round((b.advance_qty-coalesce(r.qty,0))*b.rate*(100-b.advance_percent)/100,2) end
 from public.company_pass_advance_bills b join public.styles s on s.id=b.style_id left join lateral(select sum(qty) qty from public.company_advance_releases where bill_id=b.id and voided_at is null)r on true where b.voided_at is null and public.is_boss() order by b.bill_date desc,b.id
$$;
create function public.company_pass_bill_events(p_from date,p_to date) returns table(id uuid,style_no text,colour text,bill_no text,bill_date date,new_qty integer,amount numeric,gst numeric,gross numeric)
language sql stable security definer set search_path=public,pg_temp as $$
 select e.id,s.style_no,s.colour,e.bill_no,e.bill_date,e.new_qty,e.amount,e.gst,e.gross from public.company_bill_events e join public.styles s on s.id=e.style_id where (public.my_role()='owner' or (public.my_role()='supervisor' and public.supervisor_can('earnings'))) and (p_from is null or e.bill_date>=p_from) and (p_to is null or e.bill_date<=p_to) order by e.bill_date desc,e.id
$$;
create or replace function public.owner_week_totals(p_week date) returns jsonb
language sql stable security definer set search_path=public,pg_temp as $$
 with wk as (select public.sg_week_start(p_week) w),
 bills as(select coalesce(sum(e.amount),0) revenue,coalesce(sum(e.gross),0) gross,coalesce(sum(e.gst),0) gst,coalesce(sum(e.new_qty),0) dc_qty,0 pending_rates from public.company_bill_events e cross join wk where e.bill_date>=wk.w and e.bill_date<wk.w+7),
 salary as(select coalesce(sum(piece_pay+shift_pay+extra_pay),0) accrued,coalesce(sum(greatest(net_pay,0)) filter(where not closed),0) balance,coalesce(sum(net_pay) filter(where closed),0) paid,coalesce(sum(advance),0) advance,coalesce(sum(deduction),0) deductions,coalesce(sum(pending_count),0) pending_rates from public.weekly_salary_summary(p_week)),
 correction as(select coalesce(sum(a.amount),0) amt from public.salary_adjustments a cross join wk where a.week_start=wk.w and a.kind='advance_credit' and a.voided_at is null),
 expense as(select coalesce(sum(x.amount),0) amount,count(*) entries from public.operating_expenses x cross join wk where x.voided_at is null and x.expense_date>=wk.w and x.expense_date<wk.w+7)
 select case when public.my_role()='owner' then jsonb_build_object('revenue',b.revenue,'gross',b.gross,'gst',b.gst,'dc_qty',b.dc_qty,
 'salary_cost',s.accrued-c.amt,'salary_balance',s.balance,'paid',s.paid,'advance',s.advance,'deductions',s.deductions,
 'other_expenses',e.amount,'expense_entries',e.entries,'margin_recorded',b.revenue-(s.accrued-c.amt)-e.amount,'pending_rates',b.pending_rates+s.pending_rates) end
 from bills b,salary s,correction c,expense e
$$;
create or replace function public.supervisor_dashboard_amounts(p_week date) returns jsonb
language sql stable security definer set search_path=public,pg_temp as $$
 with wk as (select public.sg_week_start(p_week) w),
 b as (select coalesce(sum(e.amount),0) revenue,coalesce(sum(e.gross),0) gross,coalesce(sum(e.gst),0) gst,0 pending from public.company_bill_events e cross join wk where e.bill_date>=wk.w and e.bill_date<wk.w+7),
 s as (select coalesce(sum(w.qty*w.rate),0) salary,count(*) filter(where w.rate is null) pending from public.work w join public.staff st on st.id=w.staff_id cross join wk where st.role='tailor' and w.done_at>=wk.w::timestamp at time zone 'Asia/Kolkata' and w.done_at<(wk.w+7)::timestamp at time zone 'Asia/Kolkata')
 select jsonb_build_object('earnings',case when public.my_role()='supervisor' and public.supervisor_can('earnings') then to_jsonb(b) end,'tailor_salary',case when public.my_role()='supervisor' and public.supervisor_can('salary') then to_jsonb(s) end) from b,s
$$;
create or replace function public.owner_daily_finance(p_week date) returns table(day date,earnings numeric,tailor_pay numeric,helper_pay numeric,supervisor_pay numeric,other_salary numeric,other_expenses numeric,helper_shifts numeric,supervisor_shifts numeric,margin numeric)
language sql stable security definer set search_path=public,pg_temp as $$
 with wk as(select public.sg_week_start(p_week) w), days as(select w+i day from wk cross join generate_series(0,6) i),
 bills as(select e.bill_date day,sum(e.amount) amt from public.company_bill_events e cross join wk where e.bill_date>=w and e.bill_date<w+7 group by 1),
 workday as(select (x.done_at at time zone 'Asia/Kolkata')::date day,sum(x.qty*x.rate) amt from public.work x join public.staff s on s.id=x.staff_id cross join wk where s.role='tailor' and x.done_at>=w::timestamp at time zone 'Asia/Kolkata' and x.done_at<(w+7)::timestamp at time zone 'Asia/Kolkata' group by 1),
 shifts as(select h.shift_date day,sum(round(h.shift_count*h.rate,2)) filter(where s.role='helper') helper_pay,sum(round(h.shift_count*h.rate,2)) filter(where s.role='supervisor') supervisor_pay,sum(h.shift_count) filter(where s.role='helper') helpers,sum(h.shift_count) filter(where s.role='supervisor') supervisors from public.staff_shifts h join public.staff s on s.id=h.staff_id cross join wk where h.approval_status='approved' and h.shift_date>=w and h.shift_date<w+7 group by 1),
 extras as(select least(greatest((a.created_at at time zone 'Asia/Kolkata')::date,w),w+6) day,sum(a.amount) amt from public.salary_adjustments a cross join wk where a.week_start=w and a.voided_at is null and a.kind in ('bonus','credit') group by 1),
 expense as(select x.expense_date day,sum(x.amount) amt from public.operating_expenses x cross join wk where x.voided_at is null and x.expense_date>=w and x.expense_date<w+7 group by 1)
 select d.day,coalesce(b.amt,0),coalesce(x.amt,0),coalesce(s.helper_pay,0),coalesce(s.supervisor_pay,0),coalesce(a.amt,0),coalesce(e.amt,0),coalesce(s.helpers,0),coalesce(s.supervisors,0),coalesce(b.amt,0)-coalesce(x.amt,0)-coalesce(s.helper_pay,0)-coalesce(s.supervisor_pay,0)-coalesce(a.amt,0)-coalesce(e.amt,0)
 from days d left join bills b on b.day=d.day left join workday x on x.day=d.day left join shifts s on s.day=d.day left join extras a on a.day=d.day left join expense e on e.day=d.day where public.my_role()='owner' order by d.day
$$;
revoke execute on function public.set_company_order_qty(uuid,integer),public.record_pass_advance_bill(uuid,text,date,integer,integer),public.release_company_advance(uuid,date,text,integer),public.void_pass_advance_bill(uuid),public.void_company_advance_release(uuid),public.company_order_progress(),public.company_pass_bill_register(),public.company_pass_bill_events(date,date) from public,anon,authenticated;
grant execute on function public.set_company_order_qty(uuid,integer),public.record_pass_advance_bill(uuid,text,date,integer,integer),public.release_company_advance(uuid,date,text,integer),public.void_pass_advance_bill(uuid),public.void_company_advance_release(uuid),public.company_order_progress(),public.company_pass_bill_register(),public.company_pass_bill_events(date,date) to authenticated;
notify pgrst,'reload schema';
commit;
