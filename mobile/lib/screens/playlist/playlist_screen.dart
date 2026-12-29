import 'dart:ui';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:ember_flutter/blocs/audio/audio_bloc.dart';
import 'package:ember_flutter/blocs/audio/audio_event.dart';
import 'package:ember_flutter/blocs/audio/audio_state.dart';
import 'package:ember_flutter/widgets/mini_player.dart';
import 'package:ember_flutter/widgets/shared_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import '../../blocs/storage/storage_bloc.dart';
import '../../blocs/storage/storage_event.dart';
import '../../blocs/storage/storage_state.dart';
import '../../services/python_service.dart';
import '../../theme.dart';
import '../../utils/result.dart';
import '../../widgets/ember_app_bar.dart';

class PlaylistScreen extends StatefulWidget {
  final String playlistName;
  final String? remoteIdentifier;

  const PlaylistScreen({super.key, required this.playlistName, this.remoteIdentifier});

  @override
  State<PlaylistScreen> createState() => _PlaylistScreenState();
}

class _PlaylistScreenState extends State<PlaylistScreen> {
  bool _isLoading = false;
  List<Map<String, String>> _remoteTracks = [];
  String? _remoteArt;

  @override
  void initState() {
    super.initState();
    if (widget.remoteIdentifier != null) {
      _fetchRemotePlaylist();
    }
  }

