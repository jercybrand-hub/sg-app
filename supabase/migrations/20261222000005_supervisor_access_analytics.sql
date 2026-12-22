begin;
create table public.supervisor_access(
 staff_id uuid primary key references public.staff(id),
 earnings_view boolean not null default false,
 salary_view boolean not null default false,
 tailor_rate_proposal boolean not null default false,
 company_rate_proposal boolean not null default false,
 require_shift_approval boolean not null default true
);
alter table public.supervisor_access enable row level security;
revoke all on public.supervisor_access from public,anon,authenticated;
grant select on public.supervisor_access to authenticated;
create policy supervisor_access_owner on public.supervisor_access for select to authenticated using(public.my_role()='owner');
create function public.supervisor_can(p_permission text) returns boolean
language sql stable security definer set search_path=public,pg_temp as $$
 select coalesce((select case p_permission
 when 'earnings' then earnings_view when 'salary' then salary_view
 when 'tailor_rate' then tailor_rate_proposal when 'company_rate' then company_rate_proposal
 when 'shift_approval' then require_shift_approval else false end
 from public.supervisor_access where staff_id=(public.me()).id and public.my_role()='supervisor'),p_permission='shift_approval')
$$;
create function public.my_supervisor_access() returns jsonb
language sql stable security definer set search_path=public,pg_temp as $$
 select jsonb_build_object('earnings_view',public.supervisor_can('earnings'),'salary_view',public.supervisor_can('salary'),'tailor_rate_proposal',public.supervisor_can('tailor_rate'),'company_rate_proposal',public.supervisor_can('company_rate'),'require_shift_approval',public.supervisor_can('shift_approval'))
$$;
create function public.set_supervisor_access(p_staff uuid,p_earnings boolean,p_salary boolean,p_tailor_rate boolean,p_company_rate boolean,p_shift_approval boolean) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
begin
 if public.my_role() is distinct from 'owner' then raise exception 'Only owner grants access';end if;
 if not exists(select 1 from public.staff where id=p_staff and role='supervisor') then raise exception 'Choose a supervisor';end if;
 insert into public.supervisor_access values(p_staff,p_earnings,p_salary,p_tailor_rate,p_company_rate,p_shift_approval)
 on conflict(staff_id) do update set earnings_view=excluded.earnings_view,salary_view=excluded.salary_view,tailor_rate_proposal=excluded.tailor_rate_proposal,company_rate_proposal=excluded.company_rate_proposal,require_shift_approval=excluded.require_shift_approval;
 insert into public.activity_log(staff_id,action,detail) values((public.me()).id,'supervisor_access_changed',jsonb_build_object('supervisor',p_staff,'earnings',p_earnings,'salary',p_salary,'tailor_rate',p_tailor_rate,'company_rate',p_company_rate,'shift_approval',p_shift_approval));
end $$;
create function public.rate_group_choices() returns table(id uuid,name text)
language sql stable security definer set search_path=public,pg_temp as $$ select id,name from public.rate_groups where public.is_boss() order by name $$;
drop policy groups_read on public.rate_groups;
create policy groups_read on public.rate_groups for select using(public.my_role()='owner' or (public.my_role()='supervisor' and (public.supervisor_can('company_rate') or public.supervisor_can('earnings'))));
drop policy groups_write on public.rate_groups;
create policy groups_write on public.rate_groups for all using(public.my_role()='owner') with check(public.my_role()='owner');
drop policy gor_read on public.group_op_rates;
create policy gor_read on public.group_op_rates for select using(public.my_role()='owner' or (public.my_role()='supervisor' and (public.supervisor_can('tailor_rate') or public.supervisor_can('salary'))));
drop policy gor_write on public.group_op_rates;
create policy gor_write on public.group_op_rates for all using(public.my_role()='owner') with check(public.my_role()='owner');
drop policy work_read on public.work;
create policy work_read on public.work for select using(public.my_role()='owner' or (public.my_role()='supervisor' and public.supervisor_can('salary')) or staff_id=(public.me()).id);
-- Style totals remain available to production supervisors without salary access.
create or replace function public.style_size_progress() returns table(style_id uuid,size text,received bigint,finished bigint)
language sql stable security definer set search_path=public,pg_temp as $$
 select b.style_id,upper(btrim(b.size)),sum(b.qty),coalesce(sum(b.qty) filter(where exists(select 1 from public.operations op where op.line=b.line)
 and not exists(select 1 from public.operations op where op.line=b.line and not exists(select 1 from public.work w where w.bundle_id=b.id and w.operation_id=op.id))),0)
 from public.bundles b where public.is_boss() group by b.style_id,upper(btrim(b.size))
