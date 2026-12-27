-- Restore point inside the same database, taken before security_prod.sql / empathy_posts_prod.sql.
-- This is NOT a full backup: it is lost if the project is lost.
-- The copies contain password hashes and personal data. The schema is not exposed to the API;
-- drop it once the deployment is verified:  drop schema deploy_backup cascade;

begin;

create schema deploy_backup;   -- fails if a snapshot already exists, so it is never overwritten
revoke all on schema deploy_backup from public, anon, authenticated;

create table deploy_backup.employees        as table public.employees;
create table deploy_backup.empathy_comments as table public.empathy_comments;
create table deploy_backup.comment_likes    as table public.comment_likes;
create table deploy_backup.auth_users       as table auth.users;

-- Definitions that the scripts replace or drop
create table deploy_backup.functions as
select p.proname, pg_get_functiondef(p.oid) as definition
from pg_proc p
where p.pronamespace = 'public'::regnamespace and p.prokind = 'f'
  and p.proname in ('is_admin', 'verify_user_passcode', 'link_auth_user',
                    'get_empathy_people', 'get_notifications');

create table deploy_backup.policies as select * from pg_policies;

create table deploy_backup.triggers as
select tgrelid::regclass::text as table_name, pg_get_triggerdef(oid) as definition
from pg_trigger
where not tgisinternal
  and tgrelid in ('public.employees'::regclass, 'public.empathy_comments'::regclass);

commit;

select 'employees' as item, count(*) from deploy_backup.employees
union all select 'empathy_comments', count(*) from deploy_backup.empathy_comments
union all select 'comment_likes',    count(*) from deploy_backup.comment_likes
union all select 'auth_users',       count(*) from deploy_backup.auth_users;
