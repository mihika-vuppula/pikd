-- =============================================================
-- PIKD — MVP Database Schema (Supabase / Postgres)
-- Run this in the Supabase SQL Editor after creating your project.
-- Encodes the MVP spec rules: 2-3 options, one vote change,
-- anonymous votes, 24h auto-close behavior, points gating.
-- =============================================================

-- ---------- ENUMS ----------
create type post_category as enum ('outfit', 'food', 'coffee', 'beauty', 'other');

-- active          : timer running, votes accepted
-- awaiting_close  : timer ended, waiting for poster to mark their pick (24h window)
-- closed          : poster marked their pick (or auto-closed WITH enough votes)
-- expired_unclosed: poster never marked a pick -> lives only on their own profile,
--                   never resurfaces in friends' feeds (per spec note)
create type post_status as enum ('active', 'awaiting_close', 'closed', 'expired_unclosed');

create type friendship_status as enum ('pending', 'accepted', 'declined');

-- ---------- PROFILES ----------
create table profiles (
  id          uuid primary key references auth.users(id) on delete cascade,
  username    text unique not null check (char_length(username) between 3 and 24),
  avatar_url  text,
  bio         text check (char_length(bio) <= 160),
  points      integer not null default 0,          -- denormalized total; source of truth = points_events
  posts_count integer not null default 0,          -- used to gate voting points (must be >= 1)
  created_at  timestamptz not null default now()
);

-- ---------- FRIENDSHIPS ----------
-- One row per request. requester -> addressee.
create table friendships (
  id           uuid primary key default gen_random_uuid(),
  requester_id uuid not null references profiles(id) on delete cascade,
  addressee_id uuid not null references profiles(id) on delete cascade,
  status       friendship_status not null default 'pending',
  created_at   timestamptz not null default now(),
  responded_at timestamptz,
  check (requester_id <> addressee_id),
  unique (requester_id, addressee_id)
);
create index idx_friendships_addressee on friendships(addressee_id) where status = 'pending';

