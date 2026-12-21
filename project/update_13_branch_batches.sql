-- =====================================================================
-- New Monis Stock - UPDATE 13 (v2.14.0): batch number on branch bills
--   * "Send to branch": for each item the Storekeeper / Admin can choose one of the
--     Production Store batches (batch no, MFD, EXP). Optional per item.
--   * The batch is saved with the bill and printed on it; branch delivery bills print item tokens
--     (quantity split by "per token", with batch, dates and quantity) under the bill.
-- Safe to run again.
-- =====================================================================

-- p_batches: [{product_id, batch_no, mfd, exp}] - zero or one for each item on the bill
create or replace function nm.parse_batches_some(p_batches jsonb, p_lines jsonb) returns jsonb
language plpgsql stable security definer set search_path = nm, public as $$
declare e jsonb; out jsonb := '[]'::jsonb; seen jsonb := '{}'::jsonb; v_pid text; v_bn text; v_m date; v_x date; v_r int; nm_en text;
begin
  for e in select * from jsonb_array_elements(p_batches) loop
    v_pid := e->>'product_id';
    if v_pid is null or not (p_lines ? v_pid) then raise exception 'BAD_REQUEST: Batch details for an item that is not on the bill'; end if;
    if seen ? v_pid then raise exception 'BAD_REQUEST: Only one batch per item on a bill'; end if;
    seen := seen || jsonb_build_object(v_pid, true);
    select name_en into nm_en from nm.products where id = v_pid::bigint;
    v_bn := upper(left(trim(coalesce(e->>'batch_no', '')), 40));
    if v_bn = '' then continue; end if;   -- no batch chosen for this item
    begin v_m := (e->>'mfd')::date; v_x := (e->>'exp')::date;
    exception when others then raise exception 'BAD_REQUEST: Dates for % are not valid', nm_en; end;
    if v_m is null or v_x is null then raise exception 'BAD_REQUEST: Manufacture and expiry dates are needed for the batch of %', nm_en; end if;
    if v_x < v_m then raise exception 'BAD_REQUEST: Expiry date for % is before the manufacture date', nm_en; end if;
    v_r := null;   -- optional: how many on one token (tray / pack)
    if coalesce(e->>'rack_size', '') ~ '^\s*\d{1,6}\s*$' and (e->>'rack_size')::int >= 1 then v_r := (e->>'rack_size')::int; end if;
    out := out || jsonb_build_array(jsonb_build_object('product_id', v_pid, 'batch_no', v_bn, 'mfd', v_m, 'exp', v_x, 'rack_size', v_r));
  end loop;
  if jsonb_array_length(out) = 0 then return null; end if;
  return out;
end $$;
revoke all on function nm.parse_batches_some(jsonb, jsonb) from public, anon, authenticated;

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
  -- an entry saved on a phone before the Admin's master reset is not counted
  if exists (select 1 from nm.resets where at > v_saved) then
    raise exception 'CONFLICT: This entry was saved before the Admin''s master reset, so it was not counted';
  end if;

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
  elsif v_type = 'DISPATCH' and jsonb_typeof(p->'batches') = 'array' and jsonb_array_length(p->'batches') > 0 then
    -- branch bill: batch chosen for some or all items (optional)
    v_bat := nm.parse_batches_some(p->'batches', v_lines);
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

do $$
begin
  revoke all on function public.post_movement(jsonb) from public;
  revoke all on function public.post_movement(jsonb) from anon;
  grant execute on function public.post_movement(jsonb) to authenticated;
end $$;
