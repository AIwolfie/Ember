
"""
stream.py
Resolves a track id (or a pasted link) into a direct HTTPS audio stream with
yt-dlp. Nothing is ever written to disk — we only read the resolved URL.
"""

from __future__ import annotations

import datetime
import html
import json
import logging
from pathlib import Path
import threading
import time
from typing import Any, Dict, List, Optional, Tuple

import yt_dlp

try:
    from .cache import AudioDiskCache
    from .config import STREAM_CACHE_TTL_S, YTDLP_MAX_AGE_DAYS
    from .models import Song
except ImportError:
    from cache import AudioDiskCache
    from config import STREAM_CACHE_TTL_S, YTDLP_MAX_AGE_DAYS
    from models import Song

log = logging.getLogger(__name__)

WATCH_URL = "https://www.youtube.com/watch?v={0}"

# Conditions yt-dlp cannot recover from by trying again: the extractor needs an
# authenticated session, so a retry returns the same refusal seconds later.
PERMANENT_FAILURE_MARKERS = (
    "sign in to confirm your age",
    "sign in to confirm you're not a bot",
    "sign in to confirm you’re not a bot",
    "this video is age-restricted",
    "video unavailable",
    "this video is unavailable",
    "private video",
    "members-only",
)


def _is_permanent_failure(exc: BaseException) -> bool:
    """True when the extractor error will not resolve on a retry."""
    text = str(exc).lower()
    return any(marker in text for marker in PERMANENT_FAILURE_MARKERS)


# --------------------------------------------------------------- yt-dlp guard
_YTDLP_FRESHNESS_CHECKED = False


def ytdlp_version() -> str:
    """Version string reported by the installed yt-dlp build."""
    try:
        from yt_dlp.version import __version__ as version
    except Exception:  # noqa: BLE001 - the version module has moved between releases
        return str(getattr(yt_dlp, "__version__", "unknown"))
    return str(version)


def ytdlp_age_days(version: Optional[str] = None) -> Optional[int]:
    """Days since the installed yt-dlp release, or None when it is not dated.

    yt-dlp versions are calendar releases (2026.9.15), which is the only reason
    an "is this build stale" check is possible at all.
    """
    raw = version or ytdlp_version()
    parts = raw.split(".")
    if len(parts) < 3:
        return None
    try:
        released = datetime.date(int(parts[0]), int(parts[1]), int(parts[2]))
    except (TypeError, ValueError):
        return None
    return (datetime.date.today() - released).days


def check_ytdlp_freshness(max_age_days: int = YTDLP_MAX_AGE_DAYS) -> Optional[int]:
    """Log once when the installed yt-dlp is old enough to be the bug report.

    An extractor that lags YouTube by a month is the single most likely cause of
    "it stopped working", so this is worth saying out loud in the log.
    """
    global _YTDLP_FRESHNESS_CHECKED
    if _YTDLP_FRESHNESS_CHECKED:
        return None
    _YTDLP_FRESHNESS_CHECKED = True

    age = ytdlp_age_days()
    if age is None:
        log.debug("yt-dlp %s is not date-versioned — skipping freshness check", ytdlp_version())
        return None
    if age > max_age_days:
        log.warning(
            "yt-dlp %s is %d days old (budget %d). Extractor changes land "
            "continuously; run: python -m pip install -U yt-dlp",
            ytdlp_version(),
            age,
            max_age_days,
        )
    else:
        log.info("yt-dlp %s is %d days old", ytdlp_version(), age)
    return age


# ------------------------------------------------------------- resolved streams
class StreamCache:
    """Short-TTL map of video_id -> direct audio URL.

    Replaying a track used to re-run yt-dlp with three attempts and exponential
    backoff — seconds of dead air for a track the user already heard. Signed
    URLs expire, so entries live for STREAM_CACHE_TTL_S and are dropped early
    when the backend rejects one.
    """

    def __init__(self, ttl_seconds: int = STREAM_CACHE_TTL_S) -> None:
        self.ttl = int(ttl_seconds)
        self._entries: Dict[str, tuple] = {}
        self._lock = threading.Lock()

    def get(self, video_id: str) -> Optional[str]:
        """Cached URL for a track, or None when missing or expired."""
        if not video_id:
            return None
        now = time.monotonic()
        with self._lock:
            entry = self._entries.get(video_id)
            if entry is None:
                return None
            stamped, url = entry
            if now - stamped > self.ttl:
                del self._entries[video_id]
                return None
            return url

    def put(self, video_id: str, url: str) -> None:
        """Remember a freshly resolved URL. Never logged — it is signed."""
        if not video_id or not url:
            return
        with self._lock:
            self._entries[video_id] = (time.monotonic(), url)

    def invalidate(self, video_id: str) -> None:
        """Drop one entry — used when the backend rejects an expired signature."""
        with self._lock:
            self._entries.pop(video_id, None)

    def clear(self) -> None:
        with self._lock:
            self._entries.clear()

    def __len__(self) -> int:
        with self._lock:
            return len(self._entries)


