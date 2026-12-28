"""Tests for Ember's Playlists feature (storage, import flow, and queue integration)."""

import os
import tempfile
from unittest.mock import MagicMock, patch
import pytest
from ember.models import Song
from ember.storage import EmberStorage
from ember.importer import parse_youtube_playlist, fetch_spotify_tracks
from ember.catalog import CatalogSource
from ember.player import PlaybackCore


@pytest.fixture
def temp_storage():
    with tempfile.TemporaryDirectory() as tmp_dir:
        db_path = os.path.join(tmp_dir, "test_playlists.db")
        storage = EmberStorage(db_path=db_path)
        yield storage


def test_playlist_creation_and_retrieval(temp_storage):
    pl_id = temp_storage.create_playlist("Chill Vibes", source_type="custom")
    assert pl_id > 0

    pl = temp_storage.get_playlist(pl_id)
    assert pl is not None
    assert pl["name"] == "Chill Vibes"
    assert pl["source_type"] == "custom"
    assert pl["track_count"] == 0

    playlists = temp_storage.get_playlists()
    assert len(playlists) == 1
    assert playlists[0]["id"] == pl_id
    assert playlists[0]["name"] == "Chill Vibes"


def test_playlist_add_tracks_and_duplicates(temp_storage):
    pl_id = temp_storage.create_playlist("Workout", source_type="custom")

    song1 = Song("s1", "Song One", "Artist A", duration="3:15")
    song2 = Song("s2", "Song Two", "Artist B", duration="4:20")
    song3 = Song("s1", "Song One Duplicate", "Artist A", duration="3:15")

    temp_storage.add_tracks_to_playlist(pl_id, [song1, song2, song3])

    tracks = temp_storage.get_playlist_tracks(pl_id)
    assert len(tracks) == 2
    assert tracks[0].video_id == "s1"
    assert tracks[0].title == "Song One"
    assert tracks[1].video_id == "s2"

    pl = temp_storage.get_playlist(pl_id)
    assert pl["track_count"] == 2


def test_playlist_remove_track_and_recompact(temp_storage):
    pl_id = temp_storage.create_playlist("Favorites 2", source_type="custom")
    songs = [
        Song(f"v_{i}", f"Track {i}", "Artist", duration="3:00")
        for i in range(5)
    ]
    temp_storage.add_tracks_to_playlist(pl_id, songs)
    assert len(temp_storage.get_playlist_tracks(pl_id)) == 5

    # Remove track 2 (v_2)
    temp_storage.remove_track_from_playlist(pl_id, "v_2")
    remaining = temp_storage.get_playlist_tracks(pl_id)
    assert len(remaining) == 4
    vids = [s.video_id for s in remaining]
    assert "v_2" not in vids
    assert vids == ["v_0", "v_1", "v_3", "v_4"]


def test_playlist_rename_and_deletion_cascade(temp_storage):
    pl_id = temp_storage.create_playlist("Old Name", source_type="custom")
    songs = [Song("x1", "Track 1", "Artist")]
    temp_storage.add_tracks_to_playlist(pl_id, songs)

    # Rename
    renamed = temp_storage.rename_playlist(pl_id, "New Name")
    assert renamed is True
    pl = temp_storage.get_playlist(pl_id)
    assert pl["name"] == "New Name"

    # Delete
    deleted = temp_storage.delete_playlist(pl_id)
    assert deleted is True
    assert temp_storage.get_playlist(pl_id) is None
    assert len(temp_storage.get_playlists()) == 0
    assert len(temp_storage.get_playlist_tracks(pl_id)) == 0


def test_core_enqueue_and_enqueue_many():
    mock_catalog = MagicMock(spec=CatalogSource)
    mock_resolver = MagicMock()
    core = PlaybackCore(catalog=mock_catalog, resolver=mock_resolver)

    s1 = Song("v1", "One", "A")
    s2 = Song("v2", "Two", "B")
    s3 = Song("v3", "Three", "C")

    core.enqueue(s1)
    assert len(core.queue) == 1
    assert core.queue[0].video_id == "v1"

    core.enqueue_many([s2, s3])
    assert len(core.queue) == 3
    assert [s.video_id for s in core.queue] == ["v1", "v2", "v3"]


def test_importer_title_extraction_youtube():
    mock_data = {
        "title": "Late Night Lo-Fi Beats",
        "entries": [
            {
                "id": "abc12345678",
                "title": "Midnight Rain",
                "uploader": "Chill Artist",
                "duration": 225,
                "thumbnails": [{"url": "http://thumb.jpg"}],
            }
        ],
    }
    with patch("yt_dlp.YoutubeDL") as mock_ydl_cls:
        instance = MagicMock()
        instance.extract_info.return_value = mock_data
        mock_ydl_cls.return_value.__enter__.return_value = instance

        title, songs = parse_youtube_playlist("https://youtube.com/playlist?list=PL123")
        assert title == "Late Night Lo-Fi Beats"
        assert len(songs) == 1
        assert songs[0].title == "Midnight Rain"
        assert songs[0].artist == "Chill Artist"
        assert songs[0].duration == "3:45"


def test_import_playlist_handles_single_youtube_and_spotify_songs():
    cat = CatalogSource()
    cat.api = MagicMock()
    cat.api.get_watch_playlist.return_value = {
        "tracks": [
            {
                "videoId": "dQw4w9WgXcQ",
                "title": "Never Gonna Give You Up",
                "artists": [{"name": "Rick Astley"}],
                "length": "3:34",
                "thumbnails": [{"url": "https://img.example/thumb.jpg", "width": 500, "height": 500}],
            }
        ]
    }
    res = cat.import_playlist("https://music.youtube.com/watch?v=dQw4w9WgXcQ&list=RDAMVMdQw4w9WgXcQ")
    assert res["kind"] == "single"
    assert len(res["tracks"]) == 1
    assert res["tracks"][0].video_id == "dQw4w9WgXcQ"
    cat.api.get_playlist.assert_not_called()

    cat.api.get_playlist.return_value = {
        "title": "My Playlist",
        "tracks": [
            {"videoId": "s1", "title": "Song 1", "artists": [{"name": "Artist 1"}]},
            {"videoId": "s2", "title": "Song 2", "artists": [{"name": "Artist 2"}]},
        ],
    }
    pl_res = cat.import_playlist("https://music.youtube.com/playlist?list=PL12345")
    assert pl_res["kind"] == "playlist"
    assert pl_res["title"] == "My Playlist"
    assert len(pl_res["tracks"]) == 2

    mock_resp = MagicMock()
    mock_resp.status_code = 200
    mock_resp.text = (
        '<script id="__NEXT_DATA__" type="application/json">'
        '{"props":{"pageProps":{"state":{"data":{"entity":{'
        '"name":"Single Hit","artists":[{"name":"Singer One"}]'
        '}}}}}}'
        '</script>'
    )
    with patch("requests.get", return_value=mock_resp):
        cat.api.search.return_value = [
            {"videoId": "yt_single_1", "title": "Single Hit", "artists": [{"name": "Singer One"}]}
        ]
        sp_res = cat.import_playlist("https://open.spotify.com/track/4cOdK2wGLETKBW3PvgPWqT?si=abc")
        assert sp_res["kind"] == "single"
        assert len(sp_res["tracks"]) == 1
        assert sp_res["tracks"][0].video_id == "yt_single_1"

