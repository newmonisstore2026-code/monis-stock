-- =====================================================================
-- New Monis Stock - UPDATE 9: transfers between branches and returns to the Main Shop
--   * Staff can be linked to one place (e.g. the Welipenna Manager); they send / receive only there
--   * Branch Manager: branch -> other branch transfer bill (TR...), branch -> Main Shop return bill (RT...)
--     with a reason per item (Unsold / Expired / Damaged); the receiving place scans to confirm
--   * Returned Expired / Damaged items go to "Returns" until the Admin writes them off
-- Safe to run again. Does not delete data.
-- =====================================================================
insert into nm.locations (id, code, name_en, name_si, sort_order, kind)
values (6, 'RETURNS', 'Returns (expired / damaged)', 'ආපසු (කල් ඉකුත් / හානි)', 6, 'SYSTEM')
on conflict (id) do nothing;
alter table nm.staff add column if not exists location_id int references nm.locations(id);
create table if not exists nm.movement_reasons (
  movement_id bigint not null references nm.movements(id) on delete cascade,
  product_id  bigint not null references nm.products(id),
  reason      text   not null check (reason in ('UNSOLD','EXPIRED','DAMAGED')),
  primary key (movement_id, product_id)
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
    'kind', case when m.type = 'DISPATCH' then left(m.bill_no, 2) end,
    'dest', coalesce(ld.code, case when m.type = 'DISPATCH' then 'SHOP' when m.type = 'TRANSFER' and m.bill_no is not null then lt.code end),
    'dest_name', coalesce(ld.name_en, case when m.type = 'DISPATCH' then 'Main Shop' when m.type = 'TRANSFER' and m.bill_no is not null then lt.name_en end),
    'dest_name_si', coalesce(ld.name_si, case when m.type = 'DISPATCH' then 'ප්‍රධාන සාප්පුව' when m.type = 'TRANSFER' and m.bill_no is not null then lt.name_si end),
    'from_name', coalesce(lf.name_en, 'Bakery'), 'from_name_si', coalesce(lf.name_si, 'බේකරිය'),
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
                         'name_si', p.name_si, 'sent', di.qty, 'qty', coalesce(ri.qty, 0), 'reason', mr.reason) order by p.sort_order, p.id)
        from nm.movement_items di join nm.products p on p.id = di.product_id
        left join nm.movement_items ri on ri.movement_id = m.id and ri.product_id = di.product_id
        left join nm.movement_reasons mr on mr.movement_id = di.movement_id and mr.product_id = di.product_id
        where di.movement_id = m.dispatch_id), '[]'::jsonb)
      else coalesce((
        select jsonb_agg(jsonb_build_object('product_id', p.id, 'barcode', p.barcode,
                         'name_en', p.name_en, 'name_si', p.name_si, 'qty', mi.qty,
                         'batch_no', mb.batch_no, 'mfd', mb.mfd, 'exp', mb.exp, 'rack_size', mb.rack_size, 'reason', mr.reason) order by p.sort_order, p.id)
        from nm.movement_items mi join nm.products p on p.id = mi.product_id
        left join nm.movement_batches mb on mb.movement_id = mi.movement_id and mb.product_id = mi.product_id
        left join nm.movement_reasons mr on mr.movement_id = mi.movement_id and mr.product_id = mi.product_id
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
                             'full_name', s.full_name, 'role', s.role,
                             'location', (select code from nm.locations where id = s.location_id)),
    'server_time_lk', nm.lk(now()), 'timezone', 'Asia/Colombo');
  if s.role = 'PENDING' then
    return res;
  end if;
  return res || jsonb_build_object(
    'locations', (select jsonb_agg(to_jsonb(l) order by l.sort_order) from nm.locations l),
    'products',  (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'barcode', barcode,
                     'name_en', name_en, 'name_si', name_si, 'sort_order', sort_order, 'active', active, 'rack_size', rack_size)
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
    'prod_batches', case when s.role in ('ADMIN','STOREKEEPER') then coalesce((
        select jsonb_agg(jsonb_build_object('product_id', x.product_id, 'batch_no', x.batch_no, 'mfd', x.mfd, 'exp', x.exp, 'qty', x.qty)
                         order by x.last_saved desc)
        from (select mb.product_id, mb.batch_no, mb.mfd, mb.exp, sum(mi.qty) qty, max(m.saved_at) last_saved
                from nm.movement_batches mb
                join nm.movements m on m.id = mb.movement_id and m.type = 'PRODUCTION' and m.status = 'POSTED'
                join nm.movement_items mi on mi.movement_id = mb.movement_id and mi.product_id = mb.product_id
               where m.saved_at > now() - interval '45 days'
               group by mb.product_id, mb.batch_no, mb.mfd, mb.exp
               order by max(m.saved_at) desc limit 300) x), '[]'::jsonb) else '[]'::jsonb end,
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
  v_src   text := upper(trim(coalesce(nullif(p->>'source', ''), 'PRODUCTION')));
  v_bat   jsonb;
  v_rsn   jsonb := '{}'::jsonb;
  v_good  jsonb;
  v_bad   jsonb;
  e       jsonb;
  srcl    nm.locations;
begin
  if v_type = 'PRODUCTION' then
    perform nm.need_role(array['STOREKEEPER']); v_from := null; v_to := 1;
  elsif v_type = 'TRANSFER' then
    perform nm.need_role(array['STOREKEEPER']); v_from := 1; v_to := 2;
    if v_bill <> '' and v_bill !~ '^MS[0-9A-Z-]{4,30}$' then raise exception 'BAD_REQUEST: Bill number is not valid'; end if;
  elsif v_type = 'COLLECTION' then
    perform nm.need_role(array['MANAGER']); v_from := 2; v_to := 3;
    if v_note = '' then raise exception 'BAD_REQUEST: A collection note is required'; end if;
  elsif v_type = 'DISPATCH' then
    v_to := 4;
    v_from := case v_src when 'PRODUCTION' then 1 when 'MINI' then 2 when 'SHOP' then 3 end;
    if v_from is null then
      select * into srcl from nm.locations where code = v_src and kind = 'BRANCH';
      if srcl.id is null then raise exception 'BAD_REQUEST: Unknown place to send from: %', v_src; end if;
      if not srcl.active then raise exception 'BAD_REQUEST: Branch % is switched off', srcl.name_en; end if;
      v_from := srcl.id;
    end if;
    -- staff linked to one place can only send from that place
    if s.role <> 'ADMIN' and s.location_id is not null and s.location_id <> v_from then
      raise exception 'FORBIDDEN: You can only send from %', (select name_en from nm.locations where id = s.location_id);
    end if;
    if srcl.id is not null then
      -- branch -> Main Shop (return, RT...) or branch -> other branch (transfer, TR...): that branch's Manager
      perform nm.need_role(array['MANAGER']);
      if v_dcode = 'SHOP' then
        if v_bill !~ '^RT[0-9A-Z-]{4,30}$' then raise exception 'BAD_REQUEST: Bill number is missing'; end if;
        if v_drv = '' then raise exception 'BAD_REQUEST: Write the driver''s name'; end if;
        if jsonb_typeof(p->'reasons') is distinct from 'array' then raise exception 'BAD_REQUEST: Choose a reason for every item'; end if;
        for e in select * from jsonb_array_elements(p->'reasons') loop
          if upper(coalesce(e->>'reason', '')) not in ('UNSOLD','EXPIRED','DAMAGED') then
            raise exception 'BAD_REQUEST: Reason must be Unsold, Expired or Damaged'; end if;
          v_rsn := v_rsn || jsonb_build_object(e->>'product_id', upper(e->>'reason'));
        end loop;
      else
        select * into br from nm.locations where code = v_dcode and kind = 'BRANCH';
        if br.id is null then raise exception 'BAD_REQUEST: Unknown branch %', v_dcode; end if;
        if not br.active then raise exception 'BAD_REQUEST: Branch % is switched off', br.name_en; end if;
        if br.id = v_from then raise exception 'BAD_REQUEST: Choose a different branch to send to'; end if;
        if v_bill !~ '^TR[0-9A-Z-]{4,30}$' then raise exception 'BAD_REQUEST: Bill number is missing'; end if;
        if v_drv = '' then raise exception 'BAD_REQUEST: Write the driver''s name'; end if;
        v_dest := br.id;
      end if;
    elsif v_dcode = 'SHOP' then
      if v_from <> 1 then raise exception 'BAD_REQUEST: Only the Production Store sends delivery notes to the Main Shop'; end if;
      perform nm.need_role(array['STOREKEEPER','MANAGER']);
    else
      -- Production Store or Mini Store -> branch: Storekeeper.  Shop -> branch: Manager.
      if v_from = 3 then perform nm.need_role(array['MANAGER']); else perform nm.need_role(array['STOREKEEPER']); end if;
      select * into br from nm.locations where code = v_dcode and kind = 'BRANCH';
      if br.id is null then raise exception 'BAD_REQUEST: Unknown branch %', v_dcode; end if;
      if not br.active then raise exception 'BAD_REQUEST: Branch % is switched off', br.name_en; end if;
      if v_drv = '' then raise exception 'BAD_REQUEST: Write the driver''s name'; end if;
      v_dest := br.id;
    end if;
    if v_bill !~ '^(DN|BR|TR|RT)[0-9A-Z-]{4,30}$' then raise exception 'BAD_REQUEST: Bill number is missing'; end if;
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
    if s.role <> 'ADMIN' and s.location_id is not null and s.location_id <> coalesce(d.destination_location_id, 3) then
      raise exception 'FORBIDDEN: This bill is for %', (select name_en from nm.locations where id = coalesce(d.destination_location_id, 3));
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
    -- returned items marked Expired / Damaged go to "Returns" for the Admin to write off; the rest to the receiving place
    select coalesce(jsonb_object_agg(k4, v_lines->k4) filter (where mr.reason is null or mr.reason = 'UNSOLD'), '{}'::jsonb),
           coalesce(jsonb_object_agg(k4, v_lines->k4) filter (where mr.reason in ('EXPIRED','DAMAGED')), '{}'::jsonb)
      into v_good, v_bad
      from jsonb_object_keys(v_lines) k4
      left join nm.movement_reasons mr on mr.movement_id = d.id and mr.product_id = k4::bigint;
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
    if v_good <> '{}'::jsonb then
      perform nm.apply_lines(4, coalesce(d.destination_location_id, 3), v_good);
    end if;
    if v_bad <> '{}'::jsonb then
      perform nm.lock_and_check(4, 6, v_bad);   -- makes sure the Returns stock rows exist
      perform nm.apply_lines(4, 6, v_bad);
    end if;
    update nm.movements set dispatch_state = case when v_diff then 'DIFFERENCE' else 'RECEIVED' end where id = d.id;
    return jsonb_build_object('duplicate', false, 'status', 'POSTED', 'difference', v_diff,
                              'movement', nm.movement_json(v_mid));
  end if;

  -- ------------------------------------------------ all other movements
  v_lines := nm.parse_lines(p->'items');
  -- Production Store -> Mini Store bill: batch no, MFD, EXP and rack size for every item (for the rack tokens)
  if v_type = 'TRANSFER' and v_bill <> '' then
    v_bat := nm.parse_batches(p->'batches', v_lines, true);
  elsif v_type = 'PRODUCTION' and jsonb_typeof(p->'batches') = 'array' then
    -- daily production: batch no, MFD and EXP for every item (no rack size)
    v_bat := nm.parse_batches(p->'batches', v_lines, false);
  end if;
  if v_type in ('DISPATCH','TRANSFER') and v_bill <> '' and exists (select 1 from nm.movements where bill_no = v_bill) then
    raise exception 'CONFLICT: Bill number % is already used', v_bill;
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
          case when v_type = 'DISPATCH' then v_bill when v_type = 'TRANSFER' then nullif(v_bill, '') end,
          case when v_type = 'DISPATCH' then 'IN_TRANSIT' end,
          case when v_type = 'DISPATCH' then v_dest end,
          case when v_type = 'DISPATCH' then nullif(v_drv, '') end,
          case when v_type = 'DISPATCH' then nullif(v_veh, '') end,
          case when v_type = 'DISPATCH' then nullif(v_pre, '') end)
  returning id into v_mid;

  insert into nm.movement_items (movement_id, product_id, qty)
  select v_mid, k3::bigint, (v_lines->>k3)::int from jsonb_object_keys(v_lines) k3;
  if v_rsn <> '{}'::jsonb then
    if exists (select 1 from jsonb_object_keys(v_lines) k5 where not v_rsn ? k5) then
      raise exception 'BAD_REQUEST: Choose a reason for every item';
    end if;
    insert into nm.movement_reasons (movement_id, product_id, reason)
    select v_mid, k6::bigint, v_rsn->>k6 from jsonb_object_keys(v_lines) k6;
  end if;
  if v_bat is not null then
    insert into nm.movement_batches (movement_id, product_id, batch_no, mfd, exp, rack_size)
    select v_mid, (b->>'product_id')::bigint, b->>'batch_no', (b->>'mfd')::date, (b->>'exp')::date, (b->>'rack_size')::int
      from jsonb_array_elements(v_bat) b;
    -- remember the rack size for next time
    update nm.products pr set rack_size = (b->>'rack_size')::int
      from jsonb_array_elements(v_bat) b where pr.id = (b->>'product_id')::bigint and (b->>'rack_size') is not null;
  end if;

  if jsonb_array_length(v_short) = 0 then
    perform nm.apply_lines(v_from, v_to, v_lines);
    return jsonb_build_object('duplicate', false, 'status', 'POSTED', 'movement', nm.movement_json(v_mid));
  end if;
  return jsonb_build_object('duplicate', false, 'status', 'REVIEW', 'shortages', v_short,
                            'movement', nm.movement_json(v_mid));
