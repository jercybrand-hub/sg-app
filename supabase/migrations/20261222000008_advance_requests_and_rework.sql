begin;
alter table public.staff_pay_settings add column advance_enabled boolean not null default false;
create function public.set_advance_permission(p_staff uuid,p_enabled boolean) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
begin if public.my_role() is distinct from 'owner' or p_enabled is null then raise exception 'Only owner changes advance access';end if;
 if not exists(select 1 from public.staff where id=p_staff and role in ('tailor','helper','supervisor')) then raise exception 'Choose staff';end if;
 insert into public.staff_pay_settings(staff_id,advance_enabled) values(p_staff,p_enabled) on conflict(staff_id) do update set advance_enabled=excluded.advance_enabled;
end $$;
create function public.my_advance_enabled() returns boolean language sql stable security definer set search_path=public,pg_temp as $$ select coalesce((select advance_enabled from public.staff_pay_settings where staff_id=(public.me()).id),false) $$;
revoke execute on function public.set_advance_permission(uuid,boolean),public.my_advance_enabled() from public,anon,authenticated;
grant execute on function public.set_advance_permission(uuid,boolean),public.my_advance_enabled() to authenticated;

create table public.advance_requests(
 id uuid primary key default gen_random_uuid(),staff_id uuid not null references public.staff(id),
 amount numeric(12,2) not null check(amount>0),reason text not null check(btrim(reason)<>''),
 status text not null default 'pending' check(status in ('pending','approved','rejected','paid','cancelled')),
 requested_at timestamptz not null default now(),reviewed_by uuid references public.staff(id),reviewed_at timestamptz,
 paid_at timestamptz,paid_method text check(paid_method in ('GPay','PhonePe','UPI','Cash')),
 payment_reference text, adjustment_id uuid unique references public.salary_adjustments(id)
);
alter table public.advance_requests enable row level security;
revoke all on public.advance_requests from public,anon,authenticated;
grant select on public.advance_requests to authenticated;
create policy advance_request_read on public.advance_requests for select to authenticated using(public.my_role()='owner' or staff_id=(public.me()).id);
create function public.request_advance(p_amount numeric,p_reason text) returns uuid
language plpgsql security definer set search_path=public,pg_temp as $$
declare req uuid;
begin
 if coalesce(public.my_role(),'') not in ('tailor','helper','supervisor') then raise exception 'Only staff can request advances';end if;
 if not public.my_advance_enabled() then raise exception 'Advance requests are disabled by owner';end if;
 if p_amount is null or p_amount<=0 or p_amount<>round(p_amount,2) or nullif(btrim(p_reason),'') is null then raise exception 'Enter amount and reason';end if;
 insert into public.advance_requests(staff_id,amount,reason) values((public.me()).id,p_amount,btrim(p_reason)) returning id into req;return req;
end $$;
create function public.cancel_advance_request(p_id uuid) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
begin
 update public.advance_requests set status='cancelled' where id=p_id and staff_id=(public.me()).id and status='pending';
 if not found then raise exception 'Only your pending request can be cancelled';end if;
end $$;
create function public.review_advance_request(p_id uuid,p_approve boolean) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
begin
 if public.my_role() is distinct from 'owner' or p_approve is null then raise exception 'Only owner reviews advances';end if;
 update public.advance_requests set status=case when p_approve then 'approved' else 'rejected' end,reviewed_at=now(),reviewed_by=(public.me()).id where id=p_id and status='pending';
 if not found then raise exception 'Pending request not found';end if;
end $$;
create function public.mark_advance_paid(p_id uuid,p_method text,p_reference text) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
declare a public.advance_requests; adj uuid; w date:=public.sg_week_start((now() at time zone 'Asia/Kolkata')::date);
begin
 if public.my_role() is distinct from 'owner' then raise exception 'Only owner records actual payment';end if;
 if p_method is null or p_method not in ('GPay','PhonePe','UPI','Cash') then raise exception 'Choose payment method';end if;
 select * into a from public.advance_requests where id=p_id and status='approved' for update;
 if not found then raise exception 'Approved unpaid request not found';end if;
 perform 1 from public.staff where id=a.staff_id for no key update;
 if exists(select 1 from public.salary_closures where staff_id=a.staff_id and week_start=w) then raise exception 'Current salary week is closed';end if;
 if p_method<>'Cash' and nullif(btrim(p_reference),'') is null then raise exception 'Enter actual UPI transaction reference';end if;
 if p_method<>'Cash' and exists(select 1 from public.advance_requests where payment_reference=btrim(p_reference) and status='paid') then raise exception 'Payment reference already recorded';end if;
 insert into public.salary_adjustments(staff_id,week_start,kind,amount,note,recorded_by) values(a.staff_id,w,'advance',a.amount,'Paid advance request: '||a.reason||' ('||p_method||')',(public.me()).id) returning id into adj;
 update public.advance_requests set status='paid',paid_at=now(),paid_method=p_method,payment_reference=nullif(btrim(p_reference),''),adjustment_id=adj where id=p_id;
 insert into public.activity_log(staff_id,action,detail) values((public.me()).id,'advance_paid',jsonb_build_object('request',p_id,'amount',a.amount,'week',w));
