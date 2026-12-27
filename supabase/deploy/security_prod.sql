-- Security hardening for an existing database. Back up first. Run security_precheck.sql first.
--
-- STEP 1 (by hand): list who claims to be admin, and confirm each one is really an admin.
--   select email, created_at, last_sign_in_at from auth.users
--   where raw_user_meta_data ->> 'role' = 'admin';
-- Then grant the role only to the confirmed emails:
--   update auth.users
--   set raw_app_meta_data = coalesce(raw_app_meta_data, '{}'::jsonb) || '{"role":"admin"}'
--   where email in ('CONFIRMED_ADMIN_EMAIL');
--
-- STEP 2: run everything below. STEP 3: admins log out and in again.

begin;

-- 20261227000002_security_hardening.sql
-- 1) admin role must come from app_metadata (server-only), not user_metadata (user-editable)
-- 2) passcode hashes move out of the publicly readable employees table
-- 3) link_auth_user requires the matching account email AND the correct passcode
-- BEFORE running: give the real admins app_metadata.role = 'admin' (see deploy/security_prod.sql).

-- ── 0. Refuse to lock every admin out ────────────────────────
do $guard$
begin
  if exists (select 1 from auth.users where raw_user_meta_data ->> 'role' = 'admin')
     and not exists (select 1 from auth.users where raw_app_meta_data ->> 'role' = 'admin') then
    raise exception 'no user has app_metadata.role = admin yet - grant it first, nothing changed';
  end if;
end
$guard$;

-- ── 1. Admin role ────────────────────────────────────────────
create or replace function is_admin()
returns boolean language sql stable
as $$
  select coalesce((auth.jwt() -> 'app_metadata' ->> 'role') = 'admin', false);
$$;

-- Every policy that reads user_metadata directly, including ones not in the migration files
do $policies$
declare p record;
begin
  for p in
    select schemaname, tablename, policyname, qual, with_check from pg_policies
    where coalesce(qual, '') || coalesce(with_check, '') like '%user_metadata%'
  loop
    execute format('alter policy %I on %I.%I', p.policyname, p.schemaname, p.tablename)
      || coalesce(' using (' || replace(p.qual, 'user_metadata', 'app_metadata') || ')', '')
      || coalesce(' with check (' || replace(p.with_check, 'user_metadata', 'app_metadata') || ')', '');
  end loop;
end
$policies$;

-- ── 2. Passcode hashes ───────────────────────────────────────
-- employees.passcode keeps only the state: null = not required, '' = needs setup, '*' = set
create table if not exists employee_secrets (
  employee_id   text primary key,
  passcode_hash text not null
);
alter table employee_secrets enable row level security;   -- no policies: no API access
revoke all on employee_secrets from anon, authenticated;

create or replace function protect_employee_passcode()
returns trigger language plpgsql security definer set search_path = public
as $$
begin
  if new.passcode like '$2%' then
    insert into employee_secrets (employee_id, passcode_hash) values (new.id::text, new.passcode)
    on conflict (employee_id) do update set passcode_hash = excluded.passcode_hash;
    new.passcode := '*';
  elsif coalesce(new.passcode, '') = '' then
    delete from employee_secrets where employee_id = new.id::text;
    if tg_op = 'UPDATE' and old.passcode is distinct from new.passcode then
      new.auth_user_id := null;
    end if;
  elsif new.passcode <> '*' then
    raise exception 'passcode must be a bcrypt hash';
  end if;
  return new;
end;
$$;

-- A passcode reset also removes the old login account, otherwise its old password
-- stays valid and the employee cannot sign up again with the new one.
create or replace function remove_employee_login()
returns trigger language plpgsql security definer set search_path = public
as $$
begin
  delete from auth.users
  where lower(email) = lower(trim(old.emp_code)) || '@ds-community.internal'
    and coalesce(raw_app_meta_data ->> 'role', '') <> 'admin';
  if tg_op = 'DELETE' then
    delete from employee_secrets where employee_id = old.id::text;
  end if;
  return null;
end;
$$;

drop trigger if exists trg_protect_passcode on employees;
create trigger trg_protect_passcode
  before insert or update of passcode on employees
  for each row execute function protect_employee_passcode();

drop trigger if exists trg_passcode_reset on employees;
create trigger trg_passcode_reset
  after update of passcode on employees
  for each row
  when (old.passcode is distinct from new.passcode and coalesce(new.passcode, '') = '')
  execute function remove_employee_login();

drop trigger if exists trg_employee_deleted on employees;
create trigger trg_employee_deleted
  after delete on employees
  for each row execute function remove_employee_login();

create or replace function verify_user_passcode(p_emp_code text, p_passcode text)
returns boolean language sql security definer set search_path = public, extensions
as $$
  select exists (
    select 1 from employees e
    join employee_secrets s on s.employee_id = e.id::text
    where e.emp_code = p_emp_code
      and e.passcode = '*'
      and s.passcode_hash = crypt(p_passcode, s.passcode_hash)
  );
$$;

-- Move existing hashes (fires trg_protect_passcode)
update employees set passcode = passcode where passcode like '$2%';

-- ── 3. Account linking ───────────────────────────────────────
drop function if exists link_auth_user(text);

create or replace function link_auth_user(p_emp_code text, p_passcode text)
returns boolean language plpgsql security definer set search_path = public
as $$
begin
  if auth.uid() is null
     or lower(coalesce(auth.jwt() ->> 'email', ''))
        <> lower(trim(p_emp_code)) || '@ds-community.internal'
     or not verify_user_passcode(p_emp_code, p_passcode) then
    return false;
  end if;

  update employees set auth_user_id = auth.uid()
  where emp_code = p_emp_code and auth_user_id is null;
  return found;
end;
$$;

revoke all on function link_auth_user(text, text) from public, anon;
grant execute on function link_auth_user(text, text) to authenticated;

commit;

-- Record it: supabase migration repair --status applied 20261227000002
