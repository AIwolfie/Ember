import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import 'package:ember_flutter/blocs/audio/audio_bloc.dart';
import 'package:ember_flutter/blocs/audio/audio_event.dart';
import 'package:ember_flutter/blocs/audio/audio_state.dart';
import 'package:ember_flutter/blocs/storage/storage_bloc.dart';
import 'package:ember_flutter/blocs/storage/storage_event.dart';
import 'package:ember_flutter/blocs/storage/storage_state.dart';
import 'package:ember_flutter/services/recommender_service.dart';
import 'package:ember_flutter/theme.dart';
import 'package:ember_flutter/widgets/ember_app_bar.dart';
import 'package:ember_flutter/widgets/mini_player.dart';
import 'package:ember_flutter/widgets/shared_ui.dart';

class HistoryScreen extends StatefulWidget {
  const HistoryScreen({super.key});

  @override
  State<HistoryScreen> createState() => _HistoryScreenState();
}

class _HistoryScreenState extends State<HistoryScreen> {
  Map<String, double> _topArtists = {};
  bool _isLoadingStats = true;

  @override
  void initState() {
    super.initState();
    _loadStats();
  }

  Future<void> _loadStats() async {
    final recommender = RecommenderService.instance;
    await recommender.initializeAffinities();
    if (!mounted) return;

    final entries = recommender.getTopArtistAffinityEntries(limit: 5);
    setState(() {
      _topArtists = Map.fromEntries(entries);
      _isLoadingStats = false;
    });
  }

  void _playSong(BuildContext context, List<Map<String, String>> history, int index) {
    HapticFeedback.selectionClick();
    context.read<AudioBloc>().add(AudioPlayQueue(history, startIndex: index));
  }

  Widget _buildListeningStats() {
    if (_isLoadingStats) {
      return Padding(
        padding: EdgeInsets.all(32.0),
        child: Center(child: CircularProgressIndicator(color: YTColors.primary)),
      );
    }

    if (_topArtists.isEmpty) {
      return const SizedBox.shrink();
    }

    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: YTColors.surfaceLight,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.bar_chart_rounded, color: YTColors.primary, size: 24),
              SizedBox(width: 8),
              Text(
                "Your Top Artists",
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 18,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          ..._topArtists.entries.map((e) {
            return Padding(
              padding: const EdgeInsets.only(bottom: 8.0),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    e.key,
                    style: const TextStyle(color: Colors.white70, fontSize: 16, fontWeight: FontWeight.w500),
                  ),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                    decoration: BoxDecoration(
                      color: YTColors.primary.withValues(alpha: 0.2),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Text(
                      "${e.value.toStringAsFixed(1)} points",
                      style: TextStyle(color: YTColors.primary, fontSize: 12, fontWeight: FontWeight.bold),
                    ),
                  )
                ],
              ),
            );
          }),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: YTColors.background,
      appBar: EmberAppBar(
        titleText: 'Listening History',
        actions: [
          IconButton(
            icon: const Icon(Icons.delete_outline, color: YTColors.secondary),
            onPressed: () {
              context.read<StorageBloc>().add(StorageClearPlayHistory());
              ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('History cleared')));
              setState(() => _topArtists.clear());
            },
          ),
          const SizedBox(width: 8),
        ],
      ),
      body: Stack(
        children: [
          BlocBuilder<StorageBloc, StorageState>(
            builder: (context, storageState) {
              final history = storageState.playHistory;

              if (history.isEmpty) {
                return const Center(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(Icons.history, size: 64, color: Colors.white24),
                      SizedBox(height: 16),
                      Text("No recently played songs.", style: TextStyle(color: Colors.white54, fontSize: 16)),
                    ],
                  ),
                );
              }

              return ListView.builder(
                physics: const ClampingScrollPhysics(),
                padding: EdgeInsets.only(
                  bottom: 110 + MediaQuery.of(context).padding.bottom,
                ),
                itemCount: history.length + 2, // 1 for stats, 1 for "Recent Plays" header
                itemBuilder: (context, index) {
                  if (index == 0) return _buildListeningStats();
                  if (index == 1) {
                    return const Padding(
                      padding: EdgeInsets.fromLTRB(16, 8, 16, 12),
                      child: Text(
                        "Recent Plays",
                        style: TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.bold),
                      ),
                    );
                  }

                  final itemIdx = index - 2;
                  final track = history[itemIdx];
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

                      return Listener(
                        behavior: HitTestBehavior.translucent,
                        onPointerDown: (_) =>
                            context.read<AudioBloc>().prepareTrack(track),
                        child: ListTile(
                        contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                        leading: Stack(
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
                                placeholder: (context, url) => Container(width: 56, height: 56, color: YTColors.surfaceLight),
                                errorWidget: (context, error, stackTrace) => Container(
                                  width: 56,
                                  height: 56,
                                  color: YTColors.surface,
                                  child: const Icon(Icons.music_note, color: YTColors.secondary),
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
                                          width: 18,
                                          height: 18,
                                          child: CircularProgressIndicator(strokeWidth: 2, color: YTColors.primary),
                                        )
                                      : Icon(
                                          isPlaying ? Icons.equalizer : Icons.pause_rounded,
                                          color: YTColors.primary,
                                          size: 22,
                                        ),
                                ),
                              ),
                          ],
                        ),
                        title: Text(
                          track['title'] ?? 'Unknown',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: isCurrent ? YTColors.primary : Colors.white,
                            fontWeight: FontWeight.bold,
                            fontSize: 16,
                          ),
                        ),
                        subtitle: Padding(
                          padding: const EdgeInsets.only(top: 4.0),
                          child: Text(
                            track['artist'] ?? '',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(color: YTColors.secondary, fontSize: 14),
                          ),
                        ),
                        trailing: IconButton(
                          icon: const Icon(Icons.more_vert_rounded, color: YTColors.secondary),
                          onPressed: () => SharedUI.showTrackOptions(context, track),
                        ),
                          onLongPress: () => SharedUI.showTrackOptions(context, track),
                          onTap: () => _playSong(context, history, itemIdx),
                        ),
                      );
                    },
                  );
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
  }
}
