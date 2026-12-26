"""
test_new_systems.py
Unit tests for AudioDiskCache, ScrobbleEngine, Audio Device Management,
Studio/Lossless quality resolution, and Micro-Pill mode.
"""

from __future__ import annotations

import tempfile
from pathlib import Path
from unittest.mock import MagicMock, patch

from ember.cache import AudioDiskCache
from ember.models import Song
from ember.scrobbler import ScrobbleEngine
from ember.stream import FORMAT_STANDARD, FORMAT_STUDIO, StreamResolver


def test_audio_disk_cache_basic_lifecycle() -> None:
    with tempfile.TemporaryDirectory() as tmpdir:
        cache = AudioDiskCache(cache_dir=Path(tmpdir), max_bytes=1024 * 1024)

        assert cache.has("song_1") is False
        assert cache.get_path("song_1") is None

        # Store a dummy audio file
        data = b"AUDIO_DATA_FOR_TEST"
        stored_path = cache.store("song_1", data, ext="m4a")
        assert stored_path is not None
        assert stored_path.is_file()

        assert cache.has("song_1") is True
        retrieved_path = cache.get_path("song_1")
        assert retrieved_path == stored_path
        assert retrieved_path.read_bytes() == data

        assert cache.total_size_bytes() == len(data)

        # Clear cache
        cache.clear()
        assert cache.has("song_1") is False
        assert cache.total_size_bytes() == 0


def test_audio_disk_cache_lru_eviction() -> None:
    with tempfile.TemporaryDirectory() as tmpdir:
        # 100 byte max cache
        cache = AudioDiskCache(cache_dir=Path(tmpdir), max_bytes=100)

        # Write first track (60 bytes)
        cache.store("track_1", b"A" * 60, ext="m4a")
        assert cache.has("track_1") is True

        # Write second track (60 bytes) -> exceeds 100 bytes, evicts track_1
        cache.store("track_2", b"B" * 60, ext="m4a")

        assert cache.has("track_2") is True
        assert cache.has("track_1") is False


def test_scrobble_engine_threshold_and_dispatch() -> None:
    engine = ScrobbleEngine(listenbrainz_token="dummy_token")
    song = Song(
        video_id="vid_123",
        title="Midnight City",
        artist="M83",
        duration="4:00",
    )

    with patch.object(engine, "_send_listenbrainz") as mock_send:
        # Song changed emits playing_now
        engine.on_song_changed(song, generation=1)
        assert mock_send.call_count == 1
        assert mock_send.call_args[0][1] == "playing_now"

        # Position at 20 seconds (under min threshold 30s) -> no scrobble
        engine.on_progress(20000, 240000)
        assert mock_send.call_count == 1

        # Position at 125 seconds (over 50% of 240s) -> scrobbles single listen
        engine.on_progress(125000, 240000)
        assert mock_send.call_count == 2
        assert mock_send.call_args[0][1] == "single"

        # Repeated progress does not scrobble duplicate
        engine.on_progress(130000, 240000)
        assert mock_send.call_count == 2


def test_stream_resolver_quality_mode_and_disk_cache() -> None:
    with tempfile.TemporaryDirectory() as tmpdir:
        cache = AudioDiskCache(cache_dir=Path(tmpdir))
        resolver = StreamResolver(disk_cache=cache)

        assert resolver.options["format"] == FORMAT_STANDARD

        resolver.set_quality_mode("studio")
        assert resolver.options["format"] == FORMAT_STUDIO

        resolver.set_quality_mode("standard")
        assert resolver.options["format"] == FORMAT_STANDARD

        # When disk cache holds the song, resolve returns local URI instantly with 0ms probing
        cache.store("cached_song", b"LOCAL_AUDIO_STREAM", ext="opus")
        url, msg, perm = resolver.resolve("cached_song")
        assert url is not None
        assert url.startswith("file:")
        assert "cached_song" in url


def test_stream_resolver_fallback_client_on_empty_primary():
    from ember.stream import FALLBACK_EXTRACTOR_ARGS, StreamResolver

    resolver = StreamResolver()
    calls = []

    def fake_probe(target, max_attempts=3, options_override=None):
        calls.append(options_override)
        if options_override is None:
            return {"formats": []}
        return {
            "formats": [
                {
                    "format_id": "140",
                    "ext": "m4a",
                    "acodec": "mp4a.40.2",
                    "vcodec": "none",
                    "protocol": "https",
                    "abr": 128,
                    "url": "https://example.com/audio.m4a",
                }
            ]
        }

    resolver._probe = fake_probe
    url, msg, perm = resolver.resolve("abc123")
    assert url == "https://example.com/audio.m4a"
    assert msg == ""
    assert perm is False
    assert len(calls) == 2
    assert calls[0] is None
    assert calls[1] == {"extractor_args": FALLBACK_EXTRACTOR_ARGS}


