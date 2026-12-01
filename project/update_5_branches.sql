-- =====================================================================
-- New Monis Stock - UPDATE 5: Branches
--   * Admin / Storekeeper create branches and presets (saved item lists)
--   * Storekeeper sends Production Store -> Branch with a bill (auto number BR..., barcode,
--     date/time, driver, vehicle, signed-in person, preset)
--   * Branch Manager / Cashier scans the bill barcode, counts, confirms
--   * Admin: bills dashboard; each branch has its own balance
-- Safe to run again. Does not delete data.
-- =====================================================================

alter table nm.locations add column if not exists kind   text not null default 'CORE';
alter table nm.locations add column if not exists active boolean not null default true;
alter table nm.locations add column if not exists created_by_name text;
update nm.locations set kind = 'SYSTEM' where code in ('TRANSIT','LOSS') and kind = 'CORE';

alter table nm.movements add column if not exists destination_location_id int references nm.locations(id);
alter table nm.movements add column if not exists driver_name text;
alter table nm.movements add column if not exists vehicle_no  text;
alter table nm.movements add column if not exists preset_name text;

create table if not exists nm.presets (
  id              bigint generated always as identity primary key,
  name            text not null unique,
  active          boolean not null default true,
  created_by_name text,
  created_at      timestamptz not null default now()
);
create table if not exists nm.preset_items (
  preset_id  bigint not null references nm.presets(id) on delete cascade,
  product_id bigint not null references nm.products(id),
  sort       int not null default 0,
  primary key (preset_id, product_id)
);
revoke all on all tables in schema nm from public;

create or replace function nm.movement_json(p_id bigint) returns jsonb
language sql stable security definer set search_path = nm, public as $$
  select jsonb_build_object(
    'id', m.id, 'request_id', m.request_id, 'type', m.type, 'status', m.status,
    'from', coalesce(lf.code, 'BAKERY'), 'to', lt.code,
    'user_id', m.user_id, 'user_name', m.staff_name, 'user_role', st.role,
    'note', m.note,
    'saved_at_lk', nm.lk(m.saved_at), 'received_at_lk', nm.lk(m.received_at),
    'posted_at_lk', nm.lk(m.posted_at), 'was_offline', m.was_offline,
    'review_reason', m.review_reason, 'resolved_by_name', m.resolved_by_name,
    'resolved_at_lk', nm.lk(m.resolved_at), 'resolve_note', m.resolve_note,
    'bill_no', coalesce(m.bill_no, (select d.bill_no from nm.movements d where d.id = m.dispatch_id)),
    'dispatch_state', m.dispatch_state,
    'received_by_name', m.received_by_name,
    'dest', coalesce(ld.code, case when m.type = 'DISPATCH' then 'SHOP' end),
    'dest_name', coalesce(ld.name_en, case when m.type = 'DISPATCH' then 'Shop' end),
    'dest_name_si', coalesce(ld.name_si, case when m.type = 'DISPATCH' then 'සාප්පුව' end),
    'driver', m.driver_name, 'vehicle', m.vehicle_no, 'preset_name', m.preset_name,
    'receipt', (select jsonb_build_object('id', r.id, 'received_by_name', r.received_by_name,
                       'user_name', r.staff_name, 'user_id', r.user_id,
                       'username', (select username from nm.staff where user_id = r.user_id),
                       'user_role', (select role from nm.staff where user_id = r.user_id),
                       'saved_at_lk', nm.lk(r.saved_at), 'received_at_lk', nm.lk(r.received_at), 'note', r.note,
                       'items', (select coalesce(jsonb_agg(jsonb_build_object('product_id', ri2.product_id, 'qty', ri2.qty)), '[]'::jsonb)
                                   from nm.movement_items ri2 where ri2.movement_id = r.id))
                  from nm.movements r where r.dispatch_id = m.id and r.type = 'RECEIPT'),
    'items', case when m.type = 'RECEIPT' then coalesce((
        select jsonb_agg(jsonb_build_object('product_id', p.id, 'barcode', p.barcode, 'name_en', p.name_en,
                         'name_si', p.name_si, 'sent', di.qty, 'qty', coalesce(ri.qty, 0)) order by p.sort_order, p.id)
        from nm.movement_items di join nm.products p on p.id = di.product_id
        left join nm.movement_items ri on ri.movement_id = m.id and ri.product_id = di.product_id
        where di.movement_id = m.dispatch_id), '[]'::jsonb)
      else coalesce((
        select jsonb_agg(jsonb_build_object('product_id', p.id, 'barcode', p.barcode,
                         'name_en', p.name_en, 'name_si', p.name_si, 'qty', mi.qty) order by p.sort_order, p.id)
        from nm.movement_items mi join nm.products p on p.id = mi.product_id
        where mi.movement_id = m.id), '[]'::jsonb) end)
  from nm.movements m
  join nm.staff st on st.user_id = m.user_id
  left join nm.locations lf on lf.id = m.from_location_id
  join nm.locations lt on lt.id = m.to_location_id
  left join nm.locations ld on ld.id = m.destination_location_id
  where m.id = p_id
