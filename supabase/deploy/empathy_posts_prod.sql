-- Empathy posts: migrations 20260805000001..06, 20260806000001 and 20261227000001 in one transaction.
-- Run ONCE, after a backup. Any error rolls the whole script back.
-- Afterwards record them as applied (see end of file), or a later `db push` will re-run them
-- and TRUNCATE empathy_posts.

begin;

-- Stop if already applied: parts of this script truncate empathy_posts.
do $guard$
begin
  if to_regclass('public.empathy_posts') is not null then
    raise exception 'empathy_posts already exists - aborting, nothing changed';
  end if;
end
$guard$;


-- ════ 20260805000001_empathy_posts.sql ════
-- 20260805000001_empathy_posts.sql
-- Real "post" records for empathy kudos, separate from replies (empathy_comments).
-- Additive/non-invasive: empathy_comments, its RLS, and the existing points trigger
-- are left completely untouched — a DB trigger keeps empathy_posts in sync going
-- forward, so no client/RPC that already reads empathy_comments needs to change.

-- ── 1. Table ─────────────────────────────────────────────────
create table if not exists empathy_posts (
  id          text primary key,       -- reuses the originating empathy_comments.id
  channel_id  text not null,          -- recipient (matches empathy_comments.post_id)
  author_name text,
  text        text,
  created_at  timestamptz default now()
);
create index if not exists idx_empathy_posts_channel on empathy_posts(channel_id);
create index if not exists idx_empathy_posts_created  on empathy_posts(created_at desc);

alter table empathy_posts enable row level security;

drop policy if exists "public read"    on empathy_posts;
drop policy if exists "public insert"  on empathy_posts;
drop policy if exists "author update"  on empathy_posts;
drop policy if exists "author delete"  on empathy_posts;

create policy "public read"   on empathy_posts for select using (true);
create policy "public insert" on empathy_posts for insert with check (true);
create policy "author update" on empathy_posts for update using (true) with check (true);
create policy "author delete" on empathy_posts for delete using (true);

-- ── 2. Backfill from existing top-level comments ────────────
insert into empathy_posts (id, channel_id, author_name, text, created_at)
select id, post_id, author_name, text, created_at
from empathy_comments
where parent_id is null or parent_id = ''
on conflict (id) do nothing;

-- ── 3. Keep in sync going forward ───────────────────────────
-- Mirrors INSERT/UPDATE/DELETE of top-level rows (parent_id null) in
-- empathy_comments into empathy_posts. Replies never touch this table.
create or replace function sync_empathy_post()
returns trigger language plpgsql security definer
set search_path = public
as $$
begin
  if TG_OP = 'DELETE' then
    if OLD.parent_id is null or OLD.parent_id = '' then
      delete from empathy_posts where id = OLD.id;
    end if;
    return OLD;
  end if;

  if NEW.parent_id is null or NEW.parent_id = '' then
    insert into empathy_posts (id, channel_id, author_name, text, created_at)
    values (NEW.id, NEW.post_id, NEW.author_name, NEW.text, NEW.created_at)
    on conflict (id) do update
      set author_name = excluded.author_name,
          text        = excluded.text;
  end if;
  return NEW;
end;
$$;

drop trigger if exists trg_sync_empathy_post on empathy_comments;
create trigger trg_sync_empathy_post
  after insert or update or delete on empathy_comments
  for each row execute function sync_empathy_post();

grant select, insert, update, delete on empathy_posts to anon, authenticated;


-- ════ 20260805000002_fix_empathy_posts_structure.sql ════
-- 20260805000002_fix_empathy_posts_structure.sql
-- Fix: 20260805000001 duplicated comment content (text/author_name) into
-- empathy_posts. Posts should hold no content of their own — they're just a
-- container that comments (both the original top-level message and its
-- replies) attach to via empathy_comments.empathy_post_id.

-- ── 1. Drop the old sync trigger/function (will be recreated below) ──
drop trigger if exists trg_sync_empathy_post on empathy_comments;
drop function if exists sync_empathy_post();

