-- Apply to the existing Supabase database after schema.sql.
-- Upgrade the receiving and production workflow without changing existing rows.
begin;

-- The published Styles screen already uses these objects. Supply them on a
-- fresh install of the checked-in schema, and keep any existing definitions.
do $setup$
begin
  if to_regclass('public.style_sizes') is null then
    create table public.style_sizes (
      id uuid primary key default gen_random_uuid(),
      style_id uuid not null references public.styles(id) on delete cascade,
      size text not null,
      qty int not null check (qty >= 0),
      unique (style_id, size)
    );
    alter table public.style_sizes enable row level security;
    create policy style_sizes_boss on public.style_sizes for all to authenticated
      using (public.is_boss()) with check (public.is_boss());
    grant select, insert, update, delete on public.style_sizes to authenticated;
  end if;

  if to_regprocedure('public.style_size_progress()') is null then
    create function public.style_size_progress()
    returns table (style_id uuid, size text, received bigint, finished bigint)
    language sql stable security invoker set search_path = public, pg_temp as $progress$
      select b.style_id, upper(btrim(b.size)), sum(b.qty),
        coalesce(sum(b.qty) filter (where
          exists (select 1 from operations op where op.line = b.line)
          and not exists (
            select 1 from operations op where op.line = b.line
              and not exists (
                select 1 from work w where w.bundle_id = b.id and w.operation_id = op.id
              )
          )
        ), 0)
      from bundles b
      where is_boss()
      group by b.style_id, upper(btrim(b.size))
    $progress$;
    revoke execute on function public.style_size_progress() from public, anon;
    grant execute on function public.style_size_progress() to authenticated;
  end if;
end
$setup$;

create index if not exists bundles_receiving_size_idx
  on public.bundles (style_id, upper(btrim(size)), lower(btrim(bundle_no)));
create index if not exists bundles_manual_number_idx
  on public.bundles (lower(btrim(bundle_no))) where manual;
create index if not exists bundles_ready_line_idx
  on public.bundles (line, created_at, id);

-- Intake and target edits take the same style row lock so two phones cannot
-- take the same remaining pieces or enter the same printed number at once.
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
  if new.line is null or new.line not between 1 and 3 then raise exception 'Choose line 1, 2 or 3'; end if;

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

drop trigger if exists check_bundle_intake on public.bundles;
create trigger check_bundle_intake
  before insert or update on public.bundles
  for each row execute function public.check_bundle_intake();

create or replace function public.check_size_target()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
declare
  style uuid;
  size_key text;
  received bigint;
begin
  if tg_op = 'DELETE' then
    style := old.style_id;
    size_key := upper(btrim(old.size));
  else
    style := new.style_id;
    size_key := upper(btrim(new.size));
    if coalesce(size_key, '') = '' then raise exception 'Type the size'; end if;
    if new.qty is null or new.qty < 0 then raise exception 'Enter a whole order quantity of zero or more'; end if;
    if tg_op = 'UPDATE' and
      (new.style_id is distinct from old.style_id or size_key is distinct from upper(btrim(old.size)))
    then
      raise exception 'Add a new size to change the style or size of an order';
    end if;
    if tg_op = 'INSERT' then new.size := size_key; end if;
  end if;

  perform 1 from styles where id = style for no key update;
  select coalesce(sum(qty), 0) into received from bundles
    where style_id = style and upper(btrim(size)) = size_key;

  if tg_op = 'DELETE' then
    if received > 0 and not exists (
      select 1 from style_sizes where style_id = style and upper(btrim(size)) = size_key
        and id <> old.id and qty >= received
    ) then
      raise exception 'Cannot remove size % after receiving % pieces', size_key, received;
    end if;
    return old;
  end if;

  if exists (select 1 from style_sizes where style_id = style and upper(btrim(size)) = size_key and id <> new.id) then
    raise exception 'This size is already added. Review the existing order quantity.';
  end if;
  if new.qty < received then
    raise exception 'Order quantity cannot be less than the % pieces already received', received;
  end if;
  return new;
end
$$;

drop trigger if exists check_size_target on public.style_sizes;
create trigger check_size_target
  before insert or update or delete on public.style_sizes
  for each row execute function public.check_size_target();

create or replace function public.receive_bundle(
  p_style uuid, p_size text, p_qty integer, p_line integer, p_bundle_no text, p_barcode text
) returns void
language plpgsql security invoker set search_path = public, pg_temp as $$
begin
  if not is_boss() then raise exception 'Only the admin or supervisor can receive bundles'; end if;
  insert into bundles (style_id, size, qty, line, bundle_no, barcode, manual, created_by)
    values (p_style, p_size, p_qty, p_line, p_bundle_no,
      coalesce(p_barcode, 'M-' || gen_random_uuid()), p_barcode is null, (me()).id);
end
$$;

