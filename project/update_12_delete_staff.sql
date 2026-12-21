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
