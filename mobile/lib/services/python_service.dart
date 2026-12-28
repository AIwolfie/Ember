import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'package:ember_flutter/services/database_service.dart';
import 'package:ember_flutter/utils/result.dart';
import 'package:ember_flutter/utils/search_algorithm.dart';

class _MemCacheEntry<T> {
  final T value;
  final int expiresAtMs;
  const _MemCacheEntry(this.value, this.expiresAtMs);

  bool get isValid => DateTime.now().millisecondsSinceEpoch < expiresAtMs;
}

class PermanentStreamFailure implements Exception {
  const PermanentStreamFailure();
}

class _StreamRequest {
  _StreamRequest(this.preload);
  bool preload;
  late final Future<Result<Map<String, String?>>> result;
}

class PythonService {
  static const MethodChannel _channel = MethodChannel(
    'com.example.ember/python',
  );
  static const String _homeCacheKey = 'cache_home_data';
  static const int _streamCacheTtlMs = 2700000; // 45 minutes
  static const int _homeCacheTtlMs = 3 * 60 * 60 * 1000; // 3 hours
  static const int _searchCacheTtlMs = 5 * 60 * 1000; // 5 minutes
  static const int _recCacheTtlMs = 15 * 60 * 1000; // 15 minutes
  static const int _detailCacheTtlMs = 20 * 60 * 1000; // 20 minutes

  // In-memory hot caches (0ms lookups, LRU-bounded)
  static final Map<String, _MemCacheEntry<Map<String, String?>>>
      _streamMemCache = {};
  static final Map<String, _MemCacheEntry<List<Map<String, String>>>>
      _searchMemCache = {};
  static final Map<String, _MemCacheEntry<List<Map<String, String>>>>
      _similarMemCache = {};
  static final Map<String, _MemCacheEntry<List<Map<String, String>>>>
      _relatedMemCache = {};
  static final Map<String, _MemCacheEntry<List<Map<String, String>>>>
      _moodMixMemCache = {};
  static final Map<String, _MemCacheEntry<Map<String, dynamic>>>
      _artistMemCache = {};
  static final Map<String, _MemCacheEntry<Map<String, dynamic>>>
      _playlistMemCache = {};

  // In-flight request deduplication maps
  static final _inflightStreams = <String, _StreamRequest>{};
  // Match Android's two background workers. Keep the backlog here so a
  // tapped song can move to a foreground worker before native dispatch.
  static int _runningPreloads = 0;
  static final _waitingPreloads = <String, Completer<bool>>{};
  static final Map<String, Future<Result<List<Map<String, String>>>>>
      _inflightSearches = {};
  static final Map<String, Future<Result<List<Map<String, String>>>>>
      _inflightSimilar = {};
  static final Map<String, Future<Result<List<Map<String, String>>>>>
      _inflightRelated = {};
  static final Map<String, Future<Result<List<Map<String, String>>>>>
      _inflightMoodMix = {};
  static Future<Result<List<Map<String, dynamic>>>>? _inflightHome;

  static void _putBounded<V>(
    Map<String, _MemCacheEntry<V>> map,
    String key,
    V value,
    int ttlMs, {
    int maxEntries = 60,
  }) {
    if (map.length >= maxEntries && !map.containsKey(key)) {
      map.remove(map.keys.first);
    }
    map[key] = _MemCacheEntry(
      value,
      DateTime.now().millisecondsSinceEpoch + ttlMs,
    );
  }

  static List<Map<String, String>> _decodeSongList(dynamic raw) {
    final List<dynamic> decoded;
    if (raw is String) {
      if (raw.isEmpty || raw == '[]') return const [];
      decoded = jsonDecode(raw) as List<dynamic>;
    } else if (raw is List) {
      decoded = raw;
    } else {
      return const [];
    }
    return decoded.map((e) {
      final map = e as Map<dynamic, dynamic>;
      return map.map(
        (key, value) => MapEntry(key.toString(), value?.toString() ?? ''),
      );
    }).toList();
  }