$$;

create or replace function public.app_bootstrap(p jsonb default '{}'::jsonb) returns jsonb
language plpgsql security definer set search_path = nm, public as $$
declare s nm.staff := nm.me(); res jsonb;
begin
  res := jsonb_build_object(
    'me', jsonb_build_object('user_id', s.user_id, 'username', s.username,
                             'full_name', s.full_name, 'role', s.role),
    'server_time_lk', nm.lk(now()), 'timezone', 'Asia/Colombo');
  if s.role = 'PENDING' then
    return res;
  end if;
  return res || jsonb_build_object(
    'locations', (select jsonb_agg(to_jsonb(l) order by l.sort_order) from nm.locations l),
    'products',  (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'barcode', barcode,
                     'name_en', name_en, 'name_si', name_si, 'sort_order', sort_order, 'active', active)
                     order by sort_order, id), '[]'::jsonb)
                  from nm.products where active or s.role = 'ADMIN'),
    'balances',  nm.balances(),
    'branches',  (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'code', code, 'name_en', name_en,
                     'name_si', name_si, 'active', active) order by sort_order, id), '[]'::jsonb)
                  from nm.locations where kind = 'BRANCH' and (active or s.role in ('ADMIN','STOREKEEPER'))),
    'presets',   case when s.role in ('ADMIN','STOREKEEPER') then (
                   select coalesce(jsonb_agg(jsonb_build_object('id', pr.id, 'name', pr.name, 'active', pr.active,
                       'created_by_name', pr.created_by_name,
                       'product_ids', coalesce((select jsonb_agg(pi.product_id order by pi.sort, pi.product_id)
                                                from nm.preset_items pi where pi.preset_id = pr.id), '[]'::jsonb))
                       order by pr.name), '[]'::jsonb) from nm.presets pr) else '[]'::jsonb end,
    'review_count', (select count(*) from nm.movements
                      where (status = 'REVIEW' or dispatch_state = 'DIFFERENCE')
                        and (s.role = 'ADMIN' or user_id = s.user_id)),
    'open_dispatches', case when s.role in ('MANAGER','CASHIER','ADMIN') then coalesce((
        select jsonb_agg(nm.movement_json(x.id) order by x.saved_at desc)
        from (select id, saved_at from nm.movements
               where type = 'DISPATCH' and dispatch_state = 'IN_TRANSIT' and status <> 'CANCELLED'
               order by saved_at desc limit 100) x), '[]'::jsonb) else '[]'::jsonb end);
end $$;

create or replace function public.post_movement(p jsonb) returns jsonb
language plpgsql security definer set search_path = nm, public as $$
declare
  s       nm.staff := nm.me();
  v_type  text := upper(coalesce(p->>'type', ''));
  v_rid   uuid;
  v_note  text := left(trim(coalesce(p->>'note', '')), 500);
  v_saved timestamptz;
  v_off   boolean := coalesce((p->>'offline')::boolean, false);
  v_bill  text := upper(trim(coalesce(p->>'bill_no', '')));
  v_recv  text := left(trim(coalesce(p->>'received_by', '')), 80);
  v_from  int;
  v_to    int;
  v_lines jsonb;
  v_short jsonb;
  v_mid   bigint;
  v_sent  int;
  v_diff  boolean;
  k       text;
  ex      nm.movements;
  d       nm.movements;
  v_dest  int := 3;
  v_dcode text := upper(trim(coalesce(nullif(p->>'destination', ''), 'SHOP')));
  v_drv   text := left(trim(coalesce(p->>'driver', '')), 80);
  v_veh   text := left(trim(coalesce(p->>'vehicle', '')), 30);
  v_pre   text := left(trim(coalesce(p->>'preset_name', '')), 80);
  br      nm.locations;
