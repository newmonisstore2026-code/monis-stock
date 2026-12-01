-- =====================================================================
-- New Monis Stock - UPDATE 3: Production Store -> Shop direct, with delivery note
--   * Storekeeper / Manager dispatch with a delivery note (bill no + barcode)
--   * Stock waits in "In transit to Shop" until the Shop confirms
--   * Manager / Cashier scans the bill, counts, enters "received by" -> Shop
--   * Differences go to the Admin: return to Production Store or write off
--   * New role: CASHIER
-- Safe to run again. Does not delete data.
-- =====================================================================

insert into nm.locations values
  (4, 'TRANSIT', 'In transit to Shop', 'සාප්පුවට යමින්', 4),
  (5, 'LOSS',    'Written off',        'අලාභ ලෙස සටහන් කළ', 5)
on conflict (id) do nothing;

alter table nm.staff drop constraint if exists staff_role_check;
alter table nm.staff add constraint staff_role_check
  check (role in ('PENDING','STOREKEEPER','MANAGER','CASHIER','ADMIN'));

alter table nm.movements drop constraint if exists movements_type_check;
alter table nm.movements add constraint movements_type_check
  check (type in ('PRODUCTION','TRANSFER','COLLECTION','DISPATCH','RECEIPT','ADJUST'));

alter table nm.movements add column if not exists bill_no          text;
alter table nm.movements add column if not exists dispatch_id      bigint references nm.movements(id);
alter table nm.movements add column if not exists dispatch_state   text;   -- IN_TRANSIT / RECEIVED / DIFFERENCE / CLOSED
alter table nm.movements add column if not exists received_by_name text;
create unique index if not exists movements_bill_no_uq     on nm.movements (bill_no) where bill_no is not null;
create unique index if not exists movements_one_receipt_uq on nm.movements (dispatch_id) where type = 'RECEIPT';

-- ---------------------------------------------------------------- movement as JSON (adds bill / receipt info)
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
    'receipt', (select jsonb_build_object('id', r.id, 'received_by_name', r.received_by_name,
                       'user_name', r.staff_name, 'saved_at_lk', nm.lk(r.saved_at), 'note', r.note)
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
  where m.id = p_id
$$;

-- ---------------------------------------------------------------- bootstrap (adds open delivery notes for the Shop)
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
    'review_count', (select count(*) from nm.movements
                      where (status = 'REVIEW' or dispatch_state = 'DIFFERENCE')
                        and (s.role = 'ADMIN' or user_id = s.user_id)),
    'open_dispatches', case when s.role in ('MANAGER','CASHIER','ADMIN') then coalesce((
        select jsonb_agg(nm.movement_json(x.id) order by x.saved_at desc)
        from (select id, saved_at from nm.movements
               where type = 'DISPATCH' and dispatch_state = 'IN_TRANSIT' and status <> 'CANCELLED'
               order by saved_at desc limit 100) x), '[]'::jsonb) else '[]'::jsonb end);
end $$;