  static final _spaces = RegExp(r'\s+');

  static String searchKey(String query, String? filterType) =>
      '${(filterType ?? 'all').toLowerCase()}::${query.trim().replaceAll(_spaces, ' ').toLowerCase()}';

  /// Reuse already fetched catalogue metadata for instant prefix and
  /// filter previews. The full query still runs for authoritative results.
  static _MemCacheEntry<SearchIndex>? _previewIndex;
  static SearchIndex get recentSearchIndex {
    final cached = _previewIndex;
    if (cached != null && cached.isValid) return cached.value;
    final entries = _searchMemCache.values.where((e) => e.isValid).toList();
    final index = SearchIndex(entries.reversed.expand((e) => e.value).take(240));
    if (entries.isNotEmpty) {
      _previewIndex = _MemCacheEntry(index, entries.first.expiresAtMs);
    }
    return index;
  }

  /// Synchronous cache lookup so SearchScreen can switch filters/repeat queries
  /// without flashing a loading skeleton.
  static List<Map<String, String>>? getCachedSearch(
    String query, {
    String? filterType,
  }) {
    final key = searchKey(query, filterType);
    final entry = _searchMemCache[key];
    if (entry != null && entry.isValid) {
      return entry.value;
    }
    return null;
  }

  static Future<Result<List<Map<String, String>>>> search(
    String query, {
    String? filterType,
    bool interactive = false,
  }) async {
    final cleanQuery = query.trim().replaceAll(_spaces, ' ');
    if (cleanQuery.isEmpty) return const Success([]);

    final key = searchKey(cleanQuery, filterType);
    final cached = _searchMemCache[key];
    if (cached != null && cached.isValid) {
      return Success(cached.value);
    }

    final inflight = _inflightSearches[key];
    if (inflight != null) return inflight;

    final Future<Result<List<Map<String, String>>>> future = (() async {
      try {
        final dynamic result = await _channel.invokeMethod('search', {
          'query': cleanQuery,
          'filter': filterType,
          'interactive': interactive,
        }).timeout(const Duration(seconds: 8));
        final data = _decodeSongList(result);
        if (data.isNotEmpty) {
          _previewIndex = null;
          _searchMemCache.remove(key);
          _putBounded(_searchMemCache, key, data, _searchCacheTtlMs);
        }
        return Success<List<Map<String, String>>>(data);
      } catch (e) {
        debugPrint("Error in search: $e");
        return Failure<List<Map<String, String>>>(
          "Failed to search. Check internet or try again later.",
          e,
        );
      } finally {
        _inflightSearches.remove(key);
      }
    })();

    _inflightSearches[key] = future;
    return future;
  }

  static Future<Result<List<Map<String, String>>>> similar(
    String seedId, {
    bool forceRefresh = false,
  }) async {
    final cleanId = seedId.trim();
    if (cleanId.isEmpty) return const Success([]);

    if (!forceRefresh) {
      final cached = _similarMemCache[cleanId];
      if (cached != null && cached.isValid) {
        return Success(cached.value);
      }
    }

    final inflight = _inflightSimilar[cleanId];
    if (inflight != null) return inflight;

    final Future<Result<List<Map<String, String>>>> future = (() async {
      try {
        final dynamic result = await _channel.invokeMethod('similar', {
          'seedId': cleanId,
        }).timeout(const Duration(seconds: 10));
        final data = _decodeSongList(result);
        if (data.isNotEmpty) {
          _putBounded(_similarMemCache, cleanId, data, _recCacheTtlMs);
        }
        return Success<List<Map<String, String>>>(data);
      } catch (e) {
        debugPrint("Error in similar: $e");
        return Failure<List<Map<String, String>>>(
          "Failed to find similar tracks.",
          e,
        );
      } finally {
        _inflightSimilar.remove(cleanId);
      }
    })();

    _inflightSimilar[cleanId] = future;
    return future;
  }