end $$;
create unique index unique_paid_advance_ref on public.advance_requests(payment_reference) where status='paid' and payment_reference is not null and paid_method<>'Cash';
alter table public.supervisor_access add column rework_allowed boolean not null default false;
create or replace function public.supervisor_can(p_permission text) returns boolean
language sql stable security definer set search_path=public,pg_temp as $$
 select coalesce((select case p_permission when 'earnings' then earnings_view when 'salary' then salary_view when 'tailor_rate' then tailor_rate_proposal when 'company_rate' then company_rate_proposal when 'shift_approval' then require_shift_approval when 'rework' then rework_allowed else false end from public.supervisor_access where staff_id=(public.me()).id and public.my_role()='supervisor'),p_permission='shift_approval')
$$;
create or replace function public.my_supervisor_access() returns jsonb
language sql stable security definer set search_path=public,pg_temp as $$
 select jsonb_build_object('earnings_view',public.supervisor_can('earnings'),'salary_view',public.supervisor_can('salary'),'tailor_rate_proposal',public.supervisor_can('tailor_rate'),'company_rate_proposal',public.supervisor_can('company_rate'),'require_shift_approval',public.supervisor_can('shift_approval'),'rework_allowed',public.supervisor_can('rework'))
$$;
create function public.set_rework_permission(p_staff uuid,p_allowed boolean) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
begin
 if public.my_role() is distinct from 'owner' or p_allowed is null then raise exception 'Only owner grants rework access';end if;
 if not exists(select 1 from public.staff where id=p_staff and role='supervisor') then raise exception 'Choose supervisor';end if;
 insert into public.supervisor_access(staff_id,rework_allowed) values(p_staff,p_allowed) on conflict(staff_id) do update set rework_allowed=excluded.rework_allowed;
end $$;
create table public.rework_cases(
 id uuid primary key default gen_random_uuid(),
 original_work uuid not null references public.work(id),
 worker_id uuid not null references public.staff(id),
 bundle_id uuid not null references public.bundles(id),
 operation_id uuid not null references public.operations(id),
 qty integer not null check(qty>0),
 reason text not null check(btrim(reason)<>''),
 status text not null default 'open' check(status in ('open','completed')),
 reported_by uuid not null references public.staff(id),reported_at timestamptz not null default now(),
 completed_at timestamptz,completed_by uuid references public.staff(id),
 deduction_id uuid unique references public.salary_adjustments(id)
);
alter table public.rework_cases enable row level security;
revoke all on public.rework_cases from public,anon,authenticated;
grant select on public.rework_cases to authenticated;
create policy rework_read on public.rework_cases for select to authenticated using(public.my_role()='owner' or (public.my_role()='supervisor' and public.supervisor_can('rework')) or worker_id=(public.me()).id);
create function public.find_rework_bundle(p_code text) returns table(work_id uuid,bundle_id uuid,worker_name text,operation_name text,qty integer,done_at timestamptz)
language plpgsql stable security definer set search_path=public,pg_temp as $$
begin
 if not (public.my_role()='owner' or (public.my_role()='supervisor' and public.supervisor_can('rework'))) then raise exception 'Rework permission is off';end if;
 if (select count(*) from public.bundles b where b.barcode=btrim(p_code) or (b.manual and b.bundle_no=btrim(p_code)))<>1 then raise exception 'Bundle missing or ambiguous. Scan the unique sticker.';end if;
 return query select w.id,b.id,s.name,o.name,w.qty,w.done_at from public.bundles b join public.work w on w.bundle_id=b.id join public.staff s on s.id=w.staff_id join public.operations o on o.id=w.operation_id where b.barcode=btrim(p_code) or (b.manual and b.bundle_no=btrim(p_code)) order by o.seq;
end $$;
create function public.record_rework(p_work uuid,p_qty integer,p_reason text) returns uuid
language plpgsql security definer set search_path=public,pg_temp as $$
declare w public.work; c uuid;
begin
 if not (public.my_role()='owner' or (public.my_role()='supervisor' and public.supervisor_can('rework'))) then raise exception 'Rework permission is off';end if;
 select * into w from public.work where id=p_work;if not found then raise exception 'Original work missing';end if;
 perform 1 from public.bundles where id=w.bundle_id for no key update;
 if p_qty is null or p_qty<=0 or nullif(btrim(p_reason),'') is null or p_qty+(select coalesce(sum(qty),0) from public.rework_cases where original_work=p_work and status='open')>w.qty then raise exception 'Enter valid rejected pieces and reason; open rework cannot exceed original pieces';end if;
 insert into public.rework_cases(original_work,worker_id,bundle_id,operation_id,qty,reason,reported_by) values(w.id,w.staff_id,w.bundle_id,w.operation_id,p_qty,btrim(p_reason),(public.me()).id) returning id into c;return c;
