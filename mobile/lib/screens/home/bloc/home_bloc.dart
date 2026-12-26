import 'dart:async';
import 'dart:convert';

import 'package:flutter_bloc/flutter_bloc.dart';

import 'package:ember_flutter/services/python_service.dart';
import 'package:ember_flutter/services/database_service.dart';
import 'package:ember_flutter/services/recommender_service.dart';
import 'package:ember_flutter/services/ai_recommendation_service.dart';
import 'package:ember_flutter/utils/result.dart';
import 'package:ember_flutter/screens/home/bloc/home_event.dart';
import 'package:ember_flutter/screens/home/bloc/home_state.dart';

class HomeBloc extends Bloc<HomeEvent, HomeState> {
  static const String _builtHomeCacheKey = 'cache_built_home_v2';
  static const int _builtHomeFreshTtlMs = 45 * 60 * 1000; // 45 minutes

  List<Map<String, dynamic>>? _cachedBaseSections;
  List<Map<String, dynamic>>? _cachedRemoteSections;
  bool _isColdStart = false;
  int _requestGeneration = 0;
  int _lastTasteVersion = -1;
  bool _isSoftRefreshing = false;

  HomeBloc() : super(HomeLoading()) {
    on<HomeLoadRequested>(_onLoadRequested);
    on<HomeSoftRefreshRequested>(_onSoftRefreshRequested);
  }

  Future<void> _onSoftRefreshRequested(
    HomeSoftRefreshRequested event,
    Emitter<HomeState> emit,
  ) async {
    if (_isSoftRefreshing) return;
    final current = state;
    if (current is! HomeLoaded || current.activeMood != null || current.isRefreshing) return;
    final recommender = RecommenderService.instance;
    if (recommender.tasteVersion == _lastTasteVersion) return;

    _isSoftRefreshing = true;
    final gen = _requestGeneration;
    try {
      final baseRemote = _cachedRemoteSections ??
          (await PythonService.getHome()).data ?? const <Map<String, dynamic>>[];
      if (gen != _requestGeneration) return;
      final built = await _buildPersonalizedHomeSections(
        remoteSections: baseRemote,
        gen: gen,
      );
      if (gen != _requestGeneration || built == null) return;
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
      DatabaseService.instance.setCache(
        _builtHomeCacheKey,
        jsonEncode({
          'timestamp': DateTime.now().millisecondsSinceEpoch,
          'isColdStart': _isColdStart,
          'sections': sections,
        }),
      ),
    );
  }

