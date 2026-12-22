begin;
alter table public.company_week_settlement_entries drop constraint company_week_settlement_entries_kind_check;
alter table public.company_week_settlement_entries add constraint company_week_settlement_entries_kind_check check(kind in ('received','gst_received','canteen','room_rent','esi','pf','other','diwali_savings','tds'));
create unique index company_week_gst_receipt_reference on public.company_week_settlement_entries(bill_week,reference) where kind='gst_received' and reference is not null and voided_at is null;
create or replace function public.record_company_week_settlement(p_week date,p_date date,p_kind text,p_amount numeric,p_note text,p_ref text) returns uuid
language plpgsql security definer set search_path=public,pg_temp as $$
declare w date:=public.sg_week_start(p_week); gross numeric; allocated numeric; eid uuid;
begin
 if public.my_role() is distinct from 'owner' then raise exception 'Owner records company settlement';end if;
 if p_week is null or p_date is null or p_date>(now() at time zone 'Asia/Kolkata')::date or p_kind is null or p_kind not in ('received','gst_received','canteen','room_rent','esi','pf','other','diwali_savings','tds') or p_amount is null or p_amount<=0 or p_amount<>round(p_amount,2) or nullif(btrim(p_note),'') is null then raise exception 'Enter week, actual date, category, amount and reason';end if;
 perform pg_advisory_xact_lock(hashtext('sg-company-settlement:'||w::text));
 select coalesce(sum(e.gross),0) into gross from public.company_bill_events e where e.bill_date>=w and e.bill_date<w+7;
 select coalesce(sum(amount),0) into allocated from public.company_week_settlement_entries where bill_week=w and voided_at is null;
 if p_kind='gst_received' and p_amount+(select coalesce(sum(amount),0) from public.company_week_settlement_entries where bill_week=w and kind='gst_received' and voided_at is null)>(select coalesce(sum(gst),0) from public.company_bill_events where bill_date>=w and bill_date<w+7) then raise exception 'GST receipt exceeds GST due for selected bill week';end if;
 if allocated+p_amount>gross then raise exception 'Amount exceeds unpaid bill balance for selected week';end if;
 insert into public.company_week_settlement_entries(bill_week,entry_date,kind,amount,note,reference,recorded_by)
 values(w,p_date,p_kind,p_amount,btrim(p_note),nullif(btrim(p_ref),''),(public.me()).id) returning id into eid;
 return eid;
end $$;


create or replace function public.company_week_settlement(p_week date) returns jsonb language sql stable security definer set search_path=public,pg_temp as $$
 with wk as(select public.sg_week_start(p_week) w),
 bills as(select coalesce(sum(e.amount),0) amount,coalesce(sum(e.gst),0) gst,coalesce(sum(e.gross),0) gross from public.company_bill_events e cross join wk where e.bill_date>=w and e.bill_date<w+7),
 d as(select coalesce(sum(amount) filter(where kind in ('received','gst_received')),0) received,coalesce(sum(amount) filter(where kind not in ('received','gst_received')),0) deducted,
 coalesce(sum(amount) filter(where kind='canteen'),0) canteen,coalesce(sum(amount) filter(where kind='room_rent'),0) room_rent,
 coalesce(sum(amount) filter(where kind='esi'),0) esi,coalesce(sum(amount) filter(where kind='pf'),0) pf,coalesce(sum(amount) filter(where kind='other'),0) other,coalesce(sum(amount) filter(where kind='diwali_savings'),0) savings,coalesce(sum(amount) filter(where kind='tds'),0) tds
 from public.company_week_settlement_entries x cross join wk where x.bill_week=w and x.voided_at is null),
 actual as(select coalesce(sum(amount),0) received_in_week from public.company_week_settlement_entries x cross join wk where x.kind in ('received','gst_received') and x.entry_date>=w and x.entry_date<w+7 and x.voided_at is null)
 select case when public.my_role()='owner' or (public.my_role()='supervisor' and public.supervisor_can('earnings')) then jsonb_build_object('bill_amount',bills.amount,'gst',bills.gst,'gross',bills.gross,'received',d.received,'received_in_week',actual.received_in_week,'deducted',d.deducted,'net_payable',bills.gross-d.deducted,'balance',bills.gross-d.deducted-d.received,'canteen',d.canteen,'room_rent',d.room_rent,'esi',d.esi,'pf',d.pf,'other',d.other,'savings',case when public.my_role()='owner' then d.savings end,'tds',case when public.my_role()='owner' then d.tds end) end from bills,d,actual
