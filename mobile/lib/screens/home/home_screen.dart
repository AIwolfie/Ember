import 'dart:async';

import 'package:ember_flutter/blocs/audio/audio_bloc.dart';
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

class HomeScreen extends StatelessWidget {
  const HomeScreen({super.key});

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
          // The toolbar handles refresh progress. Keep the list and its
          // scroll position intact until there is new content to render.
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
            return SafeArea(
              top: false,
              bottom: false,
              child: RefreshIndicator.noSpinner(
                onRefresh: () => _handleRefresh(context, mood: mood),
                child: ListView.builder(
                  physics: const AlwaysScrollableScrollPhysics(
                      parent: ClampingScrollPhysics()),
                  padding: const EdgeInsets.only(top: 4, bottom: 164),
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
                                for (final m in MusicMood.values) m.label
                              ],
                              selected: mood ?? 'For you',
                              onSelect: (label) {
                                final next = label == 'For you' || label == mood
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
                                child: Row(children: [
                                  Icon(Icons.favorite_border_rounded,
                                      size: 20, color: YTColors.accent),
                                  const SizedBox(width: 10),
                                  const Expanded(
                                      child: Text(
                                          'Like a few songs to personalize your picks.',
                                          style: TextStyle(
                                              fontSize: 14,
                                              color: Colors.white70))),
                                ]),
                              ),
                          ]);
                    }
                    if (sections.isNotEmpty) {
                      final section = sections[i - 1];
                      return HomeShelf(section,
                          key: ValueKey(
                              '${section['layout']}-${section['title']}-$i'));
                    }
                    if (state is HomeLoading || state is HomeAILoading) {
                      return _HomePlaceholder(mood);
                    }
                    return Padding(
                      padding: const EdgeInsets.fromLTRB(32, 72, 32, 24),
                      child: Column(children: [
                        const Icon(Icons.music_off_rounded,
                            size: 48, color: Colors.white54),
                        const SizedBox(height: 18),
                        Text(
                            state is HomeError
                                ? state.message
                                : 'No recommendations here yet.',
                            textAlign: TextAlign.center,
                            style: const TextStyle(
                                color: Colors.white, fontSize: 16)),
                        const SizedBox(height: 20),
                        FilledButton.icon(
                          onPressed: () => _handleRefresh(context, mood: mood),
                          style: FilledButton.styleFrom(
                              backgroundColor: YTColors.primary,
                              foregroundColor: Colors.black,
                              minimumSize: const Size(112, 48)),
                          icon: const Icon(Icons.refresh_rounded),
                          label: const Text('Retry'),
                        ),
                      ]),
                    );
                  },
                ),
              ),
            );
          },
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
    Widget bar(double width, double height) => Container(
          width: width,
          height: height,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(8),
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
          padding: const EdgeInsets.fromLTRB(16, 28, 16, 0),
          child:
              Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            bar(148, 24),
            const SizedBox(height: 16),
            for (var i = 0; i < 4; i++)
              Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  child: Row(children: [
                    bar(50, 50),
                    const SizedBox(width: 12),
                    Expanded(
                        child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                          bar(178, 14),
                          const SizedBox(height: 8),
                          bar(104, 12),
                        ])),
                  ])),
            const SizedBox(height: 28),
            bar(164, 24),
            const SizedBox(height: 16),
            Row(children: [
              Expanded(
                  child: AspectRatio(aspectRatio: 1, child: bar(150, 150))),
              const SizedBox(width: 12),
              Expanded(child: AspectRatio(aspectRatio: 1, child: bar(150, 150)))
            ]),
          ]),
        ),
      ),
    );
  }
}
