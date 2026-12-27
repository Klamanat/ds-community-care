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
