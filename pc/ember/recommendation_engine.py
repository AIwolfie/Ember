import json
import logging
import math
import re
import time
from collections import defaultdict
from typing import Any, Dict, List

log = logging.getLogger("recommendation_engine")

_TOPIC_RE = re.compile(r"\s*-\s*topic$", re.IGNORECASE)
_ARTIST_SPLIT_RE = re.compile(
    r"\s*(?:,|&|\bfeat\.?|\bft\.?|\bwith\b|\bx\b)\s*", re.IGNORECASE
)
_IGNORED_ARTISTS = {"", "unknown", "unknown artist", "various artists"}


def normalize_artist_name(raw: Any) -> str:
    """Normalize a single artist string for matching."""
    text = _TOPIC_RE.sub("", str(raw or "")).strip()
    if text.lower() in _IGNORED_ARTISTS:
        return ""
    return text


def split_artists(raw: Any) -> List[str]:
    """Split collaborative artist strings into normalized unique names."""
    base = normalize_artist_name(raw)
    if not base:
        return []
    parts = [p.strip() for p in _ARTIST_SPLIT_RE.split(base)]
    out: List[str] = []
    seen = set()
    for part in parts:
        clean = normalize_artist_name(part)
        key = clean.lower()
        if clean and key not in seen:
            seen.add(key)
            out.append(clean)
    return out or [base]


def _get_ts_ms(item: Dict[str, Any]) -> int:
    for key in ("startedAt", "timestamp", "playedAt"):
        raw = item.get(key)
        if raw is not None and str(raw).strip():
            try:
                return int(float(raw))
            except (ValueError, TypeError):
                pass
    return 0


def _time_bucket(ts_ms: int, fallback: str = "") -> str:
    if fallback in {"morning", "afternoon", "evening", "night"}:
        return fallback
    if ts_ms <= 0:
        return "evening"
    hour = time.localtime(ts_ms / 1000.0).tm_hour
    if 5 <= hour < 12:
        return "morning"
    if 12 <= hour < 17:
        return "afternoon"
    if 17 <= hour < 22:
        return "evening"
    return "night"


def _engagement_weight(item: Dict[str, Any], now_ms: int) -> float:
    ts = _get_ts_ms(item)
    days_old = max(0.0, (now_ms - ts) / 86400000.0) if ts > 0 else 0.0
    recency = math.exp(-days_old / 21.0)

    raw_ratio = item.get("completionRatio")
    skipped = bool(item.get("skippedEarly")) or str(item.get("skippedEarly", "")).lower() in {"1", "true"}
    if skipped:
        return 0.0
    if raw_ratio is not None:
        try:
            ratio = max(0.2, min(1.5, float(raw_ratio)))
            return recency * (0.5 + ratio)
        except (ValueError, TypeError):
            pass
    return recency


def build_cooccurrence_matrix(
    history: List[Dict[str, Any]],
    session_threshold_ms: int = 30 * 60 * 1000,
) -> Dict[str, Dict[str, float]]:
    """Builds a session-based artist co-occurrence matrix from play history."""
    if not history:
        return {}

    now_ms = int(time.time() * 1000)
    sorted_history = sorted(history, key=_get_ts_ms)

    sessions: List[List[str]] = []
    current_session: List[str] = []
    last_ts = 0

    canonical_names: Dict[str, str] = {}

    def _canon(name: str) -> str:
        key = name.lower()
        if key not in canonical_names:
            canonical_names[key] = name
        return canonical_names[key]

    for track in sorted_history:
        if bool(track.get("skippedEarly")) or str(track.get("skippedEarly", "")).lower() in {"1", "true"}:
            continue
        artists = [_canon(a) for a in split_artists(track.get("artistNormalized") or track.get("artist"))]
        if not artists:
            continue
        ts = _get_ts_ms(track)
        if not current_session:
            current_session.extend(artists)
            last_ts = ts
        else:
            # When timestamps are present, break sessions at >30m gaps.
            if ts > 0 and last_ts > 0 and (ts - last_ts) > session_threshold_ms:
                sessions.append(current_session)
                current_session = list(artists)
            else:
                current_session.extend(artists)
            if ts > 0:
                last_ts = ts

    if current_session:
        sessions.append(current_session)

    co_occurrence = defaultdict(lambda: defaultdict(float))
    artist_counts = defaultdict(float)

    for session in sessions:
        unique_artists = list(dict.fromkeys(session))
        for i in range(len(unique_artists)):
            artist_a = unique_artists[i]
            artist_counts[artist_a] += 1.0
            for j in range(i + 1, len(unique_artists)):
                artist_b = unique_artists[j]
                co_occurrence[artist_a][artist_b] += 1.0
                co_occurrence[artist_b][artist_a] += 1.0

    _ = now_ms
    affinity_graph: Dict[str, Dict[str, float]] = {}
    for artist_a, related in co_occurrence.items():
        edges: Dict[str, float] = {}
        for artist_b, count in related.items():
            denom = float(artist_counts[artist_a] + artist_counts[artist_b] - count)
            if denom <= 0:
                continue
            score = (count / denom) * 100.0
            if score > 0:
                edges[artist_b] = round(score, 2)
        if edges:
            affinity_graph[artist_a] = edges

    return affinity_graph