  static Future<Result<List<Map<String, String>>>> topArtists() async {
    try {
      final dynamic result = await _channel.invokeMethod('top_artists');
      return Success(_decodeSongList(result));
    } catch (e) {
      debugPrint("Error in topArtists: $e");
      return Failure("Failed to find top artists.", e);
    }
  }

  static Future<void> invalidateStreamUrl(String videoId) async {
    _streamMemCache.remove(videoId);
    _inflightStreams.remove(videoId);
    _waitingPreloads.remove(videoId)?.complete(false);
    try {
      await DatabaseService.instance.deleteCache('stream_url_$videoId');
    } catch (e) {
      debugPrint('Stream cache delete failed: $e');
    }
  }

  /// Drop only work that hasn't reached an Android worker. Already running
  /// lookups can still warm the URL cache for a later tap.
  static void discardQueuedPreloads({String? keep}) {
    for (final id in _waitingPreloads.keys.toList()) {
      if (id == keep) continue;
      _inflightStreams.remove(id);
      _waitingPreloads.remove(id)!.complete(false);
    }
  }

  static Future<void> setPlaybackWakeLock(bool enabled) async {
    try {
      await _channel.invokeMethod('set_playback_wakelock', {
        'enabled': enabled,
      });
    } catch (_) {}
  }

  static Map<String, String?>? getCachedStreamUrlSync(String videoId) {
    final entry = _streamMemCache[videoId];
    if (entry != null && entry.isValid) {
      return entry.value;
    }
    return null;
  }

  // A disk hit retains its original lifetime. Leave headroom for buffering
  // when the provider supplies an earlier expiry in Unix seconds.
  @visibleForTesting
  static int remainingStreamTtl(String? url, int timestamp, int now) {
    if (url == null || url.isEmpty || timestamp <= 0 || timestamp > now) return 0;
    final uri = Uri.tryParse(url);
    if (uri == null || !uri.hasScheme) return 0;
    final expiry = int.tryParse(uri.queryParameters['expire'] ?? '');
    final ttl = timestamp + _streamCacheTtlMs - now;
    if (ttl <= 0) return 0;
    return expiry == null ? ttl : (expiry * 1000 - now - 30000).clamp(0, ttl);
  }