begin
  if v_type = 'PRODUCTION' then
    perform nm.need_role(array['STOREKEEPER']); v_from := null; v_to := 1;
  elsif v_type = 'TRANSFER' then
    perform nm.need_role(array['STOREKEEPER']); v_from := 1; v_to := 2;
  elsif v_type = 'COLLECTION' then
    perform nm.need_role(array['MANAGER']); v_from := 2; v_to := 3;
    if v_note = '' then raise exception 'BAD_REQUEST: A collection note is required'; end if;
  elsif v_type = 'DISPATCH' then
    v_from := 1; v_to := 4;
    if v_dcode = 'SHOP' then
      perform nm.need_role(array['STOREKEEPER','MANAGER']);
    else
      perform nm.need_role(array['STOREKEEPER']);
      select * into br from nm.locations where code = v_dcode and kind = 'BRANCH';
      if br.id is null then raise exception 'BAD_REQUEST: Unknown branch %', v_dcode; end if;
      if not br.active then raise exception 'BAD_REQUEST: Branch % is switched off', br.name_en; end if;
      if v_drv = '' then raise exception 'BAD_REQUEST: Write the driver''s name'; end if;
      v_dest := br.id;
    end if;
    if v_bill !~ '^(DN|BR)[0-9A-Z-]{4,30}$' then raise exception 'BAD_REQUEST: Bill number is missing'; end if;
  elsif v_type = 'RECEIPT' then
    perform nm.need_role(array['MANAGER','CASHIER']); v_from := 4; v_to := 3;
    if v_recv = '' then raise exception 'BAD_REQUEST: Write the name of the person who received the goods'; end if;
    if v_bill = '' then raise exception 'BAD_REQUEST: Scan the delivery note barcode'; end if;
  else
    raise exception 'BAD_REQUEST: Unknown movement type';
  end if;

  begin
    v_rid := (p->>'request_id')::uuid;
  exception when others then
    raise exception 'BAD_REQUEST: request_id must be a UUID';
  end;
  if v_rid is null then raise exception 'BAD_REQUEST: request_id is required'; end if;
  begin
    v_saved := coalesce((p->>'saved_at')::timestamptz, now());
  exception when others then
    v_saved := now();
  end;
  if v_saved > now() + interval '5 minutes' then v_saved := now(); end if;

  -- the same save arriving twice is counted once
  perform pg_advisory_xact_lock(hashtextextended(v_rid::text, 7));
  select * into ex from nm.movements where request_id = v_rid;
  if found then
    if ex.user_id <> s.user_id or ex.type <> v_type then
      raise exception 'CONFLICT: This entry ID was already used for a different save';
    end if;
    return jsonb_build_object('duplicate', true, 'status', ex.status, 'movement', nm.movement_json(ex.id));
  end if;

  -- ------------------------------------------------ Shop receives a delivery note
  if v_type = 'RECEIPT' then
    perform pg_advisory_xact_lock(hashtextextended('bill:' || v_bill, 7));
    select * into d from nm.movements where bill_no = v_bill and type = 'DISPATCH' for update;
    if d.id is null then
      raise exception 'WAIT: Delivery note % is not on the server yet. It will be checked again automatically.', v_bill;
    end if;
    if d.status = 'REVIEW' then
      raise exception 'WAIT: Delivery note % is waiting for Admin review. It will be received automatically after that.', v_bill;
    end if;
    if d.status = 'CANCELLED' then
      raise exception 'CONFLICT: Delivery note % was cancelled by the Admin', v_bill;
    end if;
    select * into ex from nm.movements where dispatch_id = d.id and type = 'RECEIPT';
    if found then
      raise exception 'CONFLICT: Delivery note % was already received by % at %', v_bill, ex.received_by_name, nm.lk(ex.saved_at);
    end if;
    v_lines := nm.parse_lines(p->'items', true);
    for k in select jsonb_object_keys(v_lines) loop
      v_sent := null;
      select qty into v_sent from nm.movement_items where movement_id = d.id and product_id = k::bigint;
      if v_sent is null then
        raise exception 'BAD_REQUEST: An item that is not on delivery note % was counted', v_bill;
      end if;
      if (v_lines->>k)::int > v_sent then
        raise exception 'BAD_REQUEST: Counted % but only % were sent. Please count again.', v_lines->>k, v_sent;
      end if;
    end loop;
    v_diff := exists (select 1 from nm.movement_items di where di.movement_id = d.id
                       and di.qty <> coalesce((v_lines->>di.product_id::text)::int, 0));
    if v_lines <> '{}'::jsonb then
      v_short := nm.lock_and_check(4, coalesce(d.destination_location_id, 3), v_lines);
      if jsonb_array_length(v_short) > 0 then
        raise exception 'CONFLICT: In-transit stock does not match delivery note %. Ask the Admin.', v_bill;
      end if;
    end if;
    insert into nm.movements (request_id, type, from_location_id, to_location_id, user_id, staff_name, note,
                              saved_at, posted_at, status, was_offline, dispatch_id, received_by_name)
    values (v_rid, 'RECEIPT', 4, coalesce(d.destination_location_id, 3), s.user_id, s.full_name, v_note, v_saved, now(), 'POSTED', v_off, d.id, v_recv)
    returning id into v_mid;
    insert into nm.movement_items (movement_id, product_id, qty)
    select v_mid, k2::bigint, (v_lines->>k2)::int from jsonb_object_keys(v_lines) k2;
    if v_lines <> '{}'::jsonb then
      perform nm.apply_lines(4, coalesce(d.destination_location_id, 3), v_lines);
    end if;
    update nm.movements set dispatch_state = case when v_diff then 'DIFFERENCE' else 'RECEIVED' end where id = d.id;
    return jsonb_build_object('duplicate', false, 'status', 'POSTED', 'difference', v_diff,
                              'movement', nm.movement_json(v_mid));
  end if;

  -- ------------------------------------------------ all other movements
  v_lines := nm.parse_lines(p->'items');
  if v_type = 'DISPATCH' and exists (select 1 from nm.movements where bill_no = v_bill) then
    raise exception 'CONFLICT: Delivery note number % is already used', v_bill;
  end if;
  v_short := nm.lock_and_check(v_from, v_to, v_lines);
  if jsonb_array_length(v_short) > 0 and not v_off then
    return jsonb_build_object('duplicate', false, 'status', 'REJECTED', 'shortages', v_short);
  end if;

  insert into nm.movements (request_id, type, from_location_id, to_location_id, user_id, staff_name,
                            note, saved_at, posted_at, status, was_offline, review_reason, bill_no, dispatch_state,
                            destination_location_id, driver_name, vehicle_no, preset_name)
  values (v_rid, v_type, v_from, v_to, s.user_id, s.full_name, v_note, v_saved,
          case when jsonb_array_length(v_short) = 0 then now() end,
          case when jsonb_array_length(v_short) = 0 then 'POSTED' else 'REVIEW' end,
          v_off,
          case when jsonb_array_length(v_short) > 0 then
            (select string_agg(format('%s: needed %s, only %s available when synced',
                     x->>'name_en', x->>'requested', x->>'available'), '; ')
               from jsonb_array_elements(v_short) x) end,
          case when v_type = 'DISPATCH' then v_bill end,
          case when v_type = 'DISPATCH' then 'IN_TRANSIT' end,
          case when v_type = 'DISPATCH' then v_dest end,
          case when v_type = 'DISPATCH' then nullif(v_drv, '') end,
          case when v_type = 'DISPATCH' then nullif(v_veh, '') end,
          case when v_type = 'DISPATCH' then nullif(v_pre, '') end)
  returning id into v_mid;

  insert into nm.movement_items (movement_id, product_id, qty)
  select v_mid, k3::bigint, (v_lines->>k3)::int from jsonb_object_keys(v_lines) k3;

  if jsonb_array_length(v_short) = 0 then
    perform nm.apply_lines(v_from, v_to, v_lines);
    return jsonb_build_object('duplicate', false, 'status', 'POSTED', 'movement', nm.movement_json(v_mid));
  end if;
  return jsonb_build_object('duplicate', false, 'status', 'REVIEW', 'shortages', v_short,
                            'movement', nm.movement_json(v_mid));
