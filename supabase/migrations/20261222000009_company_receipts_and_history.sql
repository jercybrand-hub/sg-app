begin;
create table public.company_receipts(
 id uuid primary key default gen_random_uuid(),dc_id uuid not null references public.delivery_challan_bills(dc_id),
 received_on date not null,amount numeric(16,2) not null check(amount>0),method text not null check(method in ('Bank','UPI','Cash','Cheque','Other')),
 reference text,note text,recorded_by uuid not null references public.staff(id),recorded_at timestamptz not null default now(),
 voided_at timestamptz,voided_by uuid references public.staff(id)
);
alter table public.company_receipts enable row level security;
revoke all on public.company_receipts from public,anon,authenticated;
grant select on public.company_receipts to authenticated;
create policy company_receipt_owner_read on public.company_receipts for select to authenticated using(public.my_role()='owner');
create unique index company_receipt_ref_unique on public.company_receipts(dc_id,reference) where reference is not null and voided_at is null;
create function public.record_company_receipt(p_dc uuid,p_date date,p_amount numeric,p_method text,p_reference text,p_note text) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
declare gross numeric; received numeric;
begin
 if public.my_role() is distinct from 'owner' then raise exception 'Only owner records company receipt';end if;
 if p_date is null or p_date>(now() at time zone 'Asia/Kolkata')::date or p_amount is null or p_amount<=0 or p_amount<>round(p_amount,2) or p_method not in ('Bank','UPI','Cash','Cheque','Other') then raise exception 'Enter actual date, amount and method';end if;
 select gross_value into gross from public.delivery_challan_bills where dc_id=p_dc for update;
 if not found or gross is null then raise exception 'Company rate pending or bill not found';end if;
 select coalesce(sum(amount),0) into received from public.company_receipts where dc_id=p_dc and voided_at is null;
 if received+p_amount>gross then raise exception 'Receipt exceeds remaining bill amount';end if;
 insert into public.company_receipts(dc_id,received_on,amount,method,reference,note,recorded_by) values(p_dc,p_date,p_amount,p_method,nullif(btrim(p_reference),''),nullif(btrim(p_note),''),(public.me()).id);
end $$;
create function public.void_company_receipt(p_id uuid) returns void language plpgsql security definer set search_path=public,pg_temp as $$
declare dc uuid;
begin
 if public.my_role() is distinct from 'owner' then raise exception 'Only owner can cancel a receipt record';end if;
 select dc_id into dc from public.company_receipts where id=p_id and voided_at is null;
 if not found then raise exception 'Receipt not found';end if;
 perform 1 from public.delivery_challan_bills where dc_id=dc for update;
 update public.company_receipts set voided_at=now(),voided_by=(public.me()).id where id=p_id and voided_at is null;
 if not found then raise exception 'Receipt already cancelled';end if;
end $$;
create function public.company_bill_register(p_from date,p_to date) returns table(dc_id uuid,dc_no text,style_no text,colour text,output_date date,qty integer,company_rate numeric,amount numeric,cgst numeric,sgst numeric,gross_value numeric,received numeric,due numeric,sizes text)
language sql stable security definer set search_path=public,pg_temp as $$
 select d.id,d.dc_no,d.style_no,d.colour,d.output_date,b.qty,b.company_rate,b.amount,b.cgst,b.sgst,b.gross_value,coalesce(r.received,0),case when b.gross_value is not null then b.gross_value-coalesce(r.received,0) end,z.sizes
 from public.delivery_challans d join public.delivery_challan_bills b on b.dc_id=d.id
 left join lateral(select sum(amount) received from public.company_receipts where dc_id=d.id and voided_at is null)r on true
 left join lateral(select string_agg(sz.size||' '||sz.qty,', ' order by sz.size) sizes from (select size,sum(qty)::text qty from public.delivery_challan_bundles where dc_id=d.id group by size)sz)z on true
 where (public.my_role()='owner' or (public.my_role()='supervisor' and public.supervisor_can('earnings'))) and (p_from is null or d.output_date>=p_from) and (p_to is null or d.output_date<=p_to)
 order by d.output_date desc,d.id
$$;
create function public.company_receipt_totals(p_week date) returns jsonb
language sql stable security definer set search_path=public,pg_temp as $$
 with due as(select coalesce(sum(due),0) amount,count(*) filter(where due>0) bills,count(*) filter(where due is null) pending from public.company_bill_register(null,null)),
 rec as(select coalesce(sum(amount),0) received from public.company_receipts where voided_at is null and received_on>=public.sg_week_start(p_week) and received_on<public.sg_week_start(p_week)+7)
 select case when public.my_role()='owner' or (public.my_role()='supervisor' and public.supervisor_can('earnings')) then jsonb_build_object('received_this_week',rec.received,'outstanding',due.amount,'outstanding_bills',due.bills,'pending_rate_bills',due.pending) end from due,rec
