-- =====================================================================
-- New Monis Bakery & Restaurant (Pvt) Ltd
-- Production & Stock Transfer app - Supabase database setup (v2, PWA)
--
-- HOW TO RUN: Supabase dashboard -> SQL Editor -> New query -> paste this
-- whole file -> Run. Safe to run again (it will not delete data).
--
-- Design:
--  * All tables live in schema "nm", which the public API cannot reach.
--  * The app only calls the functions below (public.*). Each function checks
--    the signed-in user's role, so phones cannot change stock directly.
--  * post_movement() applies both sides of a transfer in ONE transaction,
--    locks the stock rows, blocks overdraw, and uses the device-made
--    request_id so a retried save is counted only once.
--  * Entries saved offline that no longer fit the available stock are
--    stored with status REVIEW (not applied) for the Admin to resolve.
-- =====================================================================

create extension if not exists pgcrypto with schema extensions;
create schema if not exists nm;
revoke all on schema nm from public;

-- ---------------------------------------------------------------- tables
create table if not exists nm.locations (
  id         int primary key,
  code       text not null unique,
  name_en    text not null,
  name_si    text not null,
  sort_order int  not null
);
insert into nm.locations values
  (1, 'PRODUCTION', 'Production Store (Main Store)', 'නිෂ්පාදන ගබඩාව (ප්‍රධාන ගබඩාව)', 1),
  (2, 'MINI',       'Mini Store',                    'කුඩා ගබඩාව',                        2),
  (3, 'SHOP',       'Shop',                          'සාප්පුව',                           3)
on conflict (id) do nothing;

create table if not exists nm.staff (
  user_id    uuid primary key references auth.users(id) on delete cascade,
  username   text not null unique,
  full_name  text not null,
  role       text not null default 'PENDING'
             check (role in ('PENDING','STOREKEEPER','MANAGER','ADMIN')),
  active     boolean not null default true,
  created_at timestamptz not null default now()
);

create table if not exists nm.products (
  id         bigint generated always as identity primary key,
  barcode    text not null unique,          -- one reusable barcode per product
  name_en    text not null,
  name_si    text not null,
  sort_order int  not null default 0,
  active     boolean not null default true,
  created_at timestamptz not null default now()
);
insert into nm.products (barcode, name_en, name_si, sort_order) values
  ('NM1001', 'Boruwa',      'බොරුව',       1),
  ('NM1002', 'Rusk',        'රස්ක්',        2),
  ('NM1003', 'Layer Thara', 'ලේයර් තාරා',  3)
on conflict (barcode) do nothing;

create table if not exists nm.stock (
  location_id int    not null references nm.locations(id),
  product_id  bigint not null references nm.products(id),
  qty         int    not null default 0 check (qty >= 0),   -- can never go negative
  primary key (location_id, product_id)
);

create table if not exists nm.movements (
  id               bigint generated always as identity primary key,
  request_id       uuid not null unique,     -- made on the phone; blocks duplicate posting
  type             text not null check (type in ('PRODUCTION','TRANSFER','COLLECTION')),
  from_location_id int references nm.locations(id),     -- null = from the bakery
  to_location_id   int not null references nm.locations(id),
  user_id          uuid not null references nm.staff(user_id),
  staff_name       text not null,            -- name at the time of saving (audit record)
  note             text not null default '',
  saved_at         timestamptz not null,     -- when the staff member pressed Save on the phone
  received_at      timestamptz not null default now(),  -- when it reached the server
  posted_at        timestamptz,              -- when applied to stock (null while in review)
  status           text not null check (status in ('POSTED','REVIEW','CANCELLED')),
  was_offline      boolean not null default false,
  review_reason    text,
  resolved_by_name text,
  resolved_at      timestamptz,
  resolve_note     text
);
create index if not exists movements_saved_idx  on nm.movements (saved_at);
create index if not exists movements_status_idx on nm.movements (status);

create table if not exists nm.movement_items (
  movement_id bigint not null references nm.movements(id) on delete cascade,
  product_id  bigint not null references nm.products(id),
  qty         int    not null check (qty > 0),
  primary key (movement_id, product_id)
);

-- ---------------------------------------------------------------- new sign-ups
-- Staff create their own sign-in in the app. They start as PENDING until the
-- Admin gives them a role. The very first person to sign up becomes ADMIN.
create or replace function nm.on_auth_user_created() returns trigger
language plpgsql security definer set search_path = nm, public as $$
declare
  v_user text := lower(coalesce(new.raw_user_meta_data->>'username', split_part(new.email, '@', 1)));
  v_name text := coalesce(nullif(trim(new.raw_user_meta_data->>'full_name'), ''), v_user);
  v_role text := 'PENDING';
begin
  perform pg_advisory_xact_lock(424242);
  if not exists (select 1 from nm.staff where role = 'ADMIN') then
    v_role := 'ADMIN';
  end if;
  insert into nm.staff (user_id, username, full_name, role)
  values (new.id, v_user, v_name, v_role)
  on conflict do nothing;
  return new;
end $$;

drop trigger if exists nm_on_auth_user_created on auth.users;
create trigger nm_on_auth_user_created after insert on auth.users
  for each row execute function nm.on_auth_user_created();

-- ---------------------------------------------------------------- helpers
create or replace function nm.me() returns nm.staff
language plpgsql stable security definer set search_path = nm, public as $$
declare s nm.staff;
begin
  select * into s from nm.staff where user_id = auth.uid();
  if s.user_id is null then
    raise exception 'NOT_SIGNED_IN: Please sign in again';
  end if;
  if not s.active then
    raise exception 'INACTIVE: This account has been switched off. Please ask the Admin.';
  end if;
  return s;
end $$;

create or replace function nm.need_role(roles text[]) returns nm.staff
language plpgsql stable security definer set search_path = nm, public as $$
declare s nm.staff := nm.me();
begin
  if not (s.role = any(roles)) then
    raise exception 'FORBIDDEN: Your role (%) cannot do this', s.role;
  end if;
  return s;
end $$;

create or replace function nm.lk(ts timestamptz) returns text
language sql immutable as $$
  select to_char(ts at time zone 'Asia/Colombo', 'YYYY-MM-DD HH24:MI:SS')
$$;

create or replace function nm.today_lk() returns date
language sql stable as $$ select (now() at time zone 'Asia/Colombo')::date $$;

create or replace function nm.balances() returns jsonb
language sql stable security definer set search_path = nm, public as $$
  select coalesce(jsonb_object_agg(p.id::text, b.bal), '{}'::jsonb)
  from nm.products p
  cross join lateral (
    select jsonb_object_agg(l.code, coalesce(s.qty, 0)) bal
    from nm.locations l
    left join nm.stock s on s.location_id = l.id and s.product_id = p.id
  ) b
$$;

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
    'items', coalesce((
      select jsonb_agg(jsonb_build_object('product_id', p.id, 'barcode', p.barcode,
                       'name_en', p.name_en, 'name_si', p.name_si, 'qty', mi.qty)
                       order by p.sort_order, p.id)
      from nm.movement_items mi join nm.products p on p.id = mi.product_id
      where mi.movement_id = m.id), '[]'::jsonb))
  from nm.movements m
  join nm.staff st on st.user_id = m.user_id
  left join nm.locations lf on lf.id = m.from_location_id
  join nm.locations lt on lt.id = m.to_location_id
  where m.id = p_id
$$;

-- Lock the stock rows for a set of products at the given locations (always
-- in the same order, so two phones can never deadlock), and return what is
-- short at the source location.
create or replace function nm.lock_and_check(p_from int, p_to int, p_lines jsonb) returns jsonb
language plpgsql security definer set search_path = nm, public as $$
declare r record; short jsonb := '[]'::jsonb; v_need int;
begin
  insert into nm.stock (location_id, product_id)
  select loc, k::bigint
  from jsonb_object_keys(p_lines) k
  cross join unnest(array_remove(array[p_from, p_to], null)) loc
  on conflict do nothing;

  perform 1 from nm.stock
   where product_id in (select k::bigint from jsonb_object_keys(p_lines) k)
     and location_id in (p_from, p_to)
   order by location_id, product_id
   for update;

  if p_from is not null then
    for r in select s.product_id, s.qty, p.name_en, p.name_si
               from nm.stock s join nm.products p on p.id = s.product_id
              where s.location_id = p_from
                and s.product_id in (select k::bigint from jsonb_object_keys(p_lines) k)
              order by p.sort_order, p.id
    loop
      v_need := (p_lines->>r.product_id::text)::int;
      if v_need > r.qty then
        short := short || jsonb_build_object('product_id', r.product_id, 'name_en', r.name_en,
                   'name_si', r.name_si, 'requested', v_need, 'available', r.qty);
      end if;
    end loop;
  end if;
  return short;
end $$;

create or replace function nm.apply_lines(p_from int, p_to int, p_lines jsonb) returns void
language plpgsql security definer set search_path = nm, public as $$
declare k text;
begin
  for k in select jsonb_object_keys(p_lines) loop
    if p_from is not null then
      update nm.stock set qty = qty - (p_lines->>k)::int
       where location_id = p_from and product_id = k::bigint;
    end if;
    update nm.stock set qty = qty + (p_lines->>k)::int
     where location_id = p_to and product_id = k::bigint;
  end loop;
end $$;

