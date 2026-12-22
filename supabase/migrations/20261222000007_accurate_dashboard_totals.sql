begin;
create table public.operating_expenses(
 id uuid primary key default gen_random_uuid(),
 expense_date date not null,
 title text not null check(btrim(title)<>''),
 amount numeric(14,2) not null check(amount>0),
 note text,
 recorded_by uuid not null references public.staff(id),
 recorded_at timestamptz not null default now(),
 voided_at timestamptz,voided_by uuid references public.staff(id)
);
alter table public.operating_expenses enable row level security;
revoke all on public.operating_expenses from public,anon,authenticated;
grant select on public.operating_expenses to authenticated;
create policy expenses_owner on public.operating_expenses for select to authenticated using(public.my_role()='owner');
create function public.add_operating_expense(p_date date,p_title text,p_amount numeric,p_note text) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
begin
 if public.my_role() is distinct from 'owner' then raise exception 'Only owner records expenses';end if;
 if p_date is null or p_date>(now() at time zone 'Asia/Kolkata')::date or nullif(btrim(p_title),'') is null or p_amount is null or p_amount<=0 or p_amount<>round(p_amount,2) then raise exception 'Enter valid expense date, title and amount';end if;
 insert into public.operating_expenses(expense_date,title,amount,note,recorded_by) values(p_date,btrim(p_title),p_amount,nullif(btrim(p_note),''),(public.me()).id);
end $$;
create function public.void_operating_expense(p_id uuid) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
begin
 if public.my_role() is distinct from 'owner' then raise exception 'Only owner cancels expenses';end if;
 update public.operating_expenses set voided_at=now(),voided_by=(public.me()).id where id=p_id and voided_at is null;
 if not found then raise exception 'Expense not found or already cancelled';end if;
end $$;
create function public.owner_week_totals(p_week date) returns jsonb
language sql stable security definer set search_path=public,pg_temp as $$
 with wk as (select public.sg_week_start(p_week) w),
 bills as(select coalesce(sum(b.amount),0) revenue,coalesce(sum(b.gross_value),0) gross,coalesce(sum(b.cgst+b.sgst),0) gst,coalesce(sum(b.qty),0) dc_qty,count(*) filter(where b.company_rate is null) pending_rates from public.delivery_challan_bills b join public.delivery_challans d on d.id=b.dc_id cross join wk where d.output_date>=wk.w and d.output_date<wk.w+7),
 salary as(select coalesce(sum(piece_pay+shift_pay+extra_pay),0) accrued,coalesce(sum(greatest(net_pay,0)) filter(where not closed),0) balance,coalesce(sum(net_pay) filter(where closed),0) paid,coalesce(sum(advance),0) advance,coalesce(sum(deduction),0) deductions,coalesce(sum(pending_count),0) pending_rates from public.weekly_salary_summary(p_week)),
 correction as(select coalesce(sum(a.amount),0) amt from public.salary_adjustments a cross join wk where a.week_start=wk.w and a.kind='advance_credit' and a.voided_at is null),
 expense as(select coalesce(sum(x.amount),0) amount,count(*) entries from public.operating_expenses x cross join wk where x.voided_at is null and x.expense_date>=wk.w and x.expense_date<wk.w+7)
 select case when public.my_role()='owner' then jsonb_build_object('revenue',b.revenue,'gross',b.gross,'gst',b.gst,'dc_qty',b.dc_qty,
 'salary_cost',s.accrued-c.amt,'salary_balance',s.balance,'paid',s.paid,'advance',s.advance,'deductions',s.deductions,
 'other_expenses',e.amount,'expense_entries',e.entries,'margin_recorded',b.revenue-(s.accrued-c.amt)-e.amount,'pending_rates',b.pending_rates+s.pending_rates) end
 from bills b,salary s,correction c,expense e
$$;
create function public.production_day_totals(p_day date) returns jsonb
language sql stable security definer set search_path=public,pg_temp as $$
 with all_work as(select w.qty,w.rate,s.id,s.name from public.work w join public.staff s on s.id=w.staff_id where public.is_boss() and w.done_at>=p_day::timestamp at time zone 'Asia/Kolkata' and w.done_at<(p_day+1)::timestamp at time zone 'Asia/Kolkata'),
 totals as(select count(*) entries,coalesce(sum(qty),0) operation_pieces,case when public.my_role()='owner' or public.supervisor_can('salary') then coalesce(sum(qty*rate),0) end wages,case when public.my_role()='owner' or public.supervisor_can('salary') then count(*) filter(where rate is null) end pending from all_work),
 by_staff as(select id,name,sum(qty)::bigint pieces,case when public.my_role()='owner' or public.supervisor_can('salary') then sum(qty*rate) end wages from all_work group by id,name order by name)
 select case when public.is_boss() then to_jsonb(totals)||jsonb_build_object('staff',coalesce((select jsonb_agg(to_jsonb(x)) from by_staff x),'[]'::jsonb)) end from totals
$$;
create or replace function public.production_entries(p_day date)
returns table(id uuid,qty integer,rate numeric,done_at timestamptz,how text,staff jsonb,operations jsonb,bundles jsonb)
language sql stable security definer set search_path=public,pg_temp as $$
 select w.id,w.qty,case when public.my_role()='owner' or public.supervisor_can('salary') then w.rate end,w.done_at,w.how,jsonb_build_object('name',st.name),jsonb_build_object('name',o.name,'line',o.line,'seq',o.seq),
 jsonb_build_object('bundle_no',b.bundle_no,'barcode',b.barcode,'size',b.size,'styles',jsonb_build_object('style_no',s.style_no))
 from public.work w join public.staff st on st.id=w.staff_id join public.operations o on o.id=w.operation_id join public.bundles b on b.id=w.bundle_id join public.styles s on s.id=b.style_id
 where public.is_boss() and w.done_at>=p_day::timestamp at time zone 'Asia/Kolkata' and w.done_at<(p_day+1)::timestamp at time zone 'Asia/Kolkata'
 order by w.done_at desc,w.id