end $$;
create function public.complete_rework(p_id uuid) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
declare c public.rework_cases;
begin
 select * into c from public.rework_cases where id=p_id and status='open';if not found then raise exception 'Open case not found';end if;
 if not (public.my_role()='owner' or (public.my_role()='supervisor' and public.supervisor_can('rework')) or c.worker_id=(public.me()).id) then raise exception 'No rework access';end if;
 perform 1 from public.bundles where id=c.bundle_id for no key update;
 update public.rework_cases set status='completed',completed_at=now(),completed_by=(public.me()).id where id=p_id and status='open';
 if not found then raise exception 'Rework already completed';end if;
end $$;
create function public.record_rework_deduction(p_id uuid,p_week date,p_amount numeric,p_reason text) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
declare c public.rework_cases; adj uuid;
begin
 if public.my_role() is distinct from 'owner' then raise exception 'Only owner can record a reviewed deduction';end if;
 select * into c from public.rework_cases where id=p_id and deduction_id is null for update;if not found then raise exception 'Rework not found or deduction already recorded';end if;
 perform 1 from public.staff where id=c.worker_id for no key update;
 if p_week is null or p_amount is null or p_amount<=0 or p_amount<>round(p_amount,2) or nullif(btrim(p_reason),'') is null then raise exception 'Enter week, amount and reason';end if;
 if exists(select 1 from public.salary_closures where staff_id=c.worker_id and week_start=public.sg_week_start(p_week)) then raise exception 'Salary week closed';end if;
 insert into public.salary_adjustments(staff_id,week_start,kind,amount,note,recorded_by) values(c.worker_id,public.sg_week_start(p_week),'deduction',p_amount,'Rework review: '||btrim(p_reason),(public.me()).id) returning id into adj;
 update public.rework_cases set deduction_id=adj where id=c.id;
end $$;
create or replace function public.dc_ready_bundles(p_style uuid) returns table(bundle_id uuid,bundle_no text,barcode text,size text,qty integer,line integer,output_operation text)
language sql stable security definer set search_path=public,pg_temp as $$
 select b.id,b.bundle_no,b.barcode,b.size,b.qty,b.line,op.name from public.bundles b join public.style_output_points sp on sp.style_id=b.style_id and sp.line=b.line join public.operations op on op.id=sp.operation_id and op.line=b.line
 where public.is_boss() and b.style_id=p_style and not exists(select 1 from public.delivery_challan_bundles d where d.bundle_id=b.id) and not exists(select 1 from public.rework_cases c where c.bundle_id=b.id and c.status='open')
 and not exists(select 1 from public.operations req where req.line=b.line and req.seq<=op.seq and not exists(select 1 from public.work w where w.bundle_id=b.id and w.operation_id=req.id)) order by b.created_at,b.id
$$;
revoke execute on function public.request_advance(numeric,text),public.cancel_advance_request(uuid),public.review_advance_request(uuid,boolean),public.mark_advance_paid(uuid,text,text),public.set_rework_permission(uuid,boolean),public.find_rework_bundle(text),public.record_rework(uuid,integer,text),public.complete_rework(uuid),public.record_rework_deduction(uuid,date,numeric,text) from public,anon,authenticated;
grant execute on function public.request_advance(numeric,text),public.cancel_advance_request(uuid),public.review_advance_request(uuid,boolean),public.mark_advance_paid(uuid,text,text),public.set_rework_permission(uuid,boolean),public.find_rework_bundle(text),public.record_rework(uuid,integer,text),public.complete_rework(uuid),public.record_rework_deduction(uuid,date,numeric,text) to authenticated;
create or replace function public.set_supervisor_access(p_staff uuid,p_earnings boolean,p_salary boolean,p_tailor_rate boolean,p_company_rate boolean,p_shift_approval boolean) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
begin
 if public.my_role() is distinct from 'owner' then raise exception 'Only owner grants access';end if;
 if not exists(select 1 from public.staff where id=p_staff and role='supervisor') then raise exception 'Choose a supervisor';end if;
 insert into public.supervisor_access(staff_id,earnings_view,salary_view,tailor_rate_proposal,company_rate_proposal,require_shift_approval) values(p_staff,p_earnings,p_salary,p_tailor_rate,p_company_rate,p_shift_approval)
 on conflict(staff_id) do update set earnings_view=excluded.earnings_view,salary_view=excluded.salary_view,tailor_rate_proposal=excluded.tailor_rate_proposal,company_rate_proposal=excluded.company_rate_proposal,require_shift_approval=excluded.require_shift_approval;
 insert into public.activity_log(staff_id,action,detail) values((public.me()).id,'supervisor_access_changed',jsonb_build_object('supervisor',p_staff,'earnings',p_earnings,'salary',p_salary,'tailor_rate',p_tailor_rate,'company_rate',p_company_rate,'shift_approval',p_shift_approval));
end $$;
notify pgrst,'reload schema';
commit;
