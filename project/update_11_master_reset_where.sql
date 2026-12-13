-- Repair the installed reset function without running a reset.
-- Both predicates cover all rows because the referenced columns are NOT NULL.
CREATE OR REPLACE FUNCTION public.admin_master_reset(p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'nm', 'public'
AS $function$
declare s nm.staff := nm.need_role(array['ADMIN']); v_n int; v_pcs bigint;
begin
  if s.role <> 'ADMIN' then raise exception 'FORBIDDEN: Only the Admin can reset'; end if;
  if coalesce(p->>'confirm', '') <> 'RESET' then raise exception 'BAD_REQUEST: Type RESET to confirm'; end if;
  lock table nm.movements, nm.stock in exclusive mode;
  select count(*) into v_n from nm.movements;
  select coalesce(sum(qty), 0) into v_pcs from nm.stock;
  delete from nm.movements where id is not null;
  delete from nm.stock where product_id is not null;
  insert into nm.resets (by_user_id, by_name, movements_removed, pieces_removed) values (s.user_id, s.full_name, v_n, v_pcs);
  return public.app_bootstrap('{}'::jsonb) || jsonb_build_object('reset', jsonb_build_object('movements_removed', v_n, 'pieces_removed', v_pcs));
end $function$;
