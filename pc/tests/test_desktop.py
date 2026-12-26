"""Desktop paths from user actions to background jobs."""
from unittest.mock import MagicMock, patch

from ember.catalog import CatalogSource
from ember.exporter import AudioExporter
from ember.jobs import SearchJob
from ember.models import Song
from ember.panel import FloatingPanel
from ember.stream import _is_permanent_failure


def test_search_job_only_queues_playable_results():
    catalog = CatalogSource.__new__(CatalogSource)
    catalog.api = MagicMock()
    catalog.api.search.return_value = [
        {"browseId": "UCartist", "resultType": "artist"},
        {"videoId": "first"}, {"videoId": "second"},
    ]
    job = SearchJob(catalog, "query", 1)
    tracks = []
    job.signals.done.connect(lambda _, results: tracks.extend(results))
    job.run()
    catalog.api.search.assert_called_once_with("query", filter="songs", limit=1)
    assert [s.video_id for s in tracks] == ["first"]


def test_playlist_panel_dispatches_correct_arguments():
    panel = MagicMock()
    url = "https://www.youtube.com/playlist?list=PLtest"
    FloatingPanel._import_playlist(panel, url)
    job = panel.core.pool.start.call_args.args[0]
    with patch("ember.importer.parse_youtube_playlist", return_value=("List", [Song("id", "T", "A")])) as parse:
        job.run()
    parse.assert_called_once_with(url)
    assert job.catalog is panel.core.catalog
    panel._on_playlist_ready.assert_called_once()


def test_uncached_export_uses_resolved_url(tmp_path):
    resolver = MagicMock()
    resolver.resolve.return_value = ("https://example.invalid/audio", "", False)
    exporter = AudioExporter(cache=None, resolver=resolver, base_dir=tmp_path)
    with patch("ember.exporter.requests.get") as get, patch.object(exporter, "_tag_audio_file"):
        get.return_value.iter_content.return_value = [b"test"]
        result = exporter.export_song(Song("id", "Title", "Artist"))
    assert get.call_args.args[0] == "https://example.invalid/audio"
    assert result.read_bytes() == b"test"


def test_unavailable_video_is_permanent():
    assert _is_permanent_failure(RuntimeError("This video is unavailable"))
