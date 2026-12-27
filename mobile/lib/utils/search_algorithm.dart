import 'dart:math' as math;

class SearchAlgorithm {
  static final _spaces = RegExp(r'\s+');
  static String _normalize(String? text) {
    final value = (text ?? '').trim().toLowerCase();
    if (value.contains('  ') || value.contains('\t') || value.contains('\n')) {
      return value.replaceAll(_spaces, ' ');
    }
    return value;
  }

  static List<Map<String, String>> localMatches(
    Iterable<Map<String, String>> library,
    String query, {
    String? filterType,
  }) =>
      SearchIndex(library).matches(query, filterType: filterType);

  static List<Map<String, String>> optimizeResults(
    List<Map<String, String>> rawItems,
    String query,
  ) {
    final ids = <String>{};
    final items = rawItems.where((track) {
      final id = track['videoId'] ?? '';
      return id.isEmpty || ids.add(id);
    }).toList();
    final q = _normalize(query);
    if (items.isEmpty || q.isEmpty) return items;

    final titles = items.map((track) => _normalize(track['title'])).toList();
    var best = titles.indexOf(q);
    if (best < 0) {
      for (var i = 0; i < items.length; i++) {
        if (titles[i].length + 2 > q.length) continue;
        final artist = _normalize(items[i]['artist']);
        if (artist.isNotEmpty &&
            (q == '${titles[i]} $artist' || q == '$artist ${titles[i]}')) {
          best = i;
          break;
        }
      }
    }
    // Keep short queries in catalogue order. Bound fuzzy work on pasted text.
    if (best < 0 && q.length >= 4 && q.length <= 80) {
      var maxEdits = math.min(3, q.length ~/ 4);
      for (var i = 0; i < titles.length && maxEdits > 0; i++) {
        if ((titles[i].length - q.length).abs() > maxEdits) continue;
        final distance = _levenshtein(titles[i], q, maxEdits);
        if (distance <= maxEdits) {
          best = i;
          maxEdits = distance - 1;
        }
      }
    }
    if (best < 0) return items;

    final first = items.removeAt(best);
    final artists = _normalize(first['artist'])
        .split(',')
        .map((s) => s.trim())
        .toSet()
      ..remove('');
    final related = <Map<String, String>>[];
    if (first['type'] != 'artist' && artists.isNotEmpty) {
      items.removeWhere((item) {
        if (item['type'] != 'artist' ||
            !artists.contains(_normalize(item['title']))) {
          return false;
        }
        related.add(item);
        return true;
      });
    }
    return [first, ...related, ...items];
  }

  // Edits outside this diagonal band cannot beat the current match.
  static int _levenshtein(String a, String b, int limit) {
    var previous = List.generate(b.length + 1, (i) => i);
    var row = List<int>.filled(b.length + 1, limit + 1);
    for (var i = 1; i <= a.length; i++) {
      final low = math.max(1, i - limit);
      final high = math.min(b.length, i + limit);
      row[low - 1] = low == 1 ? i : limit + 1;
      if (high < b.length) row[high + 1] = limit + 1;
      var minDistance = limit + 1;
      for (var j = low; j <= high; j++) {
        final cost = a.codeUnitAt(i - 1) == b.codeUnitAt(j - 1) ? 0 : 1;
        row[j] = math.min(
            math.min(row[j - 1], previous[j]) + 1, previous[j - 1] + cost);
        minDistance = math.min(minDistance, row[j]);
      }
      if (minDistance > limit) return limit + 1;
      final tmp = row;
      row = previous;
      previous = tmp;
    }
    return previous.last;
  }

  /// Extracts explicitly unmasked subtitles for UI displaying.
  static String getSubtitle(
    Map<String, String> track,
    String type, {
    required bool isTopCard,
  }) {
    final topArtist = track['artist'] ?? '';
    final duration = track['duration'] ?? '';

    // If it is a standard list item for a track, YTMusic style shows just "Artist • length"
    if (!isTopCard && (type == 'song' || type == 'video')) {
      if (topArtist.isNotEmpty && duration.isNotEmpty) {
        return '$topArtist • $duration';
      }
      if (topArtist.isNotEmpty) return topArtist;
      return 'Unknown';
    }

    if (type == 'artist') {
      return 'Artist';
    } else if (type == 'album') {
      return topArtist.isNotEmpty ? 'Album • $topArtist' : 'Album';
    } else if (type == 'playlist') {
      return topArtist.isNotEmpty ? 'Playlist • $topArtist' : 'Playlist';
    } else if (type == 'video') {
      return topArtist.isNotEmpty ? 'Video • $topArtist' : 'Video';
    } else {
      return topArtist.isNotEmpty ? 'Song • $topArtist' : 'Song';
    }
  }
}

typedef _SearchRow = ({
  Map<String, String> track,
  String title,
  String text,
  String filter,
});

/// Normalize once per library snapshot rather than once per keystroke.
class SearchIndex {
  final _rows = <_SearchRow>[];
  List<_SearchRow>? _candidates;
  String _lastQuery = '';
  String? _lastFilter;

  SearchIndex(Iterable<Map<String, String>> tracks) {
    final seen = <String>{};
    for (final track in tracks) {
      final id = track['videoId'] ?? '';
      if (id.isEmpty || !seen.add(id)) continue;
      final title = SearchAlgorithm._normalize(track['title']);
      final artist = SearchAlgorithm._normalize(track['artist']);
      _rows.add((
        track: track,
        filter: "${track['type'] ?? 'song'}s",
        title: title,
        text: '$title $artist',
      ));
    }
  }

  List<Map<String, String>> matches(String query, {String? filterType}) {
    final q = SearchAlgorithm._normalize(query);
    if (q.isEmpty) return [];
    final words = q.contains(' ') ? q.split(' ') : null;
    final exact = <Map<String, String>>[];
    final prefix = <Map<String, String>>[];
    final other = <Map<String, String>>[];
    // Extending a query can only narrow the candidates. Retain all matches
    // (even beyond the 12 displayed), so a later exact match isn't lost.
    final rows = _lastFilter == filterType && q.startsWith(_lastQuery)
        ? _candidates ?? _rows
        : _rows;
    final candidates = <_SearchRow>[];
    for (final row in rows) {
      if (filterType != null && row.filter != filterType) continue;
      if (words == null ? !row.text.contains(q) : !words.every(row.text.contains)) {
        continue;
      }
      candidates.add(row);
      if (row.title == q) {
        if (exact.length < 12) exact.add(row.track);
      } else if (prefix.length < 12 && row.title.startsWith(q)) {
        prefix.add(row.track);
      } else if (other.length < 12) {
        other.add(row.track);
      }
    }
    _lastQuery = q;
    _lastFilter = filterType;
    _candidates = candidates;
    return [...exact, ...prefix, ...other].take(12).toList();
  }
}
