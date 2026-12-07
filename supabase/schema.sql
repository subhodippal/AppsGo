-- AppsGo — Supabase schema (schema "appsgo" in OneDB)
-- 1. Run OneDB/platform.sql first (shared helpers such as touch_updated_at).
-- 2. Run this file in Supabase Dashboard → SQL Editor. Safe to re-run.
-- 3. Add "appsgo" under Project Settings → Data API → Exposed schemas.

create schema if not exists appsgo;
grant usage on schema appsgo to anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- Feedback about AppsGo itself or any app / game in its store.
-- Anyone (signed in or not) can send AND read it. Likes / dislikes / 1-5 ratings go through vote_feedback().
-- ---------------------------------------------------------------------------
create table if not exists appsgo.feedback (
  id          uuid primary key default gen_random_uuid(),   -- may also be generated on the client (offline queue)
  user_id     uuid default auth.uid() references auth.users (id) on delete set null, -- null when sent without signing in
  app_id      text not null default '' check (char_length(app_id) <= 80),   -- id from apps.json; '' = AppsGo itself / general
  app_name    text not null default '' check (char_length(app_name) <= 120),
  name        text not null default '' check (char_length(name) <= 80),     -- "your name"
  message     text not null check (char_length(message) between 1 and 2000),
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  deleted     boolean not null default false
);

create index if not exists feedback_app_created_idx on appsgo.feedback (app_id, created_at desc);
create index if not exists feedback_user_idx on appsgo.feedback (user_id);

drop trigger if exists feedback_touch_updated_at on appsgo.feedback;
create trigger feedback_touch_updated_at
  before insert or update on appsgo.feedback
  for each row execute function public.touch_updated_at();

alter table appsgo.feedback enable row level security;

-- Anyone can send feedback. A signed-in sender can only tag it with their own user id.
drop policy if exists feedback_insert on appsgo.feedback;
create policy feedback_insert on appsgo.feedback for insert to anon, authenticated
  with check (user_id is null or user_id = auth.uid());

-- Everyone can read the feedback (it is a public board).
drop policy if exists feedback_select_own on appsgo.feedback;
drop policy if exists feedback_select_all on appsgo.feedback;
create policy feedback_select_all on appsgo.feedback for select to anon, authenticated
  using (not deleted);

grant insert, select on appsgo.feedback to anon, authenticated;
grant all on appsgo.feedback to service_role;

-- ---------------------------------------------------------------------------
-- Votes: one row per (feedback, voter). The voter is a random id the app keeps on the device,
-- so people don't need an account. Closed to direct access: use the two functions below.
--   vote   1 = like, -1 = dislike
--   rating 1..5 = "how useful is this?"
-- ---------------------------------------------------------------------------
create table if not exists appsgo.feedback_votes (
  id          uuid primary key default gen_random_uuid(),
  feedback_id uuid not null references appsgo.feedback (id) on delete cascade,
  voter       text not null check (char_length(voter) between 8 and 64),
  vote        smallint check (vote in (-1, 1)),
  rating      smallint check (rating between 1 and 5),
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);
create unique index if not exists feedback_votes_one_idx on appsgo.feedback_votes (feedback_id, voter);

drop trigger if exists feedback_votes_touch_updated_at on appsgo.feedback_votes;
create trigger feedback_votes_touch_updated_at
  before insert or update on appsgo.feedback_votes
  for each row execute function public.touch_updated_at();

alter table appsgo.feedback_votes enable row level security;   -- no policies: only the functions below (security definer) touch it
grant all on appsgo.feedback_votes to service_role;

-- The board: feedback with its totals, plus what this voter chose. p_app = null → everything.
create or replace function appsgo.feedback_list(p_voter text default '', p_app text default null, p_limit int default 100)
returns table (id uuid, app_id text, app_name text, name text, message text, created_at timestamptz,
               likes int, dislikes int, rating_avg numeric, rating_count int, my_vote smallint, my_rating smallint)
language sql stable security definer set search_path = appsgo as $$
  select f.id, f.app_id, f.app_name, f.name, f.message, f.created_at,
         (count(*) filter (where v.vote = 1))::int,
         (count(*) filter (where v.vote = -1))::int,
         round(avg(v.rating), 1),
         (count(v.rating))::int,
         max(v.vote) filter (where v.voter = p_voter),
         max(v.rating) filter (where v.voter = p_voter)
  from appsgo.feedback f
  left join appsgo.feedback_votes v on v.feedback_id = f.id
  where not f.deleted and (p_app is null or f.app_id = p_app)
  group by f.id
  order by f.created_at desc
  limit least(greatest(p_limit, 1), 200)
$$;

-- Like / dislike / rate. p_vote: 1, -1, 0 (clear) or null (leave as is). p_rating: 1..5 or null (leave as is).
create or replace function appsgo.vote_feedback(p_feedback uuid, p_voter text, p_vote int default null, p_rating int default null)
returns void language plpgsql security definer set search_path = appsgo as $$
begin
  if p_voter is null or char_length(p_voter) not between 8 and 64 then raise exception 'bad voter'; end if;
  if p_vote is not null and p_vote not in (-1, 0, 1) then raise exception 'bad vote'; end if;
  if p_rating is not null and p_rating not between 1 and 5 then raise exception 'bad rating'; end if;
  if not exists (select 1 from appsgo.feedback where id = p_feedback and not deleted) then raise exception 'no such feedback'; end if;
  insert into appsgo.feedback_votes (feedback_id, voter, vote, rating)
  values (p_feedback, p_voter, nullif(p_vote, 0), p_rating)
  on conflict (feedback_id, voter) do update set
    vote   = case when p_vote is null then appsgo.feedback_votes.vote else nullif(p_vote, 0) end,
    rating = coalesce(p_rating, appsgo.feedback_votes.rating);
end $$;

revoke all on function appsgo.feedback_list(text, text, int) from public;
revoke all on function appsgo.vote_feedback(uuid, text, int, int) from public;
grant execute on function appsgo.feedback_list(text, text, int) to anon, authenticated, service_role;
grant execute on function appsgo.vote_feedback(uuid, text, int, int) to anon, authenticated, service_role;