-- ---------------------------------------------------------------- post a movement (all types)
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
begin
  if v_type = 'PRODUCTION' then
    perform nm.need_role(array['STOREKEEPER']); v_from := null; v_to := 1;
  elsif v_type = 'TRANSFER' then
    perform nm.need_role(array['STOREKEEPER']); v_from := 1; v_to := 2;
  elsif v_type = 'COLLECTION' then
    perform nm.need_role(array['MANAGER']); v_from := 2; v_to := 3;
    if v_note = '' then raise exception 'BAD_REQUEST: A collection note is required'; end if;
  elsif v_type = 'DISPATCH' then
    perform nm.need_role(array['STOREKEEPER','MANAGER']); v_from := 1; v_to := 4;
    if v_bill !~ '^DN[0-9A-Z-]{4,30}$' then raise exception 'BAD_REQUEST: Delivery note number is missing'; end if;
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
      v_short := nm.lock_and_check(4, 3, v_lines);
      if jsonb_array_length(v_short) > 0 then
        raise exception 'CONFLICT: In-transit stock does not match delivery note %. Ask the Admin.', v_bill;
      end if;
    end if;
    insert into nm.movements (request_id, type, from_location_id, to_location_id, user_id, staff_name, note,
                              saved_at, posted_at, status, was_offline, dispatch_id, received_by_name)
    values (v_rid, 'RECEIPT', 4, 3, s.user_id, s.full_name, v_note, v_saved, now(), 'POSTED', v_off, d.id, v_recv)
    returning id into v_mid;
    insert into nm.movement_items (movement_id, product_id, qty)
    select v_mid, k2::bigint, (v_lines->>k2)::int from jsonb_object_keys(v_lines) k2;
    if v_lines <> '{}'::jsonb then
      perform nm.apply_lines(4, 3, v_lines);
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
                            note, saved_at, posted_at, status, was_offline, review_reason, bill_no, dispatch_state)
  values (v_rid, v_type, v_from, v_to, s.user_id, s.full_name, v_note, v_saved,
          case when jsonb_array_length(v_short) = 0 then now() end,
          case when jsonb_array_length(v_short) = 0 then 'POSTED' else 'REVIEW' end,
          v_off,
          case when jsonb_array_length(v_short) > 0 then
            (select string_agg(format('%s: needed %s, only %s available when synced',
                     x->>'name_en', x->>'requested', x->>'available'), '; ')
               from jsonb_array_elements(v_short) x) end,
          case when v_type = 'DISPATCH' then v_bill end,
          case when v_type = 'DISPATCH' then 'IN_TRANSIT' end)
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

-- ---------------------------------------------------------------- look up a delivery note by its barcode
create or replace function public.lookup_dispatch(p jsonb) returns jsonb
language plpgsql stable security definer set search_path = nm, public as $$
declare s nm.staff := nm.me(); v_id bigint;
begin
  if s.role = 'PENDING' then raise exception 'FORBIDDEN: Waiting for the Admin to give you a role'; end if;
  select id into v_id from nm.movements
   where type = 'DISPATCH' and bill_no = upper(trim(coalesce(p->>'bill_no', '')));
  if v_id is null then
    raise exception 'NOT_FOUND: No delivery note %', upper(trim(coalesce(p->>'bill_no', '')));
  end if;
  return nm.movement_json(v_id);
end $$;

-- ---------------------------------------------------------------- Admin: settle a delivery note received short
-- p: {movement_id (the DISPATCH), action: "RETURN" | "WRITE_OFF", note}
create or replace function public.resolve_difference(p jsonb) returns jsonb
language plpgsql security definer set search_path = nm, public as $$
declare
  s nm.staff := nm.need_role(array['ADMIN']);
  d nm.movements;
  v_lines jsonb;
  v_short jsonb;
  v_to int;
  v_mid bigint;
  v_action text := upper(coalesce(p->>'action', ''));
