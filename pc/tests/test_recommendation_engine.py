import json
import time

from ember.recommendation_engine import (
    analyze_taste_profile,
    build_cooccurrence_matrix,
    build_taste_profile,
    normalize_artist_name,
    split_artists,
)


def test_artist_normalization_and_splitting():
    assert normalize_artist_name("Rick Astley - Topic") == "Rick Astley"
    assert normalize_artist_name("Unknown Artist") == ""
    assert split_artists("Arijit Singh, Pritam & Atif Aslam feat. Shreya Ghoshal") == [
        "Arijit Singh",
        "Pritam",
        "Atif Aslam",
        "Shreya Ghoshal",
    ]


def test_session_clustering_splits_on_time_gap():
    base = 1_700_000_000_000
    history = [
        {"artist": "Artist A", "timestamp": base},
        {"artist": "Artist B - Topic", "timestamp": base + 5 * 60 * 1000},
        # 2 hours later -> separate session, should NOT link Artist C with Artist A
        {"artist": "Artist C", "timestamp": base + 120 * 60 * 1000},
    ]
    graph = build_cooccurrence_matrix(history)
    assert "Artist B" in graph.get("Artist A", {})
    assert "Artist C" not in graph.get("Artist A", {})


def test_taste_profile_clusters_buckets_and_skip_penalty():
    now_ms = int(time.time() * 1000)
    events = [
        {
            "artist": "Pritam, Arijit Singh",
            "startedAt": now_ms - 10_000,
            "completionRatio": 1.0,
            "skippedEarly": 0,
            "timeBucket": "night",
        },
        {
            "artist": "Atif Aslam",
            "startedAt": now_ms - 5_000,
            "completionRatio": 0.9,
            "skippedEarly": 0,
            "timeBucket": "night",
        },
        {
            "artist": "Skipped Guy",
            "startedAt": now_ms - 2_000,
            "completionRatio": 0.05,
            "skippedEarly": 1,
            "timeBucket": "night",
        },
    ]
    profile = build_taste_profile(events)
    affinities = profile["artist_affinities"]
    assert affinities.get("Pritam", 0) > 1.0
    assert affinities.get("Arijit Singh", 0) > 1.0
    assert "Skipped Guy" not in affinities
    assert "night" in profile["time_buckets"]
    assert len(profile["clusters"]) >= 1

    decoded = json.loads(analyze_taste_profile(json.dumps(events)))
    assert decoded["clusters"] == profile["clusters"]


def test_taste_profile_merges_case_variants():
    now_ms = int(time.time() * 1000)
    events = [
        {"artist": "Arijit Singh", "startedAt": now_ms - 10_000, "completionRatio": 1.0},
        {"artist": "arijit singh", "startedAt": now_ms - 5_000, "completionRatio": 1.0},
    ]
    profile = build_taste_profile(events)
    affinities = profile["artist_affinities"]
    matching_keys = [k for k in affinities if k.lower() == "arijit singh"]
    assert len(matching_keys) == 1
    assert affinities[matching_keys[0]] > 2.5