  Future<void> _fetchRemotePlaylist() async {
    setState(() => _isLoading = true);
    final res = await PythonService.importPlaylist(widget.remoteIdentifier!);
    if (mounted) {
      setState(() => _isLoading = false);
      if (res is Success<Map<String, dynamic>>) {
        final data = res.data;
        final rawTracks = data['tracks'] as List<dynamic>;
        _remoteTracks = rawTracks.map((e) => (e as Map).map((k, v) => MapEntry(k.toString(), v?.toString() ?? ''))).toList();
        if (_remoteTracks.isNotEmpty) _remoteArt = _remoteTracks.first['artworkUrl'];
      } else if (res is Failure) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text((res as Failure).message)));
      }
    }
  }

  void _playAll(BuildContext context, List<Map<String, String>> tracks, {bool shuffle = false}) {
    if (tracks.isEmpty) return;
    HapticFeedback.selectionClick();

    final queue = shuffle ? (tracks.toList()..shuffle()) : tracks;

    context.read<AudioBloc>().add(AudioPlayQueue(queue, startIndex: 0));
  }

  @override
  Widget build(BuildContext context) {
    return BlocBuilder<ThemeCubit, EmberThemeOption>(builder: (context, themeOption) {
      return Scaffold(
        backgroundColor: YTColors.background,
        body: BlocBuilder<StorageBloc, StorageState>(
          builder: (context, storageState) {
            final isRemote = widget.remoteIdentifier != null;
            final isFavs = widget.playlistName == 'Favorites';

            final tracks = isRemote ? _remoteTracks : (isFavs ? storageState.favorites : (storageState.playlists[widget.playlistName] ?? []));
            final firstArt = isRemote ? (_remoteArt ?? '') : (tracks.isNotEmpty ? (tracks.first['artworkUrl'] ?? '') : '');

            return Stack(
              children: [
                CustomScrollView(
                  physics: const ClampingScrollPhysics(),
                  slivers: [
                    EmberSliverAppBar(
                      expandedHeight: 340,
                      pinned: true,
                      flexibleSpace: FlexibleSpaceBar(
                        titlePadding: const EdgeInsets.only(left: 16, right: 16, bottom: 16),
                        centerTitle: true,
                        title: Text(
                          widget.playlistName,
                          style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w900, fontSize: 26, letterSpacing: -0.5),
                          textAlign: TextAlign.center,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        background: Stack(
                          fit: StackFit.expand,
                          children: [
                            if (firstArt.isNotEmpty)
                              RepaintBoundary(
                                child: Stack(
                                  fit: StackFit.expand,
                                  children: [
                                    CachedNetworkImage(
                                      imageUrl: firstArt,
                                      memCacheWidth: 120,
                                      fit: BoxFit.cover,
                                      errorWidget: (c, e, s) => const SizedBox(),
                                    ),
                                    BackdropFilter(
                                      filter: ImageFilter.blur(sigmaX: 26, sigmaY: 26),
                                      child: Container(
                                        decoration: BoxDecoration(
                                          gradient: LinearGradient(
                                            begin: Alignment.topCenter,
                                            end: Alignment.bottomCenter,
                                            colors: [Colors.black26, YTColors.background],
                                            stops: const [0.1, 1.0],
                                          ),
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              )
                            else
                              Container(color: YTColors.surfaceLight),
                            // Premium Centered Artwork
                            if (firstArt.isNotEmpty)
                              Align(
                                alignment: Alignment.center,
                                child: Container(
                                  margin: const EdgeInsets.only(bottom: 40),
                                  decoration: BoxDecoration(
                                    boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.6), blurRadius: 40, offset: const Offset(0, 20))],
                                  ),
                                  child: ClipRRect(
                                    borderRadius: BorderRadius.circular(12),
                                    child: CachedNetworkImage(
                                      imageUrl: firstArt,
                                      width: 200,
                                      height: 200,
                                      fit: BoxFit.cover,
                                      placeholder: (c, u) => Container(color: YTColors.surfaceLight),
                                      errorWidget: (c, e, s) => Container(color: YTColors.surfaceLight),
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                      actions: [
                        if (!isFavs && !isRemote)
                          IconButton(
                            icon: const Icon(Icons.delete_outline, color: Colors.white),
                            onPressed: () {
                              context.read<StorageBloc>().add(StorageDeletePlaylist(widget.playlistName));
                              Navigator.pop(context);
                              ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Playlist deleted')));
                            },
                          ),
                      ],
                    ),
                    SliverToBoxAdapter(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 24.0, vertical: 20.0),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Expanded(
                              child: ElevatedButton.icon(
                                onPressed: tracks.isEmpty ? null : () => _playAll(context, tracks, shuffle: false),
                                icon: Icon(Icons.play_arrow, color: YTColors.background, size: 28),
                                label: Text(
                                  'Play',
                                  style: TextStyle(color: YTColors.background, fontWeight: FontWeight.bold, fontSize: 18),
                                ),
                                style: ElevatedButton.styleFrom(
                                  backgroundColor: Colors.white,
                                  foregroundColor: Colors.black,
                                  padding: const EdgeInsets.symmetric(vertical: 16),
                                  elevation: 0,
                                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(32)),
                                ),
                              ),
                            ),
                            const SizedBox(width: 16),
                            Expanded(
                              child: OutlinedButton.icon(
                                onPressed: tracks.isEmpty ? null : () => _playAll(context, tracks, shuffle: true),
                                icon: const Icon(Icons.shuffle, color: Colors.white, size: 28),
                                label: const Text(
                                  'Shuffle',
                                  style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 18),
                                ),
                                style: OutlinedButton.styleFrom(
                                  foregroundColor: Colors.white,
                                  side: const BorderSide(color: Colors.white24, width: 1.5),
                                  padding: const EdgeInsets.symmetric(vertical: 16),
                                  elevation: 0,
                                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(32)),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    if (_isLoading)
                      SliverToBoxAdapter(
                        child: Padding(
                          padding: const EdgeInsets.all(32.0),
                          child: Center(child: CircularProgressIndicator(color: YTColors.primary)),
                        ),
                      )
                    else
                      SliverReorderableList(
                        itemCount: tracks.length,
                        // ignore: deprecated_member_use
                        onReorder: (oldIndex, newIndex) {
                          if (oldIndex < newIndex) {
                            newIndex -= 1;
                          }
                          if (!isRemote && !isFavs) {
                            context
                                .read<StorageBloc>()
                                .add(StorageReorderPlaylist(name: widget.playlistName, oldIndex: oldIndex, newIndex: newIndex));
                          }
                        },
                        itemBuilder: (context, index) {
                          final track = tracks[index];
                          final videoId = track['videoId'] ?? '';
                          final isAddedFav = storageState.isFavorite(videoId);
                          return ReorderableDelayedDragStartListener(
                            key: ValueKey('${videoId}_$index'),
                            index: index,
                            enabled: !isRemote && !isFavs,
                            child: BlocBuilder<AudioBloc, AudioState>(
                              buildWhen: (prev, curr) {
                                final prevActive = prev.currentTrack?['videoId'] == videoId;
                                final currActive = curr.currentTrack?['videoId'] == videoId;
                                if (!prevActive && !currActive) return false;
                                return prevActive != currActive ||
                                    prev.playerState?.playing != curr.playerState?.playing ||
                                    prev.isFetchingStream != curr.isFetchingStream;
                              },
                              builder: (context, audioState) {
                                final isCurrent = videoId.isNotEmpty &&
                                    audioState.currentTrack?['videoId'] == videoId;
                                final isPlaying =
                                    audioState.playerState?.playing ?? false;
                                final isBusy = audioState.isFetchingStream;

                                return Listener(
                                  behavior: HitTestBehavior.translucent,
                                  onPointerDown: (_) =>
                                      context.read<AudioBloc>().prepareTrack(track),
                                  child: ListTile(
                                  contentPadding: const EdgeInsets.symmetric(
                                      horizontal: 16, vertical: 4),
                                  leading: Stack(
                                    alignment: Alignment.center,
                                    children: [
                                      ClipRRect(
                                        borderRadius: BorderRadius.circular(4),
                                        child: CachedNetworkImage(
                                          imageUrl: track['artworkUrl'] ?? '',
                                          width: 48,
                                          height: 48,
                                          memCacheWidth: 160,
                                          fit: BoxFit.cover,
                                          placeholder: (c, u) => Container(
                                              width: 48,
                                              height: 48,
                                              color: YTColors.surfaceLight),
                                          errorWidget: (c, e, s) => Container(
                                            width: 48,
                                            height: 48,
                                            color: YTColors.surface,
                                            child: const Icon(Icons.music_note,
                                                color: YTColors.secondary),
                                          ),
                                        ),
                                      ),
                                      if (isCurrent)
                                        Container(
                                          width: 48,
                                          height: 48,
                                          decoration: BoxDecoration(
                                            color: Colors.black54,
                                            borderRadius:
                                                BorderRadius.circular(4),
                                          ),
                                          child: Center(
                                            child: isBusy
                                                ? SizedBox(
                                                    width: 18,
                                                    height: 18,
                                                    child:
                                                        CircularProgressIndicator(
                                                      strokeWidth: 2,
                                                      color: YTColors.primary,
                                                    ),
                                                  )
                                                : Icon(
                                                    isPlaying
                                                        ? Icons.equalizer
                                                        : Icons.pause_rounded,
                                                    color: YTColors.primary,
                                                    size: 22,
                                                  ),
                                          ),
                                        ),
                                    ],
                                  ),
                                  title: Text(
                                    track['title'] ?? 'Unknown',
                                    style: TextStyle(
                                      color: isCurrent
                                          ? YTColors.primary
                                          : Colors.white,
                                      fontWeight: isCurrent
                                          ? FontWeight.bold
                                          : FontWeight.w500,
                                    ),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  subtitle: Text(
                                    '${track['artist']} • ${track['duration']}',
                                    style: const TextStyle(
                                        color: YTColors.secondary),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  trailing: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      if (isAddedFav)
                                        Icon(Icons.favorite,
                                            color: YTColors.primary, size: 20),
                                      IconButton(
                                        icon: const Icon(Icons.more_vert,
                                            color: YTColors.secondary),
                                        onPressed: () =>
                                            SharedUI.showTrackOptions(
                                          context,
                                          track,
                                          removeFromPlaylistName:
                                              (!isFavs && !isRemote)
                                                  ? widget.playlistName
                                                  : null,
                                        ),
                                      ),
                                      if (!isRemote && !isFavs)
                                        ReorderableDragStartListener(
                                          index: index,
                                          child: const Icon(Icons.drag_handle,
                                              color: YTColors.disabled),
                                        ),
                                    ],
                                  ),
                                  onLongPress: () => SharedUI.showTrackOptions(
                                    context,
                                    track,
                                    removeFromPlaylistName:
                                        (!isFavs && !isRemote)
                                            ? widget.playlistName
                                            : null,
                                  ),
                                    onTap: () {
                                      HapticFeedback.selectionClick();
                                      context
                                          .read<AudioBloc>()
                                          .add(AudioPlayQueue(tracks,
                                              startIndex: index));
                                    },
                                  ),
                                );
                              },
                            ),
                          );
                        },
                      ),
                    SliverToBoxAdapter(
                      child: SizedBox(
                        height: 110 + MediaQuery.of(context).padding.bottom,
                      ),
                    ),
                  ],
                ),
                const Positioned(left: 0, right: 0, bottom: 0, child: SafeArea(top: false, child: MiniPlayer())),
              ],
            );
          },
        ),
      );
    });
  }
}
