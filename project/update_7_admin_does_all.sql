-- =====================================================================
-- New Monis Stock - UPDATE 7: the Admin (owner) can do every job
--   * Admin can record production, send to Mini Store, collect, send to Shop / branches,
--     receive deliveries - every entry still records the Admin's name and time
--   * (Admin creating staff sign-ins needs no database change: the app does it)
-- Safe to run again. Does not delete data.
-- =====================================================================
create or replace function nm.need_role(roles text[]) returns nm.staff
language plpgsql stable security definer set search_path = nm, public as $$
declare s nm.staff := nm.me();
begin
  if not (s.role = any(roles) or s.role = 'ADMIN') then
    raise exception 'FORBIDDEN: Your role (%) cannot do this', s.role;
  end if;
  return s;
end $$;
revoke all on all functions in schema nm from public;
