# Ember Recommendation System: Audit, Issues & YouTube Music V2 Blueprint

This document provides a full technical audit of Ember's current recommendation pipeline across Flutter (`ember_flutter`) and Python (`ember`), explains why recommendations currently feel repetitive or disconnected from actual listening habits, and defines a concrete V2 architecture to deliver a YouTube Music-grade experience.

---

## 1. Current Architecture Overview

Ember's current recommendation flow spans both Dart and Python:

- **Storage & History (`ember_flutter/lib/services/database_service.dart`, `ember_flutter/lib/blocs/storage/storage_bloc.dart`):** Stores `play_history`, `favorites`, `playlists`, `playlist_tracks`, `search_history`, `downloads`, and `cache` in SQLite (`ember_storage.db`).
- **On-Device Scorer (`ember_flutter/lib/services/recommender_service.dart`):** Builds `_artistAffinityCache`, invokes Python's co-occurrence graph builder, fetches related tracks via `PythonService.similar()`, merges random favorites, and ranks candidates with linear heuristics.
- **Session Graph Builder (`ember/recommendation_engine.py`):** Exposes `build_cooccurrence_matrix()` / `analyze_history()` (exposed via `android_api.py` and `MainActivity.kt`) to group history into 30-minute listening sessions and compute normalized artist-to-artist co-occurrence scores.
- **Mood Mixes (`ember_flutter/lib/services/ai_recommendation_service.dart`):** Combines `PythonService.search("$mood songs")` with `RecommenderService.getRecommendations()`, caching each mood locally for 12 hours.
- **Home Feed & Autoplay Consumers (`ember_flutter/lib/screens/home/bloc/home_bloc.dart`, `ember_flutter/lib/blocs/audio/audio_bloc.dart`):** Populates Home shelves (`Quick Picks`, `Your Top Artists`, unauthenticated YTMusic home shelves) and appends up to 10 tracks to the playback queue via `_checkAndLoadRadio()`.

---

## 2. Verified Issues & Root Causes in the Current System

### 2.1 Broken Timestamp Telemetry Breaks Both Decay & Session Clustering
- **Where:** `DatabaseService.getPlayHistory()` (`database_service.dart:212-218`), `RecommenderService.initializeAffinities()` (`recommender_service.dart:24-36`), `build_cooccurrence_matrix()` (`recommendation_engine.py:22-52`).
- **Root Cause:** `addPlayHistory()` stores `timestamp` in a SQLite column while `trackData` JSON holds only track metadata (`videoId`, `title`, `artist`, etc.). When `getPlayHistory()` reads rows back, it decodes only `trackData` and drops the `timestamp` column.
- **Impact:**
  1. In `RecommenderService.initializeAffinities()`, `track['timestamp']` is always `null`, so `ts` falls back to `now`. `daysOld` is always `0` and **30-day recency decay never triggers**.
  2. In `recommendation_engine.py`, `get_ts(track)` always returns `0`. Therefore `ts - last_ts <= 1800000` is always `True`, collapsing **all historical plays ever recorded into one giant session**. The item-item co-occurrence graph becomes noisy all-to-all links rather than true session transitions.

### 2.2 Play History Recording Gaps & Lossy Storage
- **Where:** `DatabaseService.addPlayHistory()` (`database_service.dart:185-210`), `StorageAddPlayHistory` callers (`playlist_screen.dart`, `shared_ui.dart`), `AudioBloc` (`audio_bloc.dart`), `downloads_screen.dart`, `history_screen.dart`, `library_screen.dart`.
- **Root Cause:**
  1. `StorageAddPlayHistory` is dispatched only on specific UI taps (`playlist_screen.dart` and `shared_ui.dart`). Songs played via **Autoplay, Next/Previous buttons, MiniPlayer swipes, Downloads, History, or Library Recents** are never logged.
  2. `play_history` enforces `videoId TEXT UNIQUE` with `ConflictAlgorithm.replace` and deletes rows past **50 tracks**. Playing a favorite song 40 times collapses to a single row (`weight = 1`), identical to a track clicked once by accident.
  3. There is **no implicit feedback**: no listen duration, no completion ratio, no skip tracking, and no negative ("Not Interested" / dislike) signal. A song skipped after 4 seconds boosts its artist just like a song played on repeat.

### 2.3 Cold-Start Artist Picks Are Silently Discarded
- **Where:** `RecommenderService.saveColdStartArtists()` (`recommender_service.dart:76-86`) and `RecommenderService.initializeAffinities()` (`recommender_service.dart:18-62`).
- **Root Cause:**
  1. Line 83 writes `DatabaseService.instance.setCache('affinity_boost_\$name', '10.0')` with an escaped `\$`, overwriting the exact same literal cache key `'affinity_boost_$name'` for every artist.
  2. `initializeAffinities()` never reads `affinity_boost_*` entries back from SQLite, so cold-start onboarding artist preferences vanish after app restart.
  3. `_buildGraphInBackground()` also logs literal `\$e` on failure (line 72).

