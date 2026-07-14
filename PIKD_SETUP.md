# Pikd — From Zero to Running MVP

Stack: **Expo (React Native + TypeScript, expo-router) + Supabase + Expo Push Notifications + EAS Build**

Why this stack: one codebase ships to both App Store and Play Store; Supabase gives you Postgres, auth, photo storage, realtime, and scheduled jobs in one free-tier service with no server to maintain; EAS handles store builds without a Mac requirement for Android.

---

## 0. Prerequisites (one-time)

```bash
# Check you have these; install if missing
node --version        # need 18+ (install via nvm or nodejs.org)
git --version
brew install gh       # GitHub CLI (macOS)
gh auth login         # follow prompts, choose HTTPS + browser login
npm install -g eas-cli
```

Accounts you'll need (all free to start):
- github.com
- supabase.com
- expo.dev

---

## 1. Create the project + GitHub repo

```bash
cd ~/dev   # or wherever you keep projects
npx create-expo-app@latest pikd
cd pikd

git init
git add -A
git commit -m "chore: initial expo scaffold"
gh repo create pikd --private --source=. --remote=origin --push
```

The default template already includes TypeScript and expo-router. Verify it runs:

```bash
npx expo start
# press i for iOS simulator, or scan the QR with Expo Go on your phone
# This is an Expo SDK 54 project using expo-router — check whether the router root is app/ or src/app before creating screens.
# All dependencies must be installed with npx expo install (not plain npm install) so versions match SDK 54, and don't upgrade the Expo SDK.
```

## 2. Install dependencies

```bash
npx expo install @supabase/supabase-js @react-native-async-storage/async-storage \
  expo-image-picker expo-image expo-notifications expo-secure-store \
  react-native-url-polyfill expo-image-manipulator
```

- `expo-image-picker` — pick/take the 2–3 option photos
- `expo-image-manipulator` — resize/compress before upload (do this always; phone photos are huge)
- `expo-image` — fast image rendering + pinch-zoom support via gestures
- `expo-notifications` — push
- `expo-secure-store` / `async-storage` — Supabase session persistence

## 3. Create the Supabase project

1. supabase.com → New project → name it `pikd`, pick a strong DB password, region `us-east-1` (closest to Chicago with best latency/cost balance).
2. **SQL Editor** → paste the entire contents of `schema.sql` → Run.
3. **Database → Extensions** → enable `pg_cron`, then run the two `cron.schedule` blocks at the bottom of `schema.sql` (uncommented).
4. **Storage** → New bucket → name `post-photos`, public **off**.
5. **Authentication → Providers** → Email is on by default. Turn ON "Confirm email" later; for dev, leave it off so signup is instant.
6. **Project Settings → API** → copy the Project URL and anon key.

## 4. Wire Supabase into the app

Create `.env`:

```
EXPO_PUBLIC_SUPABASE_URL=https://YOURPROJECT.supabase.co
EXPO_PUBLIC_SUPABASE_ANON_KEY=eyJ...
```

Add `.env` to `.gitignore` (the anon key is safe-ish to expose but keep the habit).

Create `lib/supabase.ts`:

```ts
import 'react-native-url-polyfill/auto';
import AsyncStorage from '@react-native-async-storage/async-storage';
import { createClient } from '@supabase/supabase-js';

export const supabase = createClient(
  process.env.EXPO_PUBLIC_SUPABASE_URL!,
  process.env.EXPO_PUBLIC_SUPABASE_ANON_KEY!,
  {
    auth: {
      storage: AsyncStorage,
      autoRefreshToken: true,
      persistSession: true,
      detectSessionInUrl: false,
    },
  }
);
```

## 5. Folder structure

```
pikd/
  app/                      # expo-router screens
    (auth)/
      sign-in.tsx
      sign-up.tsx           # includes 13+ age gate
      forgot-password.tsx
    (tabs)/
      _layout.tsx           # feed | + | profile tab bar
      index.tsx             # FEED (urgent / closing soon / mixed zones)
      profile.tsx           # points, active posts, recent 5, archive
    post/
      new.tsx               # create decision (photos, caption, category, timer)
      [id].tsx              # vote screen (live) / results detail (closed)
    friends/
      index.tsx             # search, requests
  components/
    PostCard.tsx            # feed card (live + result variants)
    OptionPhoto.tsx         # tappable option w/ selected pill, zoom
    TimerPill.tsx           # countdown chip (red under 10m, amber under 30m)
    VoteBar.tsx             # results bar
  lib/
    supabase.ts
    feed.ts                 # feed query + bucket sorting logic
    points.ts
    notifications.ts        # expo push token registration
  constants/
    theme.ts                # CSS-variable-style tokens (dark mode ready per spec)
  supabase/
    schema.sql              # keep the schema in the repo
    functions/              # edge functions live here later
```

Commit checkpoint:

```bash
git add -A && git commit -m "feat: supabase client, env, project structure" && git push
```

## 6. Build order (maps to your MVP spec)

Build vertically — each step is testable on your phone before moving on:

1. **Auth** — sign up (with 13+ date-of-birth gate), sign in, reset, profile row creation on signup, account deletion in settings.
2. **Friends** — username search, send/accept/decline requests.
3. **Create post** — photo picker (min 2, max 3 enforced in UI), category chips, timer presets + custom, upload compressed images to `post-photos/{postId}/{n}.jpg`, insert post + options.
4. **Feed** — one query for visible posts, then bucket client-side: urgent (<10 min), closing soon (<a few hrs), mixed zone (active long timers + results <24h old). Expired-unclosed posts never appear here (RLS already blocks them for friends).
5. **Voting** — tap to select, submit pick, change once (the `change_count` column + RLS enforce this server-side), optional comment. Show only the user's own pick while live — the `vote_counts()` SQL function returns nothing until the timer ends, so anonymity/no-running-counts is enforced by the database, not just the UI.
6. **Results** — feed card (thumbnails, winner star, one-line summary) + detail page (bars via `vote_counts()`, named comments, "you picked X", points earned). Poster's "close with option N" band on their own ended posts.
7. **Points** — insert `points_events` on vote submit from an edge function (checks `posts_count >= 1`, computes speed bonus from `closes_at - now()` vs timer length). Leaderboard = friends sorted by `profiles.points`.
8. **Profile** — stats row, active posts with "close it" prompt, recent 5, "load more" archive.
9. **Safety** — report button (inserts to `reports`), block user (blocks table already hides content via `are_friends()`).
10. **Notifications** — register Expo push token on login; edge functions send pushes for: friend posted, your post closing soon, your post closed. (Supabase DB webhooks or cron → Expo push API.)

## 7. Testing on your phone

- Daily dev: **Expo Go** app (instant, no build).
- Push notifications need a **development build**: `eas build --profile development --platform ios` (and android). Do this once you reach step 10.

## 8. Shipping to the stores (later, but so you know)

```bash
eas build --platform all --profile production
eas submit --platform ios       # needs Apple Developer account ($99/yr)
eas submit --platform android   # needs Google Play Console ($25 one-time)
```

Store review notes: because it's a social app with user content, both stores will require your report/block features (you have them), a privacy policy URL, and account deletion (you have it). The 13+ age gate keeps you out of COPPA territory but Apple will still ask for an age rating questionnaire.

## 9. Deferred deliberately (resist adding these to MVP)

Close friends tier, public posts, all AI features, tiered notifications, night mode toggle (but keep using theme tokens from `constants/theme.ts` from day one so it's a flip later), personality stats, brand anything.
