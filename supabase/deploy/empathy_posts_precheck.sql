-- Read-only. Run before empathy_posts_prod.sql.

-- 1) empathy_posts must be null; the others must NOT be null
select to_regclass('public.empathy_posts')    as empathy_posts,
       to_regclass('public.empathy_comments') as empathy_comments,
       to_regclass('public.empathy_photos')   as empathy_photos,
       to_regclass('public.comment_likes')    as comment_likes,
       to_regprocedure('public.award_points(text,text,text,text)') as award_points;

-- 2) Save this output: these functions get replaced (needed for a rollback)
select pg_get_functiondef(oid)
from pg_proc
where pronamespace = 'public'::regnamespace
  and proname in ('get_empathy_people', 'get_notifications');

-- 3) Save this too: the points trigger that gets dropped
select pg_get_triggerdef(oid)
from pg_trigger
where tgrelid = 'public.empathy_comments'::regclass and not tgisinternal;

-- 4) Row count, to compare after the migration (must not change)
select count(*) as comments, count(distinct post_id) as channels from empathy_comments;

-- 5) Only linked employees can edit/delete their posts once the owner policies are on
select count(*) filter (where auth_user_id is not null) as linked,
       count(*)                                         as employees
from employees;