### 2.4 Dead Co-Occurrence Branch & Stale In-Session Affinities
- **Where:** `RecommenderService.getRecommendations()` (`recommender_service.dart:89-90, 155-160`), `AudioBloc._checkAndLoadRadio()` (`audio_bloc.dart:826`), `HomeBloc._onLoadRequested()` (`home_bloc.dart:103`).
- **Root Cause:**
  1. The co-occurrence graph boost (`if (currentArtist != null && _affinityGraph.containsKey(currentArtist))`) is **dead code**: neither `AudioBloc`, `HomeBloc`, nor `AiRecommendationService` passes `currentArtist`.
  2. `RecommenderService.initializeAffinities()` runs only once per session (unless visiting `HistoryScreen`), so songs played or favorited during the session do not update `_artistAffinityCache` or `_affinityGraph` until app restart (now partially mitigated on explicit Home pull-to-refresh).

### 2.5 Flattened Position Bias, Weak Consensus, & Missing Artist Normalization
- **Where:** `RecommenderService.getRecommendations()` (`recommender_service.dart:125-193`).
- **Root Cause:**
  1. **Index flattening distortion:** Multiple `similar()` calls are appended into one flat `candidates` list and scored by `100.0 - (i * 1.5)`. With 25 tracks per seed, Seed #3's #1 match starts at `100 - 50 * 1.5 = 25.0`, losing to Seed #1's #25 worst match (`64.0`).
  2. **Negligible fusion bonus:** Duplicate matches across seeds only add `+1.0` (`score[vId] += 1.0`), which is smaller than a single rank step (`1.5`), instead of strongly rewarding multi-seed consensus.
  3. **Exact artist string matching:** Collaborative/multi-artist strings like `"Arijit Singh, Pritam"` or `"Rick Astley - Topic"` fail exact map lookups against `"Arijit Singh"` or `"Rick Astley"`.
  4. **Direct favorite injection:** Mixing up to 5 random `favorites` directly into `candidates` causes `Quick Picks` and Radio queues to repeatedly recycle saved songs rather than surfacing fresh discovery.
  5. **Soft penalty without hard exclusion:** `recentVideoIds` subtracts `200.0`, but tracks are never removed. When candidate pools are small or already queued in `AudioBloc.state.queue`, recently played or already-queued tracks still get appended back into Autoplay.
  6. **No artist diversity cap:** High `_artistAffinityCache[artist]` values allow a single artist to monopolize the top 10–15 slots consecutively.

### 2.6 Generic Unauthenticated Home Feed & Inefficient Shelf Construction
- **Where:** `HomeBloc._onLoadRequested()` (`home_bloc.dart:71-158`), `PythonService.getHome()` (`python_service.dart:147`), `MainActivity.kt:74`, `android_api.py:121-157`, `catalog.py:360-394`.
- **Root Cause:**
  1. `PythonService.getHome()` passes `recent_ids_str`, but `MainActivity.kt` calls `get_home` with zero arguments and `android_api.py` ignores `*args, **kwargs`. Without authentication, `ytmusicapi.get_home()` returns generic regional charts.
  2. `HomeBloc` throws up to **6 uncached `PythonService.search(name, filterType: 'artists')` calls** on every Home load to render `Your Top Artists`, deriving artist names from `recs` rather than the user's true top taste profile.
  3. `AiRecommendationService.getAiMix()` relies on keyword search (`"$mood songs"`) instead of curated YouTube Music mood playlists (`ytmusicapi.get_mood_categories()` / `get_mood_playlists()`).

---

## 3. Target Architecture: YouTube Music-Grade Recommendation V2

To match YouTube Music's relevance, freshness, and "never-repeats / always-right-vibe" flow, Ember should move to a **4-layer hybrid architecture**: local implicit telemetry -> multi-source YTMusic retrieval -> Python session/graph scoring -> Dart real-time context & diversity re-ranking.

```
[Playback / UI Events] ──> [Implicit Telemetry DB (play_events + track_stats + feedback)]
                                      │
          ┌───────────────────────────┴───────────────────────────┐
          ▼                                                       ▼
[Python Taste Engine (Chaquopy)]                     [YTMusic Graph Retrieval (catalog.py)]
 - Ordered Markov transition matrix                   - get_watch_playlist(videoId, radio=True)
 - Normalized multi-artist co-occurrence              - get_song_related(browseId)
 - TF-IDF / token similarity (title, genre, mood)     - get_artist() top tracks & new releases
 - Time-of-day affinity buckets                       - get_mood_categories() & get_mood_playlists()
          │                                                       │
          └───────────────────────────┬───────────────────────────┘
                                      ▼
                     [Dart Real-Time Ranker & QueueDirector]
                      - Per-seed RR/NDCG + multi-seed consensus
                      - Negative skip / dislike demotion
                      - 70/30 Exploit-Explore & Artist Diversity Cap (MMR)
                      - Contextual Home Shelves + Live Autoplay Steering
```