def build_taste_profile(events: List[Dict[str, Any]], session_threshold_ms: int = 30 * 60 * 1000) -> Dict[str, Any]:
    """Compute artist co-occurrence graph, decayed affinities, time-of-day weights, and clusters."""
    if not events:
        return {
            "artist_graph": {},
            "artist_affinities": {},
            "time_buckets": {},
            "clusters": [],
        }

    now_ms = int(time.time() * 1000)
    sorted_events = sorted(events, key=_get_ts_ms)
    artist_graph = build_cooccurrence_matrix(sorted_events, session_threshold_ms=session_threshold_ms)

    artist_affinities: Dict[str, float] = defaultdict(float)
    time_buckets: Dict[str, Dict[str, float]] = defaultdict(lambda: defaultdict(float))
    canonical_names: Dict[str, str] = {a.lower(): a for a in artist_graph}

    def _canon(name: str) -> str:
        key = name.lower()
        if key not in canonical_names:
            canonical_names[key] = name
        return canonical_names[key]

    for ev in sorted_events:
        artists = [_canon(a) for a in split_artists(ev.get("artistNormalized") or ev.get("artist"))]
        if not artists:
            continue
        ts = _get_ts_ms(ev)
        bucket = _time_bucket(ts, str(ev.get("timeBucket") or ""))
        skipped = bool(ev.get("skippedEarly")) or str(ev.get("skippedEarly", "")).lower() in {"1", "true"}
        weight = -0.6 if skipped else _engagement_weight(ev, now_ms)
        for artist in artists:
            artist_affinities[artist] = max(0.0, artist_affinities[artist] + weight)
            if not skipped:
                time_buckets[bucket][artist] += weight

    ranked_artists = [
        a for a, score in sorted(artist_affinities.items(), key=lambda kv: kv[1], reverse=True) if score > 0.2
    ]

    # Build up to 3 cohesive taste clusters for "Mixed for You" shelves
    clusters: List[List[str]] = []
    used = set()
    for anchor in ranked_artists:
        if anchor in used:
            continue
        cluster = [anchor]
        used.add(anchor)
        neighbors = sorted(
            artist_graph.get(anchor, {}).items(),
            key=lambda kv: kv[1],
            reverse=True,
        )
        for neighbor, _ in neighbors:
            if neighbor not in used and artist_affinities.get(neighbor, 0.0) > 0.2:
                cluster.append(neighbor)
                used.add(neighbor)
                if len(cluster) >= 4:
                    break
        if cluster:
            clusters.append(cluster)
        if len(clusters) >= 3:
            break

    return {
        "artist_graph": artist_graph,
        "artist_affinities": {k: round(v, 3) for k, v in artist_affinities.items() if v > 0},
        "time_buckets": {
            b: {a: round(s, 3) for a, s in sorted(scores.items(), key=lambda kv: kv[1], reverse=True)[:15]}
            for b, scores in time_buckets.items()
        },
        "clusters": clusters,
    }


def analyze_history(history_json: str) -> str:
    """Parses JSON play history from Dart and builds the co-occurrence graph."""
    try:
        data = json.loads(history_json)
        if not isinstance(data, list):
            return "{}"
        graph = build_cooccurrence_matrix(data)
        return json.dumps(graph)
    except Exception as exc:
        log.error("Failed to build affinity graph: %s", exc)
        return "{}"


def analyze_taste_profile(events_json: str) -> str:
    """Parses JSON play events/history and builds a full taste profile."""
    try:
        data = json.loads(events_json)
        if not isinstance(data, list):
            return json.dumps({"artist_graph": {}, "artist_affinities": {}, "time_buckets": {}, "clusters": []})
        return json.dumps(build_taste_profile(data))
    except Exception as exc:
        log.error("Failed to build taste profile: %s", exc)
        return json.dumps({"artist_graph": {}, "artist_affinities": {}, "time_buckets": {}, "clusters": []})