  static Future<Result<Map<String, String?>>> getStreamUrl(
    String videoId, {
    bool forceRefresh = false,
    bool preload = false,
  }) async {
    if (videoId.isEmpty) {
      return const Failure("Empty videoId");
    }

    if (!forceRefresh) {
      final mem = _streamMemCache[videoId];
      if (mem != null && mem.isValid) {
        return Success(mem.value);
      }
    } else {
      _streamMemCache.remove(videoId);
    }

    final inflight = _inflightStreams[videoId];
    if (inflight != null) {
      if (!preload || forceRefresh) {
        inflight.preload = false;
        _waitingPreloads.remove(videoId)?.complete(false);
      }
      if (!forceRefresh) return inflight.result;
    }

    // Only the latest request may populate or remove an entry. A refresh
    // can overtake a disk read or a speculative queue load for the same ID.
    final request = _StreamRequest(preload);
    _inflightStreams[videoId] = request;
    bool current() => identical(_inflightStreams[videoId], request);
    request.result = (() async {
      final db = DatabaseService.instance;
      final cacheKey = 'stream_url_$videoId';
      var ownsPreloadSlot = false;
      try {
        if (!forceRefresh) {
          try {
            final raw = await db.getCache(cacheKey);
            if (raw != null && current()) {
              final decoded = jsonDecode(raw);
              final data = Map<String, String?>.from(decoded['data'] as Map);
              final ttl = remainingStreamTtl(data['url'], decoded['timestamp'] as int,
                  DateTime.now().millisecondsSinceEpoch);
              if (ttl > 0) {
                _putBounded(_streamMemCache, videoId, data, ttl, maxEntries: 120);
                return Success<Map<String, String?>>(data);
              }
            }
          } catch (e) {
            debugPrint('Stream cache read failed: $e');
          }
          if (!current()) return const Failure<Map<String, String?>>('Stream request replaced.');
        }

        if (request.preload) {
          if (_runningPreloads < 2) {
            _runningPreloads++;
            ownsPreloadSlot = true;
          } else {
            final turn = _waitingPreloads[videoId] = Completer<bool>();
            ownsPreloadSlot = await turn.future;
            if (!current()) return const Failure<Map<String, String?>>('Stream request replaced.');
          }
        }
        final Map<dynamic, dynamic> result = await _channel.invokeMethod(
          'get_stream_url',
          {'videoId': videoId, 'forceRefresh': forceRefresh, 'preload': ownsPreloadSlot},
        ).timeout(const Duration(seconds: 12));
        final data = result.map(
          (key, value) => MapEntry(key.toString(), value?.toString()),
        );
        if ((data['error'] ?? '').isNotEmpty || (data['url'] ?? '').isEmpty) {
          return Failure<Map<String, String?>>(
            data['error'] ?? 'No audio available.',
            data['permanent'] == 'true' ? const PermanentStreamFailure() : null,
          );
        }
        final now = DateTime.now().millisecondsSinceEpoch;
        final ttl = remainingStreamTtl(data['url'], now, now);
        if (current() && ttl > 0) {
          _putBounded(_streamMemCache, videoId, data, ttl, maxEntries: 120);
          unawaited(db.setCache(cacheKey, jsonEncode({
            'timestamp': now,
            'data': data,
          })).catchError((Object e) {
            debugPrint('Stream cache write failed: $e');
          }));
        }
        return Success<Map<String, String?>>(data);
      } catch (e) {
        return Failure<Map<String, String?>>("Failed to resolve audio.", e);
      } finally {
        if (current()) _inflightStreams.remove(videoId);
        if (ownsPreloadSlot) {
          if (_waitingPreloads.isEmpty) {
            _runningPreloads--;
          } else {
            // Transfer the slot directly so another arrival cannot take it.
            _waitingPreloads.remove(_waitingPreloads.keys.first)!.complete(true);
          }
        }
      }
    })();

    return request.result;
  }