-- ── 2. Reshape empathy_posts — drop content columns ─────────────
alter table empathy_posts drop column if exists text;
alter table empathy_posts drop column if exists author_name;

-- ── 3. Link column on empathy_comments ──────────────────────────
alter table empathy_comments add column if not exists empathy_post_id text;
create index if not exists idx_empathy_comments_post_link on empathy_comments(empathy_post_id);

-- ── 4. Re-backfill: fresh post per existing top-level comment ───
truncate table empathy_posts;

create temporary table _post_map as
select c.id as comment_id, gen_random_uuid()::text as new_post_id, c.post_id as channel_id, c.created_at
from empathy_comments c
where c.parent_id is null or c.parent_id = '';

insert into empathy_posts (id, channel_id, created_at)
select new_post_id, channel_id, created_at from _post_map;

-- Root comment → points at its own new post
update empathy_comments c
set empathy_post_id = m.new_post_id
from _post_map m
where c.id = m.comment_id;

-- Replies → inherit their parent's new post
update empathy_comments c
set empathy_post_id = m.new_post_id
from _post_map m
where c.parent_id = m.comment_id;

drop table _post_map;

-- ── 5. Recreate the sync trigger against the new structure ──────
-- BEFORE INSERT: assign empathy_post_id on the row being written.
--   • top-level comment → create a fresh post container
--   • reply             → inherit the parent comment's post
-- BEFORE DELETE: if the deleted row was a top-level comment (i.e. a post's
--   root), remove the now-contentless post container too.
create or replace function sync_empathy_post()
returns trigger language plpgsql security definer
set search_path = public
as $$
declare
  v_post_id text;
begin
  if TG_OP = 'DELETE' then
    if OLD.parent_id is null or OLD.parent_id = '' then
      delete from empathy_posts where id = OLD.empathy_post_id;
    end if;
    return OLD;
  end if;

  if NEW.parent_id is null or NEW.parent_id = '' then
    insert into empathy_posts (id, channel_id, created_at)
    values (gen_random_uuid()::text, NEW.post_id, NEW.created_at)
    returning id into v_post_id;
  else
    select empathy_post_id into v_post_id
    from empathy_comments where id = NEW.parent_id;
  end if;

  NEW.empathy_post_id := v_post_id;
  return NEW;
end;
$$;

create trigger trg_sync_empathy_post
  before insert or delete on empathy_comments
  for each row execute function sync_empathy_post();

grant select, insert, update, delete on empathy_posts to anon, authenticated;