$$;
revoke execute on function public.rate_for(uuid,uuid) from public,anon,authenticated;
create or replace function public.apply_rates(p_from date default null) returns int
language plpgsql security definer set search_path=public,pg_temp as $$
declare n int;
begin
 if public.my_role() is distinct from 'owner' then raise exception 'Only owner can apply rates';end if;
 update public.work w set rate=public.rate_for(w.bundle_id,w.operation_id)
 where (w.rate is null or p_from is not null) and (p_from is null or (w.done_at at time zone 'Asia/Kolkata')::date>=p_from)
 and public.rate_for(w.bundle_id,w.operation_id) is not null
 and not exists(select 1 from public.salary_closures c where c.staff_id=w.staff_id and c.week_start=public.sg_week_start((w.done_at at time zone 'Asia/Kolkata')::date));
 get diagnostics n=row_count;
 insert into public.activity_log(staff_id,action,detail) values((public.me()).id,'apply_rates',jsonb_build_object('from',p_from,'rows',n));
 return n;
end $$;
create table public.rate_proposals(
 id uuid primary key default gen_random_uuid(), supervisor_id uuid not null references public.staff(id),
 group_id uuid not null references public.rate_groups(id),operation_id uuid references public.operations(id),
 kind text not null check(kind in ('company','tailor')), amount numeric(10,2) not null check(amount>=0),
 status text not null default 'pending' check(status in ('pending','approved','rejected')),
 requested_at timestamptz not null default now(), reviewed_at timestamptz,reviewed_by uuid references public.staff(id),
 check((kind='company' and operation_id is null) or (kind='tailor' and operation_id is not null))
);
alter table public.rate_proposals enable row level security;
revoke all on public.rate_proposals from public,anon,authenticated;
grant select on public.rate_proposals to authenticated;
create policy proposals_read on public.rate_proposals for select to authenticated using(public.my_role()='owner' or (supervisor_id=(public.me()).id and ((kind='company' and public.supervisor_can('company_rate')) or (kind='tailor' and public.supervisor_can('tailor_rate')))));
create function public.submit_rate_proposal(p_group uuid,p_kind text,p_operation uuid,p_amount numeric) returns uuid
language plpgsql security definer set search_path=public,pg_temp as $$
declare proposal uuid;
begin
 if public.my_role() is distinct from 'supervisor' or not coalesce(case when p_kind='company' then public.supervisor_can('company_rate') when p_kind='tailor' then public.supervisor_can('tailor_rate') else false end,false) then raise exception 'Rate request permission is off';end if;
 if p_amount is null or p_amount<0 or p_amount<>round(p_amount,2) then raise exception 'Enter valid rate';end if;
 insert into public.rate_proposals(supervisor_id,group_id,kind,operation_id,amount) values((public.me()).id,p_group,p_kind,p_operation,p_amount) returning id into proposal;
 return proposal;
end $$;
create function public.review_rate_proposal(p_id uuid,p_approve boolean) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
declare p public.rate_proposals;
begin
 if public.my_role() is distinct from 'owner' then raise exception 'Only owner approves rates';end if;
 select * into p from public.rate_proposals where id=p_id and status='pending' for update;
 if not found or p_approve is null then raise exception 'Pending proposal not found';end if;
 if p_approve then
 if p.kind='company' then update public.rate_groups set company_rate=p.amount where id=p.group_id;
 else insert into public.group_op_rates values(p.group_id,p.operation_id,p.amount) on conflict(group_id,operation_id) do update set rate=excluded.rate;end if;
 end if;
 update public.rate_proposals set status=case when p_approve then 'approved' else 'rejected' end,reviewed_at=now(),reviewed_by=(public.me()).id where id=p.id;
 insert into public.activity_log(staff_id,action,detail) values((public.me()).id,'rate_proposal_review',jsonb_build_object('proposal',p.id,'approved',p_approve));
end $$;
create function public.supervisor_dashboard_amounts(p_week date) returns jsonb
language sql stable security definer set search_path=public,pg_temp as $$
 with wk as (select public.sg_week_start(p_week) w),
 b as (select coalesce(sum(x.amount),0) revenue,coalesce(sum(x.gross_value),0) gross,coalesce(sum(x.cgst+x.sgst),0) gst,count(*) filter(where x.company_rate is null) pending from public.delivery_challan_bills x join public.delivery_challans d on d.id=x.dc_id cross join wk where d.output_date>=wk.w and d.output_date<wk.w+7),
 s as (select coalesce(sum(w.qty*w.rate),0) salary,count(*) filter(where w.rate is null) pending from public.work w join public.staff st on st.id=w.staff_id cross join wk where st.role='tailor' and w.done_at>=wk.w::timestamp at time zone 'Asia/Kolkata' and w.done_at<(wk.w+7)::timestamp at time zone 'Asia/Kolkata')
 select jsonb_build_object('earnings',case when public.my_role()='supervisor' and public.supervisor_can('earnings') then to_jsonb(b) end,'tailor_salary',case when public.my_role()='supervisor' and public.supervisor_can('salary') then to_jsonb(s) end) from b,s
