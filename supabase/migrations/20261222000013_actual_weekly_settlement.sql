begin;
create table public.company_week_settlement_entries(
 id uuid primary key default gen_random_uuid(),bill_week date not null,entry_date date not null,
 kind text not null check(kind in ('received','canteen','room_rent','esi','pf','other')),
 amount numeric(16,2) not null check(amount>0),note text not null check(btrim(note)<>''),reference text,
 recorded_by uuid not null references public.staff(id),created_at timestamptz not null default now(),
 voided_at timestamptz,voided_by uuid references public.staff(id)
);
create unique index company_week_payment_ref on public.company_week_settlement_entries(bill_week,reference) where kind='received' and reference is not null and voided_at is null;
alter table public.company_week_settlement_entries enable row level security;
revoke all on public.company_week_settlement_entries from public,anon,authenticated;
create function public.record_company_week_settlement(p_week date,p_date date,p_kind text,p_amount numeric,p_note text,p_ref text) returns uuid
language plpgsql security definer set search_path=public,pg_temp as $$
declare w date:=public.sg_week_start(p_week); gross numeric; allocated numeric; eid uuid;
begin
 if public.my_role() is distinct from 'owner' then raise exception 'Owner records company settlement';end if;
 if p_week is null or p_date is null or p_date>(now() at time zone 'Asia/Kolkata')::date or p_kind is null or p_kind not in ('received','canteen','room_rent','esi','pf','other') or p_amount is null or p_amount<=0 or p_amount<>round(p_amount,2) or nullif(btrim(p_note),'') is null then raise exception 'Enter week, actual date, category, amount and reason';end if;
 perform pg_advisory_xact_lock(hashtext('sg-company-settlement:'||w::text));
 select coalesce(sum(gross),0) into gross from public.company_bill_events where bill_date>=w and bill_date<w+7;
 select coalesce(sum(amount),0) into allocated from public.company_week_settlement_entries where bill_week=w and voided_at is null;
 if allocated+p_amount>gross then raise exception 'Amount exceeds unpaid bill balance for selected week';end if;
 insert into public.company_week_settlement_entries(bill_week,entry_date,kind,amount,note,reference,recorded_by)
 values(w,p_date,p_kind,p_amount,btrim(p_note),nullif(btrim(p_ref),''),(public.me()).id) returning id into eid;
 return eid;
end $$;
create function public.void_company_week_settlement(p_id uuid) returns void language plpgsql security definer set search_path=public,pg_temp as $$
declare w date;
begin
 if public.my_role() is distinct from 'owner' then raise exception 'Only owner cancels settlement entry';end if;
 select bill_week into w from public.company_week_settlement_entries where id=p_id and voided_at is null;
 if not found then raise exception 'Entry missing';end if;
 perform pg_advisory_xact_lock(hashtext('sg-company-settlement:'||w::text));
 update public.company_week_settlement_entries set voided_at=now(),voided_by=(public.me()).id where id=p_id and voided_at is null;
 if not found then raise exception 'Entry already cancelled';end if;
end $$;
create function public.company_week_settlement(p_week date) returns jsonb language sql stable security definer set search_path=public,pg_temp as $$
 with wk as(select public.sg_week_start(p_week) w),
 bills as(select coalesce(sum(e.amount),0) amount,coalesce(sum(e.gst),0) gst,coalesce(sum(e.gross),0) gross from public.company_bill_events e cross join wk where e.bill_date>=w and e.bill_date<w+7),
 d as(select coalesce(sum(amount) filter(where kind='received'),0) received,coalesce(sum(amount) filter(where kind<>'received'),0) deducted,
 coalesce(sum(amount) filter(where kind='canteen'),0) canteen,coalesce(sum(amount) filter(where kind='room_rent'),0) room_rent,
 coalesce(sum(amount) filter(where kind='esi'),0) esi,coalesce(sum(amount) filter(where kind='pf'),0) pf,coalesce(sum(amount) filter(where kind='other'),0) other
 from public.company_week_settlement_entries x cross join wk where x.bill_week=w and x.voided_at is null),
 actual as(select coalesce(sum(amount),0) received_in_week from public.company_week_settlement_entries x cross join wk where x.kind='received' and x.entry_date>=w and x.entry_date<w+7 and x.voided_at is null)
 select case when public.my_role()='owner' or (public.my_role()='supervisor' and public.supervisor_can('earnings')) then jsonb_build_object('bill_amount',bills.amount,'gst',bills.gst,'gross',bills.gross,'received',d.received,'received_in_week',actual.received_in_week,'deducted',d.deducted,'net_payable',bills.gross-d.deducted,'balance',bills.gross-d.deducted-d.received,'canteen',d.canteen,'room_rent',d.room_rent,'esi',d.esi,'pf',d.pf,'other',d.other) end from bills,d,actual
$$;
create function public.company_week_settlement_history(p_week date) returns table(id uuid,entry_date date,kind text,amount numeric,note text,reference text,voided_at timestamptz)
language sql stable security definer set search_path=public,pg_temp as $$
 select e.id,e.entry_date,e.kind,e.amount,e.note,e.reference,e.voided_at from public.company_week_settlement_entries e where e.bill_week=public.sg_week_start(p_week) and (public.my_role()='owner' or (public.my_role()='supervisor' and public.supervisor_can('earnings'))) order by e.entry_date desc,e.created_at desc
$$;
create table public.company_rules(buyer text primary key check(btrim(buyer)<>''),rules text not null,updated_at timestamptz not null default now(),updated_by uuid not null references public.staff(id));
alter table public.company_rules enable row level security;
revoke all on public.company_rules from public,anon,authenticated;
grant select on public.company_rules to authenticated;
create policy company_rules_boss_read on public.company_rules for select to authenticated using(public.is_boss());
create function public.save_company_rules(p_buyer text,p_rules text) returns void language plpgsql security definer set search_path=public,pg_temp as $$
begin
 if public.my_role() is distinct from 'owner' then raise exception 'Only owner sets company rules';end if;
 if nullif(btrim(p_buyer),'') is null or p_rules is null then raise exception 'Enter buyer and rules';end if;
 insert into public.company_rules(buyer,rules,updated_by) values(btrim(p_buyer),p_rules,(public.me()).id)
 on conflict(buyer) do update set rules=excluded.rules,updated_at=now(),updated_by=excluded.updated_by;
end $$;
revoke execute on function public.record_company_week_settlement(date,date,text,numeric,text,text),public.void_company_week_settlement(uuid),public.company_week_settlement(date),public.company_week_settlement_history(date),public.save_company_rules(text,text) from public,anon,authenticated;
grant execute on function public.record_company_week_settlement(date,date,text,numeric,text,text),public.void_company_week_settlement(uuid),public.company_week_settlement(date),public.company_week_settlement_history(date),public.save_company_rules(text,text) to authenticated;
notify pgrst,'reload schema';
commit;