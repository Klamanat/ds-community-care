-- Read-only. Run before security_prod.sql and read every result.

-- 1) Accounts claiming admin. Any email you do not recognise = treat as a break-in.
select email, created_at, last_sign_in_at from auth.users
where raw_user_meta_data ->> 'role' = 'admin';

-- 2) All policies on employees: nothing should let a normal user write
select policyname, cmd, roles, qual, with_check from pg_policies
where schemaname = 'public' and tablename = 'employees';

-- 3) Functions that read the passcode column or user_metadata (expected: set_user_passcode,
--    verify_user_passcode, is_admin). Anything else needs a look before migrating.
select proname from pg_proc
where pronamespace = 'public'::regnamespace
  and (prosrc like '%passcode%' or prosrc like '%user_metadata%');

-- 4) Linked accounts whose email does not match the employee (possible takeover)
select e.emp_code, u.email from employees e
join auth.users u on u.id = e.auth_user_id
where lower(u.email) <> lower(trim(e.emp_code)) || '@ds-community.internal';

-- 5) Passcode values that are neither empty nor a bcrypt hash (expected: 0)
select count(*) from employees
where coalesce(passcode, '') <> '' and passcode not like '$2%';
