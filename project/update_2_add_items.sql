-- =====================================================================
-- New Monis Stock - UPDATE 2: Storekeeper can add new items
-- Run once in Supabase -> SQL Editor (after supabase_setup.sql).
-- Safe to run again. Does not change or delete any stock data.
-- =====================================================================

alter table nm.products add column if not exists created_by_name text;

-- Storekeeper (or Admin) adds a NEW item. Editing / switching off items stays Admin-only.
-- p: {name_en, name_si, barcode?}   (blank barcode -> next free NMxxxx code)
create or replace function public.add_product(p jsonb) returns jsonb
language plpgsql security definer set search_path = nm, public as $$
declare
  s    nm.staff := nm.need_role(array['STOREKEEPER','ADMIN']);
  v_bc text := trim(coalesce(p->>'barcode', ''));
  v_en text := left(trim(coalesce(p->>'name_en', '')), 60);
  v_si text := left(trim(coalesce(p->>'name_si', '')), 60);
  v_id bigint;
  ex   nm.products;
begin
  if v_en = '' or v_si = '' then
    raise exception 'BAD_REQUEST: English and Sinhala names are both required';
  end if;
  perform pg_advisory_xact_lock(515151);   -- two phones adding at once get different codes
  select * into ex from nm.products where lower(name_en) = lower(v_en) or name_si = v_si limit 1;
  if found then
    raise exception 'CONFLICT: % (%) already exists with barcode %', ex.name_en, ex.name_si, ex.barcode;
  end if;
  if v_bc = '' then
    select 'NM' || (coalesce(max(substring(barcode from '^NM(\d+)$')::int), 1000) + 1)
      into v_bc from nm.products;
  end if;
  if v_bc !~ '^[\x20-\x7E]{3,40}$' then
    raise exception 'BAD_REQUEST: Barcode must be 3-40 plain characters';
  end if;
  select * into ex from nm.products where barcode = v_bc;
  if found then
    raise exception 'CONFLICT: Barcode % is already used by %', v_bc, ex.name_en;
  end if;
  insert into nm.products (barcode, name_en, name_si, sort_order, created_by_name)
  values (v_bc, v_en, v_si, (select coalesce(max(sort_order), 0) + 1 from nm.products), s.full_name)
  returning id into v_id;
  return public.app_bootstrap('{}'::jsonb) || jsonb_build_object('added',
    (select jsonb_build_object('id', id, 'barcode', barcode, 'name_en', name_en, 'name_si', name_si)
       from nm.products where id = v_id));
end $$;

revoke all on function public.add_product(jsonb) from public;
revoke all on function public.add_product(jsonb) from anon;
grant execute on function public.add_product(jsonb) to authenticated;

select 'Update 2 installed: Storekeeper can add items' as result;