FORMAT_STANDARD = "bestaudio[ext=m4a]/bestaudio[acodec^=mp4a]/bestaudio/best"
FORMAT_STUDIO = "bestaudio[acodec=flac]/bestaudio[format_id=251]/bestaudio[ext=webm]/bestaudio[ext=m4a]/bestaudio/best"

BASE_OPTIONS: Dict[str, Any] = {
    "format": FORMAT_STANDARD,
    "quiet": True,
    "no_warnings": True,
    "noplaylist": True,
    "skip_download": True,
    # NOTE: internal retries removed — our _probe() controls retry attempts;
    # keeping both multiplies total attempts.
    "retries": 0,
    "socket_timeout": 10,
    "extractor_retries": 0,
    "youtube_include_dash_manifest": False,
    "youtube_include_hls_manifest": False,
    # Use the extractor's maintained client selection and available JS runtimes on desktop.
    "js_runtimes": {"deno": {}, "node": {}},
}

FALLBACK_EXTRACTOR_ARGS: Dict[str, Any] = {
    "youtube": {
        "player_client": ["android", "ios"],
        "player_skip": ["webpage", "configs", "js"],
    }
}


class StreamResolver:
    """Thin yt-dlp wrapper with persistent connection pooling and fast failover."""

    def __init__(
        self,
        overrides: Optional[Dict[str, Any]] = None,
        cache: Optional[StreamCache] = None,
        disk_cache: Optional[AudioDiskCache] = None,
    ) -> None:
        self.options = dict(BASE_OPTIONS)
        if overrides:
            self.options.update(overrides)
        self.cache = cache if cache is not None else StreamCache()
        self.disk_cache = disk_cache
        self._ydl_pool: Dict[str, Any] = {}
        self._ydl_lock = threading.Lock()
        check_ytdlp_freshness()

    def _pool_key(self, opts: Dict[str, Any]) -> str:
        return f"{opts.get('format', '')}|{json.dumps(opts.get('extractor_args', {}), sort_keys=True)}"

    def _get_ydl(self, opts: Dict[str, Any]) -> Any:
        key = self._pool_key(opts)
        with self._ydl_lock:
            ydl = self._ydl_pool.get(key)
            if ydl is None:
                ydl = yt_dlp.YoutubeDL(opts)
                self._ydl_pool[key] = ydl
            return ydl

    def _drop_ydl(self, opts: Dict[str, Any]) -> None:
        key = self._pool_key(opts)
        with self._ydl_lock:
            ydl = self._ydl_pool.pop(key, None)
        if ydl is not None:
            try:
                ydl.close()
            except Exception:
                pass

    def warmup(self) -> None:
        """Pre-initialize primary YoutubeDL instance so first playback tap skips setup."""
        try:
            self._get_ydl(dict(self.options))
        except Exception:
            pass

    def close(self) -> None:
        with self._ydl_lock:
            pool = list(self._ydl_pool.values())
            self._ydl_pool.clear()
        for ydl in pool:
            try:
                ydl.close()
            except Exception:
                pass

    def set_quality_mode(self, mode: str) -> None:
        """Toggle between 'studio' (Opus 48kHz / FLAC priority) and 'standard' (AAC / M4A)."""
        if mode == "studio":
            self.options["format"] = FORMAT_STUDIO
        else:
            self.options["format"] = FORMAT_STANDARD
        log.info("Stream resolver audio quality set to %s (%s)", mode, self.options["format"])

    def _probe(
        self,
        target: str,
        max_attempts: int = 2,
        options_override: Optional[Dict[str, Any]] = None,
    ) -> Dict[str, Any]:
        """Extract info from yt-dlp reusing persistent HTTP connection pools."""
        opts = dict(self.options)
        if options_override:
            opts.update(options_override)
        last_exc: Optional[Exception] = None
        for attempt in range(1, max_attempts + 1):
            try:
                ydl = self._get_ydl(opts)
                data = ydl.extract_info(target, download=False)
                if isinstance(data, dict):
                    return data
                raise RuntimeError("unexpected response structure from extractor")
            except Exception as exc:
                last_exc = exc
                # Age gate and bot check are not transient — retrying just burns
                # dead air before failing anyway. Bail on the first hit.
                if _is_permanent_failure(exc):
                    log.warning("stream probe %r blocked permanently: %s", target, exc)
                    raise
                self._drop_ydl(opts)
                if attempt < max_attempts:
                    sleep_sec = 0.2 * (2 ** (attempt - 1))
                    log.warning(
                        "stream probe %r attempt %d/%d failed: %s. Retrying in %.2fs...",
                        target,
                        attempt,
                        max_attempts,
                        exc,
                        sleep_sec,
                    )
                    time.sleep(sleep_sec)
                else:
                    log.error("stream probe %r failed after %d attempts: %s", target, max_attempts, exc)
        if last_exc is not None:
            raise last_exc
        return {}

    def resolve(self, video_id: str) -> Tuple[Optional[str], str, bool]:
        """Resolve a track, reporting why it failed and whether a retry can help.

        stream_url() collapses every failure into None, which is why the player
        could not tell an age-gated track (never retry, skip and remember) from
        a 403 on an expired signed URL (re-resolve, it will work). Returns
        (url, message, permanent).
        """
        if not video_id:
            return None, "no track id", True

        if video_id.startswith("local_"):
            path = Path(video_id.removeprefix("local_"))
            if path.is_absolute() and path.is_file():
                return path.as_uri(), "", False
            return None, "local file is missing", True

        # 1. Instant disk cache lookup (0ms load)
        if self.disk_cache and self.disk_cache.has(video_id):
            local_path = self.disk_cache.get_path(video_id)
            if local_path and local_path.is_file():
                log.info("Audio disk cache hit for %s (0ms load)", video_id)
                return local_path.as_uri(), "", False

        # 2. In-memory URL cache lookup
        cached = self.cache.get(video_id)
        if cached is not None:
            log.debug("stream cache hit for %s", video_id)
            return cached, "", False

        target = WATCH_URL.format(video_id)
        url: Optional[str] = None
        last_err: str = ""
        try:
            # Single fast attempt on primary client; on failure immediately fall back
            info = self._probe(target, max_attempts=1)
            url = self._pick_url(info)
        except Exception as exc:
            log.warning("primary stream resolve failed for %s: %s", video_id, exc)
            if _is_permanent_failure(exc):
                return None, str(exc), True
            last_err = str(exc)

        if not url:
            try:
                fallback_info = self._probe(
                    target,
                    max_attempts=1,
                    options_override={"extractor_args": FALLBACK_EXTRACTOR_ARGS},
                )
                url = self._pick_url(fallback_info)
            except Exception as exc:
                log.error("stream resolve failed for %s: %s", video_id, exc)
                return None, str(exc), _is_permanent_failure(exc)

        if not url:
            return None, last_err or "no playable audio stream was returned", False
        self.cache.put(video_id, url)
        return url, "", False

    def stream_url(self, video_id: str) -> Optional[str]:
        """Direct audio URL for a track id, or None when nothing playable exists."""
        return self.resolve(video_id)[0]

    @staticmethod
    def _pick_url(info: Dict[str, Any]) -> Optional[str]:
        """Best playable audio URL from an extractor response, M4A first.

        Filters out segmented DASH/HLS protocols that Windows Media Foundation
        cannot demux over plain HTTP, and prioritizes clean monolithic AAC/M4A.
        """
        # Unwrap container if wrapped in playlist or entries structure
        if info.get("_type") == "playlist" or "entries" in info:
            entries = info.get("entries")
            if isinstance(entries, list):
                first = next((e for e in entries if isinstance(e, dict)), None)
                if first:
                    info = first

        raw_formats: List[Dict[str, Any]] = info.get("formats") or []
        formats: List[Dict[str, Any]] = []
        for fmt in raw_formats:
            acodec = str(fmt.get("acodec") or "").lower()
            url = fmt.get("url")
            protocol = str(fmt.get("protocol") or "").lower()
            # Reject missing URLs, audio-less streams, and fragmented DASH/HLS protocols
            if not url or acodec in ("", "none") or "dash" in protocol or "frag" in protocol or "m3u8" in protocol:
                continue
            formats.append(fmt)

        # Fall back to the top-level entry only when the format list is empty.
        direct = info.get("url")
        if not formats:
            return direct if isinstance(direct, str) and direct else None

        def _rank(fmt: Dict[str, Any]) -> tuple:
            ext = str(fmt.get("ext") or "").lower()
            acodec = str(fmt.get("acodec") or "").lower()
            vcodec = str(fmt.get("vcodec") or "none").lower()
            is_audio_only = vcodec in ("none", "")
            is_mp4 = ext == "m4a" or acodec.startswith("mp4a")
            # WebM/Opus last resort only — WMF cuts playback on those.
            is_webm = ext == "webm" or acodec.startswith("opus")
            abr = float(fmt.get("abr") or 0)
            filesize = float(fmt.get("filesize") or fmt.get("filesize_approx") or 0)
            return (
                0 if is_audio_only else 1,
                0 if is_mp4 else (2 if is_webm else 1),
                -abr,
                filesize if is_audio_only else -filesize,
            )

        formats.sort(key=_rank)
        return formats[0].get("url")

    def describe(self, url: str) -> Optional[Song]:
        """Turn a pasted link into a Song so it can enter the normal queue."""
        if not url or not url.strip():
            return None
        try:
            info = self._probe(url.strip())
        except Exception as exc:
            log.error("describe failed for %r: %s", url, exc)
            return None

        if info.get("_type") == "playlist" or "entries" in info:
            entries = info.get("entries")
            if isinstance(entries, list):
                first = next((e for e in entries if isinstance(e, dict)), None)
                if first:
                    info = first

        video_id = info.get("id")
        if not video_id:
            return None

        raw_title = str(info.get("title") or "untitled")
        raw_artist = str(info.get("uploader") or info.get("channel") or "youtube")
        return Song(
            video_id=str(video_id),
            title=html.unescape(raw_title),
            artist=html.unescape(raw_artist),
            duration=str(info.get("duration_string") or ""),
            artwork_url=str(info.get("thumbnail") or ""),
        )
