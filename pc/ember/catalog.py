from __future__ import annotations

import concurrent.futures
import html
import logging
import threading
import time
from typing import Any, Callable, Dict, List, Optional, TypeVar

import requests
from requests.adapters import HTTPAdapter
from ytmusicapi import YTMusic

try:
    from .models import Song
except ImportError:
    from models import Song

log = logging.getLogger(__name__)

T = TypeVar("T")

_MOOD_CATS_LOCK = threading.Lock()
_MOOD_CATS_CACHE: Optional[tuple[float, Dict[str, Any]]] = None
_MOOD_CATS_TTL_S = 6 * 3600

_LRCLIB_SESSION: Optional[requests.Session] = None
_LRCLIB_LOCK = threading.Lock()


class _TimeoutSession(requests.Session):
    """requests.Session that enforces a default socket timeout on every call."""

    def __init__(self, timeout: float = 10.0) -> None:
        super().__init__()
        self._default_timeout = timeout
        adapter = HTTPAdapter(pool_connections=16, pool_maxsize=16)
        self.mount("https://", adapter)
        self.mount("http://", adapter)

    def request(self, method: Any, url: Any, *args: Any, **kwargs: Any) -> requests.Response:
        kwargs.setdefault("timeout", self._default_timeout)
        return super().request(method, url, *args, **kwargs)


def _get_lrclib_session() -> requests.Session:
    global _LRCLIB_SESSION
    with _LRCLIB_LOCK:
        if _LRCLIB_SESSION is None:
            sess = _TimeoutSession(timeout=5.0)
            sess.headers.update({"User-Agent": "EmberMusic/1.0"})
            _LRCLIB_SESSION = sess
        return _LRCLIB_SESSION

_VALID_FILTERS = {
    "albums", "artists", "playlists", "community_playlists",
    "featured_playlists", "songs", "videos", "profiles",
    "podcasts", "episodes",
}
_FILTER_ALIASES = {
    "song": "songs", "track": "songs", "tracks": "songs",
    "video": "videos", "album": "albums", "artist": "artists",
    "playlist": "playlists",
}


def _with_retry(
    operation: Callable[..., T],
    *args: Any,
    max_attempts: int = 3,
    base_delay: float = 0.6,
    operation_name: str = "request",
    **kwargs: Any,
) -> T:
    """Execute a network-bound callable with exponential backoff."""
    last_exc: Optional[Exception] = None
    for attempt in range(1, max_attempts + 1):
        try:
            return operation(*args, **kwargs)
        except Exception as exc:
            last_exc = exc
            if attempt < max_attempts:
                sleep_time = base_delay * (2 ** (attempt - 1))
                log.warning(
                    "%s attempt %d/%d failed: %s. Retrying in %.1fs...",
                    operation_name,
                    attempt,
                    max_attempts,
                    exc,
                    sleep_time,
                )
                time.sleep(sleep_time)
            else:
                log.error("%s failed permanently after %d attempts: %s", operation_name, max_attempts, exc)
    if last_exc is not None:
        raise last_exc
    raise RuntimeError(f"{operation_name} failed without exception")


def _artist_line(item: Dict[str, Any]) -> str:
    """Extract and normalize artist name(s) from a search or watch item."""
    if isinstance(item.get("artist"), str) and item["artist"].strip():
        return html.unescape(item["artist"].strip())
    raw = item.get("artists") or item.get("author") or item.get("subtitle") or item.get("artist") or []
    if isinstance(raw, dict):
        raw = [raw]
    if isinstance(raw, list):
        names = []
        for entry in raw:
            if isinstance(entry, dict) and entry.get("name"):
                names.append(str(entry["name"]).strip())
            elif isinstance(entry, str) and entry.strip():
                names.append(entry.strip())
        if names:
            return html.unescape(", ".join(names))
    if isinstance(raw, str) and raw.strip():
        return html.unescape(raw.strip())
    return "unknown artist"


