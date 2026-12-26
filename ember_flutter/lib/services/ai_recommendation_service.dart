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

  AiRecommendationResponse({
    required this.songs,
    this.discoverySongs = const [],
    required this.reason,
  });
}

class AiRecommendationService {
  static final Map<String, Future<AiRecommendationResponse>> _activeRequests = {};
  static const int _moodCacheTtlMs = 4 * 60 * 60 * 1000; // 4 hours

  /// Gets a personalized Mood Mix, falling back to local taste if offline.
  static Future<AiRecommendationResponse> getAiMix(
    String mood, {
    bool forceRefresh = false,
  }) async {
    final requestKey = '${mood}_$forceRefresh';
    if (_activeRequests.containsKey(requestKey)) {
      return _activeRequests[requestKey]!;
    }

    final future = _getAiMixInternal(mood, forceRefresh: forceRefresh);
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
      final smartSeeds = await recommender.selectSmartSeeds(maxSeeds: 2);

      // 2. Parallel Candidate Generation: curated YTMusic mood playlists + taste queries + seed radio
      final candidateFutures = <Future<Result<List<Map<String, String>>>>>[
        PythonService.moodMix(mood, limit: 24, forceRefresh: forceRefresh),
        PythonService.search('$mood $hint', filterType: 'songs'),
        ...topArtists.take(2).map(
              (artist) =>
                  PythonService.search('$artist $hint', filterType: 'songs'),
            ),
      ];

      final tasteFuture = smartSeeds.isNotEmpty
          ? recommender.getRecommendations(
              smartSeeds,
              limit: 12,
              includeRelatedGraph: false,
              forHome: true,
            )
          : Future.value(const <Map<String, String>>[]);

      final sourceLists = await RecommenderService.collectSources([
        ...candidateFutures,
        tasteFuture.then<Result<List<Map<String, String>>>>((tracks) => Success(tracks)),
      ]);

      final rankedMain = recommender.rankAndFilterCandidates(
        sourceLists: sourceLists,
        limit: 20,
        forHome: true,
      );

      if (rankedMain.isNotEmpty) {
        final primarySongs = rankedMain.take(12).toList();
        final primaryIds =
            primarySongs.map((e) => e['videoId'] ?? '').toSet();

        // Separate discovery pool from curated mood playlists
        final curatedDiscovery = recommender.rankAndFilterCandidates(
          sourceLists: sourceLists.take(2).toList(),
          excludeIds: primaryIds,
          limit: 14,
          forHome: true,
        );

        final artistHighlight = topArtists.isNotEmpty
            ? 'Featuring ${topArtists.take(2).join(' & ')} vibes for $mood'
            : 'Curated $mood tracks picked for you';

        final responseObj = AiRecommendationResponse(
          songs: primarySongs,
          discoverySongs: curatedDiscovery,
          reason: artistHighlight,
        );

        unawaited(
          db.setCache(
            cacheKey,
            jsonEncode({
              'timestamp': DateTime.now().millisecondsSinceEpoch,
              'songs': responseObj.songs,
              'discovery': responseObj.discoverySongs,
              'reason': responseObj.reason,
            }),
          ),
        );
        return responseObj;
      }
    } catch (e) {
      debugPrint("Personalized mood mix failed: $e");
    }

    return _getLocalFallback(mood);
  }

  static Future<AiRecommendationResponse> _getLocalFallback(String mood) async {
    final seeds = await RecommenderService.instance.selectSmartSeeds(maxSeeds: 3);
    final localRecs = await RecommenderService.instance.getRecommendations(
      seeds.isNotEmpty ? seeds : ['default'],
      forHome: true,
    );
    return AiRecommendationResponse(
      songs: localRecs.take(12).toList(),
      reason: "Offline $mood picks from your library",
    );
  }
}