end $$;

create or replace function public.admin_list_staff(p jsonb default '{}'::jsonb) returns jsonb
language plpgsql stable security definer set search_path = nm, public as $$
declare s nm.staff := nm.need_role(array['ADMIN']);
begin
  return coalesce((select jsonb_agg(jsonb_build_object('user_id', user_id, 'username', username,
           'full_name', full_name, 'role', role, 'active', active, 'created_at_lk', nm.lk(created_at),
           'location', (select code from nm.locations l where l.id = nm.staff.location_id))
           order by (role = 'PENDING') desc, full_name) from nm.staff), '[]'::jsonb);
end $$;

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
  if p ? 'location' then
    if coalesce(p->>'location', '') = '' then
      update nm.staff set location_id = null where user_id = v_uid;
    else
      update nm.staff set location_id = (select id from nm.locations where code = upper(p->>'location') and kind in ('CORE','BRANCH'))
       where user_id = v_uid;
      if (select location_id from nm.staff where user_id = v_uid) is null then raise exception 'BAD_REQUEST: Unknown place'; end if;
    end if;
  end if;
  if p ? 'active' then
    if v_uid = s.user_id and not (p->>'active')::boolean then
      raise exception 'BAD_REQUEST: You cannot switch off your own account';
    end if;
    update nm.staff set active = (p->>'active')::boolean where user_id = v_uid;
  end if;
  return public.admin_list_staff('{}'::jsonb);
