import 'dart:async';
import 'dart:ui';

import 'package:ember_flutter/blocs/audio/audio_bloc.dart';
import 'package:ember_flutter/blocs/audio/audio_state.dart';
import 'package:ember_flutter/screens/search/search_screen.dart';
import 'package:ember_flutter/screens/settings/settings_screen.dart';
import 'package:ember_flutter/widgets/discovery_ui.dart';
import 'home_shelf.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:shimmer/shimmer.dart';

import '../../theme.dart';
import 'bloc/home_bloc.dart';
import 'bloc/home_event.dart';
import 'bloc/home_state.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key, this.onSearchTap});
  final VoidCallback? onSearchTap;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  final ScrollController _scrollController = ScrollController();
  final ValueNotifier<bool> _isScrolled = ValueNotifier<bool>(false);

  @override
  void initState() {
    super.initState();
    _scrollController.addListener(_onScroll);
  }

  void _onScroll() {
    final scrolled = _scrollController.hasClients && _scrollController.offset > 8;
    if (scrolled != _isScrolled.value) {
      _isScrolled.value = scrolled;
    }
  }

  @override
  void dispose() {
    _scrollController.removeListener(_onScroll);
    _scrollController.dispose();
    _isScrolled.dispose();
    super.dispose();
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

  void _openSearch(BuildContext context) {
    if (widget.onSearchTap != null) {
      widget.onSearchTap!();
    } else {
      Navigator.push(
        context,
        MaterialPageRoute(builder: (_) => const SearchScreen()),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final topPadding = MediaQuery.paddingOf(context).top;
    const headerHeight = 56.0;

    return BlocBuilder<ThemeCubit, EmberThemeOption>(
      builder: (context, themeOption) {
        return Stack(
          children: [
            // Soft ambient glow synced to the currently playing track or theme
            BlocSelector<AudioBloc, AudioState, Color?>(
              selector: (state) => state.dominantColor,
              builder: (context, dominantColor) {
                final topColor = dominantColor ?? YTColors.primary;
                return Positioned(
                  top: 0,
                  left: 0,
                  right: 0,
                  height: 360,
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 900),
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [
                          topColor.withValues(alpha: 0.24),
                          YTColors.background,
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),

            // Main scrollable feed
            BlocConsumer<HomeBloc, HomeState>(
              buildWhen: (previous, current) =>
                  previous is! HomeLoaded ||
                  current is! HomeLoaded ||
                  !identical(previous.sections, current.sections) ||
                  previous.activeMood != current.activeMood ||
                  previous.isColdStart != current.isColdStart,
              listenWhen: (previous, current) =>
                  current is HomeLoaded &&
                  (previous is! HomeLoaded ||
                      (current.refreshError != null &&
                          previous.refreshError != current.refreshError)),
              listener: (context, state) {
                if (state is! HomeLoaded) return;
                if (state.refreshError == null && state.sections.isNotEmpty) {
                  final audio = context.read<AudioBloc>();
                  if (audio.state.queue.isEmpty) {
                    final first = state.sections
                        .expand((s) => (s['tracks'] as List? ?? const [])
                            .whereType<DiscoveryTrack>())
                        .where(canPlay)
                        .firstOrNull;
                    if (first != null) {
                      unawaited(audio.prepareTrack(first, speculative: true));
                    }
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
                final mood = switch (state) {
                  HomeLoaded() => state.activeMood,
                  HomeAILoading() => state.targetMood,
                  HomeError() => state.mood,
                  _ => null,
                };
                final sections = state is HomeLoaded
                    ? state.sections
                    : const <Map<String, dynamic>>[];

                return RefreshIndicator.noSpinner(
                  onRefresh: () => _handleRefresh(context, mood: mood),
                  child: ListView.builder(
                    controller: _scrollController,
                    physics: const AlwaysScrollableScrollPhysics(
                      parent: ClampingScrollPhysics(),
                    ),
                    padding: EdgeInsets.only(
                      top: topPadding + headerHeight + 8,
                      bottom: 180,
                    ),
                    itemCount: sections.isEmpty ? 2 : sections.length + 1,
                    itemBuilder: (context, i) {
                      if (i == 0) {
                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            DiscoveryFilters(
                              moods: true,
                              labels: [
                                'For you',
                                for (final m in MusicMood.values) m.label,
                              ],
                              selected: mood ?? 'For you',
                              onSelect: (label) {
                                final next =
                                    label == 'For you' || label == mood
                                        ? null
                                        : label;
                                if (next == mood && state is! HomeError) return;
                                HapticFeedback.selectionClick();
                                context
                                    .read<HomeBloc>()
                                    .add(HomeLoadRequested(mood: next));
                              },
                            ),
                            if (state is HomeLoaded &&
                                state.isColdStart &&
                                mood == null &&
                                sections.isNotEmpty)
                              Padding(
                                padding:
                                    const EdgeInsets.fromLTRB(18, 14, 18, 0),
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 14,
                                    vertical: 10,
                                  ),
                                  decoration: BoxDecoration(
                                    color: Colors.white.withValues(alpha: 0.06),
                                    borderRadius: BorderRadius.circular(14),
                                    border: Border.all(
                                      color:
                                          Colors.white.withValues(alpha: 0.07),
                                    ),
                                  ),
                                  child: Row(
                                    children: [
                                      Icon(
                                        Icons.favorite_border_rounded,
                                        size: 18,
                                        color: YTColors.accent,
                                      ),
                                      const SizedBox(width: 10),
                                      const Expanded(
                                        child: Text(
                                          'Like a few songs to personalize your picks.',
                                          style: TextStyle(
                                            fontSize: 13.5,
                                            color: Colors.white70,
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
                      if (sections.isNotEmpty) {
                        final section = sections[i - 1];
                        return HomeShelf(
                          section,
                          key: ValueKey(
                            '${section['layout']}-${section['title']}-$i',
                          ),
                        );
                      }
                      if (state is HomeLoading || state is HomeAILoading) {
                        return _HomePlaceholder(mood);
                      }
                      return Padding(
                        padding: const EdgeInsets.fromLTRB(32, 72, 32, 24),
                        child: Column(
                          children: [
                            const Icon(
                              Icons.music_off_rounded,
                              size: 48,
                              color: Colors.white54,
                            ),
                            const SizedBox(height: 18),
                            Text(
                              state is HomeError
                                  ? state.message
                                  : 'No recommendations here yet.',
                              textAlign: TextAlign.center,
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 16,
                              ),
                            ),
                            const SizedBox(height: 20),
                            FilledButton.icon(
                              onPressed: () =>
                                  _handleRefresh(context, mood: mood),
                              style: FilledButton.styleFrom(
                                backgroundColor: YTColors.primary,
                                foregroundColor: Colors.black,
                                minimumSize: const Size(112, 48),
                              ),
                              icon: const Icon(Icons.refresh_rounded),
                              label: const Text('Retry'),
                            ),
                          ],
                        ),
                      );
                    },
                  ),
                );
              },
            ),

            // Pinned frosted-glass top header
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: ValueListenableBuilder<bool>(
                valueListenable: _isScrolled,
                builder: (context, scrolled, _) {
                  return ClipRect(
                    child: BackdropFilter(
                      filter: ImageFilter.blur(
                        sigmaX: scrolled ? 18.0 : 0.0,
                        sigmaY: scrolled ? 18.0 : 0.0,
                      ),
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 220),
                        padding: EdgeInsets.only(
                          top: topPadding,
                          left: 16,
                          right: 8,
                        ),
                        height: topPadding + headerHeight,
                        decoration: BoxDecoration(
                          color: scrolled
                              ? YTColors.background.withValues(alpha: 0.72)
                              : Colors.transparent,
                          border: Border(
                            bottom: BorderSide(
                              color: scrolled
                                  ? Colors.white.withValues(alpha: 0.08)
                                  : Colors.transparent,
                            ),
                          ),
                        ),
                        child: Row(
                          children: [
                            Icon(
                              Icons.whatshot_rounded,
                              color: YTColors.primary,
                              size: 28,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                'Ember',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: Theme.of(context)
                                    .textTheme
                                    .displayMedium
                                    ?.copyWith(
                                      fontWeight: FontWeight.w800,
                                      letterSpacing: 0.3,
                                    ),
                              ),
                            ),
                            BlocSelector<HomeBloc, HomeState, bool>(
                              selector: (s) =>
                                  s is HomeLoaded && s.isRefreshing,
                              builder: (context, isRefreshing) {
                                return IconButton(
                                  icon: isRefreshing
                                      ? SizedBox(
                                          width: 18,
                                          height: 18,
                                          child: CircularProgressIndicator(
                                            strokeWidth: 2,
                                            color: YTColors.primary,
                                          ),
                                        )
                                      : const Icon(
                                          Icons.refresh_rounded,
                                          color: Colors.white70,
                                        ),
                                  tooltip: 'Refresh',
                                  onPressed: isRefreshing
                                      ? null
                                      : () {
                                          final homeState =
                                              context.read<HomeBloc>().state;
                                          final activeMood = switch (homeState) {
                                            HomeLoaded() =>
                                              homeState.activeMood,
                                            HomeAILoading() =>
                                              homeState.targetMood,
                                            HomeError() => homeState.mood,
                                            _ => null,
                                          };
                                          _handleRefresh(
                                            context,
                                            mood: activeMood,
                                          );
                                        },
                                );
                              },
                            ),
                            IconButton(
                              icon: const Icon(
                                Icons.search_rounded,
                                color: Colors.white,
                              ),
                              tooltip: 'Search',
                              onPressed: () => _openSearch(context),
                            ),
                            IconButton(
                              icon: const Icon(
                                Icons.settings_outlined,
                                color: Colors.white70,
                              ),
                              tooltip: 'Settings',
                              onPressed: () => showSettingsSheet(context),
                            ),
                          ],
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
          ],
        );
      },
    );
  }
}

class _HomePlaceholder extends StatelessWidget {
  const _HomePlaceholder(this.mood);
  final String? mood;

  @override
  Widget build(BuildContext context) {
    Widget bar(double width, double height, {double radius = 8}) => Container(
          width: width,
          height: height,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(radius),
            color: Colors.white,
          ),
        );
    return Semantics(
      label: mood == null ? 'Loading music' : 'Loading $mood mix',
      liveRegion: true,
      child: Shimmer.fromColors(
        enabled: !MediaQuery.disableAnimationsOf(context),
        baseColor: Colors.white.withValues(alpha: .07),
        highlightColor: Colors.white.withValues(alpha: .14),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 22, 16, 0),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              bar(136, 22),
              const SizedBox(height: 14),
              Row(
                children: [
                  Expanded(child: bar(160, 62, radius: 12)),
                  const SizedBox(width: 10),
                  Expanded(child: bar(160, 62, radius: 12)),
                ],
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(child: bar(160, 62, radius: 12)),
                  const SizedBox(width: 10),
                  Expanded(child: bar(160, 62, radius: 12)),
                ],
              ),
              const SizedBox(height: 26),
              bar(148, 22),
              const SizedBox(height: 14),
              for (var i = 0; i < 4; i++)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  child: Row(
                    children: [
                      bar(50, 50),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            bar(178, 14),
                            const SizedBox(height: 8),
                            bar(104, 12),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              const SizedBox(height: 26),
              bar(164, 22),
              const SizedBox(height: 14),
              Row(
                children: [
                  Expanded(
                    child: AspectRatio(
                      aspectRatio: 1,
                      child: bar(150, 150, radius: 16),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: AspectRatio(
                      aspectRatio: 1,
                      child: bar(150, 150, radius: 16),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