end $$;

-- ---------------------------------------------------------------- branches (Admin / Storekeeper)
-- p: {id?, name_en, name_si, active?}
create or replace function public.save_branch(p jsonb) returns jsonb
language plpgsql security definer set search_path = nm, public as $$
declare s nm.staff := nm.need_role(array['ADMIN','STOREKEEPER']);
        v_en text := left(trim(coalesce(p->>'name_en', '')), 60);
        v_si text := left(trim(coalesce(p->>'name_si', '')), 60);
        v_id int := nullif(p->>'id', '')::int;
begin
  if v_en = '' or v_si = '' then raise exception 'BAD_REQUEST: English and Sinhala branch names are required'; end if;
  perform pg_advisory_xact_lock(626262);
  if exists (select 1 from nm.locations where lower(name_en) = lower(v_en) and id is distinct from v_id) then
    raise exception 'CONFLICT: A place called % already exists', v_en;
  end if;
  if v_id is null then
    select greatest(coalesce(max(id), 0), 9) + 1 into v_id from nm.locations;
    insert into nm.locations (id, code, name_en, name_si, sort_order, kind, active, created_by_name)
    values (v_id, 'BR' || v_id, v_en, v_si, v_id, 'BRANCH', true, s.full_name);
  else
    update nm.locations set name_en = v_en, name_si = v_si, active = coalesce((p->>'active')::boolean, active)
     where id = v_id and kind = 'BRANCH';
    if not found then raise exception 'NOT_FOUND: Branch not found'; end if;
  end if;
  return public.app_bootstrap('{}'::jsonb);
