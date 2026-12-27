-- 20261227000001_empathy_posts_session_policies.sql
-- empathy_posts was writable without any session. Restrict it:
--   * insert/update/delete need a session (anonymous sign-in counts)
--   * update is limited to the `text` column (no changing sender or recipient)
-- Deliberately NOT limited to the post owner: most employees log in without a passcode,
-- so the database cannot tell who they are. Revisit once passcodes are mandatory.

drop policy if exists "public read"   on empathy_posts;
drop policy if exists "public insert" on empathy_posts;
drop policy if exists "author update" on empathy_posts;
drop policy if exists "author delete" on empathy_posts;

create policy "public read" on empathy_posts
  for select using (true);

create policy "public insert" on empathy_posts
  for insert to authenticated
  with check (coalesce(author_name, '') <> '');

create policy "author update" on empathy_posts
  for update to authenticated using (true) with check (true);

create policy "author delete" on empathy_posts
  for delete to authenticated using (true);

revoke insert, update, delete on empathy_posts from anon;
revoke update on empathy_posts from authenticated;
grant update (text) on empathy_posts to authenticated;
