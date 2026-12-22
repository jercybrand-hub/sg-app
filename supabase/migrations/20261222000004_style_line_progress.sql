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
notify pgrst,'reload schema';
commit;
