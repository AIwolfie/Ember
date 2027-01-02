# -*- coding: utf-8 -*-
"""
android_api.py
Bridge module for Ember Flutter Android via Chaquopy.
Exposes catalog search, home feed, radio/similar, lyrics, and stream resolution.
"""

from __future__ import annotations

import json
import logging
import threading
from typing import Any, Dict, List, Optional

try:
    from .catalog import CatalogSource
    from .models import Song
    from .stream import StreamCache, StreamResolver
except ImportError:
    from catalog import CatalogSource
    from models import Song
    from stream import StreamCache, StreamResolver

logging.basicConfig(level=logging.INFO)
log = logging.getLogger("android_api")

try:
    from .recommendation_engine import analyze_history, analyze_taste_profile as _analyze_taste
except ImportError:
    try:
        from recommendation_engine import analyze_history, analyze_taste_profile as _analyze_taste
    except ImportError:
        def analyze_history(h): return "{}"
        def _analyze_taste(h): return "{}"

_thread_local = threading.local()
_shared_stream_cache = StreamCache()


def _get_catalog(*, interactive: bool = False) -> CatalogSource:
    cat = getattr(_thread_local, "catalog", None)
    if cat is None:
        cat = CatalogSource(interactive=interactive)
        _thread_local.catalog = cat
    return cat


_MOBILE_STREAM_OPTIONS: Dict[str, Any] = {
    "js_runtimes": {},
    "socket_timeout": 6,
    "youtube_include_dash_manifest": False,
    "youtube_include_hls_manifest": False,
    "extractor_args": {
        "youtube": {
            "player_client": ["android_sdkless"],
            "player_skip": ["js"],
        }
    },
}


def _get_stream_resolver() -> StreamResolver:
    resolver = getattr(_thread_local, "stream_resolver", None)
    if resolver is None:
        # Chaquopy uses mobile clients without a desktop JavaScript runtime.
        resolver = StreamResolver(
            overrides=_MOBILE_STREAM_OPTIONS,
            cache=_shared_stream_cache,
        )
        _thread_local.stream_resolver = resolver
    return resolver


def warmup(client: str = "both") -> bool:
    """Pre-warm thread-local YTMusic and yt-dlp clients during app startup."""
    try:
        if client == "catalog":
            _get_catalog(interactive=True).warmup()
        elif client == "both":
            _get_catalog()
        if client in ("stream", "both"):
            _get_stream_resolver().warmup()
        return True
    except Exception as exc:
        log.debug("warmup failed: %s", exc)
        return False


def _song_to_dict(song: Song) -> Dict[str, str]:
    return {
        "videoId": str(getattr(song, "video_id", "") or ""),
        "title": str(getattr(song, "title", "") or ""),
        "artist": str(getattr(song, "artist", "") or ""),
        "duration": str(getattr(song, "duration", "") or ""),
        "artworkUrl": str(getattr(song, "artwork_url", "") or ""),
        "type": str(getattr(song, "type", "song") or "song"),
    }


def search(query: str, filter_type: Optional[str] = None) -> List[Dict[str, str]]:
    """Search catalog and return list of song dicts."""
    if not query or not query.strip():
        return []
    # Propagate transport errors through the channel. Empty results and an
    # unavailable catalogue need different handling (and cache lifetimes).
    f = (filter_type or "").strip().lower()
    results = _get_catalog().search(query.strip(), filter_type=None if f in ("", "all") else f)
    return [_song_to_dict(s) for s in results if s and s.video_id]


def search_json(query: str, filter_type: Optional[str] = None) -> str:
    """Fast JSON-serialized search for Kotlin/Dart bridge."""
    return json.dumps(search(query, filter_type=filter_type), ensure_ascii=False, separators=(",", ":"))


def similar(seed_id: str) -> List[Dict[str, str]]:
    """Get radio / similar tracks for a seed videoId."""
    if not seed_id or not seed_id.strip():
        return []
    try:
        cat = _get_catalog()
        results = cat.similar(seed_id.strip())
        return [_song_to_dict(s) for s in results if s and s.video_id]
    except Exception as exc:
        log.error("similar failed for %r: %s", seed_id, exc)
        return []


def similar_json(seed_id: str) -> str:
    """Fast JSON-serialized similar tracks for Kotlin/Dart bridge."""
    return json.dumps(similar(seed_id))


def top_artists() -> List[Dict[str, str]]:
    """Fetch top artists to help with cold-start onboarding."""
    try:
        cat = _get_catalog()
        results = cat.top_artists()
        return [_song_to_dict(s) for s in results if s and s.title]
    except Exception as exc:
        log.error("top_artists failed: %s", exc)
        return []


def top_artists_json() -> str:
    """Fast JSON-serialized top artists for Kotlin/Dart bridge."""
    return json.dumps(top_artists())


def get_stream_url(video_id: str, force_refresh: bool = False) -> Dict[str, str]:
    """Resolve direct audio streaming URL using yt-dlp."""
    if not video_id or not video_id.strip():
        return {"url": "", "format": "", "error": "Empty videoId"}
    try:
        clean_id = video_id.strip()
        resolver = _get_stream_resolver()
        if force_refresh:
            resolver.cache.invalidate(clean_id)
        url, err, permanent = resolver.resolve(clean_id)
        if url:
            return {"url": url, "format": "audio/mp4", "error": ""}
        return {"url": "", "format": "", "error": err or "Failed to resolve stream",
                "permanent": "true" if permanent else "false"}
    except Exception as exc:
        log.error("get_stream_url failed for %r: %s", video_id, exc)
        return {"url": "", "format": "", "error": str(exc)}


