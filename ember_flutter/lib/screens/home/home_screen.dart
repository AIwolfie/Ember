import 'dart:async';

import 'package:ember_flutter/blocs/audio/audio_bloc.dart';
import 'package:ember_flutter/widgets/shared_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:shimmer/shimmer.dart';

import '../../theme.dart';
import 'bloc/home_bloc.dart';
import 'bloc/home_event.dart';
import 'bloc/home_state.dart';

class HomeScreen extends StatelessWidget {
  const HomeScreen({super.key});

  static const List<Map<String, dynamic>> _moodChips = [
    {'label': 'Energize', 'icon': Icons.bolt_rounded, 'color': Color(0xFFFFB300)},
    {'label': 'Relax', 'icon': Icons.nights_stay_rounded, 'color': Color(0xFF4DD0E1)},
    {'label': 'Workout', 'icon': Icons.fitness_center_rounded, 'color': Color(0xFFFF5252)},
    {'label': 'Focus', 'icon': Icons.center_focus_strong_rounded, 'color': Color(0xFF7986CB)},
    {'label': 'Commute', 'icon': Icons.directions_car_rounded, 'color': Color(0xFF4DB6AC)},
    {'label': 'Party', 'icon': Icons.celebration_rounded, 'color': Color(0xFFBA68C8)},
  ];

  Color _moodAccent(String? mood) {
    if (mood == null) return YTColors.primary;
    for (final item in _moodChips) {
      if ((item['label'] as String).toLowerCase() == mood.toLowerCase()) {
        return item['color'] as Color;
      }
    }
    return YTColors.primary;
  }

  IconData _moodIcon(String? mood) {
    if (mood == null) return Icons.music_note_rounded;
    for (final item in _moodChips) {
      if ((item['label'] as String).toLowerCase() == mood.toLowerCase()) {
        return item['icon'] as IconData;
      }
    }
    return Icons.music_note_rounded;
  }

  Future<void> _handleRefresh(BuildContext context, {String? mood}) async {
    HapticFeedback.mediumImpact();
    final completer = Completer<void>();
    context.read<HomeBloc>().add(
          HomeLoadRequested(
            forceRefresh: true,
            mood: mood,
            completer: completer,
          ),
        );
    await completer.future.timeout(
      const Duration(seconds: 25),
      onTimeout: () {},
    );
  }

