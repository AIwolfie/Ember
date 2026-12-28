import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import '../blocs/audio/audio_bloc.dart';
import '../blocs/audio/audio_state.dart';
import '../theme.dart';
import '../utils/search_algorithm.dart';
import 'shared_ui.dart';

typedef DiscoveryTrack = Map<String, String>;

bool canPlay(DiscoveryTrack track) =>
    const {'song', 'video'}.contains(track['type'] ?? 'song') &&
    (track['videoId'] ?? '').isNotEmpty;

enum MusicMood {
  energize('Energize', 'upbeat pop', Icons.bolt_rounded, Color(0xFFFFB543)),
  relax('Relax', 'chill acoustic', Icons.nightlight_round, Color(0xFF67D9DF)),
  workout('Workout', 'workout hits', Icons.fitness_center_rounded,
      Color(0xFFFF7969)),
  focus('Focus', 'focus instrumentals', Icons.headphones_rounded,
      Color(0xFF99A4FF)),
  commute(
      'Commute', 'road trip', Icons.directions_car_rounded, Color(0xFF64D4AF)),
  party('Party', 'dance party', Icons.celebration_rounded, Color(0xFFDA8CF8));

  const MusicMood(this.label, this.query, this.icon, this.color);
  final String label;
  final String query;
  final IconData icon;
  final Color color;
}

/// Intrinsic height for scaled text, with a larger hit area than the fill.
class DiscoveryFilters extends StatelessWidget {
  const DiscoveryFilters(
      {super.key,
      required this.labels,
      required this.selected,
      required this.onSelect,
      this.moods = false});
  final List<String> labels;
  final String selected;
  final ValueChanged<String> onSelect;
  final bool moods;

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Row(
        children: [
          for (final label in labels)
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: _filter(label),
            ),
        ],
      ),
    );
  }

  Widget _filter(String label) {
    final active = label == selected;
    final mood = moods
        ? MusicMood.values.where((m) => m.label == label).firstOrNull
        : null;
    final color = mood?.color ?? YTColors.primary;
    return Semantics(
      selected: active,
      button: true,
      child: InkWell(
        borderRadius: BorderRadius.circular(24),
        onTap: () => onSelect(label),
        child: Container(
          constraints: const BoxConstraints(minHeight: 48, minWidth: 48),
          alignment: Alignment.center,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 200),
            curve: Curves.easeOutCubic,
            decoration: BoxDecoration(
              color: active ? color : Colors.white.withValues(alpha: 0.08),
              borderRadius: BorderRadius.circular(24),
              border: Border.all(
                color: active
                    ? color.withValues(alpha: 0.5)
                    : Colors.white.withValues(alpha: 0.08),
                width: 1,
              ),
              boxShadow: active
                  ? [
                      BoxShadow(
                        color: color.withValues(alpha: 0.25),
                        blurRadius: 12,
                        offset: const Offset(0, 3),
                      ),
                    ]
                  : null,
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 9),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                if (moods) ...[
                  Icon(mood?.icon ?? Icons.graphic_eq_rounded,
                      size: 17, color: active ? Colors.black : color),
                  const SizedBox(width: 6),
                ],
                Text(label,
                    style: TextStyle(
                        fontSize: 14,
                        height: 1.25,
                        color: active ? Colors.black : Colors.white,
                        fontWeight:
                            active ? FontWeight.w700 : FontWeight.w500)),
              ]),
            ),
          ),
        ),
      ),
    );
  }
}

class DiscoveryCover extends StatelessWidget {
  const DiscoveryCover(this.track,
      {super.key,
      required this.size,
      this.radius = 8,
      this.showPlaying = true});
  final DiscoveryTrack track;
  final double size;
  final double radius;
  final bool showPlaying;

