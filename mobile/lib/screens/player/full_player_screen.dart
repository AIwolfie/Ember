import 'dart:ui';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:ember_flutter/blocs/audio/audio_bloc.dart';
import 'package:ember_flutter/blocs/audio/audio_event.dart';
import 'package:ember_flutter/blocs/audio/audio_state.dart';
import 'package:ember_flutter/widgets/shared_ui.dart';
import 'package:ember_flutter/widgets/sleep_timer_sheet.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:just_audio/just_audio.dart';

import '../../blocs/storage/storage_bloc.dart';
import '../../blocs/storage/storage_event.dart';
import '../../blocs/storage/storage_state.dart';
import '../../services/python_service.dart';
import '../../services/sleep_timer_service.dart';
import '../../theme.dart';
import '../../utils/result.dart';
import '../../widgets/playback_speed_sheet.dart';
import '../../widgets/playlist_sheet.dart';
import '../download/bloc/download_bloc.dart';

// The last line at or before the current position, including after a seek.
int activeLyricIndex(List<Duration> times, Duration position) {
  var low = 0;
  var high = times.length;
  while (low < high) {
    final mid = (low + high) ~/ 2;
    if (times[mid] <= position) {
      low = mid + 1;
    } else {
      high = mid;
    }
  }
  return low - 1;
}

class FullPlayerScreen extends StatefulWidget {
  const FullPlayerScreen({super.key});

  @override
  State<FullPlayerScreen> createState() => _FullPlayerScreenState();
}

class _FullPlayerScreenState extends State<FullPlayerScreen> {
  Future<Result<String>>? _lyricsFuture;
  String? _lastLyricsVideoId;
  String? _cachedLyricsRaw;
  List<Map<String, dynamic>> _cachedParsedLines = const [];
  bool _cachedHasTimestamps = false;
  Stream<({int index, bool follow})>? _lyricChanges;
  final DraggableScrollableController _sheetController = DraggableScrollableController();
  final Map<int, GlobalKey> _lyricKeys = {};
  int _lastActiveIndex = -1;
  double? _dragSeekMs;

  static final RegExp _tagRegex = RegExp(r'\[(\d{1,3}):(\d{2})(?:[.:](\d{1,3}))?\]');
  static final RegExp _metaRegex = RegExp(r'^\[(ti|ar|al|by|length|re|ve|offset):(.*)\]$', caseSensitive: false);
  static final RegExp _inlineWordTagRegex = RegExp(r'<\d{1,3}:\d{2}(?:[.:]\d{1,3})?>');

  @override
  void dispose() {
    _sheetController.dispose();
    super.dispose();
  }

  void _ensureLyricsParsed(String raw, AudioPlayer player) {
    if (_cachedLyricsRaw == raw) return;
    _cachedLyricsRaw = raw;
    final rawLines = raw.split(RegExp(r'\r?\n'));
    final List<Map<String, dynamic>> timedLines = [];
    final List<Map<String, dynamic>> plainLines = [];
    int offsetMs = 0;

    for (final rawLine in rawLines) {
      final trimmed = rawLine.trim();
      if (trimmed.isEmpty) continue;

      final metaMatch = _metaRegex.firstMatch(trimmed);
      if (metaMatch != null) {
        if (metaMatch.group(1)!.toLowerCase() == 'offset') {
          offsetMs = int.tryParse(metaMatch.group(2)!.trim()) ?? 0;
        }
        continue;
      }

      final matches = _tagRegex.allMatches(trimmed).toList();
      if (matches.isNotEmpty) {
        final text = trimmed
            .replaceAll(_tagRegex, '')
            .replaceAll(_inlineWordTagRegex, '')
            .trim();
        for (final match in matches) {
          final min = int.parse(match.group(1)!);
          final sec = int.parse(match.group(2)!);
          final frac = match.group(3);
          int ms = 0;
          if (frac != null) {
            ms = frac.length == 1
                ? int.parse(frac) * 100
                : (frac.length == 2 ? int.parse(frac) * 10 : int.parse(frac));
          }
          final totalMs = (min * 60 + sec) * 1000 + ms - offsetMs;
          timedLines.add({
            'time': Duration(milliseconds: totalMs < 0 ? 0 : totalMs),
            'text': text,
          });
        }
      } else {
        plainLines.add({'time': null, 'text': trimmed});
      }
    }

    _cachedHasTimestamps = timedLines.isNotEmpty;
    if (_cachedHasTimestamps) {
      timedLines.sort(
        (a, b) => (a['time'] as Duration).compareTo(b['time'] as Duration),
      );
    }
    _cachedParsedLines = _cachedHasTimestamps ? timedLines : plainLines;
    // No position subscription for plain text. For synced lyrics rebuild
    // only at line boundaries or when the sheet opens for auto-scrolling.
    final times = timedLines.map((line) => line['time'] as Duration).toList();
    _lyricChanges = times.isEmpty
        ? null
        : player.positionStream.map((position) => (
              index: activeLyricIndex(times, position),
              follow: _sheetController.isAttached && _sheetController.size > 0.25,
            )).distinct();
  }