def test_stream_resolver_reuses_ytdl_and_drops_on_transient_error():
    resolver = StreamResolver()
    fake_ydl = MagicMock()
    fake_ydl.extract_info.return_value = {
        "formats": [
            {
                "format_id": "140",
                "ext": "m4a",
                "acodec": "mp4a.40.2",
                "vcodec": "none",
                "protocol": "https",
                "abr": 128,
                "url": "https://example.com/pooled.m4a",
            }
        ]
    }
    with patch("ember.stream.yt_dlp.YoutubeDL", return_value=fake_ydl) as mock_cls:
        resolver.warmup()
        url1, _, _ = resolver.resolve("vid_1")
        url2, _, _ = resolver.resolve("vid_2")
        assert url1 == "https://example.com/pooled.m4a"
        assert url2 == "https://example.com/pooled.m4a"
        # Reused across warmup + 2 resolves -> instantiated only once
        assert mock_cls.call_count == 1

        # Simulate transient network drop -> pooled instance is dropped & recreated on next call
        fake_ydl.extract_info.side_effect = RuntimeError("socket timeout")
        try:
            resolver._probe("https://www.youtube.com/watch?v=vid_3", max_attempts=1)
        except RuntimeError:
            pass
        assert fake_ydl.close.called
        assert len(resolver._ydl_pool) == 0


def test_android_api_json_wrappers_and_warmup():
    from ember import android_api

    fake_song = Song(
        video_id="v1",
        title="Test Track",
        artist="Test Artist",
        duration="3:10",
        artwork_url="https://img.example/1.jpg",
        type="song",
    )
    mock_cat = MagicMock()
    mock_cat.search.return_value = [fake_song]
    mock_cat.similar.return_value = [fake_song]
    mock_resolver = MagicMock()

    with patch.object(android_api, "_get_catalog", return_value=mock_cat), patch.object(
        android_api, "_get_stream_resolver", return_value=mock_resolver
    ):
        assert android_api.warmup() is True
        mock_resolver.warmup.assert_called_once()
        import json

        parsed_search = json.loads(android_api.search_json("test", "songs"))
        assert len(parsed_search) == 1
        assert parsed_search[0]["videoId"] == "v1"

        parsed_similar = json.loads(android_api.similar_json("seed_1"))
        assert len(parsed_similar) == 1
        assert parsed_similar[0]["title"] == "Test Track"


def test_android_search_propagates_transport_failure():
    import pytest
    from ember import android_api

    with patch.object(android_api, "_get_catalog") as get_catalog:
        get_catalog.return_value.search.side_effect = TimeoutError("offline")
        with pytest.raises(TimeoutError):
            android_api.search_json("  title  ", "All")
        get_catalog.return_value.search.assert_called_once_with("title", filter_type=None)


def test_android_resolution_reports_permanent_failure():
    from ember import android_api

    with patch.object(android_api, "_get_stream_resolver") as resolver:
        resolver.return_value.resolve.return_value = (None, "unavailable", True)
        result = android_api.get_stream_url("missing")
        assert result["permanent"] == "true"
        assert not result["url"]


def test_catalog_search_distinguishes_browse_results_and_limits_unique_ids():
    from ember.catalog import CatalogSource

    cat = CatalogSource.__new__(CatalogSource)
    cat.api = MagicMock()
    cat.api.search.return_value = [
        {"browseId": "page", "title": "not playable"},
        {"videoId": "v1", "title": "First"},
        {"videoId": "v1", "title": "Second upload"},
        {"playlistId": "p", "title": "Playlist", "resultType": "playlist"},
        {"browseId": "MPRE1", "title": "Album", "category": "Albums"},
        {"videoId": "v2", "title": "Last"},
    ]
    results = cat.search("  example ", limit=3)
    assert [(r.video_id, r.type) for r in results] == [
        ("v1", "song"), ("p", "playlist"), ("MPRE1", "album")
    ]
    cat.api.get_album.return_value = {"tracks": [{"videoId": "v1"}]}
    assert cat.import_playlist("MPRE1")["tracks"][0].video_id == "v1"
    cat.api.get_album.assert_called_once_with("MPRE1")


def test_desktop_search_job_requests_playable_songs_and_passes_limit():
    from ember.jobs import SearchJob

    catalog = MagicMock()
    catalog.search.return_value = []
    SearchJob(catalog, "example", 12).run()
    catalog.search.assert_called_once_with("example", filter_type="songs", limit=12)


def test_interactive_worker_warms_guest_headers_and_skips_stale_retries():
    import pytest
    from ember import android_api

    class Client:
        def __init__(self):
            self.header_reads = 0
            self.search = MagicMock(side_effect=TimeoutError("no network"))

        @property
        def base_headers(self):
            self.header_reads += 1
            return {}

    client = Client()
    with patch.object(android_api, "_thread_local", type("Worker", (), {})()), patch(
        "ember.catalog.YTMusic", return_value=client
    ) as factory:
        assert android_api.warmup("catalog")
        assert client.header_reads == 1
        with pytest.raises(TimeoutError):
            android_api.search_json("prefix")
        factory.assert_called_once()
        client.search.assert_called_once()
