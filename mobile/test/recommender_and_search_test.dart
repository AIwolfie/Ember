import 'package:flutter_test/flutter_test.dart';
import 'package:ember_flutter/services/python_service.dart';
import 'package:ember_flutter/services/recommender_service.dart';
import 'package:ember_flutter/utils/search_algorithm.dart';

void main() {
  group('RecommenderService helpers & ranking', () {
    test('normalizeArtist strips Topic suffix and ignores placeholders', () {
      expect(RecommenderService.normalizeArtist('Arijit Singh - Topic'), 'Arijit Singh');
      expect(RecommenderService.normalizeArtist('Unknown Artist'), '');
      expect(RecommenderService.normalizeArtist('Various Artists'), '');
    });

    test('splitArtists splits collaborations without duplicates', () {
      expect(
        RecommenderService.splitArtists('Pritam, Arijit Singh & Pritam feat. Shreya Ghoshal'),
        ['Pritam', 'Arijit Singh', 'Shreya Ghoshal'],
      );
    });

    test('normalizeTrackKey merges video/audio/lyric upload variants', () {
      final k1 = RecommenderService.normalizeTrackKey('Tum Hi Ho', 'Arijit Singh');
      final k2 = RecommenderService.normalizeTrackKey(
        'Tum Hi Ho (Official Music Video)',
        'Arijit Singh - Topic',
      );
      final k3 = RecommenderService.normalizeTrackKey(
        'Tum Hi Ho [Lyrics]',
        'Arijit Singh',
      );
      expect(k1, k2);
      expect(k1, k3);
    });

    test('isDerivativeVariant detects slowed/reverb/cover/live variants', () {
      expect(RecommenderService.isDerivativeVariant('Song (Slowed + Reverb)'), isTrue);
      expect(RecommenderService.isDerivativeVariant('Song - Sped Up'), isTrue);
      expect(RecommenderService.isDerivativeVariant('Song (Official Audio)'), isFalse);
    });

    test('rankAndFilterCandidates deduplicates variants and enforces artist diversity', () {
      final rec = RecommenderService.instance;
      final list = <Map<String, String>>[
        {'videoId': 'v1', 'title': 'Track A', 'artist': 'Artist 1'},
        {'videoId': 'v2', 'title': 'Track A (Lyrics)', 'artist': 'Artist 1'},
        {'videoId': 'v3', 'title': 'Track B', 'artist': 'Artist 1'},
        {'videoId': 'v4', 'title': 'Track C', 'artist': 'Artist 1'},
        {'videoId': 'v5', 'title': 'Track D', 'artist': 'Artist 2'},
        {'videoId': 'v6', 'title': 'Track E', 'artist': 'Artist 3'},
      ];

      final ranked = rec.rankAndFilterCandidates(
        sourceLists: [list],
        excludeIds: {'v99'},
        limit: 10,
        forHome: true,
      );

      // v2 is a duplicate title variant of v1, so it must be deduped out
      final ids = ranked.map((e) => e['videoId']).toList();
      expect(ids, isNot(contains('v2')));
      expect(ids, containsAll(['v1', 'v5', 'v6']));
      // Artist 1 should not appear back-to-back ahead of Artist 2/3
      expect(ranked.first['artist'], 'Artist 1');
      expect(ranked[1]['artist'], isNot('Artist 1'));
    });
  });

  group('SearchAlgorithm.optimizeResults', () {
    test('typing, backspacing and changing filters preserve hidden matches', () {
      final index = SearchIndex([
        for (var i = 0; i < 40; i++)
          {'videoId': 'item$i', 'title': 'Sky $i', 'artist': 'Group'},
        {'videoId': 'last', 'title': 'Sky light', 'artist': 'Sun'},
        {'videoId': 'artist', 'title': 'Sky light', 'type': 'artist'},
      ]);
      expect(index.matches('sky', filterType: 'songs'), hasLength(12));
      expect(index.matches('sky light', filterType: 'songs').single['videoId'], 'last');
      expect(index.matches('sky light sun', filterType: 'songs').single['videoId'], 'last');
      expect(index.matches('sky', filterType: 'songs'), hasLength(12));
      expect(index.matches('sky light', filterType: 'artists').single['videoId'], 'artist');
      expect(index.matches('group sky 39').single['videoId'], 'item39');
    });

    test('preserves multiple artists when searching under Artists filter', () {
      final raw = <Map<String, String>>[
        {'videoId': 'a1', 'title': 'Arijit Singh', 'artist': 'Arijit Singh', 'type': 'artist'},
        {'videoId': 'a2', 'title': 'Atif Aslam', 'artist': 'Atif Aslam', 'type': 'artist'},
        {'videoId': 'a3', 'title': 'Armaan Malik', 'artist': 'Armaan Malik', 'type': 'artist'},
      ];

      final out = SearchAlgorithm.optimizeResults(raw, 'Arijit Singh');
      expect(out.length, 3);
      expect(out.map((e) => e['title']).toList(), containsAll(['Arijit Singh', 'Atif Aslam', 'Armaan Malik']));
    });

    test('hoists exact song match and keeps its artist underneath', () {
      final raw = <Map<String, String>>[
        {'videoId': 's1', 'title': 'Other Song', 'artist': 'Other', 'type': 'song'},
        {'videoId': 'a1', 'title': 'Artist X', 'artist': 'Artist X', 'type': 'artist'},
        {'videoId': 's2', 'title': 'Target Song', 'artist': 'Artist X', 'type': 'song'},
      ];

      final out = SearchAlgorithm.optimizeResults(raw, 'Target Song');
      expect(out[0]['videoId'], 's2');
      expect(out[1]['videoId'], 'a1');
      expect(out.length, 3);
    });

    test('PythonService synchronous cache helpers return null on miss', () {
      expect(PythonService.getCachedSearch('nonexistent_query'), isNull);
      expect(PythonService.getCachedStreamUrlSync('nonexistent_id'), isNull);
    });
  });
}