-- Turn [{product_id|barcode, qty}, ...] into {"<product_id>": total_qty}
-- (two scans of the same product are added together).
create or replace function nm.parse_lines(p_items jsonb, p_allow_zero boolean default false) returns jsonb
language plpgsql stable security definer set search_path = nm, public as $$
declare e jsonb; pr nm.products; q int; lines jsonb := '{}'::jsonb;
begin
  if jsonb_typeof(p_items) is distinct from 'array' or jsonb_array_length(p_items) = 0 then
    raise exception 'BAD_REQUEST: Scan at least one product';
  end if;
  if jsonb_array_length(p_items) > 200 then
    raise exception 'BAD_REQUEST: Too many lines';
  end if;
  for e in select * from jsonb_array_elements(p_items) loop
    pr := null;
    if e ? 'product_id' and e->>'product_id' ~ '^\d+$' then
      select * into pr from nm.products where id = (e->>'product_id')::bigint;
    elsif e ? 'barcode' then
      select * into pr from nm.products where barcode = trim(e->>'barcode');
    end if;
    if pr.id is null then
      raise exception 'NOT_FOUND: Unknown product %', coalesce(e->>'barcode', e->>'product_id');
    end if;
    if not pr.active then
      raise exception 'BAD_REQUEST: % is switched off', pr.name_en;
    end if;
    if coalesce(e->>'qty', '') !~ '^\s*\d{1,6}\s*$' then
      raise exception 'BAD_REQUEST: Quantity for % must be a whole number', pr.name_en;
    end if;
    q := (e->>'qty')::int;
    if q > 100000 or (q < 1 and not p_allow_zero) then
      raise exception 'BAD_REQUEST: Quantity for % must be between 1 and 100000', pr.name_en;
    end if;
    if q > 0 then
      lines := jsonb_set(lines, array[pr.id::text], to_jsonb(coalesce((lines->>pr.id::text)::int, 0) + q));
    end if;
  end loop;
  return lines;
end $$;

-- ================================================================ API (RPC)
-- Every function takes one JSON argument "p".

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
                      where status = 'REVIEW' and (s.role = 'ADMIN' or user_id = s.user_id)));
end $$;

create or replace function public.post_movement(p jsonb) returns jsonb
language plpgsql security definer set search_path = nm, public as $$
declare
  s        nm.staff := nm.me();
  v_type   text := upper(coalesce(p->>'type', ''));
  v_rid    uuid;
  v_note   text := left(trim(coalesce(p->>'note', '')), 500);
  v_saved  timestamptz;
  v_off    boolean := coalesce((p->>'offline')::boolean, false);
  v_from   int;
  v_to     int;
  v_lines  jsonb;
  v_short  jsonb;
  v_mid    bigint;
  ex       nm.movements;
begin
  if v_type = 'PRODUCTION' then
    perform nm.need_role(array['STOREKEEPER']); v_from := null; v_to := 1;
  elsif v_type = 'TRANSFER' then
    perform nm.need_role(array['STOREKEEPER']); v_from := 1; v_to := 2;
  elsif v_type = 'COLLECTION' then
    perform nm.need_role(array['MANAGER']); v_from := 2; v_to := 3;
    if v_note = '' then raise exception 'BAD_REQUEST: A collection note is required'; end if;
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
  if v_saved > now() + interval '5 minutes' then v_saved := now(); end if;  -- phone clock ahead

  -- Same request arriving twice at the same moment: the second waits here.
  perform pg_advisory_xact_lock(hashtextextended(v_rid::text, 7));
  select * into ex from nm.movements where request_id = v_rid;
  if found then
    if ex.user_id <> s.user_id or ex.type <> v_type then
      raise exception 'CONFLICT: This entry ID was already used for a different save';
    end if;
    return jsonb_build_object('duplicate', true, 'status', ex.status, 'movement', nm.movement_json(ex.id));
  end if;

  v_lines := nm.parse_lines(p->'items');
  v_short := nm.lock_and_check(v_from, v_to, v_lines);

  if jsonb_array_length(v_short) > 0 and not v_off then
    -- Live save: nothing is stored, the phone shows what is available.
    return jsonb_build_object('duplicate', false, 'status', 'REJECTED', 'shortages', v_short);
  end if;

  insert into nm.movements (request_id, type, from_location_id, to_location_id, user_id, staff_name,
                            note, saved_at, posted_at, status, was_offline, review_reason)
  values (v_rid, v_type, v_from, v_to, s.user_id, s.full_name, v_note, v_saved,
          case when jsonb_array_length(v_short) = 0 then now() end,
          case when jsonb_array_length(v_short) = 0 then 'POSTED' else 'REVIEW' end,
          v_off,
          case when jsonb_array_length(v_short) > 0 then
            (select string_agg(format('%s: needed %s, only %s available when synced',
                     x->>'name_en', x->>'requested', x->>'available'), '; ')
               from jsonb_array_elements(v_short) x) end)
  returning id into v_mid;

  insert into nm.movement_items (movement_id, product_id, qty)
  select v_mid, k::bigint, (v_lines->>k)::int from jsonb_object_keys(v_lines) k;

  if jsonb_array_length(v_short) = 0 then
    perform nm.apply_lines(v_from, v_to, v_lines);
    return jsonb_build_object('duplicate', false, 'status', 'POSTED', 'movement', nm.movement_json(v_mid));
  end if;
  -- Offline entry that no longer fits: kept for review, NOT applied to stock.
  return jsonb_build_object('duplicate', false, 'status', 'REVIEW', 'shortages', v_short,
                            'movement', nm.movement_json(v_mid));
end $$;

-- Admin decides what to do with an entry flagged for review.
-- p: {movement_id, action: "POST"|"CANCEL", items?: [{product_id, qty}], note?}
create or replace function public.resolve_review(p jsonb) returns jsonb
language plpgsql security definer set search_path = nm, public as $$
declare s nm.staff := nm.need_role(array['ADMIN']); m nm.movements; v_lines jsonb; v_short jsonb;
        v_action text := upper(coalesce(p->>'action', ''));
begin
  select * into m from nm.movements where id = (p->>'movement_id')::bigint for update;
  if m.id is null then raise exception 'NOT_FOUND: Entry not found'; end if;
  if m.status <> 'REVIEW' then raise exception 'CONFLICT: This entry is already %', m.status; end if;

  if v_action = 'CANCEL' then
    update nm.movements set status = 'CANCELLED', resolved_by_name = s.full_name, resolved_at = now(),
           resolve_note = left(coalesce(p->>'note', ''), 500) where id = m.id;
  elsif v_action = 'POST' then
    if p ? 'items' then
      v_lines := nm.parse_lines(p->'items', true);
    else
      select jsonb_object_agg(product_id::text, qty) into v_lines from nm.movement_items where movement_id = m.id;
    end if;
    if v_lines = '{}'::jsonb then raise exception 'BAD_REQUEST: Nothing left to post - use Cancel'; end if;
    v_short := nm.lock_and_check(m.from_location_id, m.to_location_id, v_lines);
    if jsonb_array_length(v_short) > 0 then
      return jsonb_build_object('status', 'REJECTED', 'shortages', v_short);
    end if;
    delete from nm.movement_items where movement_id = m.id;
    insert into nm.movement_items (movement_id, product_id, qty)
    select m.id, k::bigint, (v_lines->>k)::int from jsonb_object_keys(v_lines) k;
    perform nm.apply_lines(m.from_location_id, m.to_location_id, v_lines);
    update nm.movements set status = 'POSTED', posted_at = now(), resolved_by_name = s.full_name,
           resolved_at = now(), resolve_note = left(coalesce(p->>'note', ''), 500) where id = m.id;
  else
    raise exception 'BAD_REQUEST: action must be POST or CANCEL';
  end if;
  return jsonb_build_object('status', (select status from nm.movements where id = m.id),
                            'movement', nm.movement_json(m.id), 'balances', nm.balances());
end $$;

-- Recent entries: Admin sees everyone's, staff see their own.
create or replace function public.recent_movements(p jsonb default '{}'::jsonb) returns jsonb
language plpgsql stable security definer set search_path = nm, public as $$
declare s nm.staff := nm.me(); v_lim int := least(coalesce((p->>'limit')::int, 30), 300);
begin
  if s.role = 'PENDING' then raise exception 'FORBIDDEN: Waiting for the Admin to give you a role'; end if;
  return coalesce((select jsonb_agg(nm.movement_json(id) order by saved_at desc, id desc)
                   from (select id, saved_at from nm.movements
                          where s.role = 'ADMIN' or user_id = s.user_id
                          order by saved_at desc, id desc limit v_lim) x), '[]'::jsonb);
end $$;

-- Admin report. p: {from: 'YYYY-MM-DD', to: 'YYYY-MM-DD'} in Sri Lanka dates.
-- Movements are dated by when they were saved on the phone (Asia/Colombo).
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
        'produced',    coalesce(t.produced, 0),
        'transferred', coalesce(t.transferred, 0),
        'collected',   coalesce(t.collected, 0),
        'balance_end', e.bal,
        'balance_now', (nm.balances())->(pr.id::text)) order by pr.sort_order, pr.id), '[]'::jsonb)
      from nm.products pr
      left join lateral (
        select sum(mi.qty) filter (where m.type = 'PRODUCTION') produced,
               sum(mi.qty) filter (where m.type = 'TRANSFER')   transferred,
               sum(mi.qty) filter (where m.type = 'COLLECTION') collected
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
                        from nm.movements where status = 'REVIEW'), '[]'::jsonb));
end $$;

-- ---------------------------------------------------------------- admin: staff
create or replace function public.admin_list_staff(p jsonb default '{}'::jsonb) returns jsonb
language plpgsql stable security definer set search_path = nm, public as $$
declare s nm.staff := nm.need_role(array['ADMIN']);
begin
  return coalesce((select jsonb_agg(jsonb_build_object('user_id', user_id, 'username', username,
           'full_name', full_name, 'role', role, 'active', active, 'created_at_lk', nm.lk(created_at))
           order by (role = 'PENDING') desc, full_name) from nm.staff), '[]'::jsonb);
end $$;

-- p: {user_id, role?, full_name?, active?}
create or replace function public.admin_update_staff(p jsonb) returns jsonb
language plpgsql security definer set search_path = nm, public as $$
declare s nm.staff := nm.need_role(array['ADMIN']); v_uid uuid := (p->>'user_id')::uuid; t nm.staff;
begin
  select * into t from nm.staff where user_id = v_uid for update;
  if t.user_id is null then raise exception 'NOT_FOUND: Staff member not found'; end if;
  if p ? 'role' then
    if upper(p->>'role') not in ('PENDING','STOREKEEPER','MANAGER','ADMIN') then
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

