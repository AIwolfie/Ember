import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:ember_flutter/services/database_service.dart';
import 'package:ember_flutter/services/recommender_service.dart';
import 'package:ember_flutter/services/python_service.dart';
import 'package:ember_flutter/utils/result.dart';

class AiRecommendationResponse {
  final List<Map<String, String>> songs;
  final List<Map<String, String>> discoverySongs;
  final String reason;
  final bool isFallback;

  AiRecommendationResponse({
    required this.songs,
    this.discoverySongs = const [],
    required this.reason,
    this.isFallback = false,
  });
}

class AiRecommendationService {
  static final Map<String, Future<AiRecommendationResponse>> _activeRequests =
      {};
  static const int _moodCacheTtlMs = 4 * 60 * 60 * 1000; // 4 hours

  /// Gets a personalized Mood Mix, falling back to local taste if offline.
  static Future<AiRecommendationResponse> getAiMix(
    String mood, {
    bool forceRefresh = false,
    Set<String> previousPicks = const {},
  }) async {
    final requestKey =
        '${mood}_${forceRefresh}_${RecommenderService.instance.feedbackChanges.value}';
    if (_activeRequests.containsKey(requestKey)) {
      return _activeRequests[requestKey]!;
    }

    final future = _getAiMixInternal(mood,
        forceRefresh: forceRefresh, previousPicks: previousPicks);
    _activeRequests[requestKey] = future;

    try {
      return await future;
    } finally {
      _activeRequests.remove(requestKey);
    }
  }

  static String _moodSearchHint(String mood) {
    switch (mood.toLowerCase()) {
      case 'energize':
        return 'upbeat hits';
      case 'workout':
        return 'workout high energy';
      case 'relax':
        return 'chill acoustic lofi';
      case 'commute':
        return 'feel good drive';
      case 'focus':
        return 'focus chill instrumental';
      case 'party':
        return 'dance party remix';
      default:
        return '$mood music';
    }
  }

  static Future<AiRecommendationResponse> _getAiMixInternal(
    String mood, {
    bool forceRefresh = false,
    Set<String> previousPicks = const {},
  }) async {
    try {
      final db = DatabaseService.instance;
      final recommender = RecommenderService.instance;

      // 1. Cache Layer (4h TTL, bypassed on forceRefresh)
      final cacheKey = 'local_mix_v2_$mood';
      if (!forceRefresh) {
        final cachedString = await db.getCache(cacheKey);
        if (cachedString != null) {
          try {
            final decoded = jsonDecode(cachedString);
            final timestamp = (decoded['timestamp'] as num?)?.toInt() ?? 0;
            if (DateTime.now().millisecondsSinceEpoch - timestamp <
                _moodCacheTtlMs) {
              final cachedSongs = (decoded['songs'] as List)
                  .map((e) => Map<String, String>.from(e as Map))
                  .toList();
              final cachedDiscovery = (decoded['discovery'] as List? ?? [])
                  .map((e) => Map<String, String>.from(e as Map))
                  .toList();
              await recommender.loadFeedback();
              return AiRecommendationResponse(
                songs: cachedSongs,
                discoverySongs: cachedDiscovery,
                reason: decoded['reason']?.toString() ??
                    'Tailored for your $mood vibe',
              );
            }
          } catch (_) {}
        }
      }

      await recommender.initializeAffinities();
      final topArtists = recommender.getTopArtistNames(limit: 3);
      final hint = _moodSearchHint(mood);

      // Keep every source tied to the requested mood. Affinities still
      // personalize ranking without mixing unrelated seed radio into it.
      final candidateFutures = <Future<Result<List<Map<String, String>>>>>[
        PythonService.moodMix(mood, limit: 24, forceRefresh: forceRefresh),
        PythonService.search('$mood $hint', filterType: 'songs'),
        ...topArtists.take(2).map(
              (artist) =>
                  PythonService.search('$artist $hint', filterType: 'songs'),
            ),
      ];

      final sourceLists =
          await RecommenderService.collectSources(candidateFutures);
      final rankedMain = recommender.rankAndFilterCandidates(
        sourceLists: sourceLists,
        previousPicks: previousPicks,
        limit: 26,
        forHome: true,
      );

      if (rankedMain.isNotEmpty) {
        final primarySongs = rankedMain.take(12).toList();
        final curatedDiscovery = rankedMain.skip(12).toList();
        final artistHighlight =
            RecommenderService.featuredArtists(primarySongs);

        final responseObj = AiRecommendationResponse(
          songs: primarySongs,
          discoverySongs: curatedDiscovery,
          reason: artistHighlight,
        );

        unawaited(
          db
              .setCache(
                cacheKey,
                jsonEncode({
                  'timestamp': DateTime.now().millisecondsSinceEpoch,
                  'songs': responseObj.songs,
                  'discovery': responseObj.discoverySongs,
                  'reason': responseObj.reason,
                }),
              )
              .catchError(
                  (Object e) => debugPrint('Mood cache write failed: $e')),
        );
        return responseObj;
      }
    } catch (e) {
      debugPrint("Personalized mood mix failed: $e");
    }

    return _getLocalFallback(mood);
  }

  static Future<AiRecommendationResponse> _getLocalFallback(String mood) async {
    final local =
        await RecommenderService.instance.getListenAgainTracks(limit: 12);
    return AiRecommendationResponse(
      songs: local,
      isFallback: true,
      reason: 'Showing your recent music while the $mood mix is unavailable.',
    );
  }
}