  @override
  Widget build(BuildContext context) {
    final artist = track['type'] == 'artist';
    final url = track['artworkUrl'] ?? '';
    final tint = MusicMood
        .values[(track['title'] ?? '').hashCode % MusicMood.values.length]
        .color;
    final fallback = DecoratedBox(
      decoration: BoxDecoration(
          gradient: LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [
          Color.alphaBlend(tint.withValues(alpha: 0.32), YTColors.surface),
          YTColors.surfaceLight
        ],
      )),
      child: Center(
          child: Icon(artist ? Icons.person_rounded : Icons.album_rounded,
              size: size * .52, color: tint.withValues(alpha: .85))),
    );
    return ClipRRect(
      borderRadius: BorderRadius.circular(artist ? size / 2 : radius),
      child: SizedBox.square(
          dimension: size,
          child: Stack(fit: StackFit.expand, children: [
            if (url.isEmpty)
              fallback
            else
              CachedNetworkImage(
                imageUrl: url,
                fit: BoxFit.cover,
                memCacheWidth: (size * MediaQuery.devicePixelRatioOf(context))
                    .ceil()
                    .clamp(96, 560),
                fadeInDuration: MediaQuery.disableAnimationsOf(context)
                    ? Duration.zero
                    : const Duration(milliseconds: 130),
                placeholder: (_, url) => fallback,
                errorWidget: (_, url, error) => fallback,
              ),
            if (showPlaying && canPlay(track))
              BlocSelector<AudioBloc, AudioState, IconData?>(
                selector: (s) {
                  if (s.currentTrack?['videoId'] != track['videoId']) {
                    return null;
                  }
                  if (s.isFetchingStream) return Icons.more_horiz;
                  return s.playerState?.playing == true
                      ? Icons.equalizer_rounded
                      : Icons.pause_rounded;
                },
                builder: (_, icon) => icon == null
                    ? const SizedBox.shrink()
                    : ColoredBox(
                        color: Colors.black54,
                        child: Icon(icon,
                            color: YTColors.primary,
                            semanticLabel: icon == Icons.pause_rounded
                                ? 'Paused'
                                : icon == Icons.more_horiz
                                    ? 'Loading'
                                    : 'Now playing')),
              ),
          ])),
    );
  }
}

class DiscoveryRow extends StatelessWidget {
  const DiscoveryRow(this.track,
      {super.key, required this.onTap, this.featured = false});
  final DiscoveryTrack track;
  final VoidCallback onTap;
  final bool featured;

  @override
  Widget build(BuildContext context) {
    final type = track['type'] ?? 'song';
    final playable = canPlay(track);
    final title = track['title'] ?? 'Untitled';
    final compact = MediaQuery.sizeOf(context).width < 360 ||
        MediaQuery.textScalerOf(context).scale(14) > 19;
    final subtitle =
        SearchAlgorithm.getSubtitle(track, type, isTopCard: featured);
    return Material(
      color: Colors.transparent,
      child: Ink(
        decoration: featured
            ? BoxDecoration(
                color: YTColors.surfaceLight,
                gradient: LinearGradient(colors: [
                  Color.alphaBlend(YTColors.primary.withValues(alpha: 0.14),
                      YTColors.surface),
                  YTColors.surfaceLight,
                ]),
                borderRadius: BorderRadius.circular(18),
              )
            : null,
        child: InkWell(
          borderRadius: BorderRadius.circular(featured ? 18 : 10),
          onTapDown: playable
              ? (_) => context.read<AudioBloc>().prepareTrack(track)
              : null,
          onLongPress:
              playable ? () => SharedUI.showTrackOptions(context, track) : null,
          onTap: onTap,
          child: Padding(
            padding: featured
                ? const EdgeInsets.fromLTRB(12, 12, 8, 12)
                : const EdgeInsets.symmetric(vertical: 6),
            child: Row(children: [
              DiscoveryCover(track,
                  size: featured ? (compact ? 58 : 76) : 50,
                  radius: featured ? 12 : 8),
              SizedBox(width: compact ? 10 : 13),
              Expanded(
                  child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                    BlocSelector<AudioBloc, AudioState, bool>(
                      selector: (s) =>
                          playable &&
                          (track['videoId'] ?? '').isNotEmpty &&
                          s.currentTrack?['videoId'] == track['videoId'],
                      builder: (_, isCurrent) => Text(title,
                          maxLines: featured ? 2 : 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                              fontSize: featured ? 18 : 15,
                              height: 1.25,
                              fontWeight:
                                  featured ? FontWeight.w700 : FontWeight.w600,
                              color: isCurrent
                                  ? YTColors.primary
                                  : Colors.white)),
                    ),
                    const SizedBox(height: 4),
                    Text(subtitle,
                        maxLines: featured ? 2 : 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                            fontSize: 13, height: 1.3, color: Colors.white70)),
                  ])),
              if (featured && playable)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  child: CircleAvatar(
                      radius: 21,
                      backgroundColor: YTColors.primary,
                      child: const Icon(Icons.play_arrow,
                          color: Colors.black,
                          size: 28,
                          semanticLabel: 'Play')),
                )
              else if (!playable)
                const SizedBox(
                    width: 40,
                    child: Icon(Icons.chevron_right_rounded,
                        color: Colors.white70, semanticLabel: 'Open')),
              if (playable && (!featured || !compact))
                IconButton(
                  tooltip: 'More options for $title',
                  onPressed: () => SharedUI.showTrackOptions(context, track),
                  icon: const Icon(Icons.more_vert, color: Colors.white70),
                ),
            ]),
          ),
        ),
      ),
    );
  }
}