  Widget _buildAlbumArtSlide(Map<String, String> track, double artSize) {
    return Center(
      child: Container(
        width: artSize,
        height: artSize,
        decoration: BoxDecoration(
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.45),
              blurRadius: 30,
              offset: const Offset(0, 15),
            ),
          ],
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(20),
          child: CachedNetworkImage(
            imageUrl: track['artworkUrl'] ?? '',
            memCacheWidth: 720,
            fit: BoxFit.cover,
            errorWidget: (context, error, stack) => Container(
              color: YTColors.surface,
              child: const Icon(
                Icons.music_note,
                color: YTColors.secondary,
                size: 80,
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildControlsSection(
    Map<String, String> track,
    AudioBloc audioBloc,
    AudioState state,
  ) {
    return Column(
      children: [
        // Title and Artist
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    track['title'] ?? 'Unknown Title',
                    style: const TextStyle(
                      fontSize: 22,
                      color: Colors.white,
                      fontWeight: FontWeight.bold,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  const SizedBox(height: 4),
                  Text(
                    track['artist'] ?? 'Unknown Artist',
                    style: const TextStyle(fontSize: 16, color: Colors.white70),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ),
            ),
            IconButton(
              icon: const Icon(Icons.more_vert_rounded, color: Colors.white70),
              tooltip: 'Track Options',
              onPressed: () => SharedUI.showTrackOptions(context, track),
            ),
          ],
        ),

        const SizedBox(height: 14),

        // Pill Action Row (Like, Save, Download)
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceEvenly,
          children: [
            Expanded(
              child: BlocBuilder<StorageBloc, StorageState>(
                builder: (context, storageState) {
                  final isFav = storageState.isFavorite(track['videoId'] ?? '');
                  return _buildPillButton(
                    icon: isFav ? Icons.favorite : Icons.favorite_border,
                    label: 'Like',
                    color: isFav ? Colors.redAccent : null,
                    onTap: () => context.read<StorageBloc>().add(
                          StorageToggleFavorite(track),
                        ),
                  );
                },
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: _buildPillButton(
                icon: Icons.playlist_add,
                label: 'Save',
                onTap: () => showPlaylistSheet(context, track: track),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: BlocBuilder<DownloadBloc, DownloadState>(
                builder: (context, downloadState) {
                  final videoId = track['videoId'] ?? '';
                  final isDownloaded = downloadState.isDownloaded(videoId);
                  final isDownloading = downloadState.isDownloading(videoId);

                  return _buildPillButton(
                    icon: isDownloaded ? Icons.download_done_rounded : (isDownloading ? Icons.downloading_rounded : Icons.download_rounded),
                    label: isDownloaded ? 'Downloaded' : (isDownloading ? 'Wait..' : 'Download'),
                    color: isDownloaded ? Colors.greenAccent : null,
                    onTap: () {
                      if (isDownloaded) {
                        context.read<DownloadBloc>().add(
                              DownloadRemoveEvent(videoId),
                            );
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(
                            content: Text('Removed offline download'),
                          ),
                        );
                      } else if (!isDownloading) {
                        context.read<DownloadBloc>().add(
                              DownloadStartEvent(track),
                            );
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(
                            content: Text('Downloading for offline...'),
                          ),
                        );
                      }
                    },
                  );
                },
              ),
            ),
          ],
        ),

        const SizedBox(height: 14),

        // Progress Bar
        StreamBuilder<Duration>(
          stream: audioBloc.player.positionStream,
          builder: (context, posSnap) {
            return StreamBuilder<Duration?>(
              stream: audioBloc.player.durationStream,
              builder: (context, durSnap) {
                final position = posSnap.data ?? Duration.zero;
                final fallbackDur = _parseDurationString(track['duration']);
                final rawDuration = durSnap.data ?? Duration.zero;
                final duration = rawDuration.inMilliseconds > 0 ? rawDuration : fallbackDur;
                final maxMs = duration.inMilliseconds.toDouble() > 0
                    ? duration.inMilliseconds.toDouble()
                    : 1.0;
                final activeValueMs = (_dragSeekMs ?? position.inMilliseconds.toDouble())
                    .clamp(0.0, maxMs);
                final displayPosition = Duration(milliseconds: activeValueMs.round());

                return Column(
                  children: [
                    SliderTheme(
                      data: Theme.of(context).sliderTheme.copyWith(
                        trackHeight: 3,
                        thumbShape: const RoundSliderThumbShape(
                          enabledThumbRadius: 6,
                        ),
                        overlayShape: const RoundSliderOverlayShape(
                          overlayRadius: 14,
                        ),
                      ),
                      child: Slider(
                        min: 0.0,
                        max: maxMs,
                        value: activeValueMs,
                        onChangeStart: (value) {
                          setState(() => _dragSeekMs = value);
                        },
                        onChanged: (value) {
                          setState(() => _dragSeekMs = value);
                        },
                        onChangeEnd: (value) async {
                          final target = Duration(milliseconds: value.round());
                          await audioBloc.player.seek(target);
                          if (mounted) {
                            setState(() => _dragSeekMs = null);
                          }
                        },
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 16.0),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Text(
                            _formatDuration(displayPosition),
                            style: const TextStyle(
                              color: YTColors.secondary,
                              fontSize: 12,
                            ),
                          ),
                          Text(
                            _formatDuration(duration),
                            style: const TextStyle(
                              color: YTColors.secondary,
                              fontSize: 12,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                );
              },
            );
          },
        ),

        const SizedBox(height: 4),

        // Controls
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceEvenly,
          children: [
            IconButton(
              icon: Icon(
                Icons.shuffle_rounded,
                color: state.shuffleEnabled ? YTColors.primary : YTColors.secondary,
              ),
              tooltip: 'Shuffle',
              onPressed: () {
                HapticFeedback.selectionClick();
                audioBloc.add(AudioToggleShuffle());
              },
            ),
            IconButton(
              icon: Icon(
                Icons.skip_previous,
                color: YTColors.primary,
                size: 40,
              ),
              onPressed: () {
                HapticFeedback.selectionClick();
                audioBloc.add(AudioSeekToPrevious());
              },
            ),
            Builder(
              builder: (context) {
                final playerState = state.playerState;
                final processingState = playerState?.processingState;
                final playing = playerState?.playing ?? false;

                Widget playButton;
                if (state.isFetchingStream ||
                    processingState == ProcessingState.loading ||
                    processingState == ProcessingState.buffering) {
                  playButton = Container(
                    key: const ValueKey('loading'),
                    margin: const EdgeInsets.all(8.0),
                    width: 64.0,
                    height: 64.0,
                    child: CircularProgressIndicator(color: YTColors.primary),
                  );
                } else if (playing) {
                  playButton = IconButton(
                    key: const ValueKey('pause'),
                    icon: Icon(
                      Icons.pause_circle_filled,
                      color: YTColors.primary,
                    ),
                    iconSize: 72.0,
                    onPressed: () {
                      HapticFeedback.lightImpact();
                      audioBloc.add(AudioPause());
                    },
                  );
                } else {
                  playButton = IconButton(
                    key: const ValueKey('play'),
                    icon: Icon(
                      Icons.play_circle_filled,
                      color: YTColors.primary,
                    ),
                    iconSize: 72.0,
                    onPressed: () {
                      HapticFeedback.lightImpact();
                      audioBloc.add(AudioResume());
                    },
                  );
                }

                return AnimatedSwitcher(
                  duration: const Duration(milliseconds: 220),
                  transitionBuilder: (child, anim) => ScaleTransition(scale: anim, child: child),
                  child: playButton,
                );
              },
            ),
            IconButton(
              icon: Icon(Icons.skip_next, color: YTColors.primary, size: 40),
              onPressed: () {
                HapticFeedback.selectionClick();
                audioBloc.add(AudioSeekToNext());
              },
            ),
            IconButton(
              icon: Icon(
                state.loopMode == LoopMode.one
                    ? Icons.repeat_one_rounded
                    : Icons.repeat_rounded,
                color: state.loopMode == LoopMode.off
                    ? YTColors.secondary
                    : YTColors.primary,
              ),
              tooltip: 'Repeat',
              onPressed: () {
                HapticFeedback.selectionClick();
                audioBloc.add(AudioCycleRepeatMode());
              },
            ),
          ],
        ),
      ],
    );
  }

  Duration _parseDurationString(String? durationStr) {
    if (durationStr == null || durationStr.isEmpty) return Duration.zero;
    final parts = durationStr.split(':');
    if (parts.length == 2) {
      final m = int.tryParse(parts[0]) ?? 0;
      final s = int.tryParse(parts[1]) ?? 0;
      return Duration(minutes: m, seconds: s);
    } else if (parts.length == 3) {
      final h = int.tryParse(parts[0]) ?? 0;
      final m = int.tryParse(parts[1]) ?? 0;
      final s = int.tryParse(parts[2]) ?? 0;
      return Duration(hours: h, minutes: m, seconds: s);
    }
    return Duration.zero;
  }

  String _formatDuration(Duration? duration) {
    if (duration == null) return "0:00";
    String twoDigits(int n) => n.toString().padLeft(2, '0');
    final minutes = duration.inMinutes.remainder(60);
    final seconds = twoDigits(duration.inSeconds.remainder(60));
    return "$minutes:$seconds";
  }

  Widget _buildUpNextPage(AudioBloc audioBloc) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Column(
        children: [
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 16),
            child: Text(
              'Up Next',
              style: TextStyle(
                color: Colors.white,
                fontWeight: FontWeight.bold,
                fontSize: 18,
              ),
            ),
          ),
          Expanded(
            child: BlocBuilder<AudioBloc, AudioState>(
              bloc: audioBloc,
              builder: (context, audioState) {
                return ReorderableListView.builder(
                  physics: const ClampingScrollPhysics(),
                  itemCount: audioState.queue.length,
                  onReorderItem: (oldIndex, newIndex) {
                    context.read<AudioBloc>().add(
                          AudioReorderQueue(oldIndex, newIndex),
                        );
                  },
                  itemBuilder: (context, index) {
                    final queueTrack = audioState.queue[index];
                    final isCurrent = queueTrack['videoId'] == audioState.currentTrack?['videoId'];
                    return ListTile(
                      key: ValueKey('${queueTrack['videoId']}_$index'),
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 4,
                      ),
                      leading: ClipRRect(
                        borderRadius: BorderRadius.circular(4),
                        child: CachedNetworkImage(
                          imageUrl: queueTrack['artworkUrl'] ?? '',
                          width: 48,
                          height: 48,
                          fit: BoxFit.cover,
                          placeholder: (context, url) => Container(
                            width: 48,
                            height: 48,
                            color: YTColors.surfaceLight,
                          ),
                          errorWidget: (context, error, stackTrace) => Container(
                            width: 48,
                            height: 48,
                            color: YTColors.surfaceLight,
                          ),
                        ),
                      ),
                      title: Text(
                        queueTrack['title'] ?? 'Unknown',
                        style: TextStyle(
                          color: isCurrent ? YTColors.primary : YTColors.secondary,
                          fontWeight: isCurrent ? FontWeight.bold : FontWeight.normal,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: Text(
                        '${queueTrack['artist']} • ${queueTrack['duration'] ?? ''}',
                        style: const TextStyle(color: YTColors.disabled),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      trailing: isCurrent
                          ? Icon(Icons.volume_up, color: YTColors.primary)
                          : const Icon(
                              Icons.drag_handle,
                              color: YTColors.disabled,
                            ),
                      onTap: () {
                        context.read<AudioBloc>().add(
                              AudioJumpToQueueIndex(index),
                            );
                      },
                    );
                  },
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return BlocBuilder<ThemeCubit, EmberThemeOption>(
      builder: (context, themeOption) {
        return BlocBuilder<AudioBloc, AudioState>(
          builder: (context, state) {
            final track = state.currentTrack;
            final videoId = track?['videoId'];

            if (track != null && _lastLyricsVideoId != videoId) {
              _lastLyricsVideoId = videoId;
              _lastActiveIndex = -1;
              _cachedLyricsRaw = null;
              _cachedParsedLines = const [];
              _cachedHasTimestamps = false;
              _lyricChanges = null;
              _lyricKeys.clear();
              _lyricsFuture = PythonService.lyrics(
                videoId ?? '',
                title: track['title'] ?? '',
                artist: track['artist'] ?? '',
                duration: track['duration'] ?? '',
              );
            }

            if (track == null) {
              return Scaffold(
                backgroundColor: YTColors.background,
                appBar: AppBar(
                  backgroundColor: Colors.transparent,
                  elevation: 0,
                  leading: IconButton(
                    icon: const Icon(Icons.keyboard_arrow_down_rounded, color: Colors.white, size: 32),
                    onPressed: () => Navigator.pop(context),
                  ),
                ),
                body: Center(
                  child: Text(
                    "No track playing",
                    style: TextStyle(color: YTColors.primary),
                  ),
                ),
              );
            }

            final audioBloc = context.read<AudioBloc>();
            final screenWidth = MediaQuery.of(context).size.width;
            final artSize = (screenWidth - 56).clamp(240.0, 360.0);

            return Scaffold(
              backgroundColor: Colors.transparent,
              body: Stack(children: [
                Positioned.fill(
                  child: RepaintBoundary(
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        CachedNetworkImage(
                          imageUrl: track['artworkUrl'] ?? '',
                          memCacheWidth: 120,
                          fit: BoxFit.cover,
                          errorWidget: (context, error, stackTrace) => const SizedBox(),
                        ),
                        BackdropFilter(
                          filter: ImageFilter.blur(sigmaX: 28, sigmaY: 28),
                          child: Container(color: Colors.black.withValues(alpha: 0.58)),
                        ),
                      ],
                    ),
                  ),
                ),
                Positioned.fill(
                  child: AnimatedContainer(
                    duration: const Duration(seconds: 1),
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [
                          state.dominantColor?.withValues(alpha: 0.6) ?? Colors.transparent,
                          YTColors.background,
                        ],
                        stops: const [0.2, 1.0],
                      ),
                    ),
                  ),
                ),
                SafeArea(
                  child: Column(
                    children: [
                      // Top controls explicitly in SafeArea to avoid overlap
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 4.0),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            IconButton(
                              icon: const Icon(
                                Icons.keyboard_arrow_down_rounded,
                                color: Colors.white,
                                size: 32,
                              ),
                              onPressed: () => Navigator.pop(context),
                            ),
                            Row(
                              children: [
                                IconButton(
                                  tooltip: 'Playback Speed',
                                  icon: const Icon(Icons.speed_rounded, color: Colors.white70),
                                  onPressed: () => showPlaybackSpeedSheet(context, audioBloc),
                                ),
                                ValueListenableBuilder<bool>(
                                  valueListenable: SleepTimerService.instance.isActiveNotifier,
                                  builder: (context, isActive, _) {
                                    return IconButton(
                                      tooltip: 'Sleep Timer',
                                      icon: Icon(
                                        isActive ? Icons.bedtime_rounded : Icons.bedtime_outlined,
                                        color: isActive ? YTColors.primary : Colors.white70,
                                      ),
                                      onPressed: () => showSleepTimerSheet(context, audioBloc),
                                    );
                                  },
                                ),
                                IconButton(
                                  tooltip: 'Up Next',
                                  icon: const Icon(
                                    Icons.queue_music_rounded,
                                    color: Colors.white,
                                  ),
                                  onPressed: () {
                                    showModalBottomSheet(
                                      context: context,
                                      backgroundColor: YTColors.surface,
                                      isScrollControlled: true,
                                      useSafeArea: true,
                                      builder: (ctx) {
                                        return Padding(
                                          padding: const EdgeInsets.only(top: 24.0),
                                          child: _buildUpNextPage(audioBloc),
                                        );
                                      },
                                    );
                                  },
                                ),
                                const SizedBox(width: 4),
                              ],
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 4),
                      // Swipe Up Indicator (Optional, but let's just keep spacing clean)
                      const SizedBox(height: 12),
                      Expanded(
                        child: GestureDetector(
                          onVerticalDragEnd: (details) {
                            if (details.primaryVelocity != null && details.primaryVelocity! > 300) {
                              Navigator.pop(context);
                            }
                          },
                          onHorizontalDragEnd: (details) {
                            final vx = details.primaryVelocity ?? 0;
                            if (vx < -300) {
                              HapticFeedback.selectionClick();
                              audioBloc.add(AudioSeekToNext());
                            } else if (vx > 300) {
                              HapticFeedback.selectionClick();
                              audioBloc.add(AudioSeekToPrevious());
                            }
                          },
                          child: AnimatedSwitcher(
                            duration: const Duration(milliseconds: 260),
                            switchInCurve: Curves.easeOutCubic,
                            child: KeyedSubtree(
                              key: ValueKey(track['videoId'] ?? ''),
                              child: _buildAlbumArtSlide(track, artSize),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(height: 12),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 24.0),
                        child: _buildControlsSection(track, audioBloc, state),
                      ),
                      SizedBox(height: MediaQuery.of(context).size.height * 0.1), // Ensure controls stay exactly above the lyrics pill
                    ],
                  ),
                ),
                Align(
                  alignment: Alignment.bottomCenter,
                  child: GestureDetector(
                    onVerticalDragUpdate: (_) {}, // Swallows left-over drag so it doesn't close the modal BottomSheet
                    child: DraggableScrollableSheet(
                      controller: _sheetController,
                      initialChildSize: 0.1,
                      minChildSize: 0.1,
                      maxChildSize: 1.0,
                      snap: true,
                      builder: (context, scrollController) {
                        return Container(
                          decoration: BoxDecoration(
                            color: Colors.black.withValues(alpha: 0.7),
                            borderRadius: const BorderRadius.vertical(
                              top: Radius.circular(24),
                            ),
                          ),
                          child: CustomScrollView(
                            controller: scrollController,
                            physics: const ClampingScrollPhysics(),
                            slivers: [
                              SliverToBoxAdapter(
                                child: Column(
                                  children: [
                                    const SizedBox(height: 12),
                                    Container(
                                      height: 5,
                                      width: 40,
                                      decoration: BoxDecoration(
                                        color: Colors.white30,
                                        borderRadius: BorderRadius.circular(2.5),
                                      ),
                                    ),
                                    const SizedBox(height: 8),
                                    const Text(
                                      'Lyrics',
                                      style: TextStyle(
                                        color: Colors.white,
                                        fontSize: 16,
                                        fontWeight: FontWeight.bold,
                                      ),
                                    ),
                                    const SizedBox(height: 16),
                                  ],
                                ),
                              ),
                              SliverPadding(
                                padding: const EdgeInsets.symmetric(horizontal: 24.0),
                                sliver: SliverToBoxAdapter(
                                  child: _buildInlineLyricsView(track, audioBloc),
                                ),
                              ),
                            ],
                          ),
                        );
                      },
                    ),
                  ),
                )
              ]),
            );
          },
        );
      },
    );
  }

  Widget _buildPillButton({
    required IconData icon,
    required String label,
    required VoidCallback onTap,
    Color? color,
  }) {
    return ElevatedButton.icon(
      icon: Icon(icon, color: color ?? Colors.white, size: 18),
      label: FittedBox(
        fit: BoxFit.scaleDown,
        child: Text(
          label,
          style: TextStyle(
            color: color ?? Colors.white,
            fontWeight: FontWeight.bold,
            fontSize: 13,
          ),
        ),
      ),
      style: ElevatedButton.styleFrom(
        backgroundColor: Colors.white.withValues(alpha: 0.12),
        foregroundColor: Colors.white,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
      ),
      onPressed: onTap,
    );
  }

  Widget _buildInlineLyricsView(Map<String, String> track, AudioBloc audioBloc) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(24),
      decoration: BoxDecoration(
        color: YTColors.surface.withValues(alpha: 0.6),
        borderRadius: BorderRadius.circular(24),
        border: Border.all(color: Colors.white.withValues(alpha: 0.08)),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.3),
            blurRadius: 20,
            offset: const Offset(0, 8),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              const Text(
                'Lyrics',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 20,
                  fontWeight: FontWeight.bold,
                  letterSpacing: -0.4,
                ),
              ),
              Icon(Icons.lyrics_rounded, color: YTColors.primary, size: 22),
            ],
          ),
          const SizedBox(height: 20),
          FutureBuilder<Result<String>>(
            future: _lyricsFuture,
            builder: (context, snapshot) {
              if (snapshot.connectionState == ConnectionState.waiting) {
                return Padding(
                  padding: const EdgeInsets.symmetric(vertical: 40),
                  child: Center(
                    child: CircularProgressIndicator(color: YTColors.primary),
                  ),
                );
              }

              final result = snapshot.data;
              if (result is Success<String>) {
                _ensureLyricsParsed(result.data, audioBloc.player);
                final bool hasTimestamps = _cachedHasTimestamps;
                final parsedLines = _cachedParsedLines;

                return StreamBuilder<({int index, bool follow})>(
                  stream: _lyricChanges,
                  builder: (context, snapshot) {
                    final activeIndex = snapshot.data?.index ?? -1;
                    if (activeIndex != -1 &&
                        activeIndex != _lastActiveIndex &&
                        snapshot.data?.follow == true) {
                      _lastActiveIndex = activeIndex;
                      WidgetsBinding.instance.addPostFrameCallback((_) {
                        if (!mounted) return;
                        final key = _lyricKeys[activeIndex];
                        if (key != null && key.currentContext != null) {
                          Scrollable.ensureVisible(
                            key.currentContext!,
                            duration: const Duration(milliseconds: 300),
                            curve: Curves.easeOut,
                            alignment: 0.4,
                          );
                        }
                      });
                    }

                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: parsedLines.asMap().entries.map((entry) {
                        final idx = entry.key;
                        final item = entry.value;
                        final key = _lyricKeys.putIfAbsent(idx, () => GlobalKey());

                        // If synced, use activeIndex. If unsynced, show all lyrics uniformly
                        final isActive = hasTimestamps ? (idx == activeIndex) : true;
                        final lineTime = item['time'] as Duration?;
                        final text = item['text'] as String;
                        if (text.isEmpty) {
                          return SizedBox(key: key, height: 16);
                        }

                        return GestureDetector(
                          key: key,
                          behavior: HitTestBehavior.opaque,
                          onTap: lineTime != null
                              ? () => audioBloc.player.seek(lineTime)
                              : null,
                          child: Container(
                            width: double.infinity,
                            padding: const EdgeInsets.symmetric(
                              vertical: 6.0,
                            ),
                            child: AnimatedDefaultTextStyle(
                              duration: const Duration(milliseconds: 250),
                              style: TextStyle(
                                color: (hasTimestamps ? (isActive ? Colors.white : Colors.white38) : Colors.white70),
                                fontSize: isActive ? (hasTimestamps ? 22 : 18) : 17,
                                height: 1.4,
                                fontWeight: isActive ? FontWeight.bold : FontWeight.w500,
                              ),
                              child: Text(text),
                            ),
                          ),
                        );
                      }).toList(),
                    );
                  },
                );
              } else {
                return const Padding(
                  padding: EdgeInsets.symmetric(vertical: 32),
                  child: Center(
                    child: Text(
                      'No lyrics found for this song.',
                      style: TextStyle(color: Colors.white54, fontSize: 14),
                    ),
                  ),
                );
              }
            },
          ),
        ],
      ),
    );
  }
}
