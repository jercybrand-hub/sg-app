-- DC output and immutable billing snapshots. Apply only after configured_lines migration.
begin;
create table public.style_output_points (
  style_id uuid not null references public.styles(id),
  line integer not null check (line > 0),
  operation_id uuid not null references public.operations(id),
  primary key (style_id,line)
);
create table public.delivery_challans (
  id uuid primary key default gen_random_uuid(),
  dc_no text not null check (btrim(dc_no) <> ''),
  dc_key text not null unique,
  style_id uuid not null references public.styles(id),
  style_no text not null,
  colour text,
  created_by uuid not null references public.staff(id),
  output_date date not null default (now() at time zone 'Asia/Kolkata')::date,
  created_at timestamptz not null default now()
);
create table public.delivery_challan_bundles (
  dc_id uuid not null references public.delivery_challans(id),
  bundle_id uuid primary key references public.bundles(id),
  output_operation_id uuid not null references public.operations(id),
  size text not null,
  qty integer not null check(qty > 0)
);
create table public.delivery_challan_bills (
  dc_id uuid primary key references public.delivery_challans(id),
  company_rate numeric(10,2) check(company_rate >= 0),
  qty integer not null check(qty > 0),
  amount numeric(16,2) generated always as (company_rate * qty) stored,
  cgst numeric(16,2) generated always as (round(company_rate * qty * 0.025,2)) stored,
  sgst numeric(16,2) generated always as (round(company_rate * qty * 0.025,2)) stored,
  gross_value numeric(16,2) generated always as (company_rate * qty + 2 * round(company_rate * qty * 0.025,2)) stored
);
alter table public.style_output_points enable row level security;
alter table public.delivery_challans enable row level security;
alter table public.delivery_challan_bundles enable row level security;
alter table public.delivery_challan_bills enable row level security;
create policy output_points_boss_read on public.style_output_points for select to authenticated using(public.is_boss());
create policy dc_boss_read on public.delivery_challans for select to authenticated using(public.is_boss());
create policy dc_bundles_boss_read on public.delivery_challan_bundles for select to authenticated using(public.is_boss());
create policy dc_bills_owner_read on public.delivery_challan_bills for select to authenticated using(public.my_role()='owner');
revoke all on public.style_output_points, public.delivery_challans, public.delivery_challan_bundles, public.delivery_challan_bills from anon, authenticated;
grant select on public.style_output_points, public.delivery_challans, public.delivery_challan_bundles, public.delivery_challan_bills to authenticated;

create function public.set_dc_output_point(p_style uuid,p_line integer,p_operation uuid) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
begin
  if not public.is_boss() then raise exception 'Only the owner or supervisor can set output points'; end if;
  if p_line is null or p_line <= 0 or not exists (select 1 from public.operations where id=p_operation and line=p_line) then raise exception 'Choose an operation from the selected line'; end if;
  perform 1 from public.styles where id=p_style for no key update;
  if not found then raise exception 'Style not found'; end if;
  insert into public.style_output_points(style_id,line,operation_id)
  values(p_style,p_line,p_operation)
  on conflict(style_id,line) do update set operation_id=excluded.operation_id;
end $$;

create function public.dc_ready_bundles(p_style uuid) returns table(
 bundle_id uuid,bundle_no text,barcode text,size text,qty integer,line integer,output_operation text
) language sql stable security definer set search_path=public,pg_temp as $$
 select b.id,b.bundle_no,b.barcode,b.size,b.qty,b.line,op.name
 from public.bundles b
 join public.style_output_points sp on sp.style_id=b.style_id and sp.line=b.line
 join public.operations op on op.id=sp.operation_id and op.line=b.line
 where public.is_boss() and b.style_id=p_style
 and not exists(select 1 from public.delivery_challan_bundles d where d.bundle_id=b.id)
 and not exists(select 1 from public.operations req where req.line=b.line and req.seq<=op.seq
   and not exists(select 1 from public.work w where w.bundle_id=b.id and w.operation_id=req.id))
 order by b.created_at,b.id
$$;

