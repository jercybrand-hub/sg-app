-- Owner/supervisor style order-line progress for dashboard details.
begin;
create function public.style_line_progress(p_style uuid)
returns table(line integer,received bigint,finished bigint,dc_pieces bigint,output_operation text)
language sql stable security definer set search_path=public,pg_temp as $$
 select op_lines.line,
 coalesce(sum(b.qty),0)::bigint,
 coalesce(sum(b.qty) filter(where b.id is not null and not exists(
   select 1 from public.operations op where op.line=b.line
   and not exists(select 1 from public.work w where w.bundle_id=b.id and w.operation_id=op.id)
 )),0)::bigint,
 coalesce(sum(dc.qty),0)::bigint,
 max(o.name)
 from (select distinct line from public.operations where line>0 union select distinct line from public.bundles where style_id=p_style) op_lines
 left join public.bundles b on b.line=op_lines.line and b.style_id=p_style
 left join public.delivery_challan_bundles dc on dc.bundle_id=b.id
 left join public.style_output_points sp on sp.style_id=p_style and sp.line=op_lines.line
 left join public.operations o on o.id=sp.operation_id
 where public.is_boss()
 group by op_lines.line
 order by op_lines.line
$$;
revoke execute on function public.style_line_progress(uuid) from public,anon,authenticated;
grant execute on function public.style_line_progress(uuid) to authenticated;
create function public.staff_production_summary(p_week date)
returns table(staff_id uuid,name text,role text,piece_qty bigint,shift_count numeric)
language sql stable security definer set search_path=public,pg_temp as $$
 with wk as (select public.sg_week_start(p_week) w)
 select s.id,s.name,s.role,coalesce(p.qty,0)::bigint,coalesce(sh.n,0)
 from public.staff s cross join wk
 left join lateral (select sum(qty) qty from public.work where staff_id=s.id and done_at >= (wk.w::timestamp at time zone 'Asia/Kolkata') and done_at < ((wk.w+7)::timestamp at time zone 'Asia/Kolkata')) p on true
 left join lateral (select sum(shift_count) n from public.staff_shifts where staff_id=s.id and shift_date>=wk.w and shift_date<wk.w+7) sh on true
 where public.is_boss() and s.active and s.role in ('tailor','helper','supervisor')
 order by s.role,s.name
$$;
revoke execute on function public.staff_production_summary(date) from public,anon,authenticated;
grant execute on function public.staff_production_summary(date) to authenticated;
notify pgrst,'reload schema';
commit;
