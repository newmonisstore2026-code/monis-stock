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
