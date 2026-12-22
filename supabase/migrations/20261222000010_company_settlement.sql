begin;
create table public.company_bill_deductions(
 id uuid primary key default gen_random_uuid(),dc_id uuid not null references public.delivery_challan_bills(dc_id),
 deducted_on date not null,kind text not null check(kind in ('Canteen','ESI','PF','Other')),
 amount numeric(16,2) not null check(amount>0),note text not null check(btrim(note)<>''),recorded_by uuid not null references public.staff(id),
 recorded_at timestamptz not null default now(),voided_at timestamptz,voided_by uuid references public.staff(id)
);
create table public.company_bill_holds(dc_id uuid primary key references public.delivery_challan_bills(dc_id),hold_percent numeric(5,2) not null check(hold_percent between 0 and 100),updated_at timestamptz not null default now(),updated_by uuid not null references public.staff(id));
alter table public.company_bill_deductions enable row level security;
alter table public.company_bill_holds enable row level security;
revoke all on public.company_bill_deductions,public.company_bill_holds from public,anon,authenticated;
grant select on public.company_bill_deductions,public.company_bill_holds to authenticated;
create policy owner_read_company_deductions on public.company_bill_deductions for select to authenticated using(public.my_role()='owner');
create policy owner_read_company_holds on public.company_bill_holds for select to authenticated using(public.my_role()='owner');
create function public.record_company_deduction(p_dc uuid,p_date date,p_kind text,p_amount numeric,p_note text) returns uuid
language plpgsql security definer set search_path=public,pg_temp as $$
declare gross numeric; received numeric; deducted numeric; id uuid;
begin
 if public.my_role() is distinct from 'owner' then raise exception 'Only owner records company deductions';end if;
 if p_date is null or p_date>(now() at time zone 'Asia/Kolkata')::date or p_kind is null or p_kind not in ('Canteen','ESI','PF','Other') or p_amount is null or p_amount<=0 or p_amount<>round(p_amount,2) or nullif(btrim(p_note),'') is null then raise exception 'Enter actual deduction date, category, amount and reason';end if;
 select gross_value into gross from public.delivery_challan_bills where dc_id=p_dc for update;
 if not found or gross is null then raise exception 'Company rate pending or bill not found';end if;
 select coalesce(sum(amount),0) into received from public.company_receipts where dc_id=p_dc and voided_at is null;
 select coalesce(sum(amount),0) into deducted from public.company_bill_deductions where dc_id=p_dc and voided_at is null;
 if received+deducted+p_amount>gross then raise exception 'Deduction exceeds remaining bill amount';end if;
 insert into public.company_bill_deductions(dc_id,deducted_on,kind,amount,note,recorded_by) values(p_dc,p_date,p_kind,p_amount,btrim(p_note),(public.me()).id) returning company_bill_deductions.id into id;
 return id;
end $$;
create function public.void_company_deduction(p_id uuid) returns void language plpgsql security definer set search_path=public,pg_temp as $$
declare d uuid;
begin
 if public.my_role() is distinct from 'owner' then raise exception 'Only owner cancels deductions';end if;
 select dc_id into d from public.company_bill_deductions where id=p_id and voided_at is null;
 if not found then raise exception 'Deduction not found';end if;
 perform 1 from public.delivery_challan_bills where dc_id=d for update;
 update public.company_bill_deductions set voided_at=now(),voided_by=(public.me()).id where id=p_id and voided_at is null;
 if not found then raise exception 'Deduction already cancelled';end if;
end $$;
create function public.set_company_bill_hold(p_dc uuid,p_percent numeric) returns void language plpgsql security definer set search_path=public,pg_temp as $$
begin
 if public.my_role() is distinct from 'owner' then raise exception 'Only owner changes bill hold';end if;
 if p_percent is null or p_percent<0 or p_percent>100 or p_percent<>round(p_percent,2) then raise exception 'Enter hold percentage from 0 to 100';end if;
 perform 1 from public.delivery_challan_bills where dc_id=p_dc and gross_value is not null for update;
 if not found then raise exception 'Company rate pending or bill not found';end if;
 insert into public.company_bill_holds(dc_id,hold_percent,updated_by) values(p_dc,p_percent,(public.me()).id) on conflict(dc_id) do update set hold_percent=excluded.hold_percent,updated_at=now(),updated_by=excluded.updated_by;
 insert into public.activity_log(staff_id,action,detail) values((public.me()).id,'company_hold_changed',jsonb_build_object('dc',p_dc,'hold_percent',p_percent));