$$;
create function public.production_entries(p_day date)
returns table(id uuid,qty integer,rate numeric,done_at timestamptz,how text,staff jsonb,operations jsonb,bundles jsonb)
language sql stable security definer set search_path=public,pg_temp as $$
 select w.id,w.qty,case when public.my_role()='owner' or public.supervisor_can('salary') then w.rate end,w.done_at,w.how,jsonb_build_object('name',st.name),jsonb_build_object('name',o.name,'line',o.line,'seq',o.seq),
 jsonb_build_object('bundle_no',b.bundle_no,'barcode',b.barcode,'size',b.size,'styles',jsonb_build_object('style_no',s.style_no))
 from public.work w join public.staff st on st.id=w.staff_id join public.operations o on o.id=w.operation_id join public.bundles b on b.id=w.bundle_id join public.styles s on s.id=b.style_id
 where public.is_boss() and w.done_at>=p_day::timestamp at time zone 'Asia/Kolkata' and w.done_at<(p_day+1)::timestamp at time zone 'Asia/Kolkata'
 order by w.done_at desc limit 500
$$;
create function public.line_analytics(p_day date,p_line integer default null) returns jsonb
language sql stable security definer set search_path=public,pg_temp as $$
 with event_rows as (
 select w.qty,w.done_at,o.line,o.name operation,st.name worker,s.style_no,b.id bundle_id,
 case when public.my_role()='owner' or public.supervisor_can('salary') then w.rate end rate
 from public.work w join public.operations o on o.id=w.operation_id join public.staff st on st.id=w.staff_id join public.bundles b on b.id=w.bundle_id join public.styles s on s.id=b.style_id
 where public.is_boss() and (p_line is null or o.line=p_line) and w.done_at>=p_day::timestamp at time zone 'Asia/Kolkata' and w.done_at<(p_day+1)::timestamp at time zone 'Asia/Kolkata'
 ), by_hour as (select extract(hour from done_at at time zone 'Asia/Kolkata')::integer hour_of_day,sum(qty)::bigint pcs from event_rows group by 1 order by 1),
 by_worker as (select worker,line,operation,style_no,sum(qty)::bigint pcs,count(*) entries,case when count(*)>1 and max(done_at)>min(done_at) then round(sum(qty)*3600.0/extract(epoch from max(done_at)-min(done_at)),1) end reported_pcs_hour,case when public.my_role()='owner' or public.supervisor_can('salary') then sum(qty*rate) end wages from event_rows group by worker,line,operation,style_no order by pcs desc),
 by_line as (select line,sum(qty)::bigint pcs,count(*) entries from event_rows group by line order by line),
 waiting as (select b.line,o.name operation,s.style_no,b.size,sum(b.qty)::bigint pcs,count(*) bundles from public.bundles b join public.styles s on s.id=b.style_id join lateral(select op.name from public.operations op where op.line=b.line and not exists(select 1 from public.work w where w.bundle_id=b.id and w.operation_id=op.id) order by op.seq limit 1)o on true where public.is_boss() and (p_line is null or b.line=p_line) group by b.line,o.name,s.style_no,b.size order by b.line,o.name,s.style_no)
 select case when public.is_boss() then jsonb_build_object('hourly',coalesce((select jsonb_agg(to_jsonb(x)) from by_hour x),'[]'::jsonb),'workers',coalesce((select jsonb_agg(to_jsonb(x)) from by_worker x),'[]'::jsonb),'lines',coalesce((select jsonb_agg(to_jsonb(x)) from by_line x),'[]'::jsonb),'waiting',coalesce((select jsonb_agg(to_jsonb(x)) from waiting x),'[]'::jsonb)) end
$$;
alter table public.staff_shifts add column approval_status text not null default 'approved' check(approval_status in ('pending','approved','rejected')),
 add column reviewed_by uuid references public.staff(id),add column reviewed_at timestamptz;
