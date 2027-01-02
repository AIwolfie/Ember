import 'package:ember_flutter/screens/home/home_feed.dart';
import 'package:ember_flutter/services/recommender_service.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, String> song(String id, [String? title, String? artist]) => {
      'videoId': id,
      'title': title ?? 'Track $id',
      'artist': artist ?? 'Group $id',
      'type': 'song',
    };

void main() {
  test(
      'replays win across uploads and the next eligible quick pick fills the gap',
      () {
    final feed = HomeFeed();
    feed.add({
      'layout': 'listen_again',
      'tracks': [song('a', 'Open sky', 'River')]
    });
    feed.add({
      'layout': 'quick_picks',
      'tracks': [
        song('b', 'Open Sky (Official Audio)', 'River - Topic'),
        song('c', 'Open sky (Live Version)', 'River'),
        song('d', 'Open sky (Remix)', 'River'),
        song('e'),
      ]
    }, limit: 2);
    expect(feed.sections[1]['tracks'], [
      song('c', 'Open sky (Live Version)', 'River'),
      song('d', 'Open sky (Remix)', 'River')
    ]);
    expect(HomeFeed.discoveryKeys(feed.sections),
        {'open sky (live version)|river', 'open sky (remix)|river'});
  });

  test(
      'discarded mixes do not consume tracks and cached credits reflect retained songs',
      () {
    final all = [
      for (final id in ['a', 'b', 'c', 'd', 'e']) song(id)
    ];
    final visible = HomeFeed.clean([
      {
        'layout': 'quick_picks',
        'tracks': [song('a')]
      },
      {
        'layout': 'mix_carousel',
        'mixes': [
          {'tracks': all.take(4).toList()},
          {'subtitle': 'Missing artist', 'tracks': all},
        ]
      },
      {
        'layout': 'carousel',
        'tracks': [song('f', 'Track d (Lyrics)', 'Group d')]
      },
    ]);
    expect(visible, hasLength(2));
    final mix = visible.last['mixes'].single;
    expect(mix['tracks'], all.skip(1).toList());
    expect(mix['subtitle'], 'Group b, Group c, Group d');
    expect(HomeFeed.clean(visible), visible);
  });

  test('bounded skip evidence can recover with completions and older history',
      () {
    const day = Duration.millisecondsPerDay;
    double penalty(int skips, int completes, [int age = 0]) =>
        RecommenderService.skipPenalty({
          'earlySkipCount': skips,
          'completeCount': completes,
          'lastPlayedAt': (300 - age) * day,
        }, 300 * day);
    expect(penalty(0, 0), 0);
    expect(penalty(1, 0), lessThan(penalty(2, 0)));
    expect(penalty(1000, 0), lessThan(48));
    expect(penalty(2, 0, 45), closeTo(penalty(2, 0) / 2, 0.01));
    expect(penalty(2, 8), lessThan(6));
  });

  test(
      'only refreshed discovery favors alternatives, without starving small pools',
      () {
    final rec = RecommenderService.instance;
    final old = song('first', 'Horizons (Lyrics)', 'Wave');
    final newTrack = song('second');
    List<String> picks(bool home, {bool small = false}) => rec
        .rankAndFilterCandidates(
          sourceLists: [
            [old, if (!small) newTrack]
          ],
          previousPicks: {'horizons|wave'},
          forHome: home,
        )
        .map((t) => t['videoId']!)
        .toList();
    expect(picks(true), ['second', 'first']);
    expect(picks(false), ['first', 'second']);
    expect(picks(true, small: true), ['first']);
  });
}