-- A bundle is ready at its line's first operation with no completed work.
create or replace function public.ready_bundles(p_operation uuid)
returns table (bundle_id uuid, barcode text, bundle_no text, manual boolean, size text, qty int, style_no text, colour text)
language sql stable security definer set search_path = public, pg_temp as $$
  select b.id, b.barcode, b.bundle_no, b.manual, b.size, b.qty, s.style_no, s.colour
  from bundles b
  join styles s on s.id = b.style_id
  join operations op on op.line = b.line and op.id = p_operation
  where my_role() in ('tailor', 'supervisor', 'owner')
    and not exists (
      select 1 from work w where w.bundle_id = b.id and w.operation_id = op.id
    )
    and not exists (
      select 1 from operations previous
      where previous.line = op.line and previous.seq < op.seq
        and not exists (
          select 1 from work w where w.bundle_id = b.id and w.operation_id = previous.id
        )
    )
  order by b.created_at, b.id
  limit 21
$$;

-- Keep the existing completion API for published clients.
create or replace function public.complete_bundle(p_barcode text, p_operation uuid, p_how text default 'scan')
returns json language plpgsql security definer set search_path = public, pg_temp as $$
declare
  s staff;
  b bundles;
  op operations;
  previous_name text;
  b_id uuid;
  matches int;
  code text := btrim(p_barcode);
  r numeric;
  st styles;
begin
  s := me();
  if s.id is null then raise exception 'Please log in again'; end if;
  if s.role not in ('tailor', 'supervisor', 'owner') then raise exception 'Only tailors can mark work'; end if;

  select id into b_id from bundles where barcode = code;
  if b_id is null and p_how = 'typed' then
    select count(*), min(id::text)::uuid into matches, b_id from bundles
      where manual and lower(btrim(bundle_no)) = lower(code);
    if matches > 1 then raise exception 'More than one bundle has this number. Pick the matching style and size from Ready.'; end if;
  end if;

  select * into b from bundles where id = b_id for no key update;
  if not found then raise exception 'This bundle is not in the list. Ask the supervisor to scan it in.'; end if;
  if p_how = 'typed' and not b.manual then raise exception 'This bundle has a barcode. Please scan it.'; end if;

  select * into op from operations where id = p_operation;
  if not found or op.line <> b.line then raise exception 'This operation is not on this bundle''s line'; end if;

  if exists (select 1 from work where bundle_id = b.id and operation_id = op.id) then
    raise exception 'Already done: bundle % at %', coalesce(b.bundle_no, b.barcode), op.name;
  end if;
  select previous.name into previous_name from operations previous
    where previous.line = op.line and previous.seq < op.seq
      and not exists (
        select 1 from work w where w.bundle_id = b.id and w.operation_id = previous.id
      )
    order by previous.seq limit 1;
  if found then
    raise exception 'Bundle % has not finished % yet', coalesce(b.bundle_no, b.barcode), previous_name;
  end if;

  r := rate_for(b.id, op.id);
  insert into work (bundle_id, operation_id, staff_id, qty, rate, how)
    values (b.id, op.id, s.id, b.qty, r, p_how);

  select * into st from styles where id = b.style_id;
  return json_build_object(
    'bundle', coalesce(b.bundle_no, b.barcode), 'size', b.size, 'qty', b.qty,
    'style', st.style_no, 'colour', st.colour, 'operation', op.name,
    'rate', r, 'amount', case when r is null then null else r * b.qty end
  );
end
$$;

-- A replay from a shared phone must still belong to the signed-in worker.
create or replace function public.complete_bundle_for_worker(
  p_barcode text, p_operation uuid, p_how text, p_staff uuid
) returns json
language plpgsql security invoker set search_path = public, pg_temp as $$
begin
  if p_staff is null or p_staff is distinct from (me()).id then
    raise exception 'Log in as the worker who saved this scan';
  end if;
  return complete_bundle(p_barcode, p_operation, p_how);
end
$$;

create or replace function public.undo_work(p_work uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare w work;
begin
  if not is_boss() then raise exception 'Only the supervisor or owner can undo'; end if;
  select * into w from work where id = p_work;
  if not found then return; end if;

  perform 1 from bundles where id = w.bundle_id for no key update;
  if exists (
    select 1 from work later
    join operations later_op on later_op.id = later.operation_id
    join operations this_op on this_op.id = w.operation_id
    where later.bundle_id = w.bundle_id and later_op.line = this_op.line and later_op.seq > this_op.seq
  ) then
    raise exception 'Undo the later operation first';
  end if;

  delete from work where id = p_work returning * into w;
  if found then
    insert into activity_log (staff_id, action, detail)
      values ((me()).id, 'undo_work', to_jsonb(w));
  end if;
end
$$;

revoke execute on function public.check_bundle_intake(), public.check_size_target()
  from public, anon, authenticated;
revoke execute on function public.receive_bundle(uuid, text, integer, integer, text, text),
  public.ready_bundles(uuid), public.complete_bundle_for_worker(text, uuid, text, uuid) from public, anon;
grant execute on function public.receive_bundle(uuid, text, integer, integer, text, text),
  public.ready_bundles(uuid), public.complete_bundle_for_worker(text, uuid, text, uuid) to authenticated;

notify pgrst, 'reload schema';
commit;
