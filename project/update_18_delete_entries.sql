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