end $$;
create or replace function public.record_company_receipt(p_dc uuid,p_date date,p_amount numeric,p_method text,p_reference text,p_note text) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
declare gross numeric; received numeric;
begin
 if public.my_role() is distinct from 'owner' then raise exception 'Only owner records company receipt';end if;
 if p_date is null or p_date>(now() at time zone 'Asia/Kolkata')::date or p_amount is null or p_amount<=0 or p_amount<>round(p_amount,2) or p_method not in ('Bank','UPI','Cash','Cheque','Other') then raise exception 'Enter actual date, amount and method';end if;
 select gross_value into gross from public.delivery_challan_bills where dc_id=p_dc for update;
 if not found or gross is null then raise exception 'Company rate pending or bill not found';end if;
 select coalesce(sum(amount),0) into received from public.company_receipts where dc_id=p_dc and voided_at is null;
 if received+p_amount+(select coalesce(sum(amount),0) from public.company_bill_deductions where dc_id=p_dc and voided_at is null)>gross then raise exception 'Receipt exceeds remaining bill amount';end if;
 insert into public.company_receipts(dc_id,received_on,amount,method,reference,note,recorded_by) values(p_dc,p_date,p_amount,p_method,nullif(btrim(p_reference),''),nullif(btrim(p_note),''),(public.me()).id);
end $$;

create or replace function public.company_bill_register(p_from date,p_to date) returns table(dc_id uuid,dc_no text,style_no text,colour text,output_date date,qty integer,company_rate numeric,amount numeric,cgst numeric,sgst numeric,gross_value numeric,received numeric,due numeric,sizes text)
language sql stable security definer set search_path=public,pg_temp as $$
 select d.id,d.dc_no,d.style_no,d.colour,d.output_date,b.qty,b.company_rate,b.amount,b.cgst,b.sgst,b.gross_value,coalesce(r.received,0),case when b.gross_value is not null then b.gross_value-coalesce(r.received,0)-coalesce(k.deducted,0) end,z.sizes
 from public.delivery_challans d join public.delivery_challan_bills b on b.dc_id=d.id
 left join lateral(select sum(amount) received from public.company_receipts where dc_id=d.id and voided_at is null)r on true
 left join lateral(select sum(amount) deducted from public.company_bill_deductions where dc_id=d.id and voided_at is null)k on true
 left join lateral(select string_agg(sz.size||' '||sz.qty,', ' order by sz.size) sizes from (select size,sum(qty)::text qty from public.delivery_challan_bundles where dc_id=d.id group by size)sz)z on true
 where (public.my_role()='owner' or (public.my_role()='supervisor' and public.supervisor_can('earnings'))) and (p_from is null or d.output_date>=p_from) and (p_to is null or d.output_date<=p_to)
 order by d.output_date desc,d.id
$$;

create function public.company_settlement_register(p_from date,p_to date) returns table(dc_id uuid,dc_no text,style_no text,colour text,output_date date,qty integer,company_rate numeric,amount numeric,cgst numeric,sgst numeric,gross_value numeric,received numeric,due numeric,sizes text,deducted numeric,hold_percent numeric,held numeric,payable_now numeric)
language sql stable security definer set search_path=public,pg_temp as $$
 select r.*,coalesce(k.total,0),coalesce(h.hold_percent,0),case when r.due is not null then least(r.due,round(r.gross_value*coalesce(h.hold_percent,0)/100,2)) end,
 case when r.due is not null then greatest(0,r.due-round(r.gross_value*coalesce(h.hold_percent,0)/100,2)) end
 from public.company_bill_register(p_from,p_to) r left join public.company_bill_holds h on h.dc_id=r.dc_id left join lateral(select sum(amount) total from public.company_bill_deductions where dc_id=r.dc_id and voided_at is null)k on true
$$;
create or replace function public.company_receipt_totals(p_week date) returns jsonb language sql stable security definer set search_path=public,pg_temp as $$
 with due as(select coalesce(sum(due),0) amount,coalesce(sum(held),0) held,coalesce(sum(payable_now),0) payable,count(*) filter(where due>0) bills,count(*) filter(where due is null) pending from public.company_settlement_register(null,null)),
 rec as(select coalesce(sum(amount),0) received from public.company_receipts where voided_at is null and received_on>=public.sg_week_start(p_week) and received_on<public.sg_week_start(p_week)+7),
 ded as(select coalesce(sum(amount),0) deducted from public.company_bill_deductions where voided_at is null and deducted_on>=public.sg_week_start(p_week) and deducted_on<public.sg_week_start(p_week)+7)
 select case when public.my_role()='owner' or (public.my_role()='supervisor' and public.supervisor_can('earnings')) then jsonb_build_object('received_this_week',rec.received,'deducted_this_week',ded.deducted,'outstanding',due.amount,'held',due.held,'payable_now',due.payable,'outstanding_bills',due.bills,'pending_rate_bills',due.pending) end from due,rec,ded
$$;
revoke execute on function public.record_company_deduction(uuid,date,text,numeric,text),public.void_company_deduction(uuid),public.set_company_bill_hold(uuid,numeric),public.company_settlement_register(date,date) from public,anon,authenticated;
grant execute on function public.record_company_deduction(uuid,date,text,numeric,text),public.void_company_deduction(uuid),public.set_company_bill_hold(uuid,numeric),public.company_settlement_register(date,date) to authenticated;
notify pgrst,'reload schema';
commit;
