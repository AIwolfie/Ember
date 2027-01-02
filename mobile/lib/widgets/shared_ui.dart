import 'dart:ui';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import 'package:ember_flutter/blocs/audio/audio_bloc.dart';
import 'package:ember_flutter/blocs/audio/audio_event.dart';
import 'package:ember_flutter/blocs/audio/audio_state.dart';
import 'package:ember_flutter/widgets/playlist_sheet.dart';

import 'package:ember_flutter/services/recommender_service.dart';
import 'package:ember_flutter/theme.dart';
import 'package:ember_flutter/blocs/storage/storage_bloc.dart';
import 'package:ember_flutter/blocs/storage/storage_event.dart';
import 'package:ember_flutter/screens/download/bloc/download_bloc.dart';
import 'package:ember_flutter/screens/artist/artist_screen.dart';
import 'package:ember_flutter/screens/playlist/playlist_screen.dart';

class SharedUI {
  static Widget buildSectionTitle(
    String title, {
    String? eyebrow,
    VoidCallback? onMoreTap,
    VoidCallback? onPlayAll,
  }) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16.0, 14.0, 16.0, 10.0),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                if (eyebrow != null && eyebrow.isNotEmpty) ...[
                  Text(
                    eyebrow.toUpperCase(),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Colors.white54,
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      letterSpacing: 0.9,
                    ),
                  ),
                  const SizedBox(height: 2),
                ],
                Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 22,
                    fontWeight: FontWeight.w800,
                    letterSpacing: -0.5,
                  ),
                ),
              ],
            ),
          ),
          if (onPlayAll != null)
            Padding(
              padding: const EdgeInsets.only(left: 12.0),
              child: Material(
                color: Colors.transparent,
                child: InkWell(
                  onTap: onPlayAll,
                  borderRadius: BorderRadius.circular(20),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12.0,
                      vertical: 5.0,
                    ),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(20),
                      border: Border.all(
                        color: Colors.white.withValues(alpha: 0.24),
                      ),
                    ),
                    child: const Text(
                      'Play all',
                      style: TextStyle(
                        color: Colors.white,
                        fontWeight: FontWeight.w600,
                        fontSize: 12,
                      ),
                    ),
                  ),
                ),
              ),
            )
          else if (onMoreTap != null)
            Material(
              color: Colors.transparent,
              child: InkWell(
                onTap: onMoreTap,
                borderRadius: BorderRadius.circular(16),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8.0,
                    vertical: 4.0,
                  ),
                  child: Text(
                    'More',
                    style: TextStyle(
                      color: YTColors.primary,
                      fontWeight: FontWeight.w600,
                      fontSize: 14,
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  static void showTrackOptions(
    BuildContext context,
    Map<String, String> track, {
    String? removeFromPlaylistName,
  }) {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) {
        return ClipRRect(
          borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
          child: BackdropFilter(
            filter: ImageFilter.blur(sigmaX: 25, sigmaY: 25),
            child: Container(
              color: YTColors.surface.withValues(alpha: 0.8),
              padding: const EdgeInsets.only(top: 8, bottom: 16),
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                  Center(
                    child: Container(
                      width: 40,
                      height: 4,
                      margin: const EdgeInsets.only(bottom: 16),
                      decoration: BoxDecoration(color: Colors.white30, borderRadius: BorderRadius.circular(2)),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16.0, vertical: 8.0),
                    child: Row(
                      children: [
                        ClipRRect(
                          borderRadius: BorderRadius.circular(8),
                          child: CachedNetworkImage(
                            imageUrl: track['artworkUrl'] ?? '',
                            width: 48,
                            height: 48,
                            fit: BoxFit.cover,
                            errorWidget: (context, error, stackTrace) => Container(
                              width: 48,
                              height: 48,
                              color: YTColors.surfaceLight,
                              child: const Icon(Icons.music_note, color: YTColors.secondary),
                            ),
                          ),
                        ),
                        const SizedBox(width: 16),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                track['title'] ?? 'Unknown',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 16),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                track['artist'] ?? '',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(color: YTColors.secondary, fontSize: 14),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                  const Divider(color: Colors.white10),
                  ListTile(
                    leading: const Icon(Icons.radio_rounded, color: Colors.white),
                    title: const Text(
                      'Start Radio',
                      style: TextStyle(color: Colors.white, fontWeight: FontWeight.w500),
                    ),
                    onTap: () async {
                      final videoId = track['videoId'] ?? '';
                      final audioBloc = context.read<AudioBloc>();
                      final messenger = ScaffoldMessenger.of(context);
                      Navigator.pop(ctx);
                      if (videoId.isEmpty) return;
                      messenger.showSnackBar(
                        const SnackBar(
                          content: Text('Starting personalized radio...'),
                          duration: Duration(seconds: 2),
                        ),
                      );
                      // The audio queue fills radio in the background.
                      audioBloc.add(AudioPlayQueue([track]));
                    },
                  ),
                  ListTile(
                    leading: const Icon(Icons.not_interested_rounded, color: Colors.white70),
                    title: const Text(
                      'Not Interested',
                      style: TextStyle(color: Colors.white, fontWeight: FontWeight.w500),
                    ),
                    onTap: () async {
                      final audioBloc = context.read<AudioBloc>();
                      final messenger = ScaffoldMessenger.of(context);
                      Navigator.pop(ctx);
                      await RecommenderService.instance.markNotInterested(track);
                      if (audioBloc.state.currentTrack?['videoId'] == track['videoId']) {
                        audioBloc.add(AudioSeekToNext());
                      }
                      messenger.showSnackBar(
                        const SnackBar(
                          content: Text("Got it — we'll tune your recommendations"),
                          duration: Duration(seconds: 2),
                        ),
                      );
                    },
                  ),
                  if ((track['artist'] ?? '').trim().isNotEmpty)
                    ListTile(
                      leading: const Icon(Icons.person_off_outlined, color: Colors.white70),
                      title: Text(
                        "Don't play ${RecommenderService.splitArtists(track['artist']).firstOrNull ?? track['artist']}",
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w500),
                      ),
                      onTap: () async {
                        final artistName =
                            RecommenderService.splitArtists(track['artist']).firstOrNull ??
                                track['artist'] ??
                                '';
                        final audioBloc = context.read<AudioBloc>();
                        final messenger = ScaffoldMessenger.of(context);
                        Navigator.pop(ctx);
                        await RecommenderService.instance.muteArtist(artistName);
                        final currArtist = audioBloc.state.currentTrack?['artist'] ?? '';
                        if (currArtist.toLowerCase().contains(artistName.toLowerCase())) {
                          audioBloc.add(AudioSeekToNext());
                        }
                        messenger.showSnackBar(
                          SnackBar(
                            content: Text("Muted $artistName from recommendations"),
                            duration: const Duration(seconds: 2),
                          ),
                        );
                      },
                    ),
                  ListTile(
                    leading: const Icon(Icons.playlist_play_rounded, color: Colors.white),
                    title: const Text(
                      'Play Next',
                      style: TextStyle(color: Colors.white, fontWeight: FontWeight.w500),
                    ),
                    onTap: () {
                      context.read<AudioBloc>().add(AudioPlayNext(track));
                      Navigator.pop(ctx);
                      ScaffoldMessenger.of(context)
                          .showSnackBar(const SnackBar(content: Text('Playing next in queue'), duration: Duration(seconds: 2)));
                    },
                  ),
                  ListTile(
                    leading: const Icon(Icons.queue_music_rounded, color: Colors.white),
                    title: const Text(
                      'Add to Queue',
                      style: TextStyle(color: Colors.white, fontWeight: FontWeight.w500),
                    ),
                    onTap: () {
                      context.read<AudioBloc>().add(AudioAddToQueue(track));
                      Navigator.pop(ctx);
                      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Added to queue'), duration: Duration(seconds: 2)));
                    },
                  ),
                  ListTile(
                    leading: const Icon(Icons.favorite_border, color: Colors.white),
                    title: const Text(
                      'Toggle Favorite',
                      style: TextStyle(color: Colors.white, fontWeight: FontWeight.w500),
                    ),
                    onTap: () {
                      context.read<StorageBloc>().add(StorageToggleFavorite(track));
                      Navigator.pop(ctx);
                      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Updated Favorites')));
                    },
                  ),
                  ListTile(
                    leading: const Icon(Icons.playlist_add, color: Colors.white),
                    title: const Text(
                      'Add to Playlist',
                      style: TextStyle(color: Colors.white, fontWeight: FontWeight.w500),
                    ),
                    onTap: () {
                      Navigator.pop(ctx);
                      showPlaylistSheet(context, track: track);
                    },
                  ),
                  if (removeFromPlaylistName != null)
                    ListTile(
                      leading: const Icon(Icons.delete_outline, color: Colors.redAccent),
                      title: const Text(
                        'Remove from Playlist',
                        style: TextStyle(color: Colors.white, fontWeight: FontWeight.w500),
                      ),
                      onTap: () {
                        Navigator.pop(ctx);
                        context.read<StorageBloc>().add(
                              StorageRemoveFromPlaylist(
                                name: removeFromPlaylistName,
                                videoId: track['videoId'] ?? '',
                              ),
                            );
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(content: Text('Removed track from playlist')),
                        );
                      },
                    ),
                  BlocBuilder<DownloadBloc, DownloadState>(
                    builder: (context, downloadState) {
                      final videoId = track['videoId'] ?? '';
                      final isDownloaded = downloadState.isDownloaded(videoId);
                      final isDownloading = downloadState.isDownloading(videoId);

                      if (isDownloading) {
                        return ListTile(
                          leading: SizedBox(width: 24, height: 24, child: CircularProgressIndicator(strokeWidth: 2, color: YTColors.primary)),
                          title: const Text(
                            'Downloading...',
                            style: TextStyle(color: Colors.white, fontWeight: FontWeight.w500),
                          ),
                        );
                      }

                      return ListTile(
                        leading: Icon(
                          isDownloaded ? Icons.delete_outline_rounded : Icons.download_rounded,
                          color: isDownloaded ? Colors.redAccent : Colors.white,
                        ),
                        title: Text(
                          isDownloaded ? 'Remove Download' : 'Download for Offline',
                          style: TextStyle(color: isDownloaded ? Colors.redAccent : Colors.white, fontWeight: FontWeight.w500),
                        ),
                        onTap: () {
                          Navigator.pop(ctx);
                          if (isDownloaded) {
                            context.read<DownloadBloc>().add(DownloadRemoveEvent(videoId));
                            ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Removed offline download')));
                          } else {
                            context.read<DownloadBloc>().add(DownloadStartEvent(track));
                            ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Downloading for offline...')));
                          }
                        },
                      );
                    },
                  ),
                ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  static void handleItemTap(BuildContext context, Map<String, String> track, List<Map<String, String>> contextItems, int index) {
    final type = track['type'] ?? 'song';
    if (type == 'artist') {
      Navigator.push(context, MaterialPageRoute(builder: (_) => ArtistScreen(artistInfo: track)));
    } else if (type == 'playlist' || type == 'album' || type == 'podcast') {
      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => PlaylistScreen(playlistName: track['title'] ?? 'Playlist', remoteIdentifier: track['browseId'] ?? track['videoId']),
        ),
      );
    } else {
      playFromList(context, contextItems, index);
    }
  }

  static void playFromList(BuildContext context, List<Map<String, String>> list, int index) {
    HapticFeedback.selectionClick();
    context.read<AudioBloc>().add(AudioPlayQueue(list, startIndex: index));
  }

  static Widget buildHorizontalList(List<Map<String, String>> items, {String listId = 'default'}) {
    if (items.isEmpty) return const SizedBox.shrink();
    final bool isArtistList = items.first['type'] == 'artist';
    final double itemWidth = isArtistList ? 116 : 140;

    return SizedBox(
      height: isArtistList ? 176 : 220,
      child: ListView.builder(
        physics: const ClampingScrollPhysics(),
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 12.0),
        itemCount: items.length,
        itemBuilder: (context, index) {
          final track = items[index];
          return Container(
            margin: const EdgeInsets.symmetric(horizontal: 8.0, vertical: 8.0),
            width: itemWidth,
            child: Material(
              color: Colors.transparent,
              child: InkWell(
                onLongPress: () => showTrackOptions(context, track),
                onTapDown: (_) => context.read<AudioBloc>().prepareTrack(track),
                onTap: () => handleItemTap(context, track, items, index),
                borderRadius: BorderRadius.circular(12),
                splashColor: Colors.white12,
                highlightColor: Colors.white10,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: Hero(
                        tag: 'album_art_${track['videoId']}_${listId}_$index',
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(track['type'] == 'artist' ? itemWidth / 2 : 12),
                          child: Stack(
                            fit: StackFit.expand,
                            children: [
                              CachedNetworkImage(
                                imageUrl: track['artworkUrl'] ?? track['image'] ?? '',
                                width: itemWidth,
                                memCacheWidth: 320,
                                fit: BoxFit.cover,
                                placeholder: (c, u) => Container(width: itemWidth, color: YTColors.surfaceLight),
                                errorWidget: (context, error, stackTrace) => Container(
                                  width: itemWidth,
                                  color: YTColors.surfaceLight,
                                  child: Icon(track['type'] == 'artist' ? Icons.person : Icons.music_note, color: YTColors.secondary, size: isArtistList ? 36 : 48),
                                ),
                              ),
                              BlocBuilder<AudioBloc, AudioState>(
                                buildWhen: (prev, curr) {
                                  final id = track['videoId'] ?? '';
                                  if (id.isEmpty) return false;
                                  final prevActive =
                                      prev.currentTrack?['videoId'] == id;
                                  final currActive =
                                      curr.currentTrack?['videoId'] == id;
                                  if (!prevActive && !currActive) return false;
                                  return prevActive != currActive ||
                                      prev.playerState?.playing !=
                                          curr.playerState?.playing ||
                                      prev.isFetchingStream !=
                                          curr.isFetchingStream;
                                },
                                builder: (context, audioState) {
                                  if (track['videoId'] != null &&
                                      track['videoId']!.isNotEmpty &&
                                      audioState.currentTrack?['videoId'] == track['videoId']) {
                                    final isPlaying = audioState.playerState?.playing ?? false;
                                    final isBusy = audioState.isFetchingStream;
                                    return Container(
                                      color: Colors.black54,
                                      child: Center(
                                        child: isBusy
                                            ? SizedBox(
                                                width: 28,
                                                height: 28,
                                                child: CircularProgressIndicator(
                                                  strokeWidth: 2.5,
                                                  color: YTColors.primary,
                                                ),
                                              )
                                            : Icon(
                                                isPlaying ? Icons.equalizer : Icons.pause_rounded,
                                                color: YTColors.primary,
                                                size: 44,
                                              ),
                                      ),
                                    );
                                  }
                                  return const SizedBox.shrink();
                                },
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 10),
                    Text(
                      track['title'] ?? 'Unknown',
                      textAlign: isArtistList ? TextAlign.center : TextAlign.start,
                      style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600, fontSize: 14),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    if (!isArtistList) const SizedBox(height: 4),
                    if (!isArtistList)
                      Text(
                        track['artist'] ?? '',
                        style: const TextStyle(color: YTColors.secondary, fontSize: 13),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  static Widget buildQuickPicksGrid(BuildContext context, List<Map<String, String>> items, {int numRows = 4}) {
    if (items.isEmpty) return const SizedBox.shrink();
    return SwipeableQuickPicksGrid(items: items, numRows: numRows);
  }

  /// YouTube Music-style 2-row compact square tile carousel for "Listen Again".
  static Widget buildListenAgainGrid(
    BuildContext context,
    List<Map<String, String>> items,
  ) {
    if (items.isEmpty) return const SizedBox.shrink();

    // Group into columns of 2 items each
    final List<List<Map<String, String>>> columns = [];
    for (int i = 0; i < items.length; i += 2) {
      columns.add(
        items.sublist(i, i + 2 > items.length ? items.length : i + 2),
      );
    }

    return SizedBox(
      height: 294,
      child: ListView.builder(
        physics: const ClampingScrollPhysics(),
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 12.0),
        itemCount: columns.length,
        itemBuilder: (context, colIndex) {
          final col = columns[colIndex];
          return Container(
            width: 112,
            margin: const EdgeInsets.symmetric(horizontal: 6.0),
            child: Column(
              children: col.asMap().entries.map((entry) {
                final rowIdx = entry.key;
                final track = entry.value;
                final flatIndex = (colIndex * 2) + rowIdx;
                return Expanded(
                  child: Padding(
                    padding: EdgeInsets.only(bottom: rowIdx == 0 ? 10.0 : 0.0),
                    child: Material(
                      color: Colors.transparent,
                      child: InkWell(
                        onTapDown: (_) => context.read<AudioBloc>().prepareTrack(track),
                        onTap: () =>
                            handleItemTap(context, track, items, flatIndex),
                        onLongPress: () => showTrackOptions(context, track),
                        borderRadius: BorderRadius.circular(10),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Expanded(
                              child: ClipRRect(
                                borderRadius: BorderRadius.circular(8),
                                child: Stack(
                                  fit: StackFit.expand,
                                  children: [
                                    CachedNetworkImage(
                                      imageUrl: track['artworkUrl'] ?? '',
                                      memCacheWidth: 260,
                                      fit: BoxFit.cover,
                                      placeholder: (c, u) => Container(
                                        color: YTColors.surfaceLight,
                                      ),
                                      errorWidget: (c, e, s) => Container(
                                        color: YTColors.surfaceLight,
                                        child: const Icon(
                                          Icons.music_note,
                                          color: YTColors.secondary,
                                          size: 30,
                                        ),
                                      ),
                                    ),
                                    Positioned(
                                      right: 6,
                                      bottom: 6,
                                      child: Container(
                                        padding: const EdgeInsets.all(4),
                                        decoration: BoxDecoration(
                                          color: Colors.black
                                              .withValues(alpha: 0.62),
                                          shape: BoxShape.circle,
                                        ),
                                        child: const Icon(
                                          Icons.play_arrow_rounded,
                                          color: Colors.white,
                                          size: 16,
                                        ),
                                      ),
                                    ),
                                    BlocBuilder<AudioBloc, AudioState>(
                                      buildWhen: (prev, curr) {
                                        final id = track['videoId'] ?? '';
                                        if (id.isEmpty) return false;
                                        final prevActive =
                                            prev.currentTrack?['videoId'] == id;
                                        final currActive =
                                            curr.currentTrack?['videoId'] == id;
                                        if (!prevActive && !currActive) {
                                          return false;
                                        }
                                        return prevActive != currActive ||
                                            prev.playerState?.playing !=
                                                curr.playerState?.playing;
                                      },
                                      builder: (context, audioState) {
                                        if (track['videoId'] != null &&
                                            track['videoId']!.isNotEmpty &&
                                            audioState.currentTrack?['videoId'] ==
                                                track['videoId']) {
                                          final isPlaying =
                                              audioState.playerState?.playing ??
                                                  false;
                                          return Container(
                                            color: Colors.black54,
                                            child: Center(
                                              child: Icon(
                                                isPlaying
                                                    ? Icons.equalizer
                                                    : Icons.pause_rounded,
                                                color: YTColors.primary,
                                                size: 28,
                                              ),
                                            ),
                                          );
                                        }
                                        return const SizedBox.shrink();
                                      },
                                    ),
                                  ],
                                ),
                              ),
                            ),
                            const SizedBox(height: 6),
                            Text(
                              track['title'] ?? 'Unknown',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: Colors.white,
                                fontWeight: FontWeight.w600,
                                fontSize: 12.5,
                              ),
                            ),
                            Text(
                              track['artist'] ?? '',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: Colors.white60,
                                fontSize: 11.5,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                );
              }).toList(),
            ),
          );
        },
      ),
    );
  }

  /// YouTube Music-style "Mixed for you" horizontal playlist cards.
  static Widget buildMixCarousel(
    BuildContext context,
    List<Map<String, dynamic>> mixes,
  ) {
    if (mixes.isEmpty) return const SizedBox.shrink();

    final List<Color> accents = [
      YTColors.primary,
      const Color(0xFF4DD0E1),
      const Color(0xFFBA68C8),
      const Color(0xFF81C784),
    ];

    return SizedBox(
      height: 224,
      child: ListView.builder(
        physics: const ClampingScrollPhysics(),
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 12.0),
        itemCount: mixes.length,
        itemBuilder: (context, index) {
          final mix = mixes[index];
          final title = mix['title']?.toString() ?? 'My Mix ${index + 1}';
          final subtitle = mix['subtitle']?.toString() ?? '';
          final rawTracks = (mix['tracks'] as List<dynamic>? ?? []);
          final tracks = rawTracks
              .map(
                (e) => (e as Map).map(
                  (k, v) => MapEntry(k.toString(), v?.toString() ?? ''),
                ),
              )
              .toList();
          if (tracks.isEmpty) return const SizedBox.shrink();

          final coverUrl = tracks.first['artworkUrl'] ?? '';
          final accent = accents[index % accents.length];

          return Container(
            width: 156,
            margin: const EdgeInsets.symmetric(horizontal: 6.0, vertical: 6.0),
            child: Material(
              color: Colors.transparent,
              child: InkWell(
                borderRadius: BorderRadius.circular(12),
                onTap: () => playFromList(context, tracks, 0),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(12),
                        child: Stack(
                          fit: StackFit.expand,
                          children: [
                            CachedNetworkImage(
                              imageUrl: coverUrl,
                              memCacheWidth: 340,
                              fit: BoxFit.cover,
                              placeholder: (c, u) =>
                                  Container(color: YTColors.surfaceLight),
                              errorWidget: (c, e, s) => Container(
                                color: YTColors.surfaceLight,
                                child: const Icon(
                                  Icons.queue_music_rounded,
                                  color: YTColors.secondary,
                                  size: 44,
                                ),
                              ),
                            ),
                            Container(
                              decoration: BoxDecoration(
                                gradient: LinearGradient(
                                  begin: Alignment.topCenter,
                                  end: Alignment.bottomCenter,
                                  colors: [
                                    Colors.transparent,
                                    Colors.black.withValues(alpha: 0.78),
                                  ],
                                  stops: const [0.4, 1.0],
                                ),
                              ),
                            ),
                            Positioned(
                              left: 0,
                              top: 0,
                              bottom: 0,
                              width: 4,
                              child: Container(color: accent),
                            ),
                            Positioned(
                              left: 10,
                              right: 10,
                              bottom: 10,
                              child: Row(
                                mainAxisAlignment:
                                    MainAxisAlignment.spaceBetween,
                                crossAxisAlignment: CrossAxisAlignment.end,
                                children: [
                                  Expanded(
                                    child: Text(
                                      title,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        color: Colors.white,
                                        fontWeight: FontWeight.w800,
                                        fontSize: 15,
                                        letterSpacing: -0.2,
                                      ),
                                    ),
                                  ),
                                  Container(
                                    padding: const EdgeInsets.all(5),
                                    decoration: BoxDecoration(
                                      color: accent,
                                      shape: BoxShape.circle,
                                    ),
                                    child: const Icon(
                                      Icons.play_arrow_rounded,
                                      color: Colors.black,
                                      size: 16,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white,
                        fontWeight: FontWeight.w700,
                        fontSize: 14,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      subtitle.isNotEmpty
                          ? subtitle
                          : '${tracks.length} songs',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: YTColors.secondary,
                        fontSize: 12.5,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

class SwipeableQuickPicksGrid extends StatefulWidget {
  final List<Map<String, String>> items;
  final int numRows;
  const SwipeableQuickPicksGrid({super.key, required this.items, this.numRows = 4});

  @override
  State<SwipeableQuickPicksGrid> createState() => _SwipeableQuickPicksGridState();
}

class _SwipeableQuickPicksGridState extends State<SwipeableQuickPicksGrid> {
  final PageController _pageController = PageController(viewportFraction: 0.92);
  int _currentPage = 0;

  @override
  void dispose() {
    _pageController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final int numRows = widget.numRows;
    final List<List<Map<String, String>>> chunks = [];
    for (var i = 0; i < widget.items.length; i += numRows) {
      chunks.add(widget.items.sublist(i, i + numRows > widget.items.length ? widget.items.length : i + numRows));
      if (chunks.length == 4) break;
    }

    // Determine safe height based on row count
    final double gridHeight = (numRows == 2) ? 144 : 265;

    return Column(
      children: [
        SizedBox(
          height: gridHeight,
          child: PageView.builder(
            controller: _pageController,
            onPageChanged: (index) {
              setState(() {
                _currentPage = index;
              });
            },
            itemCount: chunks.length,
            itemBuilder: (context, chunkIndex) {
              final chunk = chunks[chunkIndex];
              return Padding(
                padding: const EdgeInsets.only(right: 8.0),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.start,
                  children: chunk.asMap().entries.map((entry) {
                    final track = entry.value;
                    final internalIndex = (chunkIndex * numRows) + entry.key;
                    return Padding(
                      padding: const EdgeInsets.only(bottom: 8.0),
                      child: Material(
                        color: Colors.transparent,
                        child: InkWell(
                          onTapDown: (_) => context.read<AudioBloc>().prepareTrack(track),
                          onTap: () => SharedUI.handleItemTap(context, track, widget.items, internalIndex),
                          onLongPress: () => SharedUI.showTrackOptions(context, track),
                          borderRadius: BorderRadius.circular(8),
                          splashColor: Colors.white12,
                          highlightColor: Colors.white10,
                          child: Row(
                            children: [
                              ClipRRect(
                                borderRadius: BorderRadius.circular(6),
                                child: SizedBox(
                                  width: 56,
                                  height: 56,
                                  child: Stack(
                                    fit: StackFit.expand,
                                    children: [
                                      CachedNetworkImage(
                                        imageUrl: track['artworkUrl'] ?? '',
                                        memCacheWidth: 160,
                                        fit: BoxFit.cover,
                                        placeholder: (c, u) => Container(color: YTColors.surfaceLight),
                                        errorWidget: (c, e, s) => Container(
                                          color: YTColors.surfaceLight,
                                          child: const Icon(Icons.music_note, color: Colors.white54, size: 24),
                                        ),
                                      ),
                                      BlocBuilder<AudioBloc, AudioState>(
                                        buildWhen: (prev, curr) {
                                          final id = track['videoId'] ?? '';
                                          if (id.isEmpty) return false;
                                          final prevActive =
                                              prev.currentTrack?['videoId'] ==
                                                  id;
                                          final currActive =
                                              curr.currentTrack?['videoId'] ==
                                                  id;
                                          if (!prevActive && !currActive) {
                                            return false;
                                          }
                                          return prevActive != currActive ||
                                              prev.playerState?.playing !=
                                                  curr.playerState?.playing ||
                                              prev.isFetchingStream !=
                                                  curr.isFetchingStream;
                                        },
                                        builder: (context, audioState) {
                                          if (track['videoId'] != null &&
                                              track['videoId']!.isNotEmpty &&
                                              audioState.currentTrack?['videoId'] == track['videoId']) {
                                            final isPlaying = audioState.playerState?.playing ?? false;
                                            final isBusy = audioState.isFetchingStream;
                                            return Container(
                                              color: Colors.black54,
                                              child: Center(
                                                child: isBusy
                                                    ? SizedBox(
                                                        width: 20,
                                                        height: 20,
                                                        child: CircularProgressIndicator(
                                                          strokeWidth: 2,
                                                          color: YTColors.primary,
                                                        ),
                                                      )
                                                    : Icon(
                                                        isPlaying ? Icons.equalizer : Icons.pause_rounded,
                                                        color: YTColors.primary,
                                                        size: 26,
                                                      ),
                                              ),
                                            );
                                          }
                                          return const SizedBox.shrink();
                                        },
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                              const SizedBox(width: 14),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  children: [
                                    Text(
                                      track['title'] ?? 'Unknown',
                                      style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 14),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                    const SizedBox(height: 3),
                                    Text(
                                      track['artist'] ?? '',
                                      style: const TextStyle(color: YTColors.secondary, fontSize: 13),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ],
                                ),
                              ),
                              IconButton(
                                icon: const Icon(Icons.more_vert, color: Colors.white54, size: 20),
                                onPressed: () => SharedUI.showTrackOptions(context, track),
                              ),
                            ],
                          ),
                        ),
                      ),
                    );
                  }).toList(),
                ),
              );
            },
          ),
        ),
        if (chunks.length > 1) const SizedBox(height: 8),
        if (chunks.length > 1)
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: List.generate(chunks.length, (index) {
              final isActive = _currentPage == index;
              return AnimatedContainer(
                duration: const Duration(milliseconds: 250),
                margin: const EdgeInsets.symmetric(horizontal: 4.0),
                height: 6.0,
                width: isActive ? 18.0 : 6.0,
                decoration: BoxDecoration(
                  color: isActive ? Colors.white : Colors.white24,
                  borderRadius: BorderRadius.circular(3.0),
                ),
              );
            }),
          ),
      ],
    );
  }
}
