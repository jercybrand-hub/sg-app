begin;
alter table public.styles add column buyer_name text;
alter table public.styles add column garment_type text check(garment_type in ('Top','Bottom','Other'));
alter table public.bundles add column excess_approved boolean not null default false;
alter table public.bundles add column excess_reason text;
-- Existing styles are retained unchanged; fill required details before starting a new style.
create function public.save_company_style(p_style uuid,p_buyer text,p_style_no text,p_colour text,p_order_qty integer,p_garment_type text,p_group uuid) returns uuid
language plpgsql security definer set search_path=public,pg_temp as $$
declare sid uuid; prior jsonb;
begin
 if not coalesce(public.is_boss(),false) then raise exception 'Only owner or supervisor manages styles';end if;
 if nullif(btrim(p_buyer),'') is null or nullif(btrim(p_style_no),'') is null or nullif(btrim(p_colour),'') is null or p_order_qty is null or p_order_qty<=0 then raise exception 'Buyer name, style number, colour and order quantity required';end if;
 if p_garment_type is not null and p_garment_type not in ('Top','Bottom','Other') then raise exception 'Choose valid garment type';end if;
 if p_style is null then
   insert into public.styles(buyer_name,style_no,style_key,colour,garment_type,group_id) values(btrim(p_buyer),btrim(p_style_no),public.style_key(p_style_no),btrim(p_colour),p_garment_type,p_group) returning id into sid;
 else
   select to_jsonb(s) into prior from public.styles s where id=p_style for no key update;
   if not found then raise exception 'Style missing';end if;
   update public.styles set buyer_name=btrim(p_buyer),style_no=btrim(p_style_no),colour=btrim(p_colour),garment_type=p_garment_type,group_id=p_group where id=p_style;
   sid=p_style;
 end if;
 perform public.set_company_order_qty(sid,p_order_qty);
 insert into public.activity_log(staff_id,action,detail) values((public.me()).id,'company_style_saved',jsonb_build_object('style',sid,'previous',prior,'buyer',p_buyer,'style_no',p_style_no,'colour',p_colour,'order_qty',p_order_qty,'garment_type',p_garment_type));
 return sid;
end $$;
-- Explicitly approved excess pieces remain physical output and earn normal wages.
create or replace function public.check_bundle_intake()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
declare
  target_count int;
  target_qty int;
  received bigint;
begin
  if tg_op = 'UPDATE' and
    row(new.barcode, new.style_id, new.size, new.qty, new.line, new.bundle_no, new.manual)
    is not distinct from
    row(old.barcode, old.style_id, old.size, old.qty, old.line, old.bundle_no, old.manual)
  then
    return new;
  end if;

  new.size := upper(btrim(new.size));
  new.barcode := btrim(new.barcode);
  new.bundle_no := nullif(btrim(new.bundle_no), '');
  if coalesce(new.size, '') = '' then raise exception 'Choose a size for this bundle'; end if;
  if coalesce(new.barcode, '') = '' then raise exception 'Scan the sticker barcode'; end if;
  if new.manual and new.bundle_no is null then raise exception 'Type the bundle no.'; end if;
  if new.qty is null or new.qty <= 0 then raise exception 'Enter a positive whole number of pieces'; end if;
  if new.line is null or new.line <= 0 or not exists (select 1 from public.operations where line = new.line) then
    raise exception 'Choose a configured line';
  end if;

  perform 1 from styles where id = new.style_id for no key update;
  if not found then raise exception 'Style not found. Add it in Styles first.'; end if;

  if exists (select 1 from bundles b where b.barcode = new.barcode and b.id <> new.id) then
    raise exception 'This barcode is already scanned in';
  end if;
  if new.bundle_no is not null and exists (
    select 1 from bundles b
    where b.style_id = new.style_id and upper(btrim(b.size)) = new.size
      and lower(btrim(b.bundle_no)) = lower(new.bundle_no) and b.id <> new.id
  ) then
    raise exception 'This bundle no. is already saved for this style and size';
  end if;

  select count(*), max(qty) into target_count, target_qty
  from style_sizes where style_id = new.style_id and upper(btrim(size)) = new.size;
  if target_count = 0 then return new; end if;
  if target_count > 1 then raise exception 'Size % has more than one order quantity. Ask the admin to review it.', new.size; end if;

  select coalesce(sum(qty), 0) into received from bundles
    where style_id = new.style_id and upper(btrim(size)) = new.size and id <> new.id;
  if received + new.qty > target_qty and not (new.excess_approved and public.is_boss() and nullif(btrim(new.excess_reason),'') is not null) then
    raise exception 'Size % has % pieces left to receive', new.size, greatest(target_qty - received, 0);
  end if;
  return new;
end
$$;

create function public.receive_excess_bundle(p_style uuid,p_size text,p_qty integer,p_line integer,p_bundle_no text,p_barcode text,p_reason text) returns void language plpgsql security invoker set search_path=public,pg_temp as $$
begin
 if not coalesce(public.is_boss(),false) or nullif(btrim(p_reason),'') is null then raise exception 'Supervisor or owner must approve excess reason';end if;
 insert into public.bundles(style_id,size,qty,line,bundle_no,barcode,manual,created_by,excess_approved,excess_reason)
 values(p_style,p_size,p_qty,p_line,p_bundle_no,coalesce(p_barcode,'M-'||gen_random_uuid()),p_barcode is null,(public.me()).id,true,btrim(p_reason));
end $$;
revoke execute on function public.save_company_style(uuid,text,text,text,integer,text,uuid),public.receive_excess_bundle(uuid,text,integer,integer,text,text,text) from public,anon,authenticated;
grant execute on function public.save_company_style(uuid,text,text,text,integer,text,uuid),public.receive_excess_bundle(uuid,text,integer,integer,text,text,text) to authenticated;
notify pgrst,'reload schema';
commit;
