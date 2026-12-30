-- =====================================================================
-- New Monis Stock - UPDATE 16 (v2.17.0): the Storekeeper can see and print the Stock report.
--   View only: settling differences and "needs review" entries stays with the Admin
--   (resolve_review / resolve_difference still accept the Admin only).
-- Safe to run again. Does not change or delete data.
-- =====================================================================
create or replace function public.report(p jsonb default '{}'::jsonb) returns jsonb
language plpgsql stable security definer set search_path = nm, public as $$
declare
  s      nm.staff := nm.need_role(array['STOREKEEPER','ADMIN']);
  d_from date := coalesce(nullif(p->>'from', '')::date, nm.today_lk());
  d_to   date := coalesce(nullif(p->>'to', '')::date, nm.today_lk());
  t0     timestamptz;
  t1     timestamptz;
begin
  if d_from > d_to then raise exception 'BAD_REQUEST: From date must be on or before To date'; end if;
  t0 := (d_from::timestamp) at time zone 'Asia/Colombo';
  t1 := ((d_to + 1)::timestamp) at time zone 'Asia/Colombo';
  return jsonb_build_object(
    'from', d_from, 'to', d_to, 'timezone', 'Asia/Colombo', 'generated_at_lk', nm.lk(now()),
    'locations', (select jsonb_agg(to_jsonb(l) order by l.sort_order) from nm.locations l),
    'products', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'id', pr.id, 'barcode', pr.barcode, 'name_en', pr.name_en, 'name_si', pr.name_si,
        'produced',        coalesce(t.produced, 0),
        'transferred',     coalesce(t.transferred, 0),
        'collected',       coalesce(t.collected, 0),
        'dispatched',      coalesce(t.dispatched, 0),
        'received_direct', coalesce(t.received_direct, 0),
        'balance_end', e.bal,
        'balance_now', (nm.balances())->(pr.id::text)) order by pr.sort_order, pr.id), '[]'::jsonb)
      from nm.products pr
      left join lateral (
        select sum(mi.qty) filter (where m.type = 'PRODUCTION') produced,
               sum(mi.qty) filter (where m.type = 'TRANSFER')   transferred,
               sum(mi.qty) filter (where m.type = 'COLLECTION') collected,
               sum(mi.qty) filter (where m.type = 'DISPATCH')   dispatched,
               sum(mi.qty) filter (where m.type = 'RECEIPT')    received_direct
        from nm.movements m join nm.movement_items mi on mi.movement_id = m.id
        where mi.product_id = pr.id and m.status = 'POSTED' and m.saved_at >= t0 and m.saved_at < t1) t on true
      cross join lateral (
        select jsonb_object_agg(l.code, coalesce((
          select sum(case when m.to_location_id = l.id then mi.qty else -mi.qty end)
          from nm.movements m join nm.movement_items mi on mi.movement_id = m.id
          where mi.product_id = pr.id and m.status = 'POSTED' and m.saved_at < t1
            and (m.to_location_id = l.id or m.from_location_id = l.id)), 0)) bal
        from nm.locations l) e),
    'movements', coalesce((select jsonb_agg(nm.movement_json(id) order by saved_at desc, id desc)
                           from nm.movements where saved_at >= t0 and saved_at < t1), '[]'::jsonb),
    'review', coalesce((select jsonb_agg(nm.movement_json(id) order by saved_at)
                        from nm.movements where status = 'REVIEW'), '[]'::jsonb),
    'in_transit', coalesce((select jsonb_agg(nm.movement_json(id) order by saved_at)
                            from nm.movements where type = 'DISPATCH' and status = 'POSTED'
                              and dispatch_state = 'IN_TRANSIT'), '[]'::jsonb),
    'differences', coalesce((select jsonb_agg(nm.movement_json(id) order by saved_at)
                             from nm.movements where type = 'DISPATCH' and dispatch_state = 'DIFFERENCE'), '[]'::jsonb));
end $$;
revoke all on function public.report(jsonb) from public, anon;
grant execute on function public.report(jsonb) to authenticated;