-- ════ 20260805000003_empathy_posts_direct_write.sql ════
-- 20260805000003_empathy_posts_direct_write.sql
-- New kudos now insert directly into empathy_posts (which owns its own
-- author_name/text — no more deriving content from a linked comment row).
-- empathy_comments becomes purely for replies/discussion under a post,
-- linked via empathy_post_id.
--
-- Old data: one post per channel (recipient) — aggregates every historical
-- message that channel ever received. author_name/text are NULL on these
-- (there's no single message to show — the app shows recipient info only).
-- All historical comments (former top-level "kudos" AND their replies) stay
-- exactly as they were and link to that one channel post.

-- ── 1. Drop the now-obsolete sync mechanism ──────────────────────
drop trigger if exists trg_sync_empathy_post on empathy_comments;
drop function if exists sync_empathy_post();

-- ── 2. Posts own their content again ─────────────────────────────
alter table empathy_posts add column if not exists author_name text;
alter table empathy_posts add column if not exists text        text;

-- ── 3. Re-backfill: one post per channel ─────────────────────────
truncate table empathy_posts;

insert into empathy_posts (id, channel_id, author_name, text, created_at)
select gen_random_uuid()::text, post_id, null, null, max(created_at)
from empathy_comments
group by post_id;

update empathy_comments c
set empathy_post_id = p.id
from empathy_posts p
where p.channel_id = c.post_id;

-- ── 4. Move the send_empathy points award to empathy_posts ──────
-- Old trigger (empathy_comments) is superseded — new top-level kudos no
-- longer flow through that table, so it would never fire again anyway.
drop trigger if exists trg_empathy_points on empathy_comments;

create or replace function trg_award_send_empathy_post()
returns trigger language plpgsql security definer
set search_path = public
as $$
begin
  set local row_security = off;

  if NEW.author_name is null or NEW.author_name = '' then
    return NEW;
  end if;

  -- Award only on this author's FIRST post to this channel
  if not exists (
    select 1 from empathy_posts
    where author_name = NEW.author_name
      and channel_id   = NEW.channel_id
      and id != NEW.id
  ) then
    perform award_points(NEW.author_name, 'send_empathy', '', 'ส่ง Empathy ให้เพื่อน');
  end if;

  return NEW;
end;
$$;

drop trigger if exists trg_empathy_points_posts on empathy_posts;
create trigger trg_empathy_points_posts
  after insert on empathy_posts
  for each row execute function trg_award_send_empathy_post();


-- ════ 20260805000004_empathy_posts_id_default.sql ════
-- 20260805000004_empathy_posts_id_default.sql
-- empathy_posts.id had no default — fine while only backfill/trigger code
-- generated ids explicitly, but now the client inserts directly and needs one.
alter table empathy_posts alter column id set default gen_random_uuid()::text;


-- ════ 20260805000005_empathy_posts_rpc_fixes.sql ════
-- 20260805000005_empathy_posts_rpc_fixes.sql
-- New kudos now live in empathy_posts (20260805000003), but two RPCs still
-- only looked at empathy_comments for "who's been praised" / "recent kudos"
-- notifications — new posts would silently never show up. Fix both.

-- ── 1. get_empathy_people — count from empathy_posts, not empathy_comments ──
create or replace function get_empathy_people()
returns table (
  id            text,
  emp_code      text,
  name          text,
  role          text,
  img_url       text,
  img_id        text,
  comment_count bigint,
  last_comment  timestamptz
) language sql security definer as $$
  with channel_stats as (
    select
      channel_id as post_id,
      count(*)                    as comment_count,
      max(created_at)             as last_comment
    from empathy_posts
    group by channel_id
  ),
  merged as (
    select
      coalesce(e.id, cs.post_id)                          as id,
      coalesce(e.emp_code, '')                            as emp_code,
      coalesce(e.name, cs.post_id)                        as name,
      coalesce(e.role, '')                                as role,
      coalesce(ep.img_url, e.img_url, '')                 as img_url,
      coalesce(e.img_id, '')                              as img_id,
      cs.comment_count,
      cs.last_comment
    from channel_stats cs
    left join employees e
      on e.emp_code = cs.post_id or e.id = cs.post_id
    left join empathy_photos ep
      on ep.employee_id = coalesce(e.id, cs.post_id)
  )
  select distinct on (id)
    id, emp_code, name, role, img_url, img_id, comment_count, last_comment
  from merged
  order by id, last_comment desc nulls last;
$$;

-- ── 2. get_notifications — add a branch for empathy_posts ───────
drop function if exists get_notifications(text, integer);

create or replace function get_notifications(p_emp_name text, p_month_idx integer default null)
returns table (
  id     text,
  type   text,
  title  text,
  msg    text,
  "time" text,
  target text,
  color  text
) language sql security definer as $$
  with raw as (

    -- Birthdays this month — ONE row for the whole month
    select
      'bday_month_' || coalesce(p_month_idx, extract(month from now())::integer)::text  as id,
      'birthday'                                                                          as type,
      case
        when count(*) = 1 then min(e.name) || ' มีวันเกิดเดือนนี้! 🎂'
        else              count(*)::text   || ' คน มีวันเกิดเดือนนี้ 🎂'
      end                                                                                 as title,
      string_agg(e.name, ', ' order by e.name)                                           as msg,
      now()                                                                               as ts,
      'bday'                                                                              as target,
      'linear-gradient(135deg,#F9A8D4,#EC4899)'                                          as color
    from employees e
    where e.bd_date is not null
      and e.month_idx = coalesce(p_month_idx, extract(month from now())::integer)
    having count(*) > 0

    union all

    -- Birthday wishes received (last 7 days) — shown only to the birthday person
    select
      'wish_' || bw.id                                          as id,
      'bday_wish'                                               as type,
      bw.from_name || ' อวยพรวันเกิดคุณ! 🎂'                  as title,
      left(coalesce(bw.msg, ''), 120)                           as msg,
      bw.time::timestamptz                                      as ts,
      'bday'                                                    as target,
      'linear-gradient(135deg,#F9A8D4,#EC4899)'                as color
    from birthday_wishes bw
    join employees e on bw.birthday_key = 'bday_' || e.id
    where e.name = p_emp_name
      and bw.time::timestamptz > now() - interval '7 days'

    union all

    -- Recent kudos sent to this person (last 7 days) — legacy empathy_comments
    -- rows (only ever historical now; new top-level kudos no longer land here)
    select
      'emp_' || ec.id                                          as id,
      'kudos'                                                  as type,
      ec.author_name || ' ส่งกำลังใจมาให้! 💝'               as title,
      left(coalesce(ec.text, ''), 120)                         as msg,
      ec.created_at                                            as ts,
      'empathy_' || ec.post_id                                 as target,
      'linear-gradient(135deg,#FDE68A,#F59E0B)'               as color
    from empathy_comments ec
    join employees e2 on (e2.emp_code = ec.post_id or e2.id = ec.post_id)
    where e2.name = p_emp_name
      and ec.created_at > now() - interval '7 days'
      and ec.parent_id is null

    union all

    -- Recent kudos sent to this person (last 7 days) — new post-based writes
    select
      'empost_' || eppost.id                                    as id,
      'kudos'                                                   as type,
      eppost.author_name || ' ส่งกำลังใจมาให้! 💝'            as title,
      left(coalesce(eppost.text, ''), 120)                      as msg,
      eppost.created_at                                         as ts,
      'empathy_' || eppost.channel_id                           as target,
      'linear-gradient(135deg,#FDE68A,#F59E0B)'                as color
    from empathy_posts eppost
    join employees e3 on (e3.emp_code = eppost.channel_id or e3.id = eppost.channel_id)
    where e3.name = p_emp_name
      and eppost.created_at > now() - interval '7 days'
      and eppost.author_name is not null

    union all

    -- Activities open this month
    select
      'act_' || a.id                                           as id,
      'activity'                                               as type,
      a.name || ' ' || coalesce(a.emoji, '')                   as title,
      coalesce(a.loc, 'กิจกรรมประจำเดือน')                    as msg,
      now()                                                    as ts,
      'month_' || a.month_idx::text                            as target,
      'linear-gradient(135deg,#A5B4FC,#6366F1)'               as color
    from activities a
    where a.join_open = true
      and a.month_idx = coalesce(p_month_idx, extract(month from now())::integer - 1) + 1

  )
  select
    id,
    type,
    title,
    msg,
    ts::text  as "time",
    target,
    color
  from raw
  order by ts desc
  limit 50;
$$;


-- ════ 20260805000006_empathy_post_cards_rpc.sql ════
-- 20260805000006_empathy_post_cards_rpc.sql
-- New RPC for the Home page grid: one row PER POST (not aggregated per
-- person) since each empathy_posts row is already a unique entity. A
-- person praised multiple times now appears as multiple distinct cards,
-- each opening its own post detail — unlike get_empathy_people(), which
-- stays as the one-row-per-person aggregate used for the "who to praise"
-- picker grid inside the compose flow.
create or replace function get_empathy_post_cards()
returns table (
  id          text,
  channel_id  text,
  emp_code    text,
  rec_name    text,
  rec_role    text,
  img_url     text,
  img_id      text,
  author_name text,
  text        text,
  created_at  timestamptz
) language sql security definer as $$
  select
    p.id,
    p.channel_id,
    coalesce(e.emp_code, '')            as emp_code,
    coalesce(e.name, p.channel_id)       as rec_name,
    coalesce(e.role, '')                as rec_role,
    coalesce(ep.img_url, e.img_url, '')  as img_url,
    coalesce(e.img_id, '')               as img_id,
    p.author_name,
    p.text,
    p.created_at
  from empathy_posts p
  left join employees e
    on e.emp_code = p.channel_id or e.id = p.channel_id
  left join empathy_photos ep
    on ep.employee_id = coalesce(e.id, p.channel_id)
  order by p.created_at desc;
$$;


-- ════ 20260806000001_post_cards_sort_by_activity.sql ════
-- 20260806000001_post_cards_sort_by_activity.sql
-- Home page grid should bump a post back to the top when it gets a new
-- comment, not just sort by when the post itself was created.
create or replace function get_empathy_post_cards()
returns table (
  id          text,
  channel_id  text,
  emp_code    text,
  rec_name    text,
  rec_role    text,
  img_url     text,
  img_id      text,
  author_name text,
  text        text,
  created_at  timestamptz
) language sql security definer as $$
  select
    p.id,
    p.channel_id,
    coalesce(e.emp_code, '')            as emp_code,
    coalesce(e.name, p.channel_id)       as rec_name,
    coalesce(e.role, '')                as rec_role,
    coalesce(ep.img_url, e.img_url, '')  as img_url,
    coalesce(e.img_id, '')               as img_id,
    p.author_name,
    p.text,
    p.created_at
  from empathy_posts p
  left join employees e
    on e.emp_code = p.channel_id or e.id = p.channel_id
  left join empathy_photos ep
    on ep.employee_id = coalesce(e.id, p.channel_id)
  left join (
    select empathy_post_id, max(created_at) as latest_comment
    from empathy_comments
    where empathy_post_id is not null
    group by empathy_post_id
  ) lc on lc.empathy_post_id = p.id
  order by greatest(p.created_at, coalesce(lc.latest_comment, p.created_at)) desc;
$$;


-- ════ 20261227000001_empathy_posts_owner_policies.sql ════
-- 20261227000001_empathy_posts_owner_policies.sql
-- empathy_posts was writable by anyone holding the anon key. Restrict it:
--   • insert: signed-in only; a linked employee can only post under their own name
--   • update/delete: only the linked employee who wrote the post; update limited to `text`
-- Sessions not linked to an employee (anonymous sign-in) can still post, but cannot
-- edit or delete, and the database cannot verify the name they send.
-- No admin branch on purpose: is_admin() reads user_metadata, which users can set themselves.

create or replace function current_employee_name()
returns text language sql stable security definer
set search_path = public
as $$
  select name from employees where auth_user_id = auth.uid() limit 1;
$$;

revoke all on function current_employee_name() from public;
grant execute on function current_employee_name() to authenticated;

drop policy if exists "public read"   on empathy_posts;
drop policy if exists "public insert" on empathy_posts;
drop policy if exists "author update" on empathy_posts;
drop policy if exists "author delete" on empathy_posts;

create policy "public read" on empathy_posts
  for select using (true);

create policy "public insert" on empathy_posts
  for insert to authenticated
  with check (
    coalesce(author_name, '') <> ''
    and (current_employee_name() is null or author_name = current_employee_name())
  );

create policy "author update" on empathy_posts
  for update to authenticated
  using (author_name = current_employee_name())
  with check (author_name = current_employee_name());

create policy "author delete" on empathy_posts
  for delete to authenticated
  using (author_name = current_employee_name());

revoke insert, update, delete on empathy_posts from anon;
revoke update on empathy_posts from authenticated;
grant update (text) on empathy_posts to authenticated;

commit;

-- Then, from the repo root, with the CLI linked to the same project:
--   supabase migration repair --status applied 20260805000001 20260805000002 20260805000003 \
--     20260805000004 20260805000005 20260805000006 20260806000001 20261227000001
