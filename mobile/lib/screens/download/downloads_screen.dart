import 'package:cached_network_image/cached_network_image.dart';
import 'package:ember_flutter/blocs/audio/audio_bloc.dart';
import 'package:ember_flutter/blocs/audio/audio_event.dart';
import 'package:ember_flutter/blocs/audio/audio_state.dart';
import 'package:ember_flutter/widgets/mini_player.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import '../../theme.dart';
import '../../widgets/shared_ui.dart';
import 'bloc/download_bloc.dart';

class DownloadsScreen extends StatelessWidget {
  const DownloadsScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return BlocBuilder<ThemeCubit, EmberThemeOption>(builder: (context, themeOption) {
      return Scaffold(
        backgroundColor: YTColors.background,
        appBar: _buildAppBar(context),
        body: Stack(
          children: [
            BlocBuilder<DownloadBloc, DownloadState>(
              buildWhen: (before, after) =>
                  !identical(before.downloadedTracks, after.downloadedTracks),
              builder: (context, downloadState) {
                final downloads = downloadState.downloadedTracks
                    .map((e) => e['trackData'] as Map<String, String>)
                    .toList();

                if (downloads.isEmpty) {
                  return _buildEmptyState();
                }

                return ListView.builder(
                  padding: EdgeInsets.only(
                    bottom: 110 + MediaQuery.of(context).padding.bottom,
                    top: 8,
                  ),
                  itemCount: downloads.length,
                  itemBuilder: (context, index) {
                    final track = downloads[index];
                    return _buildTrackTile(context, track, downloads, index);
                  },
                );
              },
            ),
            const Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              child: SafeArea(top: false, child: MiniPlayer()),
            ),
          ],
        ),
      );
    });
  }

  PreferredSizeWidget _buildAppBar(BuildContext context) {
    return AppBar(
      backgroundColor: YTColors.background,
      elevation: 0,
      centerTitle: true,
      title: const Text(
        'Downloaded Songs',
        style: TextStyle(
          color: Colors.white,
          fontSize: 18,
          fontWeight: FontWeight.bold,
        ),
      ),
      leading: IconButton(
        icon: const Icon(Icons.arrow_back_ios_new_rounded, color: Colors.white, size: 20),
        onPressed: () => Navigator.pop(context),
      ),
    );
  }

  Widget _buildEmptyState() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 32),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              Icons.download_done_rounded,
              size: 64,
              color: YTColors.primary.withValues(alpha: 0.8),
            ),
            const SizedBox(height: 24),
            const Text(
              'No Downloads Yet',
              style: TextStyle(
                color: Colors.white,
                fontSize: 20,
                fontWeight: FontWeight.bold,
              ),
            ),
            const SizedBox(height: 12),
            const Text(
              'Tracks you download for offline listening will appear here.',
              textAlign: TextAlign.center,
              style: TextStyle(
                color: YTColors.secondary,
                fontSize: 14,
                height: 1.5,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildTrackTile(
    BuildContext context,
    Map<String, String> track,
    List<Map<String, String>> allDownloads,
    int index,
  ) {
    final videoId = track['videoId'] ?? '';
    return BlocBuilder<AudioBloc, AudioState>(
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
        final isPlaying = audioState.playerState?.playing ?? false;
        final isBusy = audioState.isFetchingStream;

        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
          child: Material(
            color: Colors.transparent,
            child: InkWell(
              onTap: () {
                HapticFeedback.selectionClick();
                context.read<AudioBloc>().add(
                      AudioPlayQueue(allDownloads, startIndex: index),
                    );
              },
              onLongPress: () => SharedUI.showTrackOptions(context, track),
              borderRadius: BorderRadius.circular(12),
              child: Row(
                children: [
                  Stack(
                    alignment: Alignment.center,
                    children: [
                      ClipRRect(
                        borderRadius: BorderRadius.circular(8),
                        child: CachedNetworkImage(
                          imageUrl: track['artworkUrl'] ?? '',
                          width: 56,
                          height: 56,
                          memCacheWidth: 160,
                          fit: BoxFit.cover,
                          errorWidget: (_, __, ___) => Container(
                            width: 56,
                            height: 56,
                            color: YTColors.surfaceLight,
                            child: const Icon(
                              Icons.music_note_rounded,
                              color: Colors.white54,
                            ),
                          ),
                        ),
                      ),
                      if (isCurrent)
                        Container(
                          width: 56,
                          height: 56,
                          decoration: BoxDecoration(
                            color: Colors.black54,
                            borderRadius: BorderRadius.circular(8),
                          ),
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
                                    isPlaying
                                        ? Icons.equalizer
                                        : Icons.pause_rounded,
                                    color: YTColors.primary,
                                    size: 24,
                                  ),
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          track['title'] ?? 'Unknown',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: isCurrent ? YTColors.primary : Colors.white,
                            fontSize: 16,
                            fontWeight: isCurrent
                                ? FontWeight.bold
                                : FontWeight.w500,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Row(
                          children: [
                            Icon(
                              Icons.download_done_rounded,
                              color: isCurrent
                                  ? YTColors.primary
                                  : YTColors.secondary,
                              size: 14,
                            ),
                            const SizedBox(width: 4),
                            Expanded(
                              child: Text(
                                track['artist'] ?? 'Unknown',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: YTColors.secondary,
                                  fontSize: 13,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    icon: const Icon(
                      Icons.more_vert_rounded,
                      color: Colors.white54,
                      size: 22,
                    ),
                    onPressed: () => SharedUI.showTrackOptions(context, track),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}