$$;
create function public.owner_daily_finance(p_week date) returns table(day date,earnings numeric,tailor_pay numeric,helper_pay numeric,supervisor_pay numeric,other_salary numeric,other_expenses numeric,helper_shifts numeric,supervisor_shifts numeric,margin numeric)
language sql stable security definer set search_path=public,pg_temp as $$
 with wk as(select public.sg_week_start(p_week) w), days as(select w+i day from wk cross join generate_series(0,6) i),
 bills as(select d.output_date day,sum(b.amount) amt from public.delivery_challans d join public.delivery_challan_bills b on b.dc_id=d.id cross join wk where d.output_date>=w and d.output_date<w+7 group by 1),
 workday as(select (x.done_at at time zone 'Asia/Kolkata')::date day,sum(x.qty*x.rate) amt from public.work x join public.staff s on s.id=x.staff_id cross join wk where s.role='tailor' and x.done_at>=w::timestamp at time zone 'Asia/Kolkata' and x.done_at<(w+7)::timestamp at time zone 'Asia/Kolkata' group by 1),
 shifts as(select h.shift_date day,sum(round(h.shift_count*h.rate,2)) filter(where s.role='helper') helper_pay,sum(round(h.shift_count*h.rate,2)) filter(where s.role='supervisor') supervisor_pay,sum(h.shift_count) filter(where s.role='helper') helpers,sum(h.shift_count) filter(where s.role='supervisor') supervisors from public.staff_shifts h join public.staff s on s.id=h.staff_id cross join wk where h.approval_status='approved' and h.shift_date>=w and h.shift_date<w+7 group by 1),
 extras as(select least(greatest((a.created_at at time zone 'Asia/Kolkata')::date,w),w+6) day,sum(a.amount) amt from public.salary_adjustments a cross join wk where a.week_start=w and a.voided_at is null and a.kind in ('bonus','credit') group by 1),
 expense as(select x.expense_date day,sum(x.amount) amt from public.operating_expenses x cross join wk where x.voided_at is null and x.expense_date>=w and x.expense_date<w+7 group by 1)
 select d.day,coalesce(b.amt,0),coalesce(x.amt,0),coalesce(s.helper_pay,0),coalesce(s.supervisor_pay,0),coalesce(a.amt,0),coalesce(e.amt,0),coalesce(s.helpers,0),coalesce(s.supervisors,0),coalesce(b.amt,0)-coalesce(x.amt,0)-coalesce(s.helper_pay,0)-coalesce(s.supervisor_pay,0)-coalesce(a.amt,0)-coalesce(e.amt,0)
 from days d left join bills b on b.day=d.day left join workday x on x.day=d.day left join shifts s on s.day=d.day left join extras a on a.day=d.day left join expense e on e.day=d.day where public.my_role()='owner' order by d.day
$$;
create function public.my_worker_history(p_from date,p_to date) returns table(style_no text,colour text,operation text,line integer,qty bigint,days bigint,earnings numeric)
language sql stable security definer set search_path=public,pg_temp as $$
 select st.style_no,st.colour,o.name,o.line,sum(w.qty),count(distinct (w.done_at at time zone 'Asia/Kolkata')::date),
 case when coalesce((select show_pay from public.staff_pay_settings where staff_id=(public.me()).id),true) then sum(w.qty*w.rate) end
 from public.work w join public.bundles b on b.id=w.bundle_id join public.styles st on st.id=b.style_id join public.operations o on o.id=w.operation_id
 where w.staff_id=(public.me()).id and (p_from is null or w.done_at>=p_from::timestamp at time zone 'Asia/Kolkata') and (p_to is null or w.done_at<(p_to+1)::timestamp at time zone 'Asia/Kolkata')
 group by st.style_no,st.colour,o.name,o.line order by st.style_no,st.colour,o.line,o.name
$$;
create function public.my_paid_weeks() returns table(week_start date,piece_qty bigint,shift_count numeric,net_pay numeric,payment_method text,closed_at timestamptz)
language sql stable security definer set search_path=public,pg_temp as $$
 select c.week_start,c.piece_qty,c.shift_count,case when coalesce(ps.show_pay,true) then c.net_pay end,case when coalesce(ps.show_pay,true) then c.payment_method end,c.closed_at from public.salary_closures c left join public.staff_pay_settings ps on ps.staff_id=c.staff_id where c.staff_id=(public.me()).id order by week_start desc
$$;
revoke execute on function public.record_company_receipt(uuid,date,numeric,text,text,text),public.void_company_receipt(uuid),public.company_bill_register(date,date),public.company_receipt_totals(date),public.owner_daily_finance(date),public.my_worker_history(date,date),public.my_paid_weeks() from public,anon,authenticated;
grant execute on function public.record_company_receipt(uuid,date,numeric,text,text,text),public.void_company_receipt(uuid),public.company_bill_register(date,date),public.company_receipt_totals(date),public.owner_daily_finance(date),public.my_worker_history(date,date),public.my_paid_weeks() to authenticated;
notify pgrst,'reload schema';
commit;