  Future<({List<Map<String, dynamic>> sections, bool isColdStart, bool isStale})?>
      _readBuiltHomeCache() async {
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
      final sections = rawSections
          .whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .toList();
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
    final gen = ++_requestGeneration;
    final previousState = state;
    final previousLoaded = previousState is HomeLoaded ? previousState : null;

    // Keep currently rendered content visible while pull-to-refresh runs.
    final isPullToRefreshOnSameTab = event.forceRefresh &&
        previousLoaded != null &&
        previousLoaded.activeMood == event.mood;

    if (!isPullToRefreshOnSameTab) {
      if (event.mood != null) {
        emit(HomeAILoading(event.mood!));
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
            if (event.completer != null && !event.completer!.isCompleted) {
              event.completer!.complete();
            }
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
      if (event.forceRefresh) {
        PythonService.clearFeedCaches();
      }
      if (event.forceRefresh || _lastTasteVersion < 0) {
        await recommender.initializeAffinities();
      }

      if (event.mood != null) {
        final mood = event.mood!;
        final aiResult = await AiRecommendationService.getAiMix(
          mood,
          forceRefresh: event.forceRefresh,
        );
        if (gen != _requestGeneration) return;
        final sections = <Map<String, dynamic>>[];

        if (aiResult.songs.isNotEmpty) {
          sections.add({
            'title': 'Your $mood Mix',
            'eyebrow': 'PERSONALIZED FOR YOU',
            'subtitle': aiResult.reason,
            'layout': 'mood_hero',
            'mood': mood,
            'tracks': aiResult.songs.take(16).toList(),
          });
        }

        if (aiResult.discoverySongs.length >= 4) {
          sections.add({
            'title': 'More $mood picks',
            'eyebrow': 'EXPLORE THE VIBE',
            'layout': 'quick_picks',
            'tracks': aiResult.discoverySongs.take(16).toList(),
          });
        } else if (aiResult.discoverySongs.isEmpty) {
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
              sections.add({
                'title': 'Top $mood Hits',
                'eyebrow': 'TRENDING IN $mood',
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
                previousLoaded.sections,
                activeMood: previousLoaded.activeMood,
                isColdStart: previousLoaded.isColdStart,
                refreshError: 'Could not refresh $mood mix.',
              ),
            );
          } else {
            emit(const HomeError('No tracks found for this mood.'));
          }
          return;
        }

        emit(HomeLoaded(sections, activeMood: mood));
      } else {
        if (!event.forceRefresh &&
            _cachedBaseSections != null &&
            state is HomeLoaded &&
            (state as HomeLoaded).activeMood != null &&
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
        if (event.forceRefresh) {
          _cachedBaseSections = null;
          _cachedRemoteSections = null;
        }

        final metaResults = await Future.wait<dynamic>([
          recommender.selectSmartSeeds(maxSeeds: 4),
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
          if (!allowPreview || shelves.isEmpty || gen != _requestGeneration || emit.isDone) {
            return;
          }
          emit(HomeLoaded(shelves, isColdStart: _isColdStart, isRefreshing: true));
        }

        final waveResults = await Future.wait<dynamic>([
          PythonService.getHome(
            forceRefresh: event.forceRefresh,
            recentIds: smartSeeds,
          ).then((result) {
            if (state is! HomeLoaded && result.data != null) {
              preview(_mergeRemoteIntoPersonalized(
                personalized: [], remoteSections: result.data!,
              ));
            }
            return result;
          }),
          _buildPersonalizedHomeSections(
            remoteSections: const [],
            gen: gen,
            preselectedSeeds: smartSeeds,
            onPreview: preview,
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

            final sections = _mergeRemoteIntoPersonalized(
              personalized: List<Map<String, dynamic>>.from(personalBase ?? []),
              remoteSections: remoteSections,
            );

            if (sections.isEmpty) {
              if (isPullToRefreshOnSameTab) {
                emit(
                  HomeLoaded(
                    previousLoaded.sections,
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
            }
          case Failure():
            if (isPullToRefreshOnSameTab) {
              emit(
                HomeLoaded(
                  previousLoaded.sections,
                  activeMood: null,
                  isColdStart: _isColdStart,
                  refreshError: result.message,
                ),
              );
            } else if (personalBase != null && personalBase.isNotEmpty) {
              _cachedBaseSections = personalBase;
              _lastTasteVersion = recommender.tasteVersion;
              emit(
                HomeLoaded(
                  personalBase,
                  activeMood: null,
                  isColdStart: _isColdStart,
                ),
              );
            } else if (state is HomeLoaded) {
              final visible = state as HomeLoaded;
              emit(HomeLoaded(visible.sections, isColdStart: visible.isColdStart));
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
            previousLoaded.sections,
            activeMood: previousLoaded.activeMood,
            isColdStart: previousLoaded.isColdStart,
            refreshError: 'Refresh failed. Check your connection.',
          ),
        );
      } else if (state is! HomeLoaded) {
        emit(HomeError(e.toString()));
      }
    } finally {
      if (event.completer != null && !event.completer!.isCompleted) {
        event.completer!.complete();
      }
    }
  }

  Future<List<Map<String, dynamic>>> _fetchTopArtists(
    RecommenderService recommender,
    DatabaseService db,
    List<Map<String, String>> fallbackRecs,
  ) async {
    try {
      final List<String> topArtistNames = recommender.getTopArtistNames(limit: 6);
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
    void Function(List<Map<String, dynamic>>)? onPreview,
    bool skipRemoteMerge = false,
  }) async {
    final recommender = RecommenderService.instance;
    final db = DatabaseService.instance;
    final localMeta = await Future.wait<dynamic>([
      db.getPlayHistory(),
      if (preselectedSeeds == null) recommender.selectSmartSeeds(maxSeeds: 4),
    ]);
    if (gen != _requestGeneration) return null;

    final recentPlays = localMeta[0] as List<Map<String, String>>;
    final smartSeeds =
        preselectedSeeds ?? (localMeta[1] as List<String>);
    final seedIds = smartSeeds.isNotEmpty ? smartSeeds : ['default'];
    final String? latestArtist =
        recentPlays.isNotEmpty ? recentPlays.first['artist'] : null;

    final listenFuture = recommender.getListenAgainTracks(limit: 16)
        .catchError((_) => <Map<String, String>>[]);
    final recsFuture = recommender.getRecommendations(
      seedIds,
      currentArtist: latestArtist,
      limit: 28,
      forHome: true,
    ).catchError((_) => <Map<String, String>>[]);
    final mixesFuture = recommender.getDailyMixShelves(maxMixes: 3)
        .catchError((_) => <Map<String, dynamic>>[]);
    final inspiredFuture = recommender.getInspiredByShelf(limit: 16).catchError((_) => null);
    final forgottenFuture = recommender.getForgottenFavoritesTracks(limit: 12)
        .catchError((_) => <Map<String, String>>[]);
    final artistsFuture = recommender.getTopArtistNames(limit: 4).length >= 4
        ? _fetchTopArtists(recommender, db, const [])
        : recsFuture.then((tracks) => _fetchTopArtists(recommender, db, tracks));

    final listenAgain = await listenFuture;
    if (gen != _requestGeneration) return null;

    final Set<String> shownIds = {};
    final List<Map<String, dynamic>> personalized = [];

    // 1. Listen Again
    if (listenAgain.isNotEmpty) {
      for (final t in listenAgain) {
        final id = t['videoId'] ?? '';
        if (id.isNotEmpty) shownIds.add(id);
      }
      personalized.add({
        'title': 'Listen again',
        'eyebrow': 'YOUR FAVORITES & REPLAYS',
        'layout': 'listen_again',
        'tracks': listenAgain,
      });
    }

    if (personalized.isNotEmpty) onPreview?.call([...personalized]);
    final recs = await recsFuture;
    if (gen != _requestGeneration) return null;
    // 2. Quick Picks
    if (recs.isNotEmpty) {
      final quickPicks = recs
          .where((t) => !shownIds.contains(t['videoId'] ?? ''))
          .take(16)
          .toList();
      if (quickPicks.isNotEmpty) {
        for (final t in quickPicks) {
          final id = t['videoId'] ?? '';
          if (id.isNotEmpty) shownIds.add(id);
        }
        personalized.add({
          'title': 'Quick picks',
          'eyebrow': 'START RADIO FROM A SONG',
          'layout': 'quick_picks',
          'tracks': quickPicks,
        });
      }
    }

    if (personalized.length > (listenAgain.isEmpty ? 0 : 1)) {
      onPreview?.call([...personalized]);
    }

    final rawMixShelves = await mixesFuture;
    final inspired = await inspiredFuture;
    final rawForgotten = await forgottenFuture;
    final validArtists = await artistsFuture;
    if (gen != _requestGeneration) return null;

    // 3. Mixed for You (deduplicated against shownIds)
    if (rawMixShelves.isNotEmpty) {
      final dedupedMixes = <Map<String, dynamic>>[];
      for (final mix in rawMixShelves) {
        final rawTracks = (mix['tracks'] as List<Map<String, String>>?) ?? [];
        final tracks = rawTracks
            .where((t) => !shownIds.contains(t['videoId'] ?? ''))
            .take(12)
            .toList();
        if (tracks.length < 4) continue;
        for (final t in tracks) {
          final id = t['videoId'] ?? '';
          if (id.isNotEmpty) shownIds.add(id);
        }
        dedupedMixes.add({
          ...mix,
          'tracks': tracks,
        });
      }
      if (dedupedMixes.isNotEmpty) {
        personalized.add({
          'title': 'Mixed for you',
          'eyebrow': 'TAILORED PLAYLISTS',
          'layout': 'mix_carousel',
          'mixes': dedupedMixes,
          'tracks': const <Map<String, String>>[],
        });
      }
    }

    // 4. Your Favorite Artists
    if (validArtists.isNotEmpty) {
      personalized.add({
        'title': 'Your favorite artists',
        'eyebrow': 'BASED ON YOUR LISTENS',
        'layout': 'artists',
        'type': 'artists',
        'tracks': validArtists,
      });
    }

    // 5. Inspired by <Recent Enjoyed Artist>
    if (inspired != null) {
      final rawTracks = (inspired['tracks'] as List<Map<String, String>>?) ?? [];
      final tracks = rawTracks
          .where((t) => !shownIds.contains(t['videoId'] ?? ''))
          .take(12)
          .toList();
      if (tracks.length >= 4) {
        for (final t in tracks) {
          final id = t['videoId'] ?? '';
          if (id.isNotEmpty) shownIds.add(id);
        }
        personalized.add({
          'title': inspired['title'],
          'eyebrow': inspired['subtitle'],
          'layout': 'carousel',
          'tracks': tracks,
        });
      }
    }

    // 6. Forgotten Favorites
    final forgotten = rawForgotten
        .where((t) => !shownIds.contains(t['videoId'] ?? ''))
        .take(12)
        .toList();
    if (forgotten.length >= 4) {
      for (final t in forgotten) {
        final id = t['videoId'] ?? '';
        if (id.isNotEmpty) shownIds.add(id);
      }
      personalized.add({
        'title': 'Forgotten favorites',
        'eyebrow': 'REDISCOVER YOUR LIBRARY',
        'layout': 'carousel',
        'tracks': forgotten,
      });
    }

    if (skipRemoteMerge) {
      return personalized;
    }

    return _mergeRemoteIntoPersonalized(
      personalized: personalized,
      remoteSections: remoteSections,
      prePopulatedShownIds: shownIds,
    );
  }

  List<Map<String, dynamic>> _mergeRemoteIntoPersonalized({
    required List<Map<String, dynamic>> personalized,
    required List<Map<String, dynamic>> remoteSections,
    Set<String>? prePopulatedShownIds,
  }) {
    final recommender = RecommenderService.instance;
    final suppressed = recommender.suppressedIds;
    final shownIds = prePopulatedShownIds ?? <String>{};
    if (prePopulatedShownIds == null) {
      for (final sec in personalized) {
        final tracks = sec['tracks'] as List<dynamic>? ?? const [];
        for (final t in tracks) {
          if (t is Map) {
            final id = t['videoId']?.toString() ?? '';
            if (id.isNotEmpty) shownIds.add(id);
          }
        }
        final mixes = sec['mixes'] as List<dynamic>? ?? const [];
        for (final m in mixes) {
          if (m is Map) {
            final mTracks = m['tracks'] as List<dynamic>? ?? const [];
            for (final t in mTracks) {
              if (t is Map) {
                final id = t['videoId']?.toString() ?? '';
                if (id.isNotEmpty) shownIds.add(id);
              }
            }
          }
        }
      }
    }

    for (final rawSec in remoteSections) {
      final title = (rawSec['title']?.toString() ?? '').trim();
      final lowerTitle = title.toLowerCase();
      if (title.isEmpty ||
          (lowerTitle.contains('quick picks') &&
              personalized.any((s) => s['layout'] == 'quick_picks')) ||
          lowerTitle.contains('listen again') ||
          lowerTitle.contains('inspired by your recent')) {
        continue;
      }

      final rawTracks = (rawSec['tracks'] as List<dynamic>?) ?? const [];
      final cleanedTracks = <Map<String, String>>[];
      final sectionIds = <String>{};
      for (final item in rawTracks) {
        if (item is! Map) continue;
        final mapped = item.map(
          (k, v) => MapEntry(k.toString(), v?.toString() ?? ''),
        );
        final vId = mapped['videoId'] ?? '';
        if (vId.isEmpty || suppressed.contains(vId)) continue;
        if (recommender.isArtistMuted(mapped['artist'] ?? '')) continue;
        final itemType = mapped['type'] ?? 'song';
        if ((itemType == 'song' || itemType == 'video') &&
            (shownIds.contains(vId) || !sectionIds.add(vId))) {
          continue;
        }
        cleanedTracks.add(mapped);
      }

      if (cleanedTracks.length >= 3 || (personalized.isEmpty && cleanedTracks.isNotEmpty)) {
        shownIds.addAll(cleanedTracks.map((t) => t['videoId']!));
        personalized.add({
          'title': title,
          'layout': 'carousel',
          'tracks': cleanedTracks,
        });
      }
    }

    return personalized;
  }
}
