-- New Monis Stock - UPDATE 15 (v2.16.0): the Admin can reset the bag stock.
--   Every bag quantity goes to 0 and the bag history is cleared. Bag types, minimum levels
--   and pieces per bag stay. Production stock is not touched. No Telegram message for the zeros.
-- Re-runnable.
create or replace function public.bag_reset(p jsonb) returns jsonb
language plpgsql security definer set search_path = nm, public as $$
declare s nm.staff := nm.need_role(array['ADMIN']);
begin
  if coalesce(p->>'confirm', '') <> 'RESET' then raise exception 'BAD_REQUEST: Type RESET to confirm'; end if;
  perform 1 from nm.bags order by product_id for update;
  delete from nm.bag_alerts where id is not null;
  delete from nm.bag_moves where id is not null;
  update nm.bags set qty = 0, low_alerted = true, updated_at = now() where product_id is not null;
  insert into nm.bag_moves (product_id, kind, qty, qty_after, user_id, staff_name, note)
  select product_id, 'COUNT', 0, 0, s.user_id, s.full_name, 'Bag stock reset / නැවත සැකසුවා' from nm.bags where active;
  return jsonb_build_object('bags', nm.bags_json());
end $$;
revoke all on function public.bag_reset(jsonb) from public, anon;
grant execute on function public.bag_reset(jsonb) to authenticated;