create or replace function public.record_staff_shift(p_staff uuid,p_date date,p_count numeric) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
declare r text; price numeric(10,2); w date; state text;
begin
 if not public.is_boss() then raise exception 'Only the owner or supervisor can record shifts';end if;
 select role into r from public.staff where id=p_staff and active for no key update;
 if r is null or r not in ('helper','supervisor') then raise exception 'Choose active helper or supervisor';end if;
 if public.my_role()<>'owner' and r='supervisor' and p_staff<>(public.me()).id then raise exception 'A supervisor can record only their own supervisor shifts';end if;
 if p_date is null or p_date>(now() at time zone 'Asia/Kolkata')::date or p_count is null or p_count<=0 or p_count>99 or p_count<>round(p_count,2) then raise exception 'Enter valid date and count';end if;
 w:=public.sg_week_start(p_date);if exists(select 1 from public.salary_closures where staff_id=p_staff and week_start=w) then raise exception 'This salary week is closed';end if;
 state:=case when public.my_role()='supervisor' and public.supervisor_can('shift_approval') then 'pending' else 'approved' end;
 select shift_rate into price from public.staff_pay_settings where staff_id=p_staff;
 insert into public.staff_shifts(staff_id,shift_date,shift_count,rate,recorded_by,approval_status,reviewed_by,reviewed_at) values(p_staff,p_date,p_count,price,(public.me()).id,state,case when state='approved' then (public.me()).id end,case when state='approved' then now() end)
 on conflict(staff_id,shift_date) do update set shift_count=excluded.shift_count,rate=coalesce(public.staff_shifts.rate,excluded.rate),recorded_by=excluded.recorded_by,approval_status=excluded.approval_status,reviewed_by=excluded.reviewed_by,reviewed_at=excluded.reviewed_at;
 insert into public.activity_log(staff_id,action,detail) values((public.me()).id,'shift_saved',jsonb_build_object('worker',p_staff,'date',p_date,'count',p_count,'status',state));
end $$;
create function public.review_staff_shift(p_staff uuid,p_date date,p_approve boolean) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
begin
 if public.my_role() is distinct from 'owner' or p_approve is null then raise exception 'Only owner reviews shifts';end if;
 perform 1 from public.staff where id=p_staff for no key update;
 if exists(select 1 from public.salary_closures where staff_id=p_staff and week_start=public.sg_week_start(p_date)) then raise exception 'This salary week is closed';end if;
 update public.staff_shifts set approval_status=case when p_approve then 'approved' else 'rejected' end,reviewed_by=(public.me()).id,reviewed_at=now() where staff_id=p_staff and shift_date=p_date and approval_status='pending';
 if not found then raise exception 'Pending shift not found';end if;
end $$;
create function public.shift_history(p_from date,p_to date) returns table(staff_id uuid,name text,role text,shift_date date,shift_count numeric,status text,recorded_by text)
language sql stable security definer set search_path=public,pg_temp as $$
 select s.id,s.name,s.role,h.shift_date,h.shift_count,h.approval_status,rec.name from public.staff_shifts h join public.staff s on s.id=h.staff_id join public.staff rec on rec.id=h.recorded_by
 where h.shift_date between p_from and p_to and (public.my_role()='owner' or (public.my_role()='supervisor' and (s.role='helper' or s.id=(public.me()).id)) or s.id=(public.me()).id)
 order by h.shift_date desc,s.name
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
 left join lateral (select sum(amount) filter(where kind in ('bonus','credit')) extra,sum(amount) filter(where kind='advance') adv,sum(amount) filter(where kind='deduction') ded from public.salary_adjustments where staff_id=s.id and week_start=wk.w and voided_at is null) a on true
 where s.role in ('tailor','helper','supervisor') and (public.my_role()='owner' or s.id=(public.me()).id)
 )
 select id,name,role,w,piece_qty,case when visible then piece_pay end,shift_count,case when visible then shift_pay end,
 case when visible then extra_pay end,case when visible then advance end,case when visible then deduction end,
 case when visible then net_pay end,pending_count,visible,closed,case when visible then payment_method end
 from calc order by role,name
$$;
revoke execute on function public.supervisor_can(text),public.my_supervisor_access(),public.set_supervisor_access(uuid,boolean,boolean,boolean,boolean,boolean),public.rate_group_choices(),public.submit_rate_proposal(uuid,text,uuid,numeric),public.review_rate_proposal(uuid,boolean),public.supervisor_dashboard_amounts(date),public.production_entries(date),public.line_analytics(date,integer),public.review_staff_shift(uuid,date,boolean),public.shift_history(date,date) from public,anon,authenticated;
grant execute on function public.supervisor_can(text),public.my_supervisor_access(),public.set_supervisor_access(uuid,boolean,boolean,boolean,boolean,boolean),public.rate_group_choices(),public.submit_rate_proposal(uuid,text,uuid,numeric),public.review_rate_proposal(uuid,boolean),public.supervisor_dashboard_amounts(date),public.production_entries(date),public.line_analytics(date,integer),public.review_staff_shift(uuid,date,boolean),public.shift_history(date,date) to authenticated;
notify pgrst,'reload schema';
commit;