$$;
create or replace function public.staff_production_summary(p_week date)
returns table(staff_id uuid,name text,role text,piece_qty bigint,shift_count numeric)
language sql stable security definer set search_path=public,pg_temp as $$
 with wk as(select public.sg_week_start(p_week) w)
 select s.id,s.name,s.role,coalesce(p.qty,0)::bigint,coalesce(sh.n,0)
 from public.staff s cross join wk
 left join lateral(select sum(qty) qty from public.work where staff_id=s.id and done_at>=wk.w::timestamp at time zone 'Asia/Kolkata' and done_at<(wk.w+7)::timestamp at time zone 'Asia/Kolkata') p on true
 left join lateral(select sum(shift_count) n from public.staff_shifts where staff_id=s.id and shift_date>=wk.w and shift_date<wk.w+7 and approval_status='approved') sh on true
 where public.is_boss() and s.active and s.role in ('tailor','helper','supervisor') order by s.role,s.name
$$;
create function public.sg_guard_active_line() returns trigger language plpgsql security definer set search_path=public,pg_temp as $$
begin
 if exists(select 1 from public.bundles b where b.line=old.line and not exists(select 1 from public.delivery_challan_bundles d where d.bundle_id=b.id)) then
  if tg_op='DELETE' then raise exception 'Line has bundles in production; finish or review them first';end if;
  if row(new.line,new.seq) is distinct from row(old.line,old.seq) then raise exception 'Line has bundles in production; do not reorder operations';end if;
 end if;
 if tg_op='DELETE' then return old;end if;return new;
end $$;
create trigger sg_active_line_guard before update or delete on public.operations for each row execute function public.sg_guard_active_line();
revoke execute on function public.add_operating_expense(date,text,numeric,text),public.void_operating_expense(uuid),public.owner_week_totals(date),public.production_day_totals(date),public.sg_guard_active_line() from public,anon,authenticated;
grant execute on function public.add_operating_expense(date,text,numeric,text),public.void_operating_expense(uuid),public.owner_week_totals(date),public.production_day_totals(date) to authenticated;
alter table public.styles add column if not exists active boolean not null default true;
create function public.set_style_active(p_style uuid,p_active boolean) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
begin
 if public.my_role() is distinct from 'owner' or p_active is null then raise exception 'Only owner can archive or restore a style';end if;
 perform 1 from public.styles where id=p_style for no key update;
 if not found then raise exception 'Style not found';end if;
 if not p_active and exists(select 1 from public.bundles b where b.style_id=p_style and not exists(select 1 from public.delivery_challan_bundles d where d.bundle_id=b.id)) then raise exception 'Style still has bundles not included in a DC';end if;
 update public.styles set active=p_active where id=p_style;
 insert into public.activity_log(staff_id,action,detail) values((public.me()).id,'style_active_changed',jsonb_build_object('style',p_style,'active',p_active));
end $$;
create function public.sg_guard_archived_style() returns trigger language plpgsql security definer set search_path=public,pg_temp as $$
begin
 if tg_op='UPDATE' and new.style_id is not distinct from old.style_id then return new;end if;
 if not exists(select 1 from public.styles where id=new.style_id and active) then raise exception 'Choose an active style';end if;return new;
end $$;
create trigger sg_active_style_guard before insert or update on public.bundles for each row execute function public.sg_guard_archived_style();
create function public.production_period_graph(p_from date,p_to date,p_bucket text,p_line integer default null)
returns table(bucket date,operation_pieces bigint,dc_pieces bigint)
language plpgsql stable security definer set search_path=public,pg_temp as $$
begin
 if not public.is_boss() then return;end if;
 if p_from is null or p_to is null or p_to<p_from or p_to-p_from>366 or p_bucket not in ('day','week','month') then raise exception 'Choose a valid period of up to one year';end if;
 return query with w as(select date_trunc(p_bucket,(x.done_at at time zone 'Asia/Kolkata'))::date period,sum(x.qty)::bigint pcs from public.work x join public.operations o on o.id=x.operation_id where (p_line is null or o.line=p_line) and x.done_at>=p_from::timestamp at time zone 'Asia/Kolkata' and x.done_at<(p_to+1)::timestamp at time zone 'Asia/Kolkata' group by 1),
 d as(select date_trunc(p_bucket,c.output_date::timestamp)::date period,sum(l.qty)::bigint pcs from public.delivery_challans c join public.delivery_challan_bundles l on l.dc_id=c.id join public.bundles b on b.id=l.bundle_id where c.output_date between p_from and p_to and (p_line is null or b.line=p_line) group by 1)
 select coalesce(w.period,d.period),coalesce(w.pcs,0),coalesce(d.pcs,0) from w full join d on w.period=d.period order by 1;
end $$;
revoke execute on function public.set_style_active(uuid,boolean),public.sg_guard_archived_style(),public.production_period_graph(date,date,text,integer) from public,anon,authenticated;
grant execute on function public.set_style_active(uuid,boolean),public.production_period_graph(date,date,text,integer) to authenticated;
notify pgrst,'reload schema';
commit;