---

## 4. What New Features & Upgrades We Should Add

### 4.1 Rich Implicit Feedback & Behavioral Telemetry (`database_service.dart` Schema v2)
Upgrade SQLite (`version: 2` with safe non-destructive migration) to capture *how* users actually listen:
1. **`play_events` table (append-only session log, capped e.g. 2,000 events):**
   - Columns: `id`, `videoId`, `artistNormalized`, `title`, `startedAt`, `playedMs`, `durationMs`, `completionRatio`, `source` (`home`, `search`, `playlist`, `autoplay`, `radio`), `skippedEarly` (`playedMs < 20000` and `completionRatio < 0.25`), `isNight`, `timeBucket` (`morning`, `afternoon`, `evening`, `night`).
   - Logged centrally from **`AudioBloc`** whenever a track transitions or pauses/completes so **100% of plays** (including lock-screen autoplay, mini-player swipes, downloads, and playlists) feed the recommender accurately.
2. **`track_stats` table (per-track aggregates):**
   - `playCount`, `completeCount`, `earlySkipCount`, `repeatPlayCount`, `lastPlayedAt`, `affinityScore`.
3. **`track_feedback` table (explicit signals):**
   - `status`: `'like' | 'dislike' | 'not_interested'` + optional artist-level mute (`muted_artists`).
   - Expose `"Not interested"` in track menus and player overflow sheets for instant negative filtering.
4. **`artist_affinity_boosts` (or normalized cache):**
   - Persist onboarding picks cleanly per artist key (with timestamps and gradual decay once real listening history grows).

### 4.2 True Multi-Source Candidate Retrieval (`catalog.py` & `android_api.py`)
Leverage underused `ytmusicapi.YTMusic` endpoints verified available in Ember's bundled dependency (`ytmusicapi >= 1.7.0`):
1. **`watch + radio=True` (`get_watch_playlist(videoId=seed, radio=True, limit=30)`):** Uses YTMusic's continuous Radio ranking rather than a static watch list.
2. **Song Related Graph (`get_song_related(browseId)`):** Calling `get_watch_playlist` returns a `related` browse ID containing YTMusic's curated **"You might also like"**, **"Similar artists"**, and **"Recommended playlists"** shelves — ideal for deep discovery beyond repetitive top hits.
3. **Artist Deep Cuts & New Releases (`get_artist()`):** Sample up to 2 top-affinity artists periodically to fetch albums/singles/top songs not yet in user's history ("New releases from your artists" + "Deep cuts").
4. **Native YTMusic Mood Playlists (`get_mood_categories()` & `get_mood_playlists(params)`):** Replace raw `"$mood songs"` search queries in `AiRecommendationService` with real YTMusic mood playlists, then re-rank those tracks by the user's personal artist/vibe affinities.

### 4.3 Smarter Python Sequence & Taste Modeling (`recommendation_engine.py`)
Upgrade `recommendation_engine.py` from unweighted undirected co-occurrence to behavioral modeling:
1. **Artist Normalization & Splitting:** Strip `"- Topic"`, split collaborators (`","`, `"&"`, `"feat."`, `"ft."`), and track both track-level (`videoId -> videoId`) and artist-level graphs.
2. **Directed Session Transitions (Markov Bigrams + Decay):** Model `A -> B` transition probability within 30-minute sessions, weighted by `completionRatio * exp(-daysOld / 21)` and penalized when `B` was skipped early after `A`.
3. **Taste Cluster Vectors:** Group a user's top tracks/artists into **2–4 distinct taste clusters** (for example: Lo-Fi/Chill vs Bollywood Acoustic vs Workout EDM) so Home can generate cohesive **Daily Mix 1 / 2 / 3** instead of blending incompatible genres into one messy list.
4. **Light Content Similarity (No Heavy ML Deps):** Use pure-Python token/trigram + duration + artist overlap scoring for offline fallback / downloaded library radio when network is unavailable.