create function public.complete_delivery_challan(p_dc_no text,p_style uuid,p_bundles uuid[]) returns uuid
language plpgsql security definer set search_path=public,pg_temp as $$
declare d uuid; b record; point uuid; total integer:=0; r numeric(10,2); n integer;
begin
 if not public.is_boss() then raise exception 'Only the owner or supervisor can complete a DC'; end if;
 if nullif(btrim(p_dc_no),'') is null then raise exception 'Enter DC number'; end if;
 if coalesce(cardinality(p_bundles),0)=0 then raise exception 'Select finished bundles'; end if;
 select count(distinct x) into n from unnest(p_bundles) x;
 if n<>cardinality(p_bundles) then raise exception 'Duplicate or invalid bundle selection'; end if;
 perform 1 from public.styles where id=p_style for no key update;
 if not found then raise exception 'Style not found'; end if;
 select rg.company_rate into r from public.styles s left join public.rate_groups rg on rg.id=s.group_id where s.id=p_style;
 insert into public.delivery_challans(dc_no,dc_key,style_id,style_no,colour,created_by)
 select btrim(p_dc_no),upper(btrim(p_dc_no)),s.id,s.style_no,s.colour,(public.me()).id from public.styles s where s.id=p_style returning id into d;
 for b in select * from public.bundles where id=any(p_bundles) order by id for no key update loop
   if b.style_id<>p_style then raise exception 'Selected bundle belongs to a different style'; end if;
   select sp.operation_id into point from public.style_output_points sp join public.operations op on op.id=sp.operation_id and op.line=b.line where sp.style_id=p_style and sp.line=b.line;
   if point is null or not exists(select 1 from public.dc_ready_bundles(p_style) ready where ready.bundle_id=b.id) then raise exception 'Bundle is not ready for this DC or already billed'; end if;
   insert into public.delivery_challan_bundles(dc_id,bundle_id,output_operation_id,size,qty) values(d,b.id,point,b.size,b.qty);
   total:=total+b.qty;
 end loop;
 if (select count(*) from public.delivery_challan_bundles where dc_id=d)<>n then raise exception 'A selected bundle does not exist'; end if;
 insert into public.delivery_challan_bills(dc_id,company_rate,qty) values(d,r,total);
 insert into public.activity_log(staff_id,action,detail) values((public.me()).id,'dc_complete',jsonb_build_object('dc_id',d,'qty',total));
 return d;
end $$;

-- Keep completed DC quantities and work immutable. Corrections need a reviewed
-- credit/cancellation workflow, never a silent change to billed pieces.
create function public.prevent_billed_bundle_edit() returns trigger language plpgsql security definer set search_path=public,pg_temp as $$
begin
 if exists(select 1 from public.delivery_challan_bundles where bundle_id=old.id) then
   if tg_op='DELETE' then raise exception 'Bundle is in a completed DC'; end if;
   if row(new.style_id,new.size,new.qty,new.line,new.bundle_no,new.barcode) is distinct from row(old.style_id,old.size,old.qty,old.line,old.bundle_no,old.barcode) then raise exception 'Bundle is in a completed DC'; end if;
 end if;
 if tg_op='DELETE' then return old; end if;
 return new;
end $$;
create trigger prevent_billed_bundle_edit before update or delete on public.bundles for each row execute function public.prevent_billed_bundle_edit();
create function public.prevent_billed_work_delete() returns trigger language plpgsql security definer set search_path=public,pg_temp as $$
begin
 if exists(select 1 from public.delivery_challan_bundles d join public.operations out_op on out_op.id=d.output_operation_id join public.operations old_op on old_op.id=old.operation_id where d.bundle_id=old.bundle_id and old_op.line=out_op.line and old_op.seq<=out_op.seq) then raise exception 'Work is included in a completed DC'; end if;
 return old;
end $$;
create trigger prevent_billed_work_delete before delete on public.work for each row execute function public.prevent_billed_work_delete();

create function public.resolve_dc_pending_rate(p_dc uuid) returns void language plpgsql security definer set search_path=public,pg_temp as $$
declare r numeric(10,2);
begin
 if public.my_role() is distinct from 'owner' then raise exception 'Only the owner can resolve rates'; end if;
 select rg.company_rate into r from public.delivery_challans d join public.styles s on s.id=d.style_id join public.rate_groups rg on rg.id=s.group_id where d.id=p_dc;
 if r is null then raise exception 'Set the company rate first'; end if;
 update public.delivery_challan_bills set company_rate=r where dc_id=p_dc and company_rate is null;
 if not found then raise exception 'DC rate already recorded or DC not found'; end if;
 insert into public.activity_log(staff_id,action,detail) values((public.me()).id,'dc_rate_resolved',jsonb_build_object('dc_id',p_dc));
end $$;

revoke execute on function public.set_dc_output_point(uuid,integer,uuid),public.dc_ready_bundles(uuid),public.complete_delivery_challan(text,uuid,uuid[]),public.resolve_dc_pending_rate(uuid),public.prevent_billed_bundle_edit(),public.prevent_billed_work_delete() from public,anon,authenticated;
grant execute on function public.set_dc_output_point(uuid,integer,uuid),public.dc_ready_bundles(uuid),public.complete_delivery_challan(text,uuid,uuid[]),public.resolve_dc_pending_rate(uuid) to authenticated;
notify pgrst,'reload schema';
commit;