end $$;

-- Admin: write off returned items that were Expired / Damaged. p: {items: [{product_id, qty}], note}
create or replace function public.write_off_returns(p jsonb) returns jsonb
language plpgsql security definer set search_path = nm, public as $$
declare s nm.staff := nm.need_role(array['ADMIN']); v_lines jsonb; v_short jsonb; v_mid bigint;
begin
  v_lines := nm.parse_lines(p->'items');
  v_short := nm.lock_and_check(6, 5, v_lines);
  if jsonb_array_length(v_short) > 0 then raise exception 'CONFLICT: Returns stock is lower than that. Refresh and try again.'; end if;
  insert into nm.movements (request_id, type, from_location_id, to_location_id, user_id, staff_name, note, saved_at, posted_at, status)
  values (gen_random_uuid(), 'ADJUST', 6, 5, s.user_id, s.full_name,
          left('Returned expired / damaged written off. ' || coalesce(p->>'note', ''), 500), now(), now(), 'POSTED')
  returning id into v_mid;
  insert into nm.movement_items (movement_id, product_id, qty)
  select v_mid, k::bigint, (v_lines->>k)::int from jsonb_object_keys(v_lines) k;
  perform nm.apply_lines(6, 5, v_lines);
  return jsonb_build_object('status', 'POSTED', 'balances', nm.balances());
end $$;


do $$
declare f text;
begin
  foreach f in array array['post_movement(jsonb)', 'app_bootstrap(jsonb)', 'admin_list_staff(jsonb)', 'admin_update_staff(jsonb)', 'write_off_returns(jsonb)'] loop
    execute format('revoke all on function public.%s from public', f);
    execute format('revoke all on function public.%s from anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;
revoke all on all functions in schema nm from public;

select 'Update 9 installed: transfers and returns' as result;