def get_home(recent_ids_str: str = "", *args: Any, **kwargs: Any) -> str:
    """Fetch YTMusic home feed sections."""
    try:
        cat = _get_catalog()
        sections_raw = cat.home(limit=10)
        out_sections = []
        for sec in sections_raw:
            if not isinstance(sec, dict):
                continue
            title = str(sec.get("title") or "Recommended")
            raw_tracks = sec.get("tracks") or []
            tracks = []
            for t in raw_tracks:
                if isinstance(t, Song):
                    tracks.append(_song_to_dict(t))
                elif isinstance(t, dict):
                    tracks.append({
                        "videoId": str(t.get("videoId") or t.get("video_id") or ""),
                        "title": str(t.get("title") or ""),
                        "artist": str(t.get("artist") or ""),
                        "duration": str(t.get("duration") or ""),
                        "artworkUrl": str(t.get("artworkUrl") or t.get("artwork_url") or ""),
                        "type": str(t.get("type") or "song"),
                    })
            if tracks:
                out_sections.append({"title": title, "tracks": tracks})

        # Fallback if home feed returns empty sections
        if not out_sections:
            trending = cat.search("trending music", filter_type="songs")
            if trending:
                out_sections.append({
                    "title": "Quick Picks",
                    "tracks": [_song_to_dict(s) for s in trending if s and s.video_id]
                })

        return json.dumps(out_sections)
    except Exception as exc:
        log.error("get_home failed: %s", exc)
        # Attempt fallback to simple search
        try:
            cat = _get_catalog()
            trending = cat.search("popular songs", filter_type="songs")
            if trending:
                return json.dumps([{
                    "title": "Quick Picks",
                    "tracks": [_song_to_dict(s) for s in trending if s and s.video_id]
                }])
        except Exception:
            pass
        return "[]"


def lyrics(video_id: str, title: str = "", artist: str = "", duration: str = "") -> str:
    """Fetch track lyrics."""
    if not video_id and not (title and artist):
        return ""
    try:
        cat = _get_catalog()
        res = cat.lyrics(
            (video_id or "").strip(),
            title=(title or "").strip(),
            artist=(artist or "").strip(),
            duration=(duration or "").strip(),
        )
        return str(res or "")
    except Exception as exc:
        log.error("lyrics failed for %r: %s", video_id, exc)
        return ""


def get_artist_details(browse_id: str) -> str:
    """Fetch artist details JSON."""
    if not browse_id:
        return "{}"
    try:
        cat = _get_catalog()
        data = cat.artist_details(browse_id.strip())
        # Convert song dataclasses to dicts
        for key in ("songs", "albums", "singles"):
            if key in data and isinstance(data[key], list):
                data[key] = [
                    _song_to_dict(x) if isinstance(x, Song) else x
                    for x in data[key]
                ]
        return json.dumps(data)
    except Exception as exc:
        log.error("get_artist_details failed for %r: %s", browse_id, exc)
        return "{}"


def import_playlist(identifier: str) -> str:
    """Import playlist from YouTube or Spotify link / ID and return JSON."""
    if not identifier:
        return json.dumps({"title": "Empty URL", "tracks": []})
    try:
        cat = _get_catalog()
        data = cat.import_playlist(identifier.strip())
        if "tracks" in data and isinstance(data["tracks"], list):
            data["tracks"] = [
                _song_to_dict(x) if isinstance(x, Song) else x
                for x in data["tracks"]
            ]
        return json.dumps(data)
    except Exception as exc:
        log.error("import_playlist failed for %r: %s", identifier, exc)
        return json.dumps({"title": "Failed to import", "tracks": []})

def build_affinity_graph(history_json: str) -> str:
    """Analyze local play history to generate artist affinity graph."""
    if not history_json:
        return "{}"
    try:
        return analyze_history(history_json)
    except Exception as exc:
        log.error("build_affinity_graph failed: %s", exc)
        return "{}"


def analyze_taste_profile(events_json: str) -> str:
    """Analyze timestamped play events into graph, affinities, time buckets, and clusters."""
    if not events_json:
        return "{}"
    try:
        return _analyze_taste(events_json)
    except Exception as exc:
        log.error("analyze_taste_profile failed: %s", exc)
        return "{}"


def related_tracks(video_id: str, limit: int = 24) -> List[Dict[str, str]]:
    """Fetch YouTube Music related tracks for deeper discovery."""
    if not video_id or not video_id.strip():
        return []
    try:
        cat = _get_catalog()
        results = cat.song_related(video_id.strip(), limit=int(limit))
        return [_song_to_dict(s) for s in results if s and s.video_id]
    except Exception as exc:
        log.error("related_tracks failed for %r: %s", video_id, exc)
        return []


def related_tracks_json(video_id: str, limit: int = 24) -> str:
    """Fast JSON-serialized related tracks for Kotlin/Dart bridge."""
    return json.dumps(related_tracks(video_id, limit=limit))


def mood_mix(mood: str, limit: int = 24) -> List[Dict[str, str]]:
    """Fetch curated YouTube Music mood playlist tracks."""
    if not mood or not mood.strip():
        return []
    try:
        cat = _get_catalog()
        results = cat.mood_tracks(mood.strip(), limit=int(limit))
        return [_song_to_dict(s) for s in results if s and s.video_id]
    except Exception as exc:
        log.error("mood_mix failed for %r: %s", mood, exc)
        return []


def mood_mix_json(mood: str, limit: int = 24) -> str:
    """Fast JSON-serialized mood mix for Kotlin/Dart bridge."""
    return json.dumps(mood_mix(mood, limit=limit))

