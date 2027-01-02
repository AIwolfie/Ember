import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import 'package:ember_flutter/services/python_service.dart';
import 'package:ember_flutter/services/database_service.dart';
import 'package:ember_flutter/services/recommender_service.dart';
import 'package:ember_flutter/services/ai_recommendation_service.dart';
import 'package:ember_flutter/utils/result.dart';
import 'package:ember_flutter/screens/home/bloc/home_event.dart';
import 'package:ember_flutter/screens/home/bloc/home_state.dart';
import '../home_feed.dart';

class _FeedbackChanged extends HomeEvent {}

typedef _ArtistLookup = Future<List<Map<String, dynamic>>>;

class _FinishArtistShelf extends HomeEvent {
  final _ArtistLookup lookup;
  final int index;
  final int generation;
  const _FinishArtistShelf(this.lookup, this.index, this.generation);
}

class HomeBloc extends Bloc<HomeEvent, HomeState> {
  static const String _builtHomeCacheKey = 'cache_built_home_v2';
  static const int _builtHomeFreshTtlMs = 45 * 60 * 1000; // 45 minutes

  List<Map<String, dynamic>>? _cachedBaseSections;
  List<Map<String, dynamic>>? _cachedRemoteSections;
  bool _isColdStart = false;
  int _requestGeneration = 0;
  int _lastTasteVersion = -1;
  bool _isSoftRefreshing = false;
  ({String? mood, bool forced, int taste, Future<void> done})? _activeLoad;

  HomeBloc() : super(HomeLoading()) {
    on<HomeLoadRequested>(_onLoadRequested);
    on<HomeSoftRefreshRequested>(_onSoftRefreshRequested);
    on<_FinishArtistShelf>(_finishArtistShelf);
    on<_FeedbackChanged>(_applyFeedback);
    RecommenderService.instance.feedbackChanges.addListener(_feedbackChanged);
  }

  void _feedbackChanged() => add(_FeedbackChanged());

  void _applyFeedback(_FeedbackChanged event, Emitter<HomeState> emit) {
    final current = state;
    if (_cachedBaseSections != null) {
      _cachedBaseSections = HomeFeed.clean(_cachedBaseSections!);
    }
    if (current is! HomeLoaded) return;
    emit(HomeLoaded(
      HomeFeed.clean(current.sections),
      activeMood: current.activeMood,
      isColdStart: current.isColdStart,
      isRefreshing: current.isRefreshing,
    ));
  }

  Future<void> _finishArtistShelf(
    _FinishArtistShelf event,
    Emitter<HomeState> emit,
  ) async {
    final base = _cachedBaseSections;
    final artists = await event.lookup;
    final visible = state;
    if (artists.isEmpty ||
        event.generation != _requestGeneration ||
        visible is! HomeLoaded ||
        visible.activeMood != null ||
        !identical(visible.sections, base) ||
        event.index > visible.sections.length) {
      return;
    }
    final existing = {
      for (final section in visible.sections)
        for (final t
            in (section['tracks'] as List? ?? const []).whereType<Map>())
          t['videoId'],
    };
    final shelf = HomeFeed.clean([
      _artistShelf(
          artists.where((a) => !existing.contains(a['videoId'])).toList()),
    ]);
    if (shelf.isEmpty) return;
    final updated = [...visible.sections]..insert(event.index, shelf.single);
    _cachedBaseSections = updated;
    _saveBuiltHomeCache(updated);
    emit(HomeLoaded(updated, isColdStart: visible.isColdStart));
  }

  Map<String, dynamic> _artistShelf(List<Map<String, dynamic>> artists) => {
        'title': 'Artists to explore',
        'layout': 'artists',
        'type': 'artists',
        'tracks': artists,
      };