-- p: {user_id, password}  (Admin sets a new password for a staff member)
create or replace function public.admin_set_password(p jsonb) returns jsonb
language plpgsql security definer set search_path = nm, public, extensions as $$
declare s nm.staff := nm.need_role(array['ADMIN']); v_pw text := coalesce(p->>'password', '');
begin
  if length(v_pw) < 6 then raise exception 'BAD_REQUEST: Password must be at least 6 characters'; end if;
  if not exists (select 1 from nm.staff where user_id = (p->>'user_id')::uuid) then
    raise exception 'NOT_FOUND: Staff member not found';
  end if;
  update auth.users set encrypted_password = extensions.crypt(v_pw, extensions.gen_salt('bf')),
                        updated_at = now()
   where id = (p->>'user_id')::uuid;
  return jsonb_build_object('ok', true);
end $$;

-- ---------------------------------------------------------------- admin: products
-- p: {id?, barcode, name_en, name_si, active?, sort_order?}
create or replace function public.admin_save_product(p jsonb) returns jsonb
language plpgsql security definer set search_path = nm, public as $$
declare s nm.staff := nm.need_role(array['ADMIN']);
        v_bc text := trim(coalesce(p->>'barcode', ''));
        v_en text := trim(coalesce(p->>'name_en', ''));
        v_si text := trim(coalesce(p->>'name_si', ''));
        v_id bigint;
begin
  if v_bc !~ '^[\x20-\x7E]{3,40}$' then raise exception 'BAD_REQUEST: Barcode must be 3-40 plain characters'; end if;
  if v_en = '' or v_si = '' then raise exception 'BAD_REQUEST: English and Sinhala names are required'; end if;
  if exists (select 1 from nm.products where barcode = v_bc and id is distinct from nullif(p->>'id', '')::bigint) then
    raise exception 'CONFLICT: Barcode % is already used by another product', v_bc;
  end if;
  if nullif(p->>'id', '') is null then
    insert into nm.products (barcode, name_en, name_si, sort_order)
    values (v_bc, v_en, v_si, coalesce((p->>'sort_order')::int, (select coalesce(max(sort_order), 0) + 1 from nm.products)))
    returning id into v_id;
  else
    v_id := (p->>'id')::bigint;
    update nm.products set barcode = v_bc, name_en = v_en, name_si = v_si,
           active = coalesce((p->>'active')::boolean, active),
           sort_order = coalesce((p->>'sort_order')::int, sort_order)
     where id = v_id;
    if not found then raise exception 'NOT_FOUND: Product not found'; end if;
  end if;
  return public.app_bootstrap('{}'::jsonb);
end $$;

-- ---------------------------------------------------------------- items added by Storekeeper (update 2)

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


-- ---------------------------------------------------------------- permissions
-- Only signed-in users may call the API functions; nobody may touch nm.* tables directly.
do $$
declare f text;
begin
  foreach f in array array[
    'app_bootstrap(jsonb)', 'post_movement(jsonb)', 'resolve_review(jsonb)', 'recent_movements(jsonb)',
    'report(jsonb)', 'admin_list_staff(jsonb)', 'admin_update_staff(jsonb)', 'admin_set_password(jsonb)',
    'admin_save_product(jsonb)'] loop
    execute format('revoke all on function public.%s from public', f);
    execute format('revoke all on function public.%s from anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;
revoke all on all tables in schema nm from public;
revoke all on all functions in schema nm from public;

-- ================================================================ update 3: direct to Shop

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


-- ================================================================ update 5: branches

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

-- ================================================================ update 6: a bill for every send
-- =====================================================================
-- New Monis Stock - UPDATE 6: a bill with a barcode for every send
--   * Production Store -> Mini Store: bill MS... (barcode, print / PDF)
--   * Mini Store -> Branch (Storekeeper) and Shop -> Branch (Manager): branch bill BR...,
--     branch scans the barcode and confirms (same as Production Store -> Branch)
--   * Differences "returned" go back to the place the bill was sent from
--   * Bills dashboard also lists Mini Store bills
--   * Mini Store bill: batch no, MFD, EXP, rack size per item -> 2 x 2 in rack tokens
-- Safe to run again. Does not delete data.
-- =====================================================================

alter table nm.products add column if not exists rack_size int;
create table if not exists nm.movement_batches (
  movement_id bigint not null references nm.movements(id) on delete cascade,
  product_id  bigint not null references nm.products(id),
  batch_no    text   not null,
  mfd         date   not null,
  exp         date   not null,
  rack_size   int    not null check (rack_size between 1 and 100000),
  primary key (movement_id, product_id)
);
revoke all on all tables in schema nm from public;

-- p_batches: [{product_id, batch_no, mfd, exp, rack_size}] - exactly one for every item on the bill
create or replace function nm.parse_batches(p_batches jsonb, p_lines jsonb) returns jsonb
language plpgsql stable security definer set search_path = nm, public as $$
declare e jsonb; out jsonb := '[]'::jsonb; seen jsonb := '{}'::jsonb; v_pid text; v_bn text; v_m date; v_x date; v_r int; nm_en text;
begin
  if jsonb_typeof(p_batches) is distinct from 'array' then
    raise exception 'BAD_REQUEST: Batch number, dates and rack size are needed for every item';
  end if;
  for e in select * from jsonb_array_elements(p_batches) loop
    v_pid := e->>'product_id';
    if v_pid is null or not (p_lines ? v_pid) then raise exception 'BAD_REQUEST: Batch details for an item that is not on the bill'; end if;
    if seen ? v_pid then raise exception 'BAD_REQUEST: An item is on the bill twice'; end if;
    seen := seen || jsonb_build_object(v_pid, true);
    select name_en into nm_en from nm.products where id = v_pid::bigint;
    v_bn := upper(left(trim(coalesce(e->>'batch_no', '')), 40));
    if v_bn = '' then raise exception 'BAD_REQUEST: Write the batch number for %', nm_en; end if;
    begin v_m := (e->>'mfd')::date; v_x := (e->>'exp')::date;
    exception when others then raise exception 'BAD_REQUEST: Dates for % are not valid', nm_en; end;
    if v_m is null or v_x is null then raise exception 'BAD_REQUEST: Write the manufacture and expiry dates for %', nm_en; end if;
    if v_x < v_m then raise exception 'BAD_REQUEST: Expiry date for % is before the manufacture date', nm_en; end if;
    if coalesce(e->>'rack_size', '') !~ '^\s*\d{1,6}\s*$' or (e->>'rack_size')::int < 1 then
      raise exception 'BAD_REQUEST: Write how many % go on one rack', nm_en; end if;
    v_r := (e->>'rack_size')::int;
    out := out || jsonb_build_array(jsonb_build_object('product_id', v_pid, 'batch_no', v_bn, 'mfd', v_m, 'exp', v_x, 'rack_size', v_r));
  end loop;
  if (select count(*) from jsonb_object_keys(p_lines)) <> jsonb_array_length(out) then
    raise exception 'BAD_REQUEST: Batch number, dates and rack size are needed for every item';
  end if;
  return out;
end $$;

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
    'dest', coalesce(ld.code, case when m.type = 'DISPATCH' then 'SHOP' when m.type = 'TRANSFER' and m.bill_no is not null then lt.code end),
    'dest_name', coalesce(ld.name_en, case when m.type = 'DISPATCH' then 'Shop' when m.type = 'TRANSFER' and m.bill_no is not null then lt.name_en end),
    'dest_name_si', coalesce(ld.name_si, case when m.type = 'DISPATCH' then 'සාප්පුව' when m.type = 'TRANSFER' and m.bill_no is not null then lt.name_si end),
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
                         'name_si', p.name_si, 'sent', di.qty, 'qty', coalesce(ri.qty, 0)) order by p.sort_order, p.id)
        from nm.movement_items di join nm.products p on p.id = di.product_id
        left join nm.movement_items ri on ri.movement_id = m.id and ri.product_id = di.product_id
        where di.movement_id = m.dispatch_id), '[]'::jsonb)
      else coalesce((
        select jsonb_agg(jsonb_build_object('product_id', p.id, 'barcode', p.barcode,
                         'name_en', p.name_en, 'name_si', p.name_si, 'qty', mi.qty,
                         'batch_no', mb.batch_no, 'mfd', mb.mfd, 'exp', mb.exp, 'rack_size', mb.rack_size) order by p.sort_order, p.id)
        from nm.movement_items mi join nm.products p on p.id = mi.product_id
        left join nm.movement_batches mb on mb.movement_id = mi.movement_id and mb.product_id = mi.product_id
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
    if v_from is null then raise exception 'BAD_REQUEST: Unknown place to send from: %', v_src; end if;
    if v_dcode = 'SHOP' then
      if v_from <> 1 then raise exception 'BAD_REQUEST: Only the Production Store sends delivery notes to the Shop'; end if;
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
  -- Production Store -> Mini Store bill: batch no, MFD, EXP and rack size for every item (for the rack tokens)
  if v_type = 'TRANSFER' and v_bill <> '' then
    v_bat := nm.parse_batches(p->'batches', v_lines);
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
  if v_bat is not null then
    insert into nm.movement_batches (movement_id, product_id, batch_no, mfd, exp, rack_size)
    select v_mid, (b->>'product_id')::bigint, b->>'batch_no', (b->>'mfd')::date, (b->>'exp')::date, (b->>'rack_size')::int
      from jsonb_array_elements(v_bat) b;
    -- remember the rack size for next time
    update nm.products pr set rack_size = (b->>'rack_size')::int
      from jsonb_array_elements(v_bat) b where pr.id = (b->>'product_id')::bigint;
  end if;

  if jsonb_array_length(v_short) = 0 then
    perform nm.apply_lines(v_from, v_to, v_lines);
    return jsonb_build_object('duplicate', false, 'status', 'POSTED', 'movement', nm.movement_json(v_mid));
  end if;
  return jsonb_build_object('duplicate', false, 'status', 'REVIEW', 'shortages', v_short,
                            'movement', nm.movement_json(v_mid));
end $$;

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
  v_to := case v_action when 'RETURN' then coalesce(d.from_location_id, 1) when 'WRITE_OFF' then 5 end;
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
                        case v_action when 'RETURN' then 'Returned to ' || (select name_en from nm.locations where id = v_to) else 'Written off' end,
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
          where (m.type = 'DISPATCH' or (m.type = 'TRANSFER' and m.bill_no is not null))
            and m.saved_at >= (d_from::timestamp) at time zone 'Asia/Colombo'
            and m.saved_at <  ((d_to + 1)::timestamp) at time zone 'Asia/Colombo'
            and (v_dest = '' or coalesce(ld.code, case when m.type = 'TRANSFER' then 'MINI' else 'SHOP' end) = v_dest)
            and (v_state = '' or (v_state = 'REVIEW' and m.status = 'REVIEW')
                 or (v_state <> 'REVIEW' and m.dispatch_state = v_state and m.status <> 'REVIEW'))
          order by m.saved_at desc limit 500) x), '[]'::jsonb));