def _artwork_url(item: Dict[str, Any]) -> str:
    """Pick highest resolution thumbnail available."""
    raw = item.get("thumbnails") or item.get("thumbnail") or []
    if isinstance(raw, dict):
        raw = [raw]
    if isinstance(raw, list) and raw:
        # Choose highest width/height or last element
        valid = [entry for entry in raw if isinstance(entry, dict) and entry.get("url")]
        if valid:
            def _area(x: Dict[str, Any]) -> int:
                try:
                    if not isinstance(x, dict): return 0
                    return int(x.get("width") or 0) * int(x.get("height") or 0)
                except (ValueError, TypeError):
                    return 0
            valid.sort(key=_area)
            return valid[-1].get("url") or ""
    return ""


class CatalogSource:
    """Wraps the guest (no-login) YouTube Music client with resilient retries."""

    def __init__(self, *, interactive: bool = False) -> None:
        self._interactive = interactive
        self._session = _TimeoutSession(timeout=3.5 if interactive else 10.0)
        self.api = YTMusic(requests_session=self._session)
        log.info("catalogue client ready")

    def warmup(self) -> None:
        # YTMusic sets these lazily. Prime the session on its actual worker
        # so the first keystroke need not wait for the guest header request.
        _ = self.api.base_headers

    # ------------------------------------------------------------------ reads
    def search(self, query: str, filter_type: Optional[str] = None, limit: int = 20) -> List[Song]:
        """Free-text song search with fast retry.

        Raises on persistent transport failure so the UI can notify the user.
        """
        query = (query or "").strip()
        if not query or limit <= 0:
            return []

        f = filter_type.strip().lower() if isinstance(filter_type, str) else ""
        f = _FILTER_ALIASES.get(f, f)
        filter_type = f if f in _VALID_FILTERS else None

        def _do_search() -> List[Dict[str, Any]]:
            return self.api.search(query, filter=filter_type, limit=limit)

        raw_results = _with_retry(
            _do_search,
            # A retry on an obsolete prefix can block the final query.
            max_attempts=1 if getattr(self, "_interactive", False) else 2,
            base_delay=0.25,
            operation_name=f"search({query!r})",
        )

        found: List[Song] = []
        seen = set()
        for item in raw_results:
            # Browse IDs open catalog pages and cannot be played as video IDs.
            if filter_type in ("songs", "videos") and (
                not isinstance(item, dict) or not str(item.get("videoId") or "").strip()
            ):
                continue
            song = self._build(item, duration_key="duration")
            if song and song.video_id and song.video_id not in seen:
                seen.add(song.video_id)
                found.append(song)
                if len(found) >= limit:
                    break

        log.info("search %r -> %d track(s)", query, len(found))
        return found

    def similar(self, seed_id: str, limit: int = 26) -> List[Song]:
        """Tracks the recommendation graph puts next to `seed_id`. Best effort."""
        related: List[Song] = []
        seen = {seed_id}

        def _do_watch() -> Dict[str, Any]:
            return self.api.get_watch_playlist(videoId=seed_id, limit=limit, radio=True)

        try:
            watch = _with_retry(
                _do_watch,
                max_attempts=2,
                base_delay=0.25,
                operation_name=f"radio({seed_id})",
            )
        except Exception as exc:  # noqa: BLE001 - network surface
            log.warning("radio lookup failed for %s after retries: %s", seed_id, exc)
            return related

        for item in watch.get("tracks") or []:
            if not isinstance(item, dict) or not item.get("videoId"):
                continue
            song = self._build(item, duration_key="length")
            if song is None or song.video_id in seen:
                continue
            seen.add(song.video_id)
            related.append(song)

        log.debug("radio for %s -> %d track(s)", seed_id, len(related))
        return related

    def song_related(self, seed_id: str, limit: int = 24) -> List[Song]:
        """Fetch deeper 'You might also like' tracks via YTMusic get_song_related."""
        seed_id = (seed_id or "").strip()
        if not seed_id:
            return []
        try:
            watch = _with_retry(
                lambda: self.api.get_watch_playlist(videoId=seed_id, limit=10),
                max_attempts=2,
                base_delay=0.25,
                operation_name=f"watch_related({seed_id})",
            )
            related_id = watch.get("related")
            if not related_id:
                return self.similar(seed_id, limit=limit)
            shelves = _with_retry(
                lambda: self.api.get_song_related(related_id),
                max_attempts=2,
                base_delay=0.25,
                operation_name=f"song_related({related_id})",
            )
        except Exception as exc:
            log.warning("song_related failed for %s: %s", seed_id, exc)
            return []

        songs: List[Song] = []
        seen = {seed_id}
        per_shelf_lists: List[List[Song]] = []
        for shelf in shelves or []:
            if not isinstance(shelf, dict):
                continue
            shelf_songs: List[Song] = []
            for item in shelf.get("contents") or []:
                if not isinstance(item, dict) or not item.get("videoId"):
                    continue
                song = self._build(item)
                if song and song.video_id and song.video_id not in seen:
                    seen.add(song.video_id)
                    shelf_songs.append(song)
                    if len(shelf_songs) >= limit:
                        break
            if shelf_songs:
                per_shelf_lists.append(shelf_songs)

        # Interleave across related shelves for balanced discovery
        idx = 0
        while len(songs) < limit and any(idx < len(lst) for lst in per_shelf_lists):
            for lst in per_shelf_lists:
                if idx < len(lst):
                    songs.append(lst[idx])
                    if len(songs) >= limit:
                        break
            idx += 1

        if len(songs) < limit // 2:
            for extra in self.similar(seed_id, limit=limit):
                if extra.video_id and extra.video_id not in seen:
                    seen.add(extra.video_id)
                    songs.append(extra)
                    if len(songs) >= limit:
                        break
        return songs

    def mood_tracks(self, mood: str, limit: int = 24) -> List[Song]:
        """Fetch tracks from YouTube Music curated mood playlists matching `mood`."""
        mood_clean = (mood or "").strip()
        if not mood_clean:
            return []
        alias_map = {
            "relax": ("chill", "relax", "calm"),
            "chill": ("chill", "relax"),
            "workout": ("workout", "fitness"),
            "energize": ("energize", "energy", "feel good", "boost"),
            "commute": ("commute", "drive", "road"),
            "focus": ("focus", "study"),
            "party": ("party", "dance"),
            "feel good": ("feel good", "happy"),
            "sleep": ("sleep", "night"),
            "romance": ("romance", "love"),
            "sad": ("sad", "melancholy"),
        }
        targets = alias_map.get(mood_clean.lower(), (mood_clean.lower(),))
        try:
            global _MOOD_CATS_CACHE
            cats: Optional[Dict[str, Any]] = None
            now_mono = time.monotonic()
            with _MOOD_CATS_LOCK:
                if _MOOD_CATS_CACHE is not None:
                    ts, cached_cats = _MOOD_CATS_CACHE
                    if now_mono - ts < _MOOD_CATS_TTL_S:
                        cats = cached_cats
            if cats is None:
                cats = _with_retry(
                    lambda: self.api.get_mood_categories(),
                    max_attempts=2,
                    base_delay=0.25,
                    operation_name="mood_categories",
                )
                if isinstance(cats, dict) and cats:
                    with _MOOD_CATS_LOCK:
                        _MOOD_CATS_CACHE = (now_mono, cats)

            matched_params = None
            for target in targets:
                for entries in (cats or {}).values():
                    for entry in entries or []:
                        title = str(entry.get("title") or "").strip().lower()
                        if title == target or target in title:
                            matched_params = entry.get("params")
                            break
                    if matched_params:
                        break
                if matched_params:
                    break

            if matched_params:
                playlists = _with_retry(
                    lambda: self.api.get_mood_playlists(matched_params),
                    max_attempts=2,
                    base_delay=0.25,
                    operation_name=f"mood_playlists({mood_clean})",
                )
                import random
                valid_pls = [p for p in (playlists or []) if isinstance(p, dict) and p.get("playlistId")]
                if valid_pls:
                    pool = valid_pls[: min(5, len(valid_pls))]
                    sample_count = min(2, len(pool))
                    picked_pls = random.sample(pool, sample_count)

                    def _fetch_mood_pl(picked: Dict[str, Any]) -> List[Song]:
                        try:
                            pl_data = _with_retry(
                                lambda pid=picked["playlistId"]: self.api.get_playlist(pid, limit=limit),
                                max_attempts=2,
                                base_delay=0.25,
                                operation_name=f"mood_playlist({picked['playlistId']})",
                            )
                            out: List[Song] = []
                            for item in (pl_data or {}).get("tracks") or []:
                                song = self._build(item)
                                if song and song.video_id:
                                    out.append(song)
                            return out
                        except Exception as inner_exc:
                            log.warning("mood playlist %s fetch failed: %s", picked.get("playlistId"), inner_exc)
                            return []

                    per_pl_songs: List[List[Song]] = []
                    if len(picked_pls) == 1:
                        res = _fetch_mood_pl(picked_pls[0])
                        if res:
                            per_pl_songs.append(res)
                    else:
                        with concurrent.futures.ThreadPoolExecutor(max_workers=len(picked_pls)) as pool_exec:
                            for pl_songs in pool_exec.map(_fetch_mood_pl, picked_pls):
                                if pl_songs:
                                    per_pl_songs.append(pl_songs)

                    seen = set()
                    songs: List[Song] = []
                    idx = 0
                    while len(songs) < limit and any(idx < len(lst) for lst in per_pl_songs):
                        for lst in per_pl_songs:
                            if idx < len(lst):
                                candidate = lst[idx]
                                if candidate.video_id not in seen:
                                    seen.add(candidate.video_id)
                                    songs.append(candidate)
                                    if len(songs) >= limit:
                                        break
                        idx += 1
                    if songs:
                        return songs[:limit]
        except Exception as exc:
            log.warning("mood_tracks failed for %r: %s", mood_clean, exc)

        return self.search(f"{mood_clean} hits", filter_type="songs", limit=limit)

    def lyrics(
        self,
        video_id: str,
        title: str = "",
        artist: str = "",
        duration: str = "",
    ) -> Optional[str]:
        """Fetch lyrics text, preferring synced timestamps from LRCLIB or YouTube Music."""
        import json
        import re
        import urllib.parse
        import urllib.request

        try:
            from ember.lyrics import clean_title
        except ImportError:
            try:
                from lyrics import clean_title
            except ImportError:
                def clean_title(value: str) -> str:
                    return value.strip()

        video_id = (video_id or "").strip()
        raw_title = (title or "").strip()
        raw_artist = (artist or "").strip()
        raw_duration = (duration or "").strip()

        def _parse_duration_sec(val: str) -> Optional[int]:
            if not val:
                return None
            if val.isdigit():
                return int(val)
            parts = val.split(":")
            try:
                nums = [int(p) for p in parts]
            except ValueError:
                return None
            if len(nums) == 2:
                return nums[0] * 60 + nums[1]
            if len(nums) == 3:
                return nums[0] * 3600 + nums[1] * 60 + nums[2]
            return None

        def _normalize_artist(val: str) -> str:
            cleaned = re.sub(r"\s*-\s*Topic$", "", val, flags=re.IGNORECASE).strip()
            if cleaned.lower() in {"", "unknown", "unknown artist", "various artists"}:
                return ""
            return cleaned

        def _format_lrc_time(ms: int) -> str:
            ms = max(0, ms)
            minutes = ms // 60000
            seconds = (ms % 60000) // 1000
            centis = (ms % 1000) // 10
            return f"[{minutes:02d}:{seconds:02d}.{centis:02d}]"

        def _fetch_json(url: str) -> object:
            resp = _get_lrclib_session().get(url, timeout=5)
            resp.raise_for_status()
            return resp.json()

        def _pick_lrclib(entries: list, target_sec: Optional[int]) -> tuple[Optional[str], Optional[str]]:
            best_synced: Optional[str] = None
            best_synced_diff = float("inf")
            best_plain: Optional[str] = None
            for entry in entries:
                if not isinstance(entry, dict):
                    continue
                entry_dur = entry.get("duration")
                diff = abs(float(entry_dur) - target_sec) if (target_sec and isinstance(entry_dur, (int, float))) else 0.0
                synced = (entry.get("syncedLyrics") or "").strip()
                plain = (entry.get("plainLyrics") or "").strip()
                if synced:
                    if target_sec and isinstance(entry_dur, (int, float)) and diff > 15:
                        pass
                    elif diff < best_synced_diff:
                        best_synced = synced
                        best_synced_diff = diff
                if plain and best_plain is None:
                    best_plain = plain
            return best_synced, best_plain

        duration_sec = _parse_duration_sec(raw_duration)
        cleaned_title = clean_title(raw_title) if raw_title else ""
        cleaned_artist = _normalize_artist(raw_artist)
        primary_artist = re.split(r"\s*(?:,|&|\bfeat\.?|\bft\.?)\s*", cleaned_artist, maxsplit=1, flags=re.IGNORECASE)[0].strip() if cleaned_artist else ""

        lrclib_plain_fallback: Optional[str] = None

        # 1. Try LRCLIB exact /get when duration is known, then /search queries.
        if cleaned_title and cleaned_artist:
            if duration_sec:
                try:
                    get_url = (
                        "https://lrclib.net/api/get"
                        f"?track_name={urllib.parse.quote(cleaned_title)}"
                        f"&artist_name={urllib.parse.quote(cleaned_artist)}"
                        f"&duration={duration_sec}"
                    )
                    exact = _fetch_json(get_url)
                    if isinstance(exact, dict):
                        synced = (exact.get("syncedLyrics") or "").strip()
                        if synced:
                            return synced
                        plain = (exact.get("plainLyrics") or "").strip()
                        if plain:
                            lrclib_plain_fallback = plain
                except Exception:
                    pass

            queries: list[tuple[str, str]] = [(cleaned_title, cleaned_artist)]
            if primary_artist and primary_artist != cleaned_artist:
                queries.append((cleaned_title, primary_artist))
            if raw_title and raw_title != cleaned_title:
                queries.append((raw_title, primary_artist or cleaned_artist))

            for q_title, q_artist in queries:
                try:
                    search_url = (
                        "https://lrclib.net/api/search"
                        f"?track_name={urllib.parse.quote(q_title)}"
                        f"&artist_name={urllib.parse.quote(q_artist)}"
                    )
                    data = _fetch_json(search_url)
                    if isinstance(data, list) and data:
                        synced, plain = _pick_lrclib(data, duration_sec)
                        if synced:
                            return synced
                        if plain and lrclib_plain_fallback is None:
                            lrclib_plain_fallback = plain
                except Exception as exc:
                    log.warning("lrclib fetch failed for %s - %s: %s", q_title, q_artist, exc)

        # 2. Fallback to YouTube Music (prefer timed lines if available)
        if not video_id:
            return lrclib_plain_fallback

        def _do_lyrics() -> Optional[str]:
            watch = self.api.get_watch_playlist(videoId=video_id)
            lyrics_id = watch.get("lyrics")
            if not lyrics_id:
                return None
            try:
                data = self.api.get_lyrics(lyrics_id, timestamps=True)
            except TypeError:
                data = self.api.get_lyrics(lyrics_id)
            if not data or not isinstance(data, dict):
                return None
            if data.get("hasTimestamps") and isinstance(data.get("lyrics"), list):
                lrc_lines: list[str] = []
                for item in data["lyrics"]:
                    if isinstance(item, dict):
                        text = str(item.get("text", "")).strip()
                        start_ms = item.get("start_time") or item.get("startTimeMs")
                    else:
                        text = str(getattr(item, "text", "")).strip()
                        start_ms = getattr(item, "start_time", None)
                    if text and start_ms is not None:
                        lrc_lines.append(f"{_format_lrc_time(int(start_ms))} {text}")
                if lrc_lines:
                    return "\n".join(lrc_lines)
            raw = data.get("lyrics")
            if isinstance(raw, str):
                return raw.strip() or None
            if isinstance(raw, list):
                joined = "\n".join(
                    str(item.get("text", "") if isinstance(item, dict) else getattr(item, "text", "")).strip()
                    for item in raw
                ).strip()
                return joined or None
            return None

        try:
            yt_lyrics = _with_retry(
                _do_lyrics,
                max_attempts=2,
                base_delay=0.5,
                operation_name=f"lyrics({video_id})",
            )
            if yt_lyrics:
                return yt_lyrics
        except Exception as exc:
            log.warning("lyrics lookup failed for %s: %s", video_id, exc)

        return lrclib_plain_fallback

    def home(self, limit: int = 10) -> List[Dict[str, Any]]:
        """Fetch the dynamic YTMusic home feed and filter for playable tracks."""
        def _do_home() -> List[Dict[str, Any]]:
            return self.api.get_home(limit=limit)

        try:
            raw = _with_retry(
                _do_home,
                max_attempts=2,
                base_delay=0.25,
                operation_name="get_home",
            )
        except Exception as exc:
            log.warning("home fetch failed: %s", exc)
            return []
            
        sections = []
        for shelf in raw:
            if not isinstance(shelf, dict): 
                continue
            title = shelf.get("title") or "Recommended for you"
            contents = shelf.get("contents") or []
            valid_tracks = []
            for item in contents:
                vid = item.get("videoId") or item.get("browseId") or item.get("playlistId")
                if vid:
                    song = self._build(item)
                    if song:
                        valid_tracks.append(song)
            if valid_tracks:
                sections.append({
                    "title": html.unescape(title) if isinstance(title, str) else str(title),
                    "tracks": valid_tracks
                })
        return sections

    def top_artists(self, country: str = "IN") -> List[Song]:
        try:
            charts = _with_retry(lambda: self.api.get_charts(country=country), max_attempts=2, base_delay=0.5, operation_name="charts")
            artists_data = charts.get("artists") or []
            raw_artists = artists_data.get("items", []) if isinstance(artists_data, dict) else artists_data
            found = []
            for item in raw_artists:
                item["resultType"] = "artist"
                song = self._build(item)
                if song:
                    found.append(song)
            return found
        except Exception as exc:
            log.warning("top_artists failed: %s", exc)
            return []

    def artist_details(self, browse_id: str) -> Dict[str, Any]:
        try:
            data = _with_retry(lambda: self.api.get_artist(browse_id), max_attempts=2, base_delay=0.5, operation_name=f"artist({browse_id})")
            
            songs = []
            if "songs" in data and "results" in data["songs"]:
                for r in data["songs"]["results"]:
                    r["resultType"] = "song"
                    song = self._build(r)
                    if song: songs.append(song)
            
            albums = []
            if "albums" in data and "results" in data["albums"]:
                for r in data["albums"]["results"]:
                    r["resultType"] = "album"
                    pl = self._build(r)
                    if pl: albums.append(pl)
                    
            singles = []
            if "singles" in data and "results" in data["singles"]:
                for r in data["singles"]["results"]:
                    r["resultType"] = "album"
                    pl = self._build(r)
                    if pl: singles.append(pl)
            
            image_url = ""
            thumbnails = data.get("thumbnails", [])
            if thumbnails:
                image_url = sorted(thumbnails, key=lambda x: x.get("width", 0))[-1]["url"]

            return {
                "name": data.get("name", "Unknown Artist"),
                "description": data.get("description", ""),
                "image": image_url,
                "songs": songs,
                "albums": albums,
                "singles": singles
            }
        except Exception as exc:
            log.warning("artist_details failed: %s", exc)
            return {}

    @staticmethod
    def _extract_youtube_video_id(identifier: str) -> str:
        """Extract a YouTube / YouTube Music videoId from a URL if present."""
        import urllib.parse

        parsed = urllib.parse.urlparse(identifier.strip())
        host = (parsed.netloc or "").lower()
        path = (parsed.path or "").strip("/")
        qs = urllib.parse.parse_qs(parsed.query)
        if qs.get("v"):
            return str(qs["v"][0]).strip()
        if host.endswith("youtu.be") and path:
            return path.split("/")[0].strip()
        for prefix in ("shorts/", "live/", "embed/", "watch/"):
            if path.startswith(prefix):
                return path[len(prefix):].split("/")[0].strip()
        return ""

    def _import_single_youtube_song(self, video_id: str) -> Dict[str, Any]:
        """Resolve metadata for a single YouTube / YouTube Music song URL."""
        video_id = (video_id or "").strip()
        if not video_id:
            return {"title": "Failed to Import", "kind": "single", "tracks": []}

        song: Optional[Song] = None
        try:
            watch = _with_retry(
                lambda: self.api.get_watch_playlist(videoId=video_id, limit=1),
                max_attempts=2,
                base_delay=0.4,
                operation_name=f"watch_single({video_id})",
            )
            for item in (watch or {}).get("tracks") or []:
                if isinstance(item, dict) and (item.get("videoId") or "") == video_id:
                    song = self._build(item, duration_key="length")
                    if song:
                        break
        except Exception as exc:
            log.debug("watch_playlist single lookup failed for %s: %s", video_id, exc)

        if song is None:
            try:
                raw = _with_retry(
                    lambda: self.api.get_song(video_id),
                    max_attempts=2,
                    base_delay=0.4,
                    operation_name=f"get_song({video_id})",
                )
                vd = (raw or {}).get("videoDetails") or {}
                if vd.get("videoId") or vd.get("title"):
                    song = self._build(
                        {
                            "videoId": vd.get("videoId") or video_id,
                            "title": vd.get("title") or "Untitled",
                            "author": vd.get("author") or "Unknown Artist",
                            "duration": vd.get("lengthSeconds") or "",
                            "thumbnails": (vd.get("thumbnail") or {}).get("thumbnails") or [],
                            "resultType": "song",
                        }
                    )
            except Exception as exc:
                log.warning("single song lookup failed for %s: %s", video_id, exc)

        if song is None:
            return {"title": "Failed to Import", "kind": "single", "tracks": []}
        return {"title": song.title, "kind": "single", "tracks": [song]}

    def import_playlist(self, identifier: str) -> Dict[str, Any]:
        """Fetch playlist, album, or single song tracks by URL or ID."""
        identifier = identifier.strip()
        if not identifier:
            return {"title": "Unknown", "kind": "playlist", "tracks": []}

        import urllib.parse
        if "spotify.com" in identifier or "spotify.link" in identifier:
            return self._import_spotify_playlist(identifier)

        parsed = urllib.parse.urlparse(identifier)
        qs = urllib.parse.parse_qs(parsed.query)
        list_id = str(qs.get("list", [""])[0]).strip()
        video_id = self._extract_youtube_video_id(identifier)
        is_playlist_path = "/playlist" in (parsed.path or "").lower()
        is_radio_or_system_list = list_id.upper().startswith(("RD", "LL", "WL", "LM"))

        if video_id and not is_playlist_path and (not list_id or is_radio_or_system_list):
            return self._import_single_youtube_song(video_id)

        if list_id:
            identifier = list_id

        def _do_get() -> Dict[str, Any]:
            if identifier.startswith("MPRE"):
                return self.api.get_album(identifier)
            return self.api.get_playlist(playlistId=identifier, limit=300)

        try:
            data = _with_retry(_do_get, max_attempts=2, base_delay=0.6, operation_name=f"playlist({identifier})")
        except Exception as exc:
            if video_id:
                return self._import_single_youtube_song(video_id)
            log.warning("playlist import failed: %s", exc)
            return {"title": "Failed to Import", "kind": "playlist", "tracks": []}

        title = data.get("title", "Imported Playlist")
        tracks = []
        for item in data.get("tracks", []):
            song = self._build(item)
            if song:
                tracks.append(song)

        kind = "album" if identifier.startswith("MPRE") else "playlist"
        return {"title": title, "kind": kind, "tracks": tracks}

    def _import_spotify_playlist(self, url: str) -> Dict[str, Any]:
        """Scrape Spotify API for playlist/track metadata and match them to YT."""
        import concurrent.futures
        import requests
        try:
            from ember.importer import extract_spotify_id, fetch_spotify_tracks
        except ImportError:
            from importer import extract_spotify_id, fetch_spotify_tracks

        try:
            # Resolve shortlinks
            if "spotify.link" in url or "spotify.app.link" in url:
                try:
                    r = requests.head(url, allow_redirects=True, timeout=10)
                    if r.url != url:
                        url = r.url
                    else:
                        r = requests.get(url, timeout=10)
                        url = r.url
                except Exception as exc:
                    log.warning("Failed to resolve spotify link: %s", exc)

            # Use importer robust parsing
            track_list = fetch_spotify_tracks(url)
            if not track_list:
                return {"title": "Failed to Parse Spotify", "kind": "playlist", "tracks": []}

            title = track_list[0].get("playlist_title") or "Spotify Import"
            entity_type = track_list[0].get("entity_type") or extract_spotify_id(url)[0]
            kind = "single" if entity_type == "track" else ("album" if entity_type == "album" else "playlist")

            # Limit to 100 tracks to avoid crazy ytmusic rate limiting / waiting forever
            track_list = track_list[:100]

            def _resolve_track(trk):
                t_name = str(trk.get("title") or trk.get("name") or "").strip()
                raw_artist = trk.get("subtitle") or trk.get("artist") or ""
                if isinstance(raw_artist, list):
                    raw_artist = ", ".join(
                        str(a.get("name") or "") if isinstance(a, dict) else str(a)
                        for a in raw_artist
                    )
                t_artist = str(raw_artist).strip()
                if not t_name:
                    return None
                query = f"{t_name} {t_artist}".strip()
                # Search ytmusic
                try:
                    res = self.api.search(query, filter="songs", limit=1)
                    if not res:
                        res = self.api.search(query, limit=1)
                    if res:
                        return self._build(res[0])
                except Exception:
                    pass
                return None

            tracks = []
            with concurrent.futures.ThreadPoolExecutor(max_workers=5) as executor:
                for yt_song in executor.map(_resolve_track, track_list):
                    if yt_song:
                        tracks.append(yt_song)

            return {"title": title, "kind": kind, "tracks": tracks}
        except Exception as exc:
            log.warning("Spotify playlist import failed: %s", exc)
            return {"title": "Spotify Import Failed", "kind": "playlist", "tracks": []}

    # ----------------------------------------------------------------- parsing
    @staticmethod
    def _build(item: Dict[str, Any], duration_key: str = "duration") -> Optional[Song]:
        """Map raw dictionary to a validated Song dataclass."""
        if not isinstance(item, dict):
            return None
            
        result_type = str(item.get("resultType") or item.get("type") or "").lower()
        category = str(item.get("category") or "").lower()
        video_id = str(item.get("videoId") or "").strip()
        browse_id = item.get("browseId")
        if result_type == "profile" or "artist" in category or "profiles" in category:
            result_type = "artist"
        elif "playlist" in category or result_type.endswith("playlist"):
            result_type = "playlist"
        elif "album" in category:
            result_type = "album"
        elif not result_type:
            if video_id:
                result_type = "song"
            elif item.get("playlistId"):
                result_type = "playlist"
            elif browse_id and str(browse_id).startswith("MPRE"):
                result_type = "album"
            elif browse_id and str(browse_id).startswith("UC"):
                result_type = "artist"
            elif browse_id and str(browse_id).startswith("VL"):
                result_type = "playlist"

        # A browse identifier opens a page and cannot be sent to the player.
        if result_type == "artist":
            artists = item.get("artists")
            if not browse_id and isinstance(artists, list) and artists and isinstance(artists[0], dict):
                browse_id = artists[0].get("id")
            video_id = browse_id or video_id
        elif result_type in ("playlist", "album"):
            video_id = item.get("playlistId") or browse_id or video_id
        elif result_type not in ("song", "video"):
            return None
        if not video_id or not str(video_id).strip():
            return None

        raw_dur = item.get(duration_key)
        if raw_dur is None:
            raw_dur = item.get("duration") or item.get("length") or ""
            
        try:
            if isinstance(raw_dur, (int, float)) or (isinstance(raw_dur, str) and raw_dur.isdigit()):
                numeric_dur = int(raw_dur)
                minutes = numeric_dur // 60
                seconds = numeric_dur % 60
                duration = f"{minutes}:{seconds:02d}"
            else:
                duration = str(raw_dur).strip()
        except (ValueError, TypeError):
            duration = str(raw_dur).strip()

        if result_type == "artist":
            raw_title = _artist_line(item)
            if not raw_title or raw_title == "unknown artist":
                raw_title = str(item.get("artist") or item.get("title") or item.get("author") or "unknown artist")
        else:
            raw_title = str(item.get("title") or "untitled").strip()
            
        return Song(
            video_id=str(video_id).strip(),
            title=html.unescape(raw_title),
            artist=_artist_line(item),
            duration=duration,
            artwork_url=_artwork_url(item),
            type=result_type,
        )