  Future<void> _onSoftRefreshRequested(
    HomeSoftRefreshRequested event,
    Emitter<HomeState> emit,
  ) async {
    if (_isSoftRefreshing || _activeLoad != null) return;
    final current = state;
    if (current is! HomeLoaded ||
        current.activeMood != null ||
        current.isRefreshing) {
      return;
    }
    final recommender = RecommenderService.instance;
    if (recommender.tasteVersion == _lastTasteVersion) return;

    _isSoftRefreshing = true;
    final gen = _requestGeneration;
    try {
      final baseRemote = _cachedRemoteSections ??
          (await PythonService.getHome()).data ??
          const <Map<String, dynamic>>[];
      if (gen != _requestGeneration) return;
      if (baseRemote.isNotEmpty) _cachedRemoteSections = baseRemote;
      final built = await _buildPersonalizedHomeSections(
        remoteSections: baseRemote,
        gen: gen,
      );
      if (gen != _requestGeneration || built == null || built.isEmpty) return;
      _cachedBaseSections = built;
      _lastTasteVersion = recommender.tasteVersion;
      _saveBuiltHomeCache(built);
      emit(HomeLoaded(built, activeMood: null, isColdStart: _isColdStart));
    } catch (_) {
      // Non-fatal soft refresh failure keeps existing feed intact
    } finally {
      _isSoftRefreshing = false;
    }
  }

  void _saveBuiltHomeCache(List<Map<String, dynamic>> sections) {
    unawaited(
      DatabaseService.instance
          .setCache(
            _builtHomeCacheKey,
            jsonEncode({
              'timestamp': DateTime.now().millisecondsSinceEpoch,
              'isColdStart': _isColdStart,
              'sections': sections,
            }),
          )
          .catchError((Object e) => debugPrint('Home cache write failed: $e')),
    );
  }