end $$;

do $$
declare f text;
begin
  foreach f in array array['post_movement(jsonb)', 'resolve_difference(jsonb)', 'list_bills(jsonb)', 'app_bootstrap(jsonb)'] loop
    execute format('revoke all on function public.%s from public', f);
    execute format('revoke all on function public.%s from anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;
revoke all on all functions in schema nm from public;

-- ================================================================ update 7: Admin can do every job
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

-- ================================================================ update 8: production batches
-- =====================================================================
-- New Monis Stock - UPDATE 8: daily production with batch numbers
--   * Production intake records batch no, MFD and EXP for every item (Storekeeper / Admin)
--   * Send to Mini Store suggests those production batches and fills in the dates
-- Safe to run again. Does not delete data.
-- =====================================================================
alter table nm.movement_batches alter column rack_size drop not null;
update nm.locations set name_en = 'Main Shop', name_si = 'ප්‍රධාන සාප්පුව' where code = 'SHOP' and name_en = 'Shop';
drop function if exists nm.parse_batches(jsonb, jsonb);

create or replace function nm.parse_batches(p_batches jsonb, p_lines jsonb, p_need_rack boolean) returns jsonb
language plpgsql stable security definer set search_path = nm, public as $$
declare e jsonb; out jsonb := '[]'::jsonb; seen jsonb := '{}'::jsonb; v_pid text; v_bn text; v_m date; v_x date; v_r int; nm_en text;
begin
  if jsonb_typeof(p_batches) is distinct from 'array' then
    raise exception 'BAD_REQUEST: Batch number and dates are needed for every item';
  end if;
  for e in select * from jsonb_array_elements(p_batches) loop
    v_pid := e->>'product_id';
    if v_pid is null or not (p_lines ? v_pid) then raise exception 'BAD_REQUEST: Batch details for an item that is not on the bill'; end if;
    if seen ? v_pid then raise exception 'BAD_REQUEST: An item is on the bill twice'; end if;
    seen := seen || jsonb_build_object(v_pid, true);
    select name_en into nm_en from nm.products where id = v_pid::bigint;
    v_bn := upper(left(trim(coalesce(e->>'batch_no', '')), 40));
    if v_bn = '' then raise exception 'BAD_REQUEST: Write the batch number for %', nm_en; end if;
    begin v_m := (e->>'mfd')::date; v_x := (e->>'exp')::date;
    exception when others then raise exception 'BAD_REQUEST: Dates for % are not valid', nm_en; end;
    if v_m is null or v_x is null then raise exception 'BAD_REQUEST: Write the manufacture and expiry dates for %', nm_en; end if;
    if v_x < v_m then raise exception 'BAD_REQUEST: Expiry date for % is before the manufacture date', nm_en; end if;
    v_r := null;
    if p_need_rack then
      if coalesce(e->>'rack_size', '') !~ '^\s*\d{1,6}\s*$' or (e->>'rack_size')::int < 1 then
        raise exception 'BAD_REQUEST: Write how many % go on one rack', nm_en; end if;
      v_r := (e->>'rack_size')::int;
    end if;
    out := out || jsonb_build_array(jsonb_build_object('product_id', v_pid, 'batch_no', v_bn, 'mfd', v_m, 'exp', v_x, 'rack_size', v_r));
  end loop;
  if (select count(*) from jsonb_object_keys(p_lines)) <> jsonb_array_length(out) then
    raise exception 'BAD_REQUEST: Batch number, dates and rack size are needed for every item';
  end if;
  return out;
end $$;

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
    if v_from is null then raise exception 'BAD_REQUEST: Unknown place to send from: %', v_src; end if;
    if v_dcode = 'SHOP' then
      if v_from <> 1 then raise exception 'BAD_REQUEST: Only the Production Store sends delivery notes to the Shop'; end if;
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
declare f text;
begin
  foreach f in array array['post_movement(jsonb)', 'app_bootstrap(jsonb)'] loop
    execute format('revoke all on function public.%s from public', f);
    execute format('revoke all on function public.%s from anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;
revoke all on all functions in schema nm from public;

-- ================================================================ update 9: transfers and returns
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

-- ================================================================ update 10: master reset
-- =====================================================================
-- New Monis Stock - UPDATE 10: Admin master reset (for trial data)
--   * Admin types RESET: all stock entries, bills and balances are cleared
--   * Items, places, staff, presets and rack sizes are kept; every reset is logged (who, when, how much)
--   * Entries saved on a phone before the reset are not counted when they sync later
-- Safe to run again. Running this script does not delete anything by itself.
-- =====================================================================
create table if not exists nm.resets (
  id                bigint generated always as identity primary key,
  at                timestamptz not null default now(),
  by_user_id        uuid,
  by_name           text,
  movements_removed int,
  pieces_removed    bigint
);
revoke all on all tables in schema nm from public;

create or replace function public.app_bootstrap(p jsonb default '{}'::jsonb) returns jsonb
language plpgsql security definer set search_path = nm, public as $$
declare s nm.staff := nm.me(); res jsonb;
begin
  res := jsonb_build_object(
    'me', jsonb_build_object('user_id', s.user_id, 'username', s.username,
                             'full_name', s.full_name, 'role', s.role,
                             'location', (select code from nm.locations where id = s.location_id)),
    'server_time_lk', nm.lk(now()), 'timezone', 'Asia/Colombo',
    'reset_at', (select max(at) from nm.resets));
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

-- Admin: master reset of trial data. p: {confirm: "RESET"}
-- Clears every stock entry, bill and balance. Keeps items, places, staff, presets and rack sizes.
create or replace function public.admin_master_reset(p jsonb) returns jsonb
language plpgsql security definer set search_path = nm, public as $$
declare s nm.staff := nm.need_role(array['ADMIN']); v_n int; v_pcs bigint;
begin
  if s.role <> 'ADMIN' then raise exception 'FORBIDDEN: Only the Admin can reset'; end if;
  if coalesce(p->>'confirm', '') <> 'RESET' then raise exception 'BAD_REQUEST: Type RESET to confirm'; end if;
  lock table nm.movements, nm.stock in exclusive mode;
  select count(*) into v_n from nm.movements;
  select coalesce(sum(qty), 0) into v_pcs from nm.stock;
  delete from nm.movements where id is not null;   -- items, batches and reasons go with them
  delete from nm.stock where product_id is not null;
  insert into nm.resets (by_user_id, by_name, movements_removed, pieces_removed) values (s.user_id, s.full_name, v_n, v_pcs);
  return public.app_bootstrap('{}'::jsonb) || jsonb_build_object('reset', jsonb_build_object('movements_removed', v_n, 'pieces_removed', v_pcs));
end $$;


do $$
declare f text;
begin
  foreach f in array array['post_movement(jsonb)', 'app_bootstrap(jsonb)', 'admin_master_reset(jsonb)'] loop
    execute format('revoke all on function public.%s from public', f);
    execute format('revoke all on function public.%s from anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;
revoke all on all functions in schema nm from public;

-- ================================================================ update 12: delete staff
-- Update 12 (v2.13.0): Admin can delete a staff sign-in; sign-ups from other
-- New Monis apps on the same Supabase project no longer appear in the Stock staff list.
-- Re-runnable. Paste in Supabase SQL Editor and Run (choose "Run without RLS" if asked).

-- 1) Only people who signed up through the Stock app (they always send a username)
--    become Stock staff. Snacks / Display sign-ins are ignored.
create or replace function nm.on_auth_user_created() returns trigger
language plpgsql security definer set search_path = nm, public as $$
declare
  v_user text := lower(trim(coalesce(new.raw_user_meta_data->>'username', '')));
  v_name text := coalesce(nullif(trim(new.raw_user_meta_data->>'full_name'), ''), v_user);
  v_role text := 'PENDING';
begin
  if v_user = '' then return new; end if;   -- not a Stock app sign-up
  perform pg_advisory_xact_lock(424242);
  if not exists (select 1 from nm.staff where role = 'ADMIN') then
    v_role := 'ADMIN';
  end if;
  insert into nm.staff (user_id, username, full_name, role)
  values (new.id, v_user, v_name, v_role)
  on conflict do nothing;
  return new;
end $$;

-- 2) Admin deletes a staff sign-in.
--    p: {user_id}
--    * cannot delete yourself
--    * a person with stock entries cannot be deleted (history must stay) - switch them off instead
--    * the Stock staff row is removed; the login itself is removed too when it was made by the
--      Stock app (so the username can be used again). Logins used by other apps are kept.
create or replace function public.admin_delete_staff(p jsonb) returns jsonb
language plpgsql security definer set search_path = nm, public as $$
declare s nm.staff := nm.need_role(array['ADMIN']); v_uid uuid; t nm.staff; v_stock_login boolean;
begin
  begin v_uid := (p->>'user_id')::uuid; exception when others then raise exception 'BAD_REQUEST: Staff member not chosen'; end;
  if v_uid is null then raise exception 'BAD_REQUEST: Staff member not chosen'; end if;
  if v_uid = s.user_id then raise exception 'BAD_REQUEST: You cannot delete your own sign-in'; end if;
  select * into t from nm.staff where user_id = v_uid for update;
  if t.user_id is null then raise exception 'NOT_FOUND: Staff member not found'; end if;
  if exists (select 1 from nm.movements where user_id = v_uid) then
    raise exception 'CONFLICT: % has stock entries, so the history must be kept. Use "Switch off" instead.', t.full_name;
  end if;
  select coalesce(raw_user_meta_data->>'username', '') <> '' into v_stock_login from auth.users where id = v_uid;
  delete from nm.staff where user_id = v_uid;
  if coalesce(v_stock_login, false) then
    begin
      delete from auth.users where id = v_uid;
    exception when others then null;   -- login still used by another app: keep it
    end;
  end if;
  return public.admin_list_staff('{}'::jsonb);
end $$;

revoke all on function public.admin_delete_staff(jsonb) from public, anon;
grant execute on function public.admin_delete_staff(jsonb) to authenticated;

-- ================================================================ update 13: batches on branch bills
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

-- ================================================================ update 14: bag stock
-- =====================================================================
-- New Monis Stock - UPDATE 14 (v2.15.0): bag stock
--   * One bag stock per product: quantity, minimum level, pieces per bag.
--   * Saving a production entry takes the bags used off the bag stock (once per entry).
--     Production is never refused for bags; a bag stock below zero means "count again".
--   * At or below the minimum: shown on the home screen and sent once to the owner's
--     Telegram (again only after the stock has gone back above the minimum).
-- Re-runnable. Needs the edge function bag-stock-telegram for the Telegram message.
-- =====================================================================
create table if not exists nm.bags (
  product_id     bigint primary key references nm.products(id),
  qty            int     not null default 0,
  min_qty        int     not null default 0 check (min_qty >= 0),
  pieces_per_bag int     not null default 1 check (pieces_per_bag > 0),
  active         boolean not null default true,
  low_alerted    boolean not null default false,
  updated_at     timestamptz not null default now()
);
create table if not exists nm.bag_moves (
  id          bigint generated always as identity primary key,
  request_id  uuid unique,                -- made on the phone; blocks duplicate posting
  product_id  bigint not null references nm.products(id),
  kind        text   not null check (kind in ('OPENING','ADD','USED','COUNT')),
  qty         int    not null,            -- + in, - out
  qty_after   int    not null,
  movement_id bigint references nm.movements(id) on delete set null,
  user_id     uuid,
  staff_name  text   not null default '',
  note        text   not null default '',
  at          timestamptz not null default now()
);
create index if not exists bag_moves_product_idx on nm.bag_moves (product_id, id desc);
create index if not exists bag_moves_movement_idx on nm.bag_moves (movement_id);
create table if not exists nm.bag_alerts (
  id          bigint generated always as identity primary key,
  product_id  bigint not null references nm.products(id) on delete cascade,
  qty         int not null,
  min_qty     int not null,
  created_at  timestamptz not null default now(),
  sent_at     timestamptz,
  tries       int not null default 0,
  last_try    timestamptz,
  net_id      bigint
);
revoke all on all tables in schema nm from public;

-- Sends waiting alerts to Telegram through the edge function; tries again until it is delivered.
create or replace function nm.bag_alerts_send() returns void
language plpgsql security definer set search_path = nm, public as $$
declare a record; v_key text; v_ok boolean;
begin
  for a in select x.*, p.name_en, p.name_si from nm.bag_alerts x join nm.products p on p.id = x.product_id
            where x.sent_at is null and x.tries < 100 and x.created_at > now() - interval '2 days'
            order by x.id for update of x skip locked
  loop
    if a.net_id is not null then
      select r.status_code = 200 into v_ok from net._http_response r where r.id = a.net_id;
      if coalesce(v_ok, false) then
        update nm.bag_alerts set sent_at = now() where id = a.id;
        continue;
      end if;
    end if;
    if a.last_try > now() - interval '3 minutes' then continue; end if;
    if v_key is null then
      select decrypted_secret into v_key from vault.decrypted_secrets where name = 'nm_bag_alert_v1';
      if v_key is null then return; end if;
    end if;
    update nm.bag_alerts set tries = tries + 1, last_try = now(), net_id = net.http_post(
        url := 'https://hmlrniqcccrjemltrkgy.supabase.co/functions/v1/bag-stock-telegram',
        headers := jsonb_build_object('content-type', 'application/json', 'x-bag-key', v_key),
        body := jsonb_build_object('name_en', a.name_en, 'name_si', a.name_si, 'qty', a.qty,
                                   'min_qty', a.min_qty, 'at_lk', left(nm.lk(a.created_at), 16)),
        timeout_milliseconds := 20000)
     where id = a.id;
  end loop;
end $$;

-- After any change: raise one alert when the stock reaches the minimum.
create or replace function nm.bag_check(p_product bigint) returns void
language plpgsql security definer set search_path = nm, public as $$
declare b nm.bags;
begin
  select * into b from nm.bags where product_id = p_product for update;
  if b.product_id is null then return; end if;
  if b.active and b.qty <= b.min_qty then
    if b.low_alerted then return; end if;
    update nm.bags set low_alerted = true where product_id = p_product;
    insert into nm.bag_alerts (product_id, qty, min_qty) values (p_product, b.qty, b.min_qty);
    begin
      perform nm.bag_alerts_send();
    exception when others then null;   -- a Telegram problem must never stop a stock entry
    end;
  elsif b.low_alerted then
    update nm.bags set low_alerted = false where product_id = p_product;
    -- back above the minimum: an alert that never went out is out of date
    delete from nm.bag_alerts where product_id = p_product and sent_at is null and net_id is null;
  end if;
end $$;

create or replace function nm.bags_json() returns jsonb
language sql stable security definer set search_path = nm, public as $$
  select coalesce(jsonb_agg(jsonb_build_object('product_id', b.product_id, 'qty', b.qty, 'min_qty', b.min_qty,
           'pieces_per_bag', b.pieces_per_bag, 'low', b.qty <= b.min_qty) order by p.sort_order, p.id), '[]'::jsonb)
    from nm.bags b join nm.products p on p.id = b.product_id
   where b.active and p.active
$$;

-- Production saved -> bags used. Runs inside the same save, so it happens exactly once per entry.
create or replace function nm.bag_use_on_production() returns trigger
language plpgsql security definer set search_path = nm, public as $$
declare m nm.movements; v_used int; v_after int;
begin
  select * into m from nm.movements where id = new.movement_id;
  if m.type <> 'PRODUCTION' or m.status <> 'POSTED' then return null; end if;
  update nm.bags set qty = qty - ceil(new.qty::numeric / pieces_per_bag)::int, updated_at = now()
   where product_id = new.product_id and active
   returning ceil(new.qty::numeric / pieces_per_bag)::int, qty into v_used, v_after;
  if v_used is null then return null; end if;   -- no bag stock kept for this product
  insert into nm.bag_moves (product_id, kind, qty, qty_after, movement_id, user_id, staff_name)
  values (new.product_id, 'USED', -v_used, v_after, m.id, m.user_id, m.staff_name);
  perform nm.bag_check(new.product_id);
  return null;
end $$;
drop trigger if exists nm_bag_use on nm.movement_items;
create trigger nm_bag_use after insert on nm.movement_items
  for each row execute function nm.bag_use_on_production();

-- p: {action, product_id, ...}
--   SETUP (Admin): min_qty, pieces_per_bag, qty = opening stock (new bag only)
--   ADD   (Storekeeper / Admin): qty, note, request_id
--   COUNT (Admin): qty = real count, note, request_id
--   OFF   (Admin): stop keeping bag stock for this product
create or replace function public.bag_save(p jsonb) returns jsonb
language plpgsql security definer set search_path = nm, public as $$
declare s nm.staff; b nm.bags; pr nm.products; v_rid uuid; v_qty int; v_min int; v_per int; v_after int;
        v_action text := upper(coalesce(p->>'action', '')); v_note text := left(trim(coalesce(p->>'note', '')), 200);
        ex nm.bag_moves;
begin
  if v_action = 'ADD' then s := nm.need_role(array['STOREKEEPER','ADMIN']);
  elsif v_action in ('SETUP','COUNT','OFF') then s := nm.need_role(array['ADMIN']);
  else raise exception 'BAD_REQUEST: Unknown action'; end if;

  if coalesce(p->>'product_id', '') !~ '^\d{1,15}$' then raise exception 'BAD_REQUEST: Choose an item'; end if;
  select * into pr from nm.products where id = (p->>'product_id')::bigint;
  if pr.id is null then raise exception 'NOT_FOUND: Item not found'; end if;
  if p ? 'qty' and coalesce(p->>'qty', '') !~ '^\d{1,7}$' then raise exception 'BAD_REQUEST: Number of bags must be a whole number'; end if;
  v_qty := (p->>'qty')::int;
  perform pg_advisory_xact_lock(hashtextextended('bag:' || pr.id, 7));

  if v_action = 'OFF' then
    update nm.bags set active = false, low_alerted = false, updated_at = now() where product_id = pr.id;
    delete from nm.bag_alerts where product_id = pr.id and sent_at is null;
    return jsonb_build_object('bags', nm.bags_json());
  end if;

  if v_action = 'SETUP' then
    if coalesce(p->>'min_qty', '') !~ '^\d{1,7}$' then raise exception 'BAD_REQUEST: Minimum level must be a whole number'; end if;
    if coalesce(p->>'pieces_per_bag', '') !~ '^\d{1,4}$' or (p->>'pieces_per_bag')::int < 1 then
      raise exception 'BAD_REQUEST: Pieces per bag must be 1 or more'; end if;
    v_min := (p->>'min_qty')::int; v_per := (p->>'pieces_per_bag')::int;
    select * into b from nm.bags where product_id = pr.id for update;
    if b.product_id is null or not b.active then
      if v_qty is null then raise exception 'BAD_REQUEST: Write how many bags there are now'; end if;
      insert into nm.bags (product_id, qty, min_qty, pieces_per_bag) values (pr.id, v_qty, v_min, v_per)
      on conflict (product_id) do update set qty = excluded.qty, min_qty = excluded.min_qty,
        pieces_per_bag = excluded.pieces_per_bag, active = true, updated_at = now();
      insert into nm.bag_moves (product_id, kind, qty, qty_after, user_id, staff_name, note)
      values (pr.id, 'OPENING', v_qty, v_qty, s.user_id, s.full_name, v_note);
    else
      update nm.bags set min_qty = v_min, pieces_per_bag = v_per, updated_at = now() where product_id = pr.id;
    end if;
  else
    begin v_rid := (p->>'request_id')::uuid; exception when others then v_rid := null; end;
    if v_rid is null then raise exception 'BAD_REQUEST: request_id must be a UUID'; end if;
    if v_qty is null or (v_action = 'ADD' and v_qty < 1) then raise exception 'BAD_REQUEST: Write the number of bags'; end if;
    -- the same save arriving twice is counted once
    perform pg_advisory_xact_lock(hashtextextended(v_rid::text, 7));
    select * into ex from nm.bag_moves where request_id = v_rid;
    if found then
      if ex.user_id is distinct from s.user_id or ex.product_id <> pr.id or ex.kind <> v_action then
        raise exception 'CONFLICT: This entry ID was already used for a different save'; end if;
      return jsonb_build_object('duplicate', true, 'bags', nm.bags_json());
    end if;
    select * into b from nm.bags where product_id = pr.id and active for update;
    if b.product_id is null then raise exception 'NOT_FOUND: The Admin has not set up bags for % yet', pr.name_en; end if;
    v_after := case v_action when 'ADD' then b.qty + v_qty else v_qty end;
    update nm.bags set qty = v_after, updated_at = now() where product_id = pr.id;
    insert into nm.bag_moves (request_id, product_id, kind, qty, qty_after, user_id, staff_name, note)
    values (v_rid, pr.id, v_action, v_after - b.qty, v_after, s.user_id, s.full_name, v_note);
  end if;
  perform nm.bag_check(pr.id);
  return jsonb_build_object('bags', nm.bags_json());
end $$;

create or replace function public.bag_history(p jsonb default '{}'::jsonb) returns jsonb
language plpgsql security definer set search_path = nm, public as $$
declare s nm.staff := nm.need_role(array['STOREKEEPER','ADMIN']);
begin
  return coalesce((select jsonb_agg(jsonb_build_object('product_id', x.product_id, 'name_en', x.name_en, 'name_si', x.name_si,
           'kind', x.kind, 'qty', x.qty, 'qty_after', x.qty_after, 'staff_name', x.staff_name, 'note', x.note, 'at_lk', nm.lk(x.at)) order by x.id desc)
    from (select m.*, pr.name_en, pr.name_si from nm.bag_moves m join nm.products pr on pr.id = m.product_id
           order by m.id desc limit 60) x), '[]'::jsonb);
end $$;

-- home data: same as before, plus the bag stock
create or replace function public.app_bootstrap(p jsonb default '{}'::jsonb) returns jsonb
language plpgsql security definer set search_path = nm, public as $$
declare s nm.staff := nm.me(); res jsonb;
begin
  res := jsonb_build_object(
    'me', jsonb_build_object('user_id', s.user_id, 'username', s.username,
                             'full_name', s.full_name, 'role', s.role,
                             'location', (select code from nm.locations where id = s.location_id)),
    'server_time_lk', nm.lk(now()), 'timezone', 'Asia/Colombo',
    'reset_at', (select max(at) from nm.resets));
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
    'bags',      case when s.role in ('ADMIN','STOREKEEPER') then nm.bags_json() else '[]'::jsonb end,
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

do $$
declare f text;
begin
  foreach f in array array['bag_save(jsonb)', 'bag_history(jsonb)', 'app_bootstrap(jsonb)'] loop
    execute format('revoke all on function public.%s from public', f);
    execute format('revoke all on function public.%s from anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;
revoke all on function nm.bag_alerts_send(), nm.bag_check(bigint), nm.bags_json(), nm.bag_use_on_production() from public, anon, authenticated;

-- Telegram: private key for the edge function, and a retry every 5 minutes (only on real Supabase)
do $$
begin
  if exists (select 1 from pg_extension where extname = 'supabase_vault') then
    if not exists (select 1 from vault.secrets where name = 'nm_bag_alert_v1') then
      perform vault.create_secret(encode(extensions.gen_random_bytes(32), 'hex'), 'nm_bag_alert_v1', 'Bag stock Telegram alert');
    end if;
  end if;
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.schedule('new-monis-bag-stock-alerts', '*/5 * * * *', 'select nm.bag_alerts_send()');
  end if;
end $$;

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

-- =====================================================================
-- New Monis Stock - UPDATE 17 (v2.18.0): daily production sheet, printed and filed every evening.
--   * Production intake also records the number of packets and who produced the item
--   * public.daily_production: one day's production (item, batch, MFD, EXP, pieces, packets, produced by,
--     entered by, time) and the stock in every place at the end of that day (Storekeeper / Admin)
--   * Entries from phones with an older app version are still accepted (packets / produced by stay empty)
-- Safe to run again. Does not change or delete data.
-- =====================================================================
alter table nm.movement_batches add column if not exists packets int check (packets >= 0);
alter table nm.movement_batches add column if not exists produced_by text;

create or replace function nm.parse_batches(p_batches jsonb, p_lines jsonb, p_need_rack boolean) returns jsonb
language plpgsql stable security definer set search_path = nm, public as $$
declare e jsonb; out jsonb := '[]'::jsonb; seen jsonb := '{}'::jsonb; v_pid text; v_bn text; v_m date; v_x date; v_r int; v_pk int; v_by text; nm_en text;
begin
  if jsonb_typeof(p_batches) is distinct from 'array' then
    raise exception 'BAD_REQUEST: Batch number and dates are needed for every item';
  end if;
  for e in select * from jsonb_array_elements(p_batches) loop
    v_pid := e->>'product_id';
    if v_pid is null or not (p_lines ? v_pid) then raise exception 'BAD_REQUEST: Batch details for an item that is not on the bill'; end if;
    if seen ? v_pid then raise exception 'BAD_REQUEST: An item is on the bill twice'; end if;
    seen := seen || jsonb_build_object(v_pid, true);
    select name_en into nm_en from nm.products where id = v_pid::bigint;
    v_bn := upper(left(trim(coalesce(e->>'batch_no', '')), 40));
    if v_bn = '' then raise exception 'BAD_REQUEST: Write the batch number for %', nm_en; end if;
    begin v_m := (e->>'mfd')::date; v_x := (e->>'exp')::date;
    exception when others then raise exception 'BAD_REQUEST: Dates for % are not valid', nm_en; end;
    if v_m is null or v_x is null then raise exception 'BAD_REQUEST: Write the manufacture and expiry dates for %', nm_en; end if;
    if v_x < v_m then raise exception 'BAD_REQUEST: Expiry date for % is before the manufacture date', nm_en; end if;
    v_r := null;
    if p_need_rack then
      if coalesce(e->>'rack_size', '') !~ '^\s*\d{1,6}\s*$' or (e->>'rack_size')::int < 1 then
        raise exception 'BAD_REQUEST: Write how many % go on one rack', nm_en; end if;
      v_r := (e->>'rack_size')::int;
    end if;
    -- daily production: packets packed and who made it (left empty by phones that still run an older app version)
    v_pk := null; v_by := null;
    if not p_need_rack then
      if coalesce(trim(e->>'packets'), '') <> '' then
        if e->>'packets' !~ '^\s*\d{1,6}\s*$' then raise exception 'BAD_REQUEST: Number of packets for % must be a whole number', nm_en; end if;
        v_pk := (e->>'packets')::int;
      end if;
      v_by := nullif(left(trim(coalesce(e->>'produced_by', '')), 80), '');
    end if;
    out := out || jsonb_build_array(jsonb_build_object('product_id', v_pid, 'batch_no', v_bn, 'mfd', v_m, 'exp', v_x, 'rack_size', v_r,
                                                     'packets', v_pk, 'produced_by', v_by));
  end loop;
  if (select count(*) from jsonb_object_keys(p_lines)) <> jsonb_array_length(out) then
    raise exception 'BAD_REQUEST: Batch number, dates and rack size are needed for every item';
  end if;
  return out;
end $$;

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
                         'batch_no', mb.batch_no, 'mfd', mb.mfd, 'exp', mb.exp, 'rack_size', mb.rack_size,
                         'packets', mb.packets, 'produced_by', mb.produced_by, 'reason', mr.reason) order by p.sort_order, p.id)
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
    insert into nm.movement_batches (movement_id, product_id, batch_no, mfd, exp, rack_size, packets, produced_by)
    select v_mid, (b->>'product_id')::bigint, b->>'batch_no', (b->>'mfd')::date, (b->>'exp')::date, (b->>'rack_size')::int,
           (b->>'packets')::int, b->>'produced_by'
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

