import '../../services/recommender_service.dart';

typedef HomeSection = Map<String, dynamic>;
typedef _Track = Map<String, String>;

/// One selection pass in display order. Each accepted shelf reserves its
/// tracks for the whole page, even when they are inside a mix.
class HomeFeed {
  final _service = RecommenderService.instance;
  late final _hidden = _service.suppressedIds;
  final _ids = <String>{};
  final _songs = <String>{};
  final sections = <HomeSection>[];

  static List<HomeSection> clean(Iterable<HomeSection> source) {
    final feed = HomeFeed();
    for (final section in source) {
      feed.add(section);
    }
    return feed.sections;
  }

  static Set<String> discoveryKeys(List<HomeSection> sections) {
    // Move tracks from "More picks" into the main mood mix on refresh.
    // Penalizing both lists equally would keep the same first twelve songs.
    final primary = sections.any((s) => s['layout'] == 'mood_hero')
        ? 'mood_hero'
        : 'quick_picks';
    return {
      for (final section in sections)
        if (section['layout'] == primary)
          for (final t in (section['tracks'] as List).whereType<Map>())
            RecommenderService.normalizeTrackKey(t['title'], t['artist']),
    };
  }

  void add(HomeSection section, {int minimum = 1, int? limit}) {
    if (section['layout'] == 'mix_carousel') {
      final mixes = <HomeSection>[];
      for (final mix
          in (section['mixes'] as List? ?? const []).whereType<Map>()) {
        final songs = _select(mix, minimum: 4, limit: 12, playableOnly: true);
        if (songs.isEmpty) continue;
        mixes.add({
          ...Map<String, dynamic>.from(mix),
          'title': 'My Mix ${mixes.length + 1}',
          'subtitle': RecommenderService.featuredArtists(songs),
          'tracks': songs,
        });
      }
      if (mixes.isNotEmpty) sections.add({...section, 'mixes': mixes});
      return;
    }

    final tracks = _select(section, minimum: minimum, limit: limit);
    if (tracks.isEmpty) return;
    sections.add({
      ...section,
      if (section['layout'] == 'artists') 'title': 'Artists to explore',
      if (section['layout'] == 'mood_hero' && section['fallback'] != true)
        'subtitle': RecommenderService.featuredArtists(tracks),
      'tracks': tracks,
    });
  }

  List<_Track> _select(
    Map section, {
    required int minimum,
    int? limit,
    bool playableOnly = false,
  }) {
    final tracks = <_Track>[];
    final ids = <String>{};
    final songs = <String>{};
    for (final raw
        in (section['tracks'] as List? ?? const []).whereType<Map>()) {
      final track = raw is _Track
          ? raw
          : raw.map((k, v) => MapEntry(k.toString(), v?.toString() ?? ''));
      final id = track['videoId'] ?? '';
      final type = track['type'] ?? 'song';
      final playable = type == 'song' || type == 'video';
      if (id.isEmpty ||
          _hidden.contains(id) ||
          _ids.contains(id) ||
          ids.contains(id) ||
          (playableOnly && !playable) ||
          _service.isArtistMuted(track['artist'] ?? '') ||
          (type == 'artist' && _service.isArtistMuted(track['title'] ?? ''))) {
        continue;
      }
      if (playable) {
        final key = RecommenderService.normalizeTrackKey(
            track['title'], track['artist']);
        // Missing credits are common in a remote chart. IDs are safer there.
        if (!key.startsWith('|') &&
            !key.endsWith('|') &&
            (_songs.contains(key) || !songs.add(key))) {
          continue;
        }
      }
      ids.add(id);
      tracks.add(track);
      if (tracks.length == limit) break;
    }
    if (tracks.length < minimum) return [];
    _ids.addAll(ids);
    _songs.addAll(songs);
    return tracks;
  }

  void addRemote(Iterable<HomeSection> remote) {
    for (final section in remote) {
      final title = (section['title']?.toString() ?? '').trim();
      final lower = title.toLowerCase();
      final quick = lower.contains('quick picks');
      if (title.isEmpty ||
          lower.contains('listen again') ||
          lower.contains('inspired by your recent') ||
          (quick && sections.any((s) => s['layout'] == 'quick_picks'))) {
        continue;
      }
      add({
        'title': title,
        'layout': quick ? 'quick_picks' : 'carousel',
        'tracks': section['tracks'],
      }, minimum: sections.isEmpty ? 1 : 3);
    }
  }
}
