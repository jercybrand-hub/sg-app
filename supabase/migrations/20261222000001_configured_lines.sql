-- Support any positive configured operation line without changing records.
begin;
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
  if received + new.qty > target_qty then
    raise exception 'Size % has % pieces left to receive', new.size, greatest(target_qty - received, 0);
  end if;
  return new;
end
$$;
notify pgrst, 'reload schema';
commit;