-- p: {date: 'YYYY-MM-DD'} in Sri Lanka time; empty = today
create or replace function public.daily_production(p jsonb default '{}'::jsonb) returns jsonb
language plpgsql stable security definer set search_path = nm, public as $$
declare
  s  nm.staff := nm.need_role(array['STOREKEEPER','ADMIN']);
  d  date := coalesce(nullif(p->>'date', '')::date, nm.today_lk());
  t0 timestamptz := (d::timestamp) at time zone 'Asia/Colombo';
  t1 timestamptz := ((d + 1)::timestamp) at time zone 'Asia/Colombo';
begin
  return jsonb_build_object(
    'date', d, 'today', nm.today_lk(), 'generated_at_lk', nm.lk(now()),
    'entries', coalesce((
      select jsonb_agg(jsonb_build_object('movement_id', m.id, 'saved_at_lk', nm.lk(m.saved_at), 'entered_by', m.staff_name,
               'product_id', pr.id, 'name_en', pr.name_en, 'name_si', pr.name_si, 'qty', mi.qty,
               'batch_no', mb.batch_no, 'mfd', mb.mfd, 'exp', mb.exp, 'packets', mb.packets, 'produced_by', mb.produced_by, 'note', m.note)
             order by m.saved_at, m.id, pr.sort_order, pr.id)
      from nm.movements m
      join nm.movement_items mi on mi.movement_id = m.id
      join nm.products pr on pr.id = mi.product_id
      left join nm.movement_batches mb on mb.movement_id = m.id and mb.product_id = mi.product_id
      where m.type = 'PRODUCTION' and m.status = 'POSTED' and m.saved_at >= t0 and m.saved_at < t1), '[]'::jsonb),
    'products', coalesce((
      select jsonb_agg(jsonb_build_object('id', pr.id, 'name_en', pr.name_en, 'name_si', pr.name_si, 'active', pr.active, 'balance', e.bal)
             order by pr.sort_order, pr.id)
      from nm.products pr
      cross join lateral (
        select jsonb_object_agg(l.code, coalesce((
          select sum(case when m.to_location_id = l.id then mi.qty else -mi.qty end)
          from nm.movements m join nm.movement_items mi on mi.movement_id = m.id
          where mi.product_id = pr.id and m.status = 'POSTED' and m.saved_at < t1
            and (m.to_location_id = l.id or m.from_location_id = l.id)), 0)) bal
        from nm.locations l) e), '[]'::jsonb));