begin
  select * into d from nm.movements where id = (p->>'movement_id')::bigint and type = 'DISPATCH' for update;
  if d.id is null then raise exception 'NOT_FOUND: Delivery note not found'; end if;
  if d.dispatch_state is distinct from 'DIFFERENCE' then
    raise exception 'CONFLICT: This delivery note has no open difference';
  end if;
  v_to := case v_action when 'RETURN' then 1 when 'WRITE_OFF' then 5 end;
  if v_to is null then raise exception 'BAD_REQUEST: action must be RETURN or WRITE_OFF'; end if;
  select coalesce(jsonb_object_agg(di.product_id::text, di.qty - coalesce(ri.qty, 0)), '{}'::jsonb) into v_lines
    from nm.movement_items di
    left join nm.movements r on r.dispatch_id = d.id and r.type = 'RECEIPT'
    left join nm.movement_items ri on ri.movement_id = r.id and ri.product_id = di.product_id
   where di.movement_id = d.id and di.qty - coalesce(ri.qty, 0) > 0;
  if v_lines <> '{}'::jsonb then
    v_short := nm.lock_and_check(4, v_to, v_lines);
    if jsonb_array_length(v_short) > 0 then
      raise exception 'CONFLICT: In-transit stock is lower than expected. Please check the report.';
    end if;
    insert into nm.movements (request_id, type, from_location_id, to_location_id, user_id, staff_name, note,
                              saved_at, posted_at, status, dispatch_id)
    values (gen_random_uuid(), 'ADJUST', 4, v_to, s.user_id, s.full_name,
            left(format('%s for delivery note %s. %s',
                        case v_action when 'RETURN' then 'Returned to Production Store' else 'Written off' end,
                        d.bill_no, coalesce(p->>'note', '')), 500),
            now(), now(), 'POSTED', d.id)
    returning id into v_mid;
    insert into nm.movement_items (movement_id, product_id, qty)
    select v_mid, k::bigint, (v_lines->>k)::int from jsonb_object_keys(v_lines) k;
    perform nm.apply_lines(4, v_to, v_lines);
  end if;
  update nm.movements set dispatch_state = 'CLOSED', resolved_by_name = s.full_name, resolved_at = now(),
         resolve_note = left(coalesce(p->>'note', ''), 500)
   where id = d.id;
  return jsonb_build_object('status', 'CLOSED', 'movement', nm.movement_json(d.id), 'balances', nm.balances());
end $$;

-- ---------------------------------------------------------------- Admin report (adds direct-to-Shop figures)
create or replace function public.report(p jsonb default '{}'::jsonb) returns jsonb
language plpgsql stable security definer set search_path = nm, public as $$
declare
  s      nm.staff := nm.need_role(array['ADMIN']);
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

-- ---------------------------------------------------------------- Admin: staff roles (adds CASHIER)
create or replace function public.admin_update_staff(p jsonb) returns jsonb
language plpgsql security definer set search_path = nm, public as $$
declare s nm.staff := nm.need_role(array['ADMIN']); v_uid uuid := (p->>'user_id')::uuid; t nm.staff;
begin
  select * into t from nm.staff where user_id = v_uid for update;
  if t.user_id is null then raise exception 'NOT_FOUND: Staff member not found'; end if;
  if p ? 'role' then
    if upper(p->>'role') not in ('PENDING','STOREKEEPER','MANAGER','CASHIER','ADMIN') then
      raise exception 'BAD_REQUEST: Unknown role';
    end if;
    if v_uid = s.user_id and upper(p->>'role') <> 'ADMIN' then
      raise exception 'BAD_REQUEST: You cannot remove your own Admin role';
    end if;
    update nm.staff set role = upper(p->>'role') where user_id = v_uid;
  end if;
  if p ? 'full_name' and trim(p->>'full_name') <> '' then
    update nm.staff set full_name = left(trim(p->>'full_name'), 80) where user_id = v_uid;
  end if;
  if p ? 'active' then
    if v_uid = s.user_id and not (p->>'active')::boolean then
      raise exception 'BAD_REQUEST: You cannot switch off your own account';
    end if;
    update nm.staff set active = (p->>'active')::boolean where user_id = v_uid;
  end if;
  return public.admin_list_staff('{}'::jsonb);
end $$;

do $$
declare f text;
begin
  foreach f in array array['lookup_dispatch(jsonb)', 'resolve_difference(jsonb)', 'post_movement(jsonb)',
                           'report(jsonb)', 'app_bootstrap(jsonb)', 'admin_update_staff(jsonb)'] loop
    execute format('revoke all on function public.%s from public', f);
    execute format('revoke all on function public.%s from anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;
revoke all on all functions in schema nm from public;

select 'Update 3 installed: direct to Shop with delivery note' as result;