### 4.4 Two-Stage Scoring, Diversity & Anti-Repetition in Dart (`RecommenderService`)
Replace `100 - i * 1.5` with a balanced scoring pipeline:
1. **Normalized Per-Seed Rank:** Score each candidate within seed `s` as `seedWeight[s] * (1.0 / (rankInSeed + 3))` so every seed contributes fairly regardless of concatenation order.
2. **Multi-Seed Consensus Bonus:** Tracks appearing across 2+ distinct seed radios receive a multiplicative bonus (`+25 * (seedAppearances - 1)`).
3. **Continuous Engagement Signal:**
   - `+3.5 * completeCount` (strong positive)
   - `+6.0` for favorited artist / `+4.0` for playlist artist (diminishing returns via `log(1 + count)` so 100 songs from one artist don't crush everything else)
   - `-40.0 * earlySkipCount` (strong skip aversion)
   - **Hard drop (`excludeIds`):** Tracks marked `dislike`/`not_interested`, tracks already in `AudioBloc.state.queue`, and tracks heard within a configurable cooldown (e.g. last 6 hours or last 25 plays).
4. **Contextual Time-of-Day Weighting:** Compute affinity modifiers per `timeBucket` (`morning`, `afternoon`, `evening`, `night`) so morning routines vs late-night sessions automatically adapt without user configuration.
5. **Maximal Marginal Relevance (MMR) / Diversity Re-Ranker:**
   - Enforce a **sliding-window artist cap** (at most 1 track per artist in any 4-track window, max 2–3 per artist in a 16-track shelf).
   - Enforce a **Discovery Mix Ratio (~70% familiar vibe / ~30% new-artist discovery)** via epsilon-style interleaving so Ember always introduces fresh artists similar to what you like.

### 4.5 Dynamic Continuous Autoplay (`AudioBloc` Queue Steering)
Upgrade `_checkAndLoadRadio()` (`audio_bloc.dart`):
1. **Multi-Seed Context:** Pass `[lastCompletedTrack, previousTrack, ...topSessionTracks]` + `currentArtist` + `excludeIds` (current `state.queue` + recent cooldown plays).
2. **Live Session Steering:** If the user skips the current autoplay track in `< 20s`, record `skippedEarly = true`, down-rank that sub-cluster for the current session, and immediately re-seed upcoming unloaded queue tail tracks toward tracks closer to the last **completed** track.
3. **Start Radio Action:** Expose `"Start Radio"` on any song, artist, or Home card using `get_watch_playlist(..., radio=True)` + live steering.

### 4.6 YouTube Music-Style Personalized Home Shelves (`HomeBloc` & `HomeScreen`)
Evolve Home from generic YTMusic trending shelves + 1 local `Quick Picks` grid into personalized, scannable sections:
1. **Quick Picks (16 tracks, 4x4 swipeable grid):** Fresh multi-seed discovery + familiar high-completion picks with artist diversity capping.
2. **Listen Again (Horizontal Carousel):** Tracks the user loved or completed multiple times that have cooled down (> 48h since last play) — never generic trending tracks.
3. **Mixed for You (Daily Taste Clusters):** 2–3 themed mixes seeded by the user's detected listening clusters (computed locally without extra network latency via cached graph).
4. **Because You Listened to `<Recent Artist/Track>`:** Anchor shelf built from `get_song_related` / `get_watch_playlist(radio=True)` for the most recently completed song.
5. **Your Top Artists:** Ranked directly from normalized `_artistAffinityCache` (splitting collaborators and applying recency decay) and cached locally (`artist_card_<name>`) instead of firing 6 redundant search queries on every refresh.
6. **Time-of-Day Greeting & Contextual Banner:** e.g., *"Late Night Vibes"*, *"Morning Focus"*, *"Evening Wind Down"* backed by `timeBucket` affinities.

---

## 5. Phased Implementation Plan & Quality Metrics

| Phase | Scope | Key Deliverables | Success Metric |
|---|---|---|---|
| **Phase 1: Telemetry & Hygiene** | SQLite schema v2 + `AudioBloc` logging + artist normalization | Log 100% of plays with `playedMs`/`completionRatio`; fix onboarding boost persistence; hard-exclude queue/disliked tracks | Zero dropped timestamps; session clustering matches real 30-min gaps |
| **Phase 2: Retrieval & Ranking** | `catalog.py` (`radio=True`, `get_song_related`, moods) + MMR ranker | Multi-seed normalized ranking, consensus boost, artist diversity cap, skip penalty | Max 2 songs per artist in `Quick Picks`; 0 recent duplicates in Radio |
| **Phase 3: Personalized Home & Clusters** | Taste clustering in `recommendation_engine.py` + `HomeBloc` shelves | `Listen Again`, `Mixed for You`, `Because You Listened to X`, cached `Top Artists` | < 1.5s Home refresh cache hit; distinct mixes per taste cluster |
| **Phase 4: Live Queue Steering & Offline Radio** | `AudioBloc` adaptive re-seeding + offline content fallback | Early-skip triggers live queue adaptation; downloaded-library similarity radio offline | Track skip rate drops; seamless offline/online Radio |