end $$;

do $$
declare f text;
begin
  foreach f in array array['daily_production(jsonb)', 'post_movement(jsonb)'] loop
    execute format('revoke all on function public.%s from public', f);
    execute format('revoke all on function public.%s from anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;
revoke all on function nm.parse_batches(jsonb, jsonb, boolean), nm.movement_json(bigint) from public, anon, authenticated;

-- ================================================================ update 18: delete a wrong bill or entry
-- =====================================================================
-- New Monis Stock - UPDATE 18 (v2.19.0): delete a wrong bill or entry, with the Admin's approval.
--   * Staff ask to delete their own entry and write the reason. Nothing changes until the Admin approves.
--   * The Admin can also delete directly, one or several entries together (trial bills).
--   * A deleted entry is not counted any more: every piece goes back to where it came from, in one step.
--     A bill that was already received goes with its receipt and its settled difference.
--     Bags used by a deleted production entry go back too, unless the bags were counted after it.
--   * Refused when the pieces are no longer there (later bills used them) - stock can never go below zero.
--   * Nothing is wiped: who asked, who approved, when, why and what went back stays on record.
-- Safe to run again. Running it does not change or delete any data.
-- =====================================================================
create table if not exists nm.voids (
  id              bigint generated always as identity primary key,
  movement_id     bigint not null references nm.movements(id) on delete cascade,
  state           text   not null check (state in ('PENDING','DELETED','REJECTED','WITHDRAWN')),
  reason          text   not null check (char_length(reason) between 1 and 300),
  asked_by        uuid   not null references nm.staff(user_id),
  asked_by_name   text   not null,
  asked_at        timestamptz not null default now(),
  decided_by_name text,
  decided_at      timestamptz,
  decide_note     text,
  put_back        jsonb                      -- what changed in every place: [{loc, product_id, qty}]
);
create unique index if not exists voids_one_open on nm.voids (movement_id) where state = 'PENDING';
create index if not exists voids_movement_idx on nm.voids (movement_id, id desc);
revoke all on nm.voids from public, anon, authenticated;

alter table nm.bag_moves drop constraint if exists bag_moves_kind_check;
alter table nm.bag_moves add constraint bag_moves_kind_check check (kind in ('OPENING','ADD','USED','COUNT','RETURN'));

-- A receipt or a settled difference belongs to its bill: the whole bill is taken together.
create or replace function nm.void_family(p_ids bigint[]) returns bigint[]
language sql stable security definer set search_path = nm, public as $$
  with roots as (select distinct coalesce(m.dispatch_id, m.id) id from nm.movements m where m.id = any(p_ids))
  select array_agg(m.id order by m.id) from nm.movements m join roots r on r.id = coalesce(m.dispatch_id, m.id)
$$;

-- What deleting these entries changes in every place (only entries that were counted in stock).
create or replace function nm.void_effect(p_ids bigint[]) returns table (location_id int, product_id bigint, qty int)
language sql stable security definer set search_path = nm, public as $$
  select x.loc, x.product_id, sum(x.q)::int from (
    select m.from_location_id loc, mi.product_id, mi.qty q
      from nm.movements m join nm.movement_items mi on mi.movement_id = m.id
     where m.id = any(p_ids) and m.status = 'POSTED' and m.from_location_id is not null
    union all
    -- returned Expired / Damaged pieces were received into Returns (6), not into the shop
    select case when m.type = 'RECEIPT' and mr.reason in ('EXPIRED','DAMAGED') then 6 else m.to_location_id end, mi.product_id, -mi.qty
      from nm.movements m join nm.movement_items mi on mi.movement_id = m.id
      left join nm.movement_reasons mr on m.type = 'RECEIPT' and mr.movement_id = m.dispatch_id and mr.product_id = mi.product_id
     where m.id = any(p_ids) and m.status = 'POSTED') x
  group by x.loc, x.product_id having sum(x.q) <> 0
$$;

-- Bags to give back: not when the bags of that product were counted (or set) after the entry.
create or replace function nm.void_bags(p_ids bigint[]) returns table (product_id bigint, qty int)
language sql stable security definer set search_path = nm, public as $$
  select bm.product_id, -sum(bm.qty)::int from nm.bag_moves bm join nm.bags b on b.product_id = bm.product_id and b.active
   where bm.movement_id = any(p_ids) and bm.kind in ('USED','RETURN')
     and not exists (select 1 from nm.bag_moves c where c.product_id = bm.product_id and c.kind in ('COUNT','OPENING') and c.id > bm.id)
   group by bm.product_id having sum(bm.qty) < 0
$$;

create or replace function nm.void_preview(p_ids bigint[]) returns jsonb
language sql stable security definer set search_path = nm, public as $$
  select jsonb_build_object(
    'places', coalesce((select jsonb_agg(jsonb_build_object('loc', l.code, 'loc_en', l.name_en, 'loc_si', l.name_si, 'product_id', p.id,
                 'name_en', p.name_en, 'name_si', p.name_si, 'qty', e.qty, 'now', coalesce(s.qty, 0), 'after', coalesce(s.qty, 0) + e.qty)
                 order by l.sort_order, p.sort_order, p.id)
                from nm.void_effect(p_ids) e join nm.locations l on l.id = e.location_id join nm.products p on p.id = e.product_id
                left join nm.stock s on s.location_id = e.location_id and s.product_id = e.product_id), '[]'::jsonb),
    'bags', coalesce((select jsonb_agg(jsonb_build_object('product_id', p.id, 'name_en', p.name_en, 'name_si', p.name_si, 'qty', b.qty) order by p.sort_order, p.id)
                from nm.void_bags(p_ids) b join nm.products p on p.id = b.product_id), '[]'::jsonb))
$$;

create or replace function nm.void_json(p_id bigint) returns jsonb
language sql stable security definer set search_path = nm, public as $$
  select nm.movement_json(p_id) || jsonb_build_object('void', (
    select jsonb_build_object('state', v.state, 'reason', v.reason, 'asked_by', v.asked_by_name, 'asked_at_lk', nm.lk(v.asked_at),
             'by', v.decided_by_name, 'at_lk', nm.lk(v.decided_at), 'note', v.decide_note)
      from nm.voids v where v.movement_id = p_id order by v.id desc limit 1))
$$;

create or replace function nm.void_ids(p jsonb) returns bigint[]
language plpgsql stable security definer set search_path = nm, public as $$
declare v bigint[];
begin
  if jsonb_typeof(p->'movement_ids') is distinct from 'array' or jsonb_array_length(p->'movement_ids') not between 1 and 100
     or exists (select 1 from jsonb_array_elements_text(p->'movement_ids') x where x !~ '^\d{1,15}$') then
    raise exception 'BAD_REQUEST: Choose 1 to 100 entries'; end if;
  v := nm.void_family((select array_agg(x::bigint) from jsonb_array_elements_text(p->'movement_ids') x));
  if v is null then raise exception 'NOT_FOUND: Entry not found'; end if;
  return v;
end $$;

-- Entries that can be deleted (Admin: everyone's; staff: their own), requests that are waiting, and what was deleted.
-- p: {from, to} Sri Lanka dates, {id} = also this entry
create or replace function public.void_list(p jsonb default '{}'::jsonb) returns jsonb
language plpgsql stable security definer set search_path = nm, public as $$
declare s nm.staff := nm.need_role(array['STOREKEEPER','MANAGER','CASHIER']); adm boolean := s.role = 'ADMIN';
        d_from date := coalesce(nullif(p->>'from', '')::date, nm.today_lk() - 13);
        d_to   date := coalesce(nullif(p->>'to', '')::date, nm.today_lk());
        t0 timestamptz := (d_from::timestamp) at time zone 'Asia/Colombo';
        t1 timestamptz := ((d_to + 1)::timestamp) at time zone 'Asia/Colombo';
        v_id bigint := case when coalesce(p->>'id', '') ~ '^\d{1,15}$' then (select coalesce(dispatch_id, id) from nm.movements where id = (p->>'id')::bigint) end;
begin
  return jsonb_build_object('from', d_from, 'to', d_to,
    'waiting', coalesce((select jsonb_agg(nm.void_json(v.movement_id) || jsonb_build_object('preview', case when adm then nm.void_preview(nm.void_family(array[v.movement_id])) end) order by v.asked_at)
                 from nm.voids v join nm.movements m on m.id = v.movement_id where v.state = 'PENDING' and (adm or m.user_id = s.user_id)), '[]'::jsonb),
    'entries', coalesce((select jsonb_agg(nm.void_json(x.id) order by x.saved_at desc, x.id desc)
                 from (select m.id, m.saved_at from nm.movements m
                        where m.dispatch_id is null and m.status <> 'CANCELLED' and (adm or m.user_id = s.user_id)
                          and (m.id = v_id or (m.saved_at >= t0 and m.saved_at < t1))
                          and not exists (select 1 from nm.voids v where v.movement_id = m.id and v.state = 'PENDING')
                        order by (m.id = v_id) desc nulls last, m.saved_at desc, m.id desc limit 300) x), '[]'::jsonb),
    'deleted', coalesce((select jsonb_agg(nm.void_json(v.movement_id) || jsonb_build_object('put_back', v.put_back) order by v.decided_at desc, v.id desc)
                 from nm.voids v join nm.movements m on m.id = v.movement_id
                where v.state = 'DELETED' and (adm or m.user_id = s.user_id)
                  and ((v.decided_at >= t0 and v.decided_at < t1) or (m.saved_at >= t0 and m.saved_at < t1))), '[]'::jsonb));
end $$;

-- Staff: ask the Admin to delete an own entry, or take the request back.  p: {movement_id, reason, withdraw}
create or replace function public.void_ask(p jsonb) returns jsonb
language plpgsql security definer set search_path = nm, public as $$
declare s nm.staff := nm.need_role(array['STOREKEEPER','MANAGER','CASHIER']); m nm.movements;
        v_reason text := left(trim(coalesce(p->>'reason', '')), 300);
begin
  if coalesce(p->>'movement_id', '') !~ '^\d{1,15}$' then raise exception 'BAD_REQUEST: Choose an entry'; end if;
  select * into m from nm.movements where id = (p->>'movement_id')::bigint for update;
  if m.id is null then raise exception 'NOT_FOUND: Entry not found'; end if;
  if m.dispatch_id is not null then raise exception 'BAD_REQUEST: Ask for the bill itself, not for its receipt'; end if;
  if s.role <> 'ADMIN' and m.user_id <> s.user_id then raise exception 'FORBIDDEN: You can only ask for your own entries'; end if;
  if coalesce((p->>'withdraw')::boolean, false) then
    update nm.voids set state = 'WITHDRAWN', decided_by_name = s.full_name, decided_at = now() where movement_id = m.id and state = 'PENDING';
  else
    if m.status = 'CANCELLED' then raise exception 'CONFLICT: This entry is already deleted'; end if;
    if v_reason = '' then raise exception 'BAD_REQUEST: Write why it is wrong'; end if;
    insert into nm.voids (movement_id, state, reason, asked_by, asked_by_name) values (m.id, 'PENDING', v_reason, s.user_id, s.full_name)
    on conflict (movement_id) where state = 'PENDING' do nothing;      -- tapped twice: one request
  end if;
  return nm.void_json(m.id);
end $$;

-- Admin: what would change, before deciding.  p: {movement_ids: [..]}
create or replace function public.void_check(p jsonb) returns jsonb
language plpgsql stable security definer set search_path = nm, public as $$
declare s nm.staff := nm.need_role(array['ADMIN']);
begin
  return nm.void_preview(nm.void_ids(p));
end $$;

-- Admin decides.  p: {movement_ids: [..], action: DELETE | REJECT, reason}
--   DELETE works for a request that is waiting and for any other entry (then the reason is the Admin's).
create or replace function public.void_decide(p jsonb) returns jsonb
language plpgsql security definer set search_path = nm, public as $$
declare s nm.staff := nm.need_role(array['ADMIN']); v_ids bigint[] := nm.void_ids(p); v_open bigint[]; v_back jsonb; v_short text; r record; v_after int;
        v_action text := upper(coalesce(p->>'action', '')); v_reason text := left(trim(coalesce(p->>'reason', '')), 300);
begin
  -- same order as every other save: the entries first, then the stock rows
  perform 1 from nm.movements where id = any(v_ids) order by id for update;
  v_ids := nm.void_ids(p);          -- a receipt may have arrived while waiting for the lock
  perform 1 from nm.movements where id = any(v_ids) order by id for update;

  if v_action = 'REJECT' then
    update nm.voids set state = 'REJECTED', decided_by_name = s.full_name, decided_at = now(), decide_note = nullif(v_reason, '')
     where movement_id = any(v_ids) and state = 'PENDING';
    return jsonb_build_object('status', 'REJECTED');
  elsif v_action <> 'DELETE' then raise exception 'BAD_REQUEST: action must be DELETE or REJECT'; end if;

  select array_agg(id order by id) into v_open from nm.movements where id = any(v_ids) and status <> 'CANCELLED';
  if v_open is null then   -- already deleted (tapped twice, or cancelled in the review list)
    update nm.voids set state = 'DELETED', decided_by_name = s.full_name, decided_at = now(), put_back = '[]'::jsonb where movement_id = any(v_ids) and state = 'PENDING';
    return jsonb_build_object('status', 'DELETED', 'duplicate', true, 'balances', nm.balances());
  end if;
  if v_reason = '' and exists (select 1 from nm.movements m where m.id = any(v_open) and m.dispatch_id is null
       and not exists (select 1 from nm.voids v where v.movement_id = m.id and v.state = 'PENDING')) then
    raise exception 'BAD_REQUEST: Write why it is deleted'; end if;

  insert into nm.stock (location_id, product_id) select location_id, product_id from nm.void_effect(v_open) on conflict do nothing;
  perform 1 from nm.stock st where (st.location_id, st.product_id) in (select e.location_id, e.product_id from nm.void_effect(v_open) e)
   order by st.location_id, st.product_id for update;
  select string_agg(format('%s: %s needs %s, only %s there', l.name_en, pr.name_en, -e.qty, st.qty), '; ' order by l.sort_order, pr.sort_order, pr.id) into v_short
    from nm.void_effect(v_open) e join nm.stock st on st.location_id = e.location_id and st.product_id = e.product_id
    join nm.locations l on l.id = e.location_id join nm.products pr on pr.id = e.product_id where st.qty + e.qty < 0;
  if v_short is not null then
    raise exception 'CONFLICT: These pieces were already used by later entries. Delete those first, or choose them together. %', v_short; end if;

  update nm.stock st set qty = st.qty + e.qty from nm.void_effect(v_open) e where st.location_id = e.location_id and st.product_id = e.product_id;
  for r in select * from nm.void_bags(v_open) order by product_id loop
    update nm.bags set qty = qty + r.qty, updated_at = now() where product_id = r.product_id returning qty into v_after;
    insert into nm.bag_moves (product_id, kind, qty, qty_after, movement_id, user_id, staff_name, note)
    values (r.product_id, 'RETURN', r.qty, v_after,
            (select max(bm.movement_id) from nm.bag_moves bm where bm.movement_id = any(v_open) and bm.product_id = r.product_id), s.user_id, s.full_name, 'Production entry deleted');
    perform nm.bag_check(r.product_id);
  end loop;

  -- one record for every bill or entry; a request that was waiting becomes that record
  insert into nm.voids (movement_id, state, reason, asked_by, asked_by_name)
  select m.id, 'PENDING', v_reason, s.user_id, s.full_name from nm.movements m
   where m.id = any(v_open) and m.dispatch_id is null and not exists (select 1 from nm.voids v where v.movement_id = m.id and v.state = 'PENDING');
  update nm.voids v set state = 'DELETED', decided_by_name = s.full_name, decided_at = now(), decide_note = nullif(v_reason, ''),
         put_back = coalesce((select jsonb_agg(jsonb_build_object('loc', l.code, 'product_id', e.product_id, 'qty', e.qty) order by l.sort_order, e.product_id)
                       from nm.void_effect((select array_agg(f) from unnest(nm.void_family(array[v.movement_id])) f where f = any(v_open))) e
                       join nm.locations l on l.id = e.location_id), '[]'::jsonb)
   where v.movement_id = any(v_open) and v.state = 'PENDING';
  update nm.movements m set status = 'CANCELLED', dispatch_state = null, resolved_by_name = s.full_name, resolved_at = now(),
         resolve_note = left('Deleted: ' || coalesce((select v.reason from nm.voids v where v.movement_id = coalesce(m.dispatch_id, m.id) order by v.id desc limit 1), ''), 500)
   where m.id = any(v_open);
  return jsonb_build_object('status', 'DELETED', 'deleted', (select count(*) from nm.movements where id = any(v_open) and dispatch_id is null),
                            'balances', nm.balances());
end $$;

-- home data: same as before, plus delete requests (count for the Admin, state of own requests for staff)
create or replace function public.app_bootstrap(p jsonb default '{}'::jsonb) returns jsonb
language plpgsql security definer set search_path = nm, public as $$
declare s nm.staff := nm.me(); res jsonb;
begin
  res := jsonb_build_object(
    'me', jsonb_build_object('user_id', s.user_id, 'username', s.username,
                             'full_name', s.full_name, 'role', s.role,
                             'location', (select code from nm.locations where id = s.location_id)),
    'server_time_lk', nm.lk(now()), 'timezone', 'Asia/Colombo',
    'reset_at', (select max(at) from nm.resets));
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
    'bags',      case when s.role in ('ADMIN','STOREKEEPER') then nm.bags_json() else '[]'::jsonb end,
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
               order by saved_at desc limit 100) x), '[]'::jsonb) else '[]'::jsonb end,
    'void_waiting', case when s.role = 'ADMIN' then (select count(*) from nm.voids where state = 'PENDING') else 0 end,
    'voids', coalesce((
        select jsonb_agg(jsonb_build_object('request_id', x.request_id, 'state', x.state, 'reason', x.reason,
                 'by', x.decided_by_name, 'at_lk', nm.lk(x.decided_at), 'note', x.decide_note) order by x.id)
        from (select distinct on (v.movement_id) v.*, m.request_id from nm.voids v join nm.movements m on m.id = v.movement_id
               where (s.role = 'ADMIN' or m.user_id = s.user_id) and v.asked_at > now() - interval '45 days'
               order by v.movement_id, v.id desc limit 300) x), '[]'::jsonb));
end $$;

do $$
declare f text;
begin
  foreach f in array array['void_list(jsonb)', 'void_ask(jsonb)', 'void_check(jsonb)', 'void_decide(jsonb)', 'app_bootstrap(jsonb)'] loop
    execute format('revoke all on function public.%s from public', f);
    execute format('revoke all on function public.%s from anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;
revoke all on function nm.void_family(bigint[]), nm.void_effect(bigint[]), nm.void_bags(bigint[]), nm.void_preview(bigint[]), nm.void_json(bigint), nm.void_ids(jsonb) from public, anon, authenticated;

select 'New Monis database is ready' as result;