  @override
  Widget build(BuildContext context) {
    return BlocBuilder<ThemeCubit, EmberThemeOption>(
      builder: (context, themeOption) {
        return BlocConsumer<HomeBloc, HomeState>(
          listenWhen: (previous, current) =>
              current is HomeLoaded &&
              (previous is! HomeLoaded ||
                  (current.refreshError != null && previous.refreshError != current.refreshError)),
          listener: (context, state) {
            if (state is! HomeLoaded) return;
            if (state.refreshError == null && state.sections.isNotEmpty) {
              final audio = context.read<AudioBloc>();
              final tracks = state.sections.first['tracks'] as List?;
              if (tracks != null && tracks.isNotEmpty && tracks.first is Map &&
                  audio.state.queue.isEmpty) {
                final first = (tracks.first as Map).map(
                  (k, v) => MapEntry(k.toString(), v?.toString() ?? ''),
                );
                unawaited(audio.prepareTrack(first, speculative: true));
              }
            }
            if (state.refreshError != null) {
              ScaffoldMessenger.of(context)
                ..hideCurrentSnackBar()
                ..showSnackBar(
                  SnackBar(
                    content: Text(state.refreshError!),
                    behavior: SnackBarBehavior.floating,
                    duration: const Duration(seconds: 3),
                  ),
                );
            }
          },
          builder: (context, state) {
            if (state is HomeLoading) {
              return _buildHomeSkeleton();
            }

            if (state is HomeAILoading) {
              return _buildMoodLoadingSkeleton(context, state.targetMood);
            }

            if (state is HomeError) {
              return Center(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 32),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      const Icon(
                        Icons.cloud_off_rounded,
                        size: 56,
                        color: Colors.white24,
                      ),
                      const SizedBox(height: 16),
                      Text(
                        state.message,
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          color: Colors.white54,
                          fontSize: 15,
                        ),
                      ),
                      const SizedBox(height: 18),
                      ElevatedButton.icon(
                        icon: const Icon(Icons.refresh, size: 20),
                        label: const Text('Retry'),
                        style: ElevatedButton.styleFrom(
                          backgroundColor: YTColors.surfaceLight,
                          foregroundColor: Colors.white,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(24),
                          ),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 24,
                            vertical: 12,
                          ),
                        ),
                        onPressed: () {
                          context.read<HomeBloc>().add(
                                const HomeLoadRequested(forceRefresh: true),
                              );
                        },
                      ),
                    ],
                  ),
                ),
              );
            }

            if (state is HomeLoaded) {
              final sections = state.sections;

              if (sections.isEmpty) {
                return RefreshIndicator(
                  color: Colors.black,
                  backgroundColor: Colors.white,
                  onRefresh: () =>
                      _handleRefresh(context, mood: state.activeMood),
                  child: ListView(
                    physics: const AlwaysScrollableScrollPhysics(
                      parent: ClampingScrollPhysics(),
                    ),
                    children: [
                      _buildMoodChips(context, state.activeMood),
                      SizedBox(
                        height: MediaQuery.of(context).size.height * 0.58,
                        child: Center(
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              const Icon(
                                Icons.music_off,
                                size: 72,
                                color: Colors.white24,
                              ),
                              const SizedBox(height: 16),
                              const Text(
                                'Cannot load home feed',
                                style: TextStyle(
                                  color: Colors.white54,
                                  fontSize: 18,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                              const SizedBox(height: 24),
                              ElevatedButton(
                                style: ElevatedButton.styleFrom(
                                  backgroundColor: YTColors.primary,
                                  foregroundColor: Colors.black,
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(24),
                                  ),
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 24,
                                    vertical: 14,
                                  ),
                                ),
                                onPressed: () => context.read<HomeBloc>().add(
                                      HomeLoadRequested(
                                        forceRefresh: true,
                                        mood: state.activeMood,
                                      ),
                                    ),
                                child: const Text(
                                  'Tap to Refresh',
                                  style: TextStyle(fontWeight: FontWeight.bold),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                );
              }

              return SafeArea(
                bottom: false,
                top: false,
                child: Column(
                  children: [
                    if (state.isRefreshing)
                      LinearProgressIndicator(
                        minHeight: 2,
                        color: YTColors.primary,
                        backgroundColor: Colors.white10,
                      ),
                    Expanded(
                      child: RefreshIndicator(
                        color: Colors.black,
                        backgroundColor: Colors.white,
                        onRefresh: () =>
                            _handleRefresh(context, mood: state.activeMood),
                        child: ListView.builder(
                          physics: const AlwaysScrollableScrollPhysics(
                            parent: ClampingScrollPhysics(),
                          ),
                          padding: const EdgeInsets.only(bottom: 132, top: 4),
                          itemCount: sections.length + 1,
                          itemBuilder: (context, idx) {
                            if (idx == 0) {
                              return Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  _buildMoodChips(context, state.activeMood),
                                  if (state.isColdStart &&
                                      state.activeMood == null)
                                    _buildWelcomeBanner(),
                                ],
                              );
                            }

                            final section = sections[idx - 1];
                            return _buildSection(context, section);
                          },
                        ),
                      ),
                    ),
                  ],
                ),
              );
            }
            return const SizedBox.shrink();
          },
        );
      },
    );
  }

  Widget _buildSection(BuildContext context, Map<String, dynamic> section) {
    final title = section['title']?.toString() ?? 'Recommended';
    final eyebrow = section['eyebrow']?.toString();
    final subtitle = section['subtitle']?.toString();
    final layout = section['layout']?.toString() ?? '';

    if (layout == 'mix_carousel') {
      final mixes = (section['mixes'] as List<dynamic>? ?? [])
          .whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .toList();
      if (mixes.isEmpty) return const SizedBox.shrink();
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SharedUI.buildSectionTitle(title, eyebrow: eyebrow),
          SharedUI.buildMixCarousel(context, mixes),
          const SizedBox(height: 6),
        ],
      );
    }

    final rawTracks = section['tracks'] as List<dynamic>? ?? const [];
    final items = rawTracks
        .map(
          (e) => (e as Map).map(
            (k, v) => MapEntry(k.toString(), v?.toString() ?? ''),
          ),
        )
        .toList();
    if (items.isEmpty) return const SizedBox.shrink();

    if (layout == 'mood_hero') {
      final mood = section['mood']?.toString() ?? '';
      final accent = _moodAccent(mood);
      final icon = _moodIcon(mood);
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            margin: const EdgeInsets.fromLTRB(16, 14, 16, 12),
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(16),
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [
                  accent.withValues(alpha: 0.28),
                  YTColors.surfaceLight.withValues(alpha: 0.9),
                ],
              ),
              border: Border.all(color: accent.withValues(alpha: 0.35)),
            ),
            child: Row(
              children: [
                Container(
                  width: 52,
                  height: 52,
                  decoration: BoxDecoration(
                    color: accent.withValues(alpha: 0.22),
                    borderRadius: BorderRadius.circular(14),
                  ),
                  child: Icon(icon, color: accent, size: 28),
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        style: const TextStyle(
                          color: Colors.white,
                          fontWeight: FontWeight.w800,
                          fontSize: 19,
                          letterSpacing: -0.3,
                        ),
                      ),
                      if (subtitle != null && subtitle.isNotEmpty) ...[
                        const SizedBox(height: 3),
                        Text(
                          subtitle,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Colors.white70,
                            fontSize: 12.5,
                            height: 1.3,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(width: 10),
                ElevatedButton.icon(
                  onPressed: () => SharedUI.playFromList(context, items, 0),
                  icon: const Icon(Icons.play_arrow_rounded, size: 18),
                  label: const Text('Play'),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: Colors.white,
                    foregroundColor: Colors.black,
                    elevation: 0,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 8,
                    ),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(20),
                    ),
                    textStyle: const TextStyle(
                      fontWeight: FontWeight.bold,
                      fontSize: 13,
                    ),
                  ),
                ),
              ],
            ),
          ),
          SharedUI.buildQuickPicksGrid(context, items),
          const SizedBox(height: 8),
        ],
      );
    }

    if (layout == 'listen_again') {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SharedUI.buildSectionTitle(
            title,
            eyebrow: eyebrow,
            onPlayAll: () => SharedUI.playFromList(context, items, 0),
          ),
          SharedUI.buildListenAgainGrid(context, items),
          const SizedBox(height: 6),
        ],
      );
    }

    if (layout == 'quick_picks' ||
        title.toLowerCase().contains('quick picks')) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SharedUI.buildSectionTitle(
            title,
            eyebrow: eyebrow,
            onPlayAll: () => SharedUI.playFromList(context, items, 0),
          ),
          SharedUI.buildQuickPicksGrid(context, items),
          const SizedBox(height: 8),
        ],
      );
    }

    final isArtistSection =
        layout == 'artists' || items.first['type'] == 'artist';
    final isPlayableSongList =
        !isArtistSection && (items.first['type'] ?? 'song') == 'song';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SharedUI.buildSectionTitle(
          title,
          eyebrow: eyebrow,
          onPlayAll: isPlayableSongList
              ? () => SharedUI.playFromList(context, items, 0)
              : null,
        ),
        SharedUI.buildHorizontalList(
          items,
          listId: 'home_$title',
        ),
        const SizedBox(height: 8),
      ],
    );
  }

  Widget _buildMoodChips(BuildContext context, String? activeMood) {
    return SizedBox(
      height: 40,
      child: ListView.builder(
        physics: const ClampingScrollPhysics(),
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 16.0, vertical: 2),
        itemCount: _moodChips.length,
        itemBuilder: (context, index) {
          final chip = _moodChips[index];
          final label = chip['label'] as String;
          final icon = chip['icon'] as IconData;
          final isSelected = activeMood == label;

          return Padding(
            padding: const EdgeInsets.only(right: 10.0),
            child: Material(
              color: Colors.transparent,
              child: InkWell(
                onTap: () {
                  HapticFeedback.lightImpact();
                  if (isSelected) {
                    context.read<HomeBloc>().add(const HomeLoadRequested());
                  } else {
                    context
                        .read<HomeBloc>()
                        .add(HomeLoadRequested(mood: label));
                  }
                },
                borderRadius: BorderRadius.circular(10),
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 200),
                  curve: Curves.easeOut,
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                  decoration: BoxDecoration(
                    color: isSelected
                        ? Colors.white
                        : Colors.white.withValues(alpha: 0.09),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: isSelected
                          ? Colors.white
                          : Colors.white.withValues(alpha: 0.12),
                    ),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        icon,
                        size: 15,
                        color: isSelected ? Colors.black : Colors.white70,
                      ),
                      const SizedBox(width: 6),
                      Text(
                        label,
                        style: TextStyle(
                          color: isSelected ? Colors.black : Colors.white,
                          fontWeight:
                              isSelected ? FontWeight.bold : FontWeight.w500,
                          fontSize: 13.5,
                          letterSpacing: 0.2,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _buildWelcomeBanner() {
    return Container(
      margin: const EdgeInsets.fromLTRB(16.0, 14.0, 16.0, 4.0),
      padding: const EdgeInsets.all(16.0),
      decoration: BoxDecoration(
        color: YTColors.surfaceLight.withValues(alpha: 0.65),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: Colors.white10),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.auto_awesome, color: YTColors.primary, size: 26),
          const SizedBox(width: 14),
          const Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Tune your music feed',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 15,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                SizedBox(height: 4),
                Text(
                  'Play or like a few songs and Ember will build personalized Quick Picks and Mixes just like YouTube Music.',
                  style: TextStyle(
                    color: Colors.white70,
                    fontSize: 13,
                    height: 1.4,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildHomeSkeleton() {
    return Shimmer.fromColors(
      baseColor: Colors.white.withValues(alpha: 0.05),
      highlightColor: Colors.white.withValues(alpha: 0.13),
      child: ListView(
        padding: const EdgeInsets.only(top: 8, bottom: 120),
        children: [
          // Mood chips skeleton
          SizedBox(
            height: 36,
            child: ListView.builder(
              physics: const NeverScrollableScrollPhysics(),
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 16),
              itemCount: 5,
              itemBuilder: (_, __) => Container(
                width: 86,
                margin: const EdgeInsets.only(right: 10),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(10),
                ),
              ),
            ),
          ),
          const SizedBox(height: 22),
          // Quick picks list skeleton
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Container(
              width: 150,
              height: 24,
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(6),
              ),
            ),
          ),
          const SizedBox(height: 14),
          ...List.generate(
            4,
            (_) => Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
              child: Row(
                children: [
                  Container(
                    width: 56,
                    height: 56,
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(6),
                    ),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Container(
                          width: 170,
                          height: 14,
                          decoration: BoxDecoration(
                            color: Colors.white,
                            borderRadius: BorderRadius.circular(4),
                          ),
                        ),
                        const SizedBox(height: 8),
                        Container(
                          width: 110,
                          height: 12,
                          decoration: BoxDecoration(
                            color: Colors.white,
                            borderRadius: BorderRadius.circular(4),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 24),
          // Horizontal carousel skeleton
          ...List.generate(
            2,
            (_) => Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16.0),
                  child: Container(
                    width: 160,
                    height: 24,
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(6),
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                SizedBox(
                  height: 196,
                  child: ListView.builder(
                    physics: const NeverScrollableScrollPhysics(),
                    scrollDirection: Axis.horizontal,
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    itemCount: 4,
                    itemBuilder: (_, __) => Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Container(
                            width: 140,
                            height: 140,
                            decoration: BoxDecoration(
                              color: Colors.white,
                              borderRadius: BorderRadius.circular(12),
                            ),
                          ),
                          const SizedBox(height: 10),
                          Container(
                            width: 100,
                            height: 14,
                            decoration: BoxDecoration(
                              color: Colors.white,
                              borderRadius: BorderRadius.circular(4),
                            ),
                          ),
                          const SizedBox(height: 6),
                          Container(
                            width: 64,
                            height: 12,
                            decoration: BoxDecoration(
                              color: Colors.white,
                              borderRadius: BorderRadius.circular(4),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 22),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildMoodLoadingSkeleton(BuildContext context, String mood) {
    final accent = _moodAccent(mood);
    return Column(
      children: [
        _buildMoodChips(context, mood),
        Expanded(
          child: Center(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Shimmer.fromColors(
                  baseColor: accent.withValues(alpha: 0.75),
                  highlightColor: Colors.white,
                  child: Icon(_moodIcon(mood), size: 64),
                ),
                const SizedBox(height: 20),
                Shimmer.fromColors(
                  baseColor: Colors.white60,
                  highlightColor: Colors.white,
                  child: Text(
                    'Tuning your $mood mix...',
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}