  Future<
      ({
        List<Map<String, dynamic>> sections,
        bool isColdStart,
        bool isStale
      })?> _readBuiltHomeCache() async {
    try {
      final raw = await DatabaseService.instance.getCache(_builtHomeCacheKey);
      if (raw == null || raw.isEmpty) return null;
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return null;
      final rawSections = decoded['sections'];
      if (rawSections is! List || rawSections.isEmpty) return null;
      final ts = (decoded['timestamp'] as num?)?.toInt() ?? 0;
      final isStale =
          (DateTime.now().millisecondsSinceEpoch - ts) > _builtHomeFreshTtlMs;
      await RecommenderService.instance.loadFeedback();
      final sections = HomeFeed.clean(rawSections
          .whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e)));
      if (sections.isEmpty) return null;
      return (
        sections: sections,
        isColdStart: decoded['isColdStart'] == true,
        isStale: isStale,
      );
    } catch (_) {
      return null;
    }
  }

  Future<void> _onLoadRequested(
    HomeLoadRequested event,
    Emitter<HomeState> emit,
  ) async {
    final active = _activeLoad;
    final taste = RecommenderService.instance.tasteVersion;
    try {
      // A pull and a toolbar tap can arrive before either paints a busy state.
      // Share the work but finish every caller's refresh gesture.
      if (active != null &&
          active.mood == event.mood &&
          active.taste == taste &&
          (active.forced || !event.forceRefresh)) {
        await active.done;
        return;
      }
      final done = _loadFeed(event, emit);
      _activeLoad = (
        mood: event.mood,
        forced: event.forceRefresh,
        taste: taste,
        done: done
      );
      try {
        await done;
      } finally {
        if (identical(_activeLoad?.done, done)) _activeLoad = null;
      }
    } finally {
      final completer = event.completer;
      if (completer != null && !completer.isCompleted) completer.complete();
    }
  }

  @override
  Future<void> close() {
    RecommenderService.instance.feedbackChanges
        .removeListener(_feedbackChanged);
    _requestGeneration++;
    return super.close();
  }

  Future<void> _loadFeed(
    HomeLoadRequested event,
    Emitter<HomeState> emit,
  ) async {
    final gen = ++_requestGeneration;
    final previousState = state;
    final previousLoaded = previousState is HomeLoaded ? previousState : null;

    // Keep currently rendered content visible while pull-to-refresh runs.
    final isPullToRefreshOnSameTab = event.forceRefresh &&
        previousLoaded != null &&
        previousLoaded.activeMood == event.mood;

    final previousPicks = isPullToRefreshOnSameTab
        ? HomeFeed.discoveryKeys(previousLoaded.sections)
        : const <String>{};

    if (!isPullToRefreshOnSameTab) {
      if (event.mood != null) {
        emit(HomeAILoading(event.mood!));
      } else if (_cachedBaseSections != null && !event.forceRefresh) {
        emit(HomeLoaded(_cachedBaseSections!, isColdStart: _isColdStart));
      } else if (previousState is! HomeLoaded && !event.forceRefresh) {
        // Instant paint from disk cache on cold start (0ms skeleton skip!)
        final diskCached = await _readBuiltHomeCache();
        if (gen != _requestGeneration) return;
        if (diskCached != null) {
          _cachedBaseSections = diskCached.sections;
          _isColdStart = diskCached.isColdStart;
          emit(
            HomeLoaded(
              diskCached.sections,
              activeMood: null,
              isColdStart: diskCached.isColdStart,
            ),
          );
          if (!diskCached.isStale) {
            _lastTasteVersion = RecommenderService.instance.tasteVersion;
            unawaited(RecommenderService.instance.initializeAffinities());
            return;
          }
          // Stale disk cache: keep UI rendered and silently refresh in background
        } else {
          emit(HomeLoading());
        }
      } else if (previousState is! HomeLoaded || event.forceRefresh) {
        emit(HomeLoading());
      }
    } else {
      emit(
        HomeLoaded(
          previousLoaded.sections,
          activeMood: previousLoaded.activeMood,
          isColdStart: previousLoaded.isColdStart,
          isRefreshing: true,
          refreshError: null,
        ),
      );
    }

    try {
      final recommender = RecommenderService.instance;
      if (event.mood != null) {
        final mood = event.mood!;
        final aiResult = await AiRecommendationService.getAiMix(
          mood,
          previousPicks: previousPicks,
          forceRefresh: event.forceRefresh,
        );
        if (gen != _requestGeneration) return;
        final feed = HomeFeed();
        final sections = feed.sections;

        if (aiResult.songs.isNotEmpty) {
          feed.add({
            'title': aiResult.isFallback ? 'Listen again' : 'Your $mood Mix',
            'fallback': aiResult.isFallback,
            'subtitle': aiResult.reason,
            'layout': 'mood_hero',
            'mood': mood,
            'tracks': aiResult.songs.take(16).toList(),
          });
        }

        if (aiResult.discoverySongs.isNotEmpty) {
          feed.add({
            'title': 'More $mood picks',
            'layout': 'quick_picks',
            'tracks': aiResult.discoverySongs.take(16).toList(),
          });
        } else if (sections.isEmpty) {
          final result =
              await PythonService.search('$mood hits', filterType: 'songs');
          if (gen != _requestGeneration) return;
          if (result is Success<List<Map<String, String>>> &&
              result.data.isNotEmpty) {
            final primaryIds = aiResult.songs
                .map((s) => s['videoId'] ?? '')
                .where((id) => id.isNotEmpty)
                .toSet();
            final filtered = recommender.rankAndFilterCandidates(
              sourceLists: [result.data],
              excludeIds: primaryIds,
              limit: 16,
              forHome: true,
            );
            if (filtered.isNotEmpty) {
              feed.add({
                'title': '$mood picks',
                'layout': 'quick_picks',
                'tracks': filtered,
              });
            }
          }
        }

        if (sections.isEmpty) {
          if (isPullToRefreshOnSameTab) {
            emit(
              HomeLoaded(
                HomeFeed.clean(previousLoaded.sections),
                activeMood: previousLoaded.activeMood,
                isColdStart: previousLoaded.isColdStart,
                refreshError: 'Could not refresh $mood mix.',
              ),
            );
          } else {
            emit(HomeError('No tracks found for this mood.', mood: mood));
          }
          return;
        }

        emit(HomeLoaded(sections, activeMood: mood));
      } else {
        if (!event.forceRefresh &&
            _cachedBaseSections != null &&
            recommender.tasteVersion == _lastTasteVersion) {
          emit(
            HomeLoaded(
              _cachedBaseSections!,
              activeMood: null,
              isColdStart: _isColdStart,
            ),
          );
          return;
        }
        // The remote catalogue is independent of local seed selection.
        // Refresh it without discarding valid radio, artist and mood caches.
        final remote = PythonService.getHome(forceRefresh: event.forceRefresh);
        await recommender.initializeAffinities();
        if (gen != _requestGeneration) return;
        final metaResults = await Future.wait<dynamic>([
          recommender.selectSmartSeeds(
            maxSeeds: 4,
            rotate: event.forceRefresh,
          ),
          DatabaseService.instance.getFavorites(),
        ]);
        if (gen != _requestGeneration) return;
        final smartSeeds = metaResults[0] as List<String>;
        final favorites = metaResults[1] as List<Map<String, String>>;
        _isColdStart = smartSeeds.isEmpty &&
            favorites.isEmpty &&
            recommender.getTopArtistNames(limit: 1).isEmpty;

        // Paint available shelves while the remaining network work completes.
        // Do not replace an existing feed with a partial refresh.
        final allowPreview = state is! HomeLoaded;
        void preview(List<Map<String, dynamic>> shelves) {
          if (!allowPreview ||
              shelves.isEmpty ||
              gen != _requestGeneration ||
              emit.isDone) {
            return;
          }
          emit(HomeLoaded(shelves,
              isColdStart: _isColdStart, isRefreshing: true));
        }

        _FinishArtistShelf? pendingArtists;
        final waveResults = await Future.wait<dynamic>([
          remote.then((result) {
            if (state is! HomeLoaded && result.data != null) {
              preview((HomeFeed()..addRemote(result.data!)).sections);
            }
            return result;
          }),
          _buildPersonalizedHomeSections(
            remoteSections: const [],
            gen: gen,
            preselectedSeeds: smartSeeds,
            previousPicks: previousPicks,
            rotate: event.forceRefresh,
            onPreview: preview,
            deferArtists: (lookup, index) {
              pendingArtists = _FinishArtistShelf(lookup, index, gen);
            },
            skipRemoteMerge: true,
          ),
        ]);
        if (gen != _requestGeneration) return;

        final result = waveResults[0] as Result<List<Map<String, dynamic>>>;
        final personalBase = waveResults[1] as List<Map<String, dynamic>>?;

        switch (result) {
          case Success():
            final remoteSections = List<Map<String, dynamic>>.from(result.data);
            _cachedRemoteSections = remoteSections;

            final feed = HomeFeed();
            for (final section in personalBase ?? const <HomeSection>[]) {
              feed.add(section);
            }
            feed.addRemote(remoteSections);
            final sections = feed.sections;

            if (sections.isEmpty) {
              if (isPullToRefreshOnSameTab) {
                emit(
                  HomeLoaded(
                    HomeFeed.clean(previousLoaded.sections),
                    activeMood: null,
                    isColdStart: _isColdStart,
                    refreshError:
                        'Home feed returned empty; showing previous tracks.',
                  ),
                );
              } else {
                emit(const HomeError('Home feed is empty.'));
              }
            } else {
              _cachedBaseSections = sections;
              _lastTasteVersion = recommender.tasteVersion;
              _saveBuiltHomeCache(sections);
              emit(
                HomeLoaded(
                  sections,
                  activeMood: null,
                  isColdStart: _isColdStart,
                ),
              );
              if (pendingArtists != null) add(pendingArtists!);
            }
          case Failure():
            if (isPullToRefreshOnSameTab) {
              emit(
                HomeLoaded(
                  HomeFeed.clean(previousLoaded.sections),
                  activeMood: null,
                  isColdStart: _isColdStart,
                  refreshError: result.message,
                ),
              );
            } else if (personalBase != null && personalBase.isNotEmpty) {
              final eligible = HomeFeed.clean(personalBase);
              _cachedBaseSections = eligible;
              _lastTasteVersion = recommender.tasteVersion;
              emit(
                HomeLoaded(
                  eligible,
                  activeMood: null,
                  isColdStart: _isColdStart,
                ),
              );
              if (pendingArtists != null) add(pendingArtists!);
            } else if (state is HomeLoaded) {
              final visible = state as HomeLoaded;
              emit(HomeLoaded(visible.sections,
                  isColdStart: visible.isColdStart));
            } else {
              emit(HomeError(result.message));
            }
        }
      }
    } catch (e) {
      if (gen != _requestGeneration) return;
      if (isPullToRefreshOnSameTab) {
        emit(
          HomeLoaded(
            HomeFeed.clean(previousLoaded.sections),
            activeMood: previousLoaded.activeMood,
            isColdStart: previousLoaded.isColdStart,
            refreshError: 'Refresh failed. Check your connection.',
          ),
        );
      } else if (state is! HomeLoaded) {
        emit(HomeError(
            'Couldn’t load music. Check your connection and try again.',
            mood: event.mood));
      }
      if (state case HomeLoaded visible when visible.isRefreshing) {
        emit(HomeLoaded(visible.sections, isColdStart: visible.isColdStart));
      }
    }
  }

  Future<List<Map<String, dynamic>>> _fetchTopArtists(
    RecommenderService recommender,
    DatabaseService db,
    List<Map<String, String>> fallbackRecs,
  ) async {
    try {
      final List<String> topArtistNames =
          recommender.getTopArtistNames(limit: 6);
      if (topArtistNames.length < 4 && fallbackRecs.isNotEmpty) {
        for (final rec in fallbackRecs) {
          for (final name in RecommenderService.splitArtists(rec['artist'])) {
            if (!topArtistNames
                .any((a) => a.toLowerCase() == name.toLowerCase())) {
              topArtistNames.add(name);
            }
            if (topArtistNames.length >= 6) break;
          }
          if (topArtistNames.length >= 6) break;
        }
      }
      if (topArtistNames.isEmpty) return const [];

      final names = topArtistNames.take(6).toList();
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final cachedEntries = await Future.wait(
        names.map((n) => db.getCache('artist_card_${n.toLowerCase()}')),
      );

      final validArtists = <Map<String, dynamic>>[];
      final missingNames = <String>[];

      for (int i = 0; i < names.length; i++) {
        final cachedStr = cachedEntries[i];
        bool hit = false;
        if (cachedStr != null) {
          try {
            final decoded = jsonDecode(cachedStr) as Map<String, dynamic>;
            final ts = (decoded['timestamp'] as int?) ?? 0;
            if (nowMs - ts < 604800000 && decoded['data'] is Map) {
              validArtists
                  .add(Map<String, dynamic>.from(decoded['data'] as Map));
              hit = true;
            }
          } catch (_) {}
        }
        if (!hit) missingNames.add(names[i]);
      }

      if (missingNames.isNotEmpty) {
        final artistResults = await Future.wait(
          missingNames.map(
            (n) => PythonService.search(n, filterType: 'artists'),
          ),
        );
        for (int i = 0; i < missingNames.length; i++) {
          final res = artistResults[i];
          if (res is Success<List<Map<String, String>>> &&
              res.data.isNotEmpty) {
            final artistData = Map<String, dynamic>.from(res.data.first);
            artistData['type'] = 'artist';
            validArtists.add(artistData);
            unawaited(
              db.setCache(
                'artist_card_${missingNames[i].toLowerCase()}',
                jsonEncode({'timestamp': nowMs, 'data': artistData}),
              ),
            );
          }
        }
      }
      return validArtists;
    } catch (_) {
      return const [];
    }
  }

  Future<List<Map<String, dynamic>>?> _buildPersonalizedHomeSections({
    required List<Map<String, dynamic>> remoteSections,
    required int gen,
    List<String>? preselectedSeeds,
    Set<String> previousPicks = const {},
    bool rotate = false,
    void Function(List<Map<String, dynamic>>)? onPreview,
    void Function(_ArtistLookup, int)? deferArtists,
    bool skipRemoteMerge = false,
  }) async {
    final recommender = RecommenderService.instance;
    final db = DatabaseService.instance;
    final localMeta = await Future.wait<dynamic>([
      db.getPlayHistory(),
      if (preselectedSeeds == null)
        recommender.selectSmartSeeds(maxSeeds: 4, rotate: rotate),
    ]);
    if (gen != _requestGeneration) return null;

    final recentPlays = localMeta[0] as List<Map<String, String>>;
    final smartSeeds = preselectedSeeds ?? (localMeta[1] as List<String>);
    final seedIds = smartSeeds.isNotEmpty ? smartSeeds : ['default'];
    final latestArtist = recentPlays
        .where((t) => t['videoId'] == seedIds.first)
        .firstOrNull?['artist'];

    final listenFuture = recommender
        .getListenAgainTracks(limit: 16)
        .catchError((_) => <Map<String, String>>[]);
    final recsFuture = recommender
        .getRecommendations(
          seedIds,
          currentArtist: latestArtist,
          previousPicks: previousPicks,
          limit: 28,
          forHome: true,
        )
        .catchError((_) => <Map<String, String>>[]);
    final mixesFuture = recommender
        .getDailyMixShelves(maxMixes: 3, rotate: rotate)
        .catchError((_) => <Map<String, dynamic>>[]);
    final inspiredFuture = recommender
        .getInspiredByShelf(limit: 16, rotate: rotate)
        .catchError((_) => null);
    final forgottenFuture = recommender
        .getForgottenFavoritesTracks(limit: 12)
        .catchError((_) => <Map<String, String>>[]);
    final artistsFuture = recommender.getTopArtistNames(limit: 4).length >= 4
        ? _fetchTopArtists(recommender, db, const [])
        : recsFuture
            .then((tracks) => _fetchTopArtists(recommender, db, tracks));

    final listenAgain = await listenFuture;
    if (gen != _requestGeneration) return null;

    final feed = HomeFeed();
    feed.add({
      'title': 'Listen again',
      'layout': 'listen_again',
      'tracks': listenAgain,
    });
    if (feed.sections.isNotEmpty) onPreview?.call([...feed.sections]);

    final recs = await recsFuture;
    if (gen != _requestGeneration) return null;
    feed.add({
      'title': 'Quick picks',
      'layout': 'quick_picks',
      'tracks': recs,
    }, limit: 16);
    if (feed.sections.lastOrNull?['layout'] == 'quick_picks') {
      onPreview?.call([...feed.sections]);
    }

    final mixes = await mixesFuture;
    final inspired = await inspiredFuture;
    final forgotten = await forgottenFuture;
    if (gen != _requestGeneration) return null;
    feed.add({
      'title': 'Mixed for you',
      'layout': 'mix_carousel',
      'mixes': mixes,
      'tracks': const <Map<String, String>>[],
    });

    // Artist pages can finish after a playable feed has been delivered.
    final artists = deferArtists == null || feed.sections.isEmpty
        ? await artistsFuture
        : await artistsFuture.timeout(const Duration(milliseconds: 350),
            onTimeout: () {
            deferArtists(artistsFuture, feed.sections.length);
            return const <Map<String, dynamic>>[];
          });
    if (gen != _requestGeneration) return null;
    feed.add(_artistShelf(artists));
    if (inspired != null) {
      feed.add({...inspired, 'layout': 'carousel'}, minimum: 4, limit: 12);
    }
    feed.add({
      'title': 'Forgotten favorites',
      'layout': 'carousel',
      'tracks': forgotten,
    }, minimum: 4, limit: 12);

    if (!skipRemoteMerge) feed.addRemote(remoteSections);
    // Explicit feedback may have arrived during any of the lookups.
    return HomeFeed.clean(feed.sections);
  }
}
