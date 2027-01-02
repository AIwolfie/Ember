# Ember for Android · Search, Home and recommendations

## Scope and evidence

This review traces the Flutter screens, HomeBloc, local scoring and feedback, and the Android catalog bridge. It uses published studies for design direction and synthetic examples for regression tests. No production queries, user histories or listening sessions were collected. The papers do not establish Ember's optimal scoring weights or measure the outcome of this redesign.

## Search

[Search Mindsets](https://research.atspotify.com/publications/search-mindsets-understanding-focused-and-non-focused-information-needs-in-music-search) combines logs with survey responses. A known target is common, but a meaningful group arrives with an open-ended need. [Interviews about music search](https://research.atspotify.com/publications/just-give-me-what-i-want-how-people-use-and-evaluate-music-search) also show why effort and perceived success depend on that intent.

- Preserve Ember's immediate library matches, exact-match promotion, bounded network queue and stale-response protection. A tap on an instant result should be remembered just like a successful submission. Typing prefixes should stay private to that search.
- Ember's fixed filter row lacks Albums, despite [catalog support](https://ytmusicapi.readthedocs.io/en/latest/reference/search.html). Use a scrollable single-selection row, keep grouped results in order of their best match, and distinguish playing a song from opening an artist, album or playlist. The bridge can put a browse identifier in the videoId field.
- Offer a small set of editable activity and mood searches. They should issue no queries until tapped. This is a simple local alternative inspired by [research on exploratory suggestions](https://www.research.atspotify.com/2023/10/graph-learning-for-exploratory-query-suggestions-in-an-instant-search-system). No personal model or live trending claims are needed.
- Distinguish empty results from a failed request. Preserve useful matches during a network error and make retry possible without retyping.

## Home

[Spotify's study of homepage intent](https://research.atspotify.com/2021/7/user-intents-and-satisfaction-with-slate-recommendations) distinguishes quick selection and deeper browsing. [Deezer's carousel research](https://arxiv.org/abs/2009.06546) highlights how placement and visibility shape interactions. A lower shelf receiving fewer clicks does not establish dislike.

- Show compact replays first when available. Use readable track rows for Quick picks, distinct artwork for mixes and round portraits for artists. Remove redundant uppercase captions. Derive featured names from surviving tracks. Artist discovery can use suggested names before there is listening history.
- Keep one row for moods and a clear route back. [YouTube Music's guide](https://support.google.com/youtubemusic/answer/13401025?hl=en) gives a product example of activity and mood entry points. Retain the existing toolbar refresh indicator, list position and visible results during a same-feed refresh.
- Check small screens, large text, labels, touch targets and contrast using [Flutter's accessibility guidance](https://docs.flutter.dev/ui/accessibility/accessibility-testing). Exercise real scrolling and controls with widget tests. Device accessibility services and keyboard behavior still merit Android testing.

## Recommendations

Ember already retrieves candidates, scores them and applies artist limits. [Google's re-ranking guide](https://developers.google.com/machine-learning/recommendation/dnn/re-ranking) explains why freshness, diversity and filters also belong at the final selection step. [Research on repeated listening](https://arxiv.org/abs/2408.16578) gives a reason to distinguish deliberate replay from repeated discovery.

- The original ranking deducted 45 points per lifetime early skip. A first-place source vote is about 27 points and the completion bonus caps at 14. Two accidental skips could dominate years of listening. [Research on explicit feedback](https://www.research.atspotify.com/2021/10/let-me-ask-you-this-how-can-a-voice-assistant-elicit-explicit-user-feedback) discusses ambiguity in implicit signals. Bound the penalty, reduce it as completions accumulate and decay old evidence. Keep a short session cooldown. A mute or dismissal should take effect immediately, including on already rendered shelves.
- Penalize recently displayed discovery items on an explicit refresh only. Keep them eligible when supply is limited. Retain repeat listening, direct search and the existing autoplay exclusions. Use each mix's own anchor artist. Keep generic radio out of mood retrieval when mood-specific songs exist.
- Deduplicate across the whole assembled page, including nested mixes. Prefer earlier shelves, compare song IDs and normalized title plus primary artist, and preserve distinct live recordings and remixes. Never spend a candidate on a mix discarded for being too short.
- Validate with deterministic fixtures for multiple uploads, narrow catalogs, aging and recovery, collaborators, cache reads, late results, empty states and page navigation. To evaluate real impact later, compare matched tasks such as finding an album, resuming a favorite, discovering a new artist and reversing an unwanted suggestion. Measure successful choices, visible repeat rate and artist coverage separately. No live experiment is part of this change.

## Local scoring choices

These are starting values for Ember, chosen relative to its existing source and completion weights. They have not been fitted to production behavior.

| Signal | How Ember now handles it |
| --- | --- |
| One recent early skip, no completions | Deduct 16 points. A track that has only ever been skipped cannot seed the replay shelves. It remains eligible for discovery. |
| Two recent early skips, no completions | Deduct 24 points. A source's first choice contributes about 27 points. |
| Two early skips followed by eight completions | Deduct 4.8 points before aging. The existing completion bonus contributes 14 points. |
| Older playback evidence | Halve the penalty every 45 days since the last recorded play. The database does not keep a separate last-skip timestamp in the aggregate. |
| Repeated discovery on manual refresh | Deduct 28 points for each song in the previous Quick picks or primary mood mix. An alternative with similar relevance can move up. Small catalogs can still repeat. |
| Explicit feedback | Hide the dismissed video ID or muted artist, including featured credits, on Home. The catalog remains available for direct searches. |

The skip deduction is `48 × skips / (skips + 2 × completions + 2) × 0.5^(days / 45)`. For new data, track and artist feedback should be evaluated separately. An early skip also contributes to the existing short artist cooldown. Charts retain their source order after duplicate and feedback filtering.

## Checks in this workspace

| Test file | What the fixtures exercise |
| --- | --- |
| [Search](../mobile/test/search_screen_test.dart) | Burst typing, paste, recent searches, album navigation, retry with saved matches, Android touch targets, labels and mood selection at 320 × 640 with doubled text |
| [Home layouts](../mobile/test/home_layout_test.dart) | Every shelf at the same narrow size, swipe and playback index, labels, touch targets, album exclusion from mixed queues, retry and returning from a mood |
| [Refresh](../mobile/test/home_refresh_test.dart) | One toolbar spinner, retained list and search focus |
| [Feed assembly](../mobile/test/home_feed_test.dart) | Variant handling across shelves, discarded short mixes, repeat eligibility and skip recovery |
| [Playback and discovery](../mobile/test/playback_and_discovery_test.dart) | A late catalog response after a hide and a mute, delayed artist cards, independent mood refresh with only two additional tracks, and overlapping pulls |

Flutter previews used fictional track metadata, placeholder artwork and a local test font. They check composition and spacing. They cannot establish perceived recommendation quality, actual network latency or how a screen reader announces each gesture on a phone.