  static List<Map<String, dynamic>>? _decodeHomePayload(
    String raw, {
    required bool enforceTtl,
  }) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic> && decoded['data'] is List) {
        final ts = (decoded['timestamp'] as num?)?.toInt() ?? 0;
        if (enforceTtl &&
            (ts <= 0 ||
                DateTime.now().millisecondsSinceEpoch - ts > _homeCacheTtlMs)) {
          return null;
        }
        return (decoded['data'] as List)
            .whereType<Map>()
            .map((e) => Map<String, dynamic>.from(e))
            .toList();
      }
      if (!enforceTtl && decoded is List) {
        return decoded
            .whereType<Map>()
            .map((e) => Map<String, dynamic>.from(e))
            .toList();
      }
    } catch (e) {
      debugPrint("Error decoding cached home: $e");
    }
    return null;
  }

  static Future<Result<List<Map<String, dynamic>>>> getHome({
    bool forceRefresh = false,
  }) async {
    final db = DatabaseService.instance;
    final pending = _inflightHome;
    if (pending != null) return pending;
    if (!forceRefresh) {
      try {
        final cachedString = await db.getCache(_homeCacheKey);
        if (cachedString != null) {
          final cached = _decodeHomePayload(cachedString, enforceTtl: true);
          if (cached != null && cached.isNotEmpty) return Success(cached);
        }
      } catch (e) {
        debugPrint('Home cache read failed: $e');
      }
      // Another load can start while the disk read yields.
      if (_inflightHome != null) return _inflightHome!;
    }

    final Future<Result<List<Map<String, dynamic>>>> future = (() async {
      try {
        final String result = await _channel.invokeMethod('get_home')
            .timeout(const Duration(seconds: 8));
        final List<dynamic> decoded = jsonDecode(result);
        final data = decoded
            .whereType<Map>()
            .map((e) => Map<String, dynamic>.from(e))
            .toList();
        if (data.isEmpty) throw const FormatException('Empty home response');
        unawaited(
          db.setCache(
            _homeCacheKey,
            jsonEncode({
              'timestamp': DateTime.now().millisecondsSinceEpoch,
              'data': data,
            }),
          ).catchError((Object e) => debugPrint('Home cache write failed: $e')),
        );
        return Success<List<Map<String, dynamic>>>(data);
      } catch (e) {
        debugPrint("Error in getHome: $e");
        final cachedString = await db.getCache(_homeCacheKey).catchError((Object _) => null);
        if (cachedString != null) {
          final cached = _decodeHomePayload(cachedString, enforceTtl: false);
          if (cached != null && cached.isNotEmpty) {
            return Success<List<Map<String, dynamic>>>(cached);
          }
          return Failure<List<Map<String, dynamic>>>(
              "Failed to load home feed and cache is corrupted.", e);
        }
        return Failure<List<Map<String, dynamic>>>(
          "Failed to load home feed. Please check your internet connection.",
          e,
        );
      } finally {
        _inflightHome = null;
      }
    })();

    _inflightHome = future;
    return future;
  }

  static Future<Result<String>> lyrics(
    String videoId, {
    String title = "",
    String artist = "",
    String duration = "",
  }) async {
    try {
      final res = await _channel.invokeMethod('lyrics', {
        'videoId': videoId,
        'title': title,
        'artist': artist,
        'duration': duration,
      });
      if (res == null || res.toString().trim().isEmpty) {
        return const Failure("No lyrics found.");
      }
      return Success(res.toString());
    } catch (e) {
      debugPrint("Error in lyrics: $e");
      return Failure("Failed to fetch lyrics.", e);
    }
  }

  static Future<Result<Map<String, dynamic>>> getArtistDetails(
    String browseId,
  ) async {
    final cached = _artistMemCache[browseId];
    if (cached != null && cached.isValid) {
      return Success(cached.value);
    }
    try {
      final String result = await _channel.invokeMethod('get_artist_details', {
        'browse_id': browseId,
      });
      final decoded = jsonDecode(result) as Map<String, dynamic>;
      if (decoded.isNotEmpty) {
        _putBounded(
          _artistMemCache,
          browseId,
          decoded,
          _detailCacheTtlMs,
          maxEntries: 30,
        );
      }
      return Success(decoded);
    } catch (e) {
      debugPrint("Error in getArtistDetails: $e");
      return Failure("Failed to load artist details.");
    }
  }

  static Future<Result<Map<String, dynamic>>> importPlaylist(
    String identifier,
  ) async {
    final cached = _playlistMemCache[identifier];
    if (cached != null && cached.isValid) {
      return Success(cached.value);
    }
    try {
      final String result = await _channel.invokeMethod('import_playlist', {
        'identifier': identifier,
      }).timeout(const Duration(seconds: 25));
      final decoded = jsonDecode(result) as Map<String, dynamic>;
      if ((decoded['tracks'] as List?)?.isNotEmpty ?? false) {
        _putBounded(
          _playlistMemCache,
          identifier,
          decoded,
          _detailCacheTtlMs,
          maxEntries: 30,
        );
      }
      return Success(decoded);
    } catch (e) {
      debugPrint("Error in importPlaylist: $e");
      return Failure("Failed to import playlist.");
    }
  }

  static Future<Result<Map<String, Map<String, double>>>> buildAffinityGraph(
    String historyJson,
  ) async {
    try {
      final String result =
          await _channel.invokeMethod('build_affinity_graph', {
        'history_json': historyJson,
      });
      final decoded = jsonDecode(result) as Map<String, dynamic>;
      final Map<String, Map<String, double>> graph = {};
      decoded.forEach((key, value) {
        if (value is Map) {
          final Map<String, double> edges = {};
          value.forEach((k2, v2) {
            edges[k2.toString()] = (v2 as num).toDouble();
          });
          graph[key] = edges;
        }
      });
      return Success(graph);
    } catch (e) {
      debugPrint("Error in buildAffinityGraph: $e");
      return Failure("Failed to build affinity graph.", e);
    }
  }

  static Future<Result<Map<String, dynamic>>> analyzeTasteProfile(
    String eventsJson,
  ) async {
    try {
      final String result =
          await _channel.invokeMethod('analyze_taste_profile', {
        'events_json': eventsJson,
      });
      final decoded = jsonDecode(result) as Map<String, dynamic>;
      return Success(decoded);
    } catch (e) {
      debugPrint("Error in analyzeTasteProfile: $e");
      return Failure("Failed to analyze taste profile.", e);
    }
  }

  static Future<Result<List<Map<String, String>>>> relatedTracks(
    String videoId, {
    int limit = 24,
    bool forceRefresh = false,
  }) async {
    final cleanId = videoId.trim();
    if (cleanId.isEmpty) return const Success([]);

    final cacheKey = '${cleanId}_$limit';
    if (!forceRefresh) {
      final cached = _relatedMemCache[cacheKey];
      if (cached != null && cached.isValid) {
        return Success(cached.value);
      }
    }

    final inflight = _inflightRelated[cacheKey];
    if (inflight != null) return inflight;

    final Future<Result<List<Map<String, String>>>> future = (() async {
      try {
        final dynamic result = await _channel.invokeMethod('related_tracks', {
          'videoId': cleanId,
          'limit': limit,
        }).timeout(const Duration(seconds: 10));
        final data = _decodeSongList(result);
        if (data.isNotEmpty) {
          _putBounded(_relatedMemCache, cacheKey, data, _recCacheTtlMs);
        }
        return Success<List<Map<String, String>>>(data);
      } catch (e) {
        debugPrint("Error in relatedTracks: $e");
        return Failure<List<Map<String, String>>>(
          "Failed to fetch related tracks.",
          e,
        );
      } finally {
        _inflightRelated.remove(cacheKey);
      }
    })();

    _inflightRelated[cacheKey] = future;
    return future;
  }

  static Future<Result<List<Map<String, String>>>> moodMix(
    String mood, {
    int limit = 24,
    bool forceRefresh = false,
  }) async {
    final cleanMood = mood.trim().toLowerCase();
    if (cleanMood.isEmpty) return const Success([]);

    final cacheKey = '${cleanMood}_$limit';
    if (!forceRefresh) {
      final cached = _moodMixMemCache[cacheKey];
      if (cached != null && cached.isValid) {
        return Success(cached.value);
      }
    }

    final inflight = _inflightMoodMix[cacheKey];
    if (inflight != null) return inflight;

    final Future<Result<List<Map<String, String>>>> future = (() async {
      try {
        final dynamic result = await _channel.invokeMethod('mood_mix', {
          'mood': mood,
          'limit': limit,
        }).timeout(const Duration(seconds: 10));
        final data = _decodeSongList(result);
        if (data.isNotEmpty) {
          _putBounded(_moodMixMemCache, cacheKey, data, _recCacheTtlMs);
        }
        return Success<List<Map<String, String>>>(data);
      } catch (e) {
        debugPrint("Error in moodMix: $e");
        return Failure<List<Map<String, String>>>(
          "Failed to load mood mix.",
          e,
        );
      } finally {
        _inflightMoodMix.remove(cacheKey);
      }
    })();

    _inflightMoodMix[cacheKey] = future;
    return future;
  }
}