end $$;

-- ---------------------------------------------------------------- presets: saved item lists (Admin / Storekeeper)
-- p: {id?, name, product_ids: [..], active?}
create or replace function public.save_preset(p jsonb) returns jsonb
language plpgsql security definer set search_path = nm, public as $$
declare s nm.staff := nm.need_role(array['ADMIN','STOREKEEPER']);
        v_name text := left(trim(coalesce(p->>'name', '')), 80);
        v_id bigint := nullif(p->>'id', '')::bigint;
        e jsonb; n int := 0;
begin
  if v_name = '' then raise exception 'BAD_REQUEST: Give the preset a name'; end if;
  if jsonb_typeof(p->'product_ids') is distinct from 'array' or jsonb_array_length(p->'product_ids') = 0 then
    raise exception 'BAD_REQUEST: Choose at least one item';
  end if;
  if exists (select 1 from nm.presets where lower(name) = lower(v_name) and id is distinct from v_id) then
    raise exception 'CONFLICT: A preset called % already exists', v_name;
  end if;
  if v_id is null then
    insert into nm.presets (name, created_by_name) values (v_name, s.full_name) returning id into v_id;
  else
    update nm.presets set name = v_name, active = coalesce((p->>'active')::boolean, active) where id = v_id;
    if not found then raise exception 'NOT_FOUND: Preset not found'; end if;
    delete from nm.preset_items where preset_id = v_id;
  end if;
  for e in select * from jsonb_array_elements(p->'product_ids') loop
    if not exists (select 1 from nm.products where id = (e #>> '{}')::bigint) then
      raise exception 'NOT_FOUND: Unknown item %', e #>> '{}';
    end if;
    n := n + 1;
    insert into nm.preset_items (preset_id, product_id, sort) values (v_id, (e #>> '{}')::bigint, n)
    on conflict do nothing;
  end loop;
  return public.app_bootstrap('{}'::jsonb);
end $$;

-- ---------------------------------------------------------------- Admin bills dashboard
-- p: {from, to (Sri Lanka dates), destination?: 'SHOP' | branch code, state?: IN_TRANSIT|RECEIVED|DIFFERENCE|CLOSED|REVIEW}
create or replace function public.list_bills(p jsonb default '{}'::jsonb) returns jsonb
language plpgsql stable security definer set search_path = nm, public as $$
declare s nm.staff := nm.need_role(array['ADMIN']);
        d_from date := coalesce(nullif(p->>'from', '')::date, nm.today_lk() - 6);
        d_to   date := coalesce(nullif(p->>'to', '')::date, nm.today_lk());
        v_dest text := upper(coalesce(p->>'destination', ''));
        v_state text := upper(coalesce(p->>'state', ''));
begin
  return jsonb_build_object('from', d_from, 'to', d_to, 'bills', coalesce((
    select jsonb_agg(nm.movement_json(x.id) order by x.saved_at desc, x.id desc)
    from (select m.id, m.saved_at from nm.movements m
           left join nm.locations ld on ld.id = m.destination_location_id
          where m.type = 'DISPATCH'
            and m.saved_at >= (d_from::timestamp) at time zone 'Asia/Colombo'
            and m.saved_at <  ((d_to + 1)::timestamp) at time zone 'Asia/Colombo'
            and (v_dest = '' or coalesce(ld.code, 'SHOP') = v_dest)
            and (v_state = '' or (v_state = 'REVIEW' and m.status = 'REVIEW')
                 or (v_state <> 'REVIEW' and m.dispatch_state = v_state and m.status <> 'REVIEW'))
          order by m.saved_at desc limit 500) x), '[]'::jsonb));
end $$;

do $$
declare f text;
begin
  foreach f in array array['save_branch(jsonb)', 'save_preset(jsonb)', 'list_bills(jsonb)', 'post_movement(jsonb)',
                           'app_bootstrap(jsonb)'] loop
    execute format('revoke all on function public.%s from public', f);
    execute format('revoke all on function public.%s from anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;
revoke all on all functions in schema nm from public;

select 'Update 5 installed: branches' as result;