-- ---------- BLOCKS ----------
create table blocks (
  blocker_id uuid not null references profiles(id) on delete cascade,
  blocked_id uuid not null references profiles(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (blocker_id, blocked_id),
  check (blocker_id <> blocked_id)
);

-- ---------- POSTS ----------
create table posts (
  id              uuid primary key default gen_random_uuid(),
  author_id       uuid not null references profiles(id) on delete cascade,
  caption         text check (char_length(caption) <= 200),
  category        post_category not null,
  status          post_status not null default 'active',
  closes_at       timestamptz not null,             -- when the voting timer ends
  auto_expire_at  timestamptz not null,             -- closes_at + 24h: poster's window to mark a pick
  final_option_id uuid,                             -- what the poster actually went with (FK added below)
  created_at      timestamptz not null default now()
);
create index idx_posts_author on posts(author_id, created_at desc);
create index idx_posts_feed on posts(status, closes_at);

-- ---------- POST OPTIONS (2-3 photos) ----------
create table post_options (
  id         uuid primary key default gen_random_uuid(),
  post_id    uuid not null references posts(id) on delete cascade,
  position   smallint not null check (position between 1 and 3),
  image_path text not null,                          -- path in the 'post-photos' storage bucket
  unique (post_id, position)
);

alter table posts
  add constraint fk_final_option
  foreign key (final_option_id) references post_options(id);

-- Enforce the 2-option minimum at post time in the app/edge function
-- (SQL can't easily enforce "at least 2 child rows" without deferred triggers;
--  the create-post edge function inserts post + options in one transaction).

-- ---------- VOTES ----------
-- Anonymous by design: the app NEVER selects voter_id when displaying results.
-- One vote per user per post; can be changed exactly once while timer is live.
create table votes (
  id           uuid primary key default gen_random_uuid(),
  post_id      uuid not null references posts(id) on delete cascade,
  option_id    uuid not null references post_options(id) on delete cascade,
  voter_id     uuid not null references profiles(id) on delete cascade,
  change_count smallint not null default 0 check (change_count <= 1),  -- one change max
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now(),
  unique (post_id, voter_id)
);
create index idx_votes_post on votes(post_id);

-- ---------- COMMENTS (always named) ----------
create table comments (
  id         uuid primary key default gen_random_uuid(),
  post_id    uuid not null references posts(id) on delete cascade,
  author_id  uuid not null references profiles(id) on delete cascade,
  body       text not null check (char_length(body) between 1 and 300),
  created_at timestamptz not null default now()
);
create index idx_comments_post on comments(post_id, created_at);

-- ---------- POINTS LEDGER ----------
-- Every point earned is a row here; profiles.points is kept in sync by trigger.
create table points_events (
  id         uuid primary key default gen_random_uuid(),
  user_id    uuid not null references profiles(id) on delete cascade,
  post_id    uuid references posts(id) on delete set null,
  points     integer not null,
  reason     text not null,                          -- e.g. 'vote', 'fast_vote_bonus'
  created_at timestamptz not null default now()
);
create index idx_points_user on points_events(user_id);

create or replace function apply_points() returns trigger as $$
begin
  update profiles set points = points + new.points where id = new.user_id;
  return new;
end;
$$ language plpgsql security definer;

create trigger trg_apply_points
  after insert on points_events
  for each row execute function apply_points();

-- Keep posts_count in sync (gates point earning: must have posted >= 1)
create or replace function bump_posts_count() returns trigger as $$
begin
  update profiles set posts_count = posts_count + 1 where id = new.author_id;
  return new;
end;
$$ language plpgsql security definer;

create trigger trg_bump_posts_count
  after insert on posts
  for each row execute function bump_posts_count();

-- ---------- REPORTS ----------
create table reports (
  id          uuid primary key default gen_random_uuid(),
  reporter_id uuid not null references profiles(id) on delete cascade,
  target_type text not null check (target_type in ('post', 'comment', 'user')),
  target_id   uuid not null,
  reason      text,
  created_at  timestamptz not null default now()
);

-- ---------- PUSH TOKENS ----------
create table push_tokens (
  user_id    uuid not null references profiles(id) on delete cascade,
  expo_token text not null,
  updated_at timestamptz not null default now(),
  primary key (user_id, expo_token)
);

-- ---------- HELPER: are two users friends? ----------
create or replace function are_friends(a uuid, b uuid) returns boolean as $$
  select exists (
    select 1 from friendships
    where status = 'accepted'
      and ((requester_id = a and addressee_id = b)
        or (requester_id = b and addressee_id = a))
  ) and not exists (
    select 1 from blocks
    where (blocker_id = a and blocked_id = b)
       or (blocker_id = b and blocked_id = a)
  );
$$ language sql stable security definer;

-- =============================================================
-- ROW LEVEL SECURITY
-- =============================================================
alter table profiles      enable row level security;
alter table friendships   enable row level security;
alter table blocks        enable row level security;
alter table posts         enable row level security;
alter table post_options  enable row level security;
alter table votes         enable row level security;
alter table comments      enable row level security;
alter table points_events enable row level security;
alter table reports       enable row level security;
alter table push_tokens   enable row level security;

-- Profiles: readable by everyone (needed for search), writable by owner
create policy "profiles readable" on profiles for select using (true);
create policy "own profile update" on profiles for update using (auth.uid() = id);
create policy "own profile insert" on profiles for insert with check (auth.uid() = id);

-- Friendships: see rows you're part of; create requests as yourself; respond as addressee
create policy "own friendships" on friendships for select
  using (auth.uid() in (requester_id, addressee_id));
create policy "send request" on friendships for insert
  with check (auth.uid() = requester_id);
create policy "respond to request" on friendships for update
  using (auth.uid() = addressee_id);

-- Blocks: manage your own
create policy "own blocks" on blocks for all using (auth.uid() = blocker_id);

-- Posts: author sees all their posts; friends see active/awaiting/closed posts
-- (expired_unclosed is visible ONLY to the author -> never resurfaces for friends)
create policy "read posts" on posts for select using (
  auth.uid() = author_id
  or (are_friends(auth.uid(), author_id) and status <> 'expired_unclosed')
);
create policy "create own post" on posts for insert with check (auth.uid() = author_id);
create policy "author updates post" on posts for update using (auth.uid() = author_id);

-- Options: visible wherever the parent post is visible
create policy "read options" on post_options for select using (
  exists (select 1 from posts p where p.id = post_id
          and (auth.uid() = p.author_id
               or (are_friends(auth.uid(), p.author_id) and p.status <> 'expired_unclosed')))
);
create policy "insert options with own post" on post_options for insert with check (
  exists (select 1 from posts p where p.id = post_id and p.author_id = auth.uid())
);

-- Votes: you can only ever SELECT your own vote row (anonymity!).
-- Aggregate counts come from a security-definer function below.
create policy "read own vote" on votes for select using (auth.uid() = voter_id);
create policy "cast vote" on votes for insert with check (
  auth.uid() = voter_id
  and exists (select 1 from posts p where p.id = post_id
              and p.status = 'active' and p.closes_at > now()
              and are_friends(auth.uid(), p.author_id))
);
create policy "change vote once" on votes for update using (
  auth.uid() = voter_id
  and change_count < 1
  and exists (select 1 from posts p where p.id = post_id
              and p.status = 'active' and p.closes_at > now())
);

-- Comments: named, visible with the post
create policy "read comments" on comments for select using (
  exists (select 1 from posts p where p.id = post_id
          and (auth.uid() = p.author_id
               or (are_friends(auth.uid(), p.author_id) and p.status <> 'expired_unclosed')))
);
create policy "write comment" on comments for insert with check (
  auth.uid() = author_id
  and exists (select 1 from posts p where p.id = post_id
              and (p.author_id = auth.uid() or are_friends(auth.uid(), p.author_id)))
);

-- Points: read your own; leaderboard uses profiles.points (public read)
create policy "read own points" on points_events for select using (auth.uid() = user_id);

-- Reports: insert only
create policy "file report" on reports for insert with check (auth.uid() = reporter_id);

-- Push tokens: own only
create policy "own push tokens" on push_tokens for all using (auth.uid() = user_id);

-- ---------- ANONYMOUS VOTE COUNTS ----------
-- Returns counts per option with NO voter identities.
-- Only returns data once voting is over for non-authors (spec: voter sees
-- only their own selection while live; author also shouldn't see counts live
-- per "no running counts" -> we hide counts for everyone until closes_at).
create or replace function vote_counts(p_post_id uuid)
returns table (option_id uuid, votes bigint) as $$
  select v.option_id, count(*)::bigint
  from votes v
  join posts p on p.id = v.post_id
  where v.post_id = p_post_id
    and p.closes_at <= now()
  group by v.option_id;
$$ language sql stable security definer;

-- =============================================================
-- SCHEDULED JOBS (pg_cron — enable the extension in Dashboard > Database > Extensions)
-- =============================================================
-- 1) Every minute: move ended posts from 'active' -> 'awaiting_close'
-- 2) Every minute: posts past auto_expire_at with no final_option_id:
--      - if they got votes -> 'expired_unclosed' (profile-only, no "went with")
--      - (spec note: do NOT resurface these on friends' feeds)
--
-- select cron.schedule('close-timers', '* * * * *', $$
--   update posts set status = 'awaiting_close'
--   where status = 'active' and closes_at <= now();
-- $$);
--
-- select cron.schedule('expire-unclosed', '* * * * *', $$
--   update posts set status = 'expired_unclosed'
--   where status = 'awaiting_close' and auto_expire_at <= now() and final_option_id is null;
-- $$);

-- =============================================================
-- STORAGE
-- =============================================================
-- Create a bucket named 'post-photos' (public = false).
-- Path convention: {post_id}/{position}.jpg
-- Read photos via createSignedUrl() in the app (1h expiry is fine).
-- Storage policy: allow authenticated INSERT where the first path folder
-- matches a post the user authored.