$$;


create table public.gst_government_payments(
 id uuid primary key default gen_random_uuid(),tax_month date not null check(extract(day from tax_month)=1),paid_on date not null,amount numeric(16,2) not null check(amount>0),
 reference text not null unique,note text,recorded_by uuid not null references public.staff(id),recorded_at timestamptz not null default now(),
 voided_at timestamptz,voided_by uuid references public.staff(id)
);
alter table public.gst_government_payments enable row level security;
revoke all on public.gst_government_payments from public,anon,authenticated;
grant select on public.gst_government_payments to authenticated;
create policy gst_owner_read on public.gst_government_payments for select to authenticated using(public.my_role()='owner');
create function public.record_gst_government_payment(p_month date,p_date date,p_amount numeric,p_reference text,p_note text) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
begin
 if public.my_role() is distinct from 'owner' then raise exception 'Only owner records tax payment';end if;
 if p_month is null or p_date is null or p_date>(now() at time zone 'Asia/Kolkata')::date or p_amount is null or p_amount<=0 or p_amount<>round(p_amount,2) or nullif(btrim(p_reference),'') is null then raise exception 'Enter actual tax month, payment date, amount and challan reference';end if;
 insert into public.gst_government_payments(tax_month,paid_on,amount,reference,note,recorded_by) values(date_trunc('month',p_month)::date,p_date,p_amount,btrim(p_reference),p_note,(public.me()).id);
end $$;
create function public.void_gst_government_payment(p_id uuid) returns void language plpgsql security definer set search_path=public,pg_temp as $$
begin
 if public.my_role() is distinct from 'owner' then raise exception 'Only owner cancels actual tax record';end if;
 update public.gst_government_payments set voided_at=now(),voided_by=(public.me()).id where id=p_id and voided_at is null;
 if not found then raise exception 'Tax record missing';end if;
end $$;
create function public.owner_gst_weekly() returns table(week_start date,billed numeric,cgst numeric,sgst numeric,company_received numeric,company_pending numeric)
language sql stable security definer set search_path=public,pg_temp as $$
 with b as(select public.sg_week_start(bill_date) w,sum(gst) billed from public.company_bill_events group by 1),
 r as(select bill_week w,sum(amount) amount from public.company_week_settlement_entries where kind='gst_received' and voided_at is null group by 1)
 select b.w,b.billed,b.billed/2,b.billed/2,coalesce(r.amount,0),b.billed-coalesce(r.amount,0) from b left join r using(w) where public.my_role()='owner' order by b.w desc
$$;
create function public.owner_gst_monthly(p_month date) returns jsonb language sql stable security definer set search_path=public,pg_temp as $$
 with m as(select date_trunc('month',p_month)::date start_date,(date_trunc('month',p_month)+interval '1 month')::date end_date),
 billed as(select coalesce(sum(gst),0) amount from public.company_bill_events e,m where e.bill_date>=m.start_date and e.bill_date<m.end_date),
 rec as(select coalesce(sum(amount),0) amount from public.company_week_settlement_entries e,m where e.kind='gst_received' and e.voided_at is null and e.entry_date>=m.start_date and e.entry_date<m.end_date),
 paid as(select coalesce(sum(amount),0) amount from public.gst_government_payments p,m where p.tax_month=m.start_date and p.voided_at is null),
 allw as(select coalesce(sum(billed),0) billed,coalesce(sum(company_received),0) received,coalesce(sum(company_pending),0) pending from public.owner_gst_weekly())
 select case when public.my_role()='owner' then jsonb_build_object('billed_month',billed.amount,'cgst_month',billed.amount/2,'sgst_month',billed.amount/2,'received_month',rec.amount,'paid_for_tax_month',paid.amount,'total_billed',allw.billed,'total_received',allw.received,'total_pending',allw.pending) end from billed,rec,paid,allw
$$;
revoke execute on function public.record_gst_government_payment(date,date,numeric,text,text),public.void_gst_government_payment(uuid),public.owner_gst_weekly(),public.owner_gst_monthly(date) from public,anon,authenticated;
grant execute on function public.record_gst_government_payment(date,date,numeric,text,text),public.void_gst_government_payment(uuid),public.owner_gst_weekly(),public.owner_gst_monthly(date) to authenticated;
notify pgrst,'reload schema';
commit;